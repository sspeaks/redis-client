{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-name-shadowing #-}

module ClusterTunnel
  ( serveSmartProxy
  , servePinnedProxy
  , servePinnedProxyWith
  , SmartProxyFrameResult (..)
  , smartProxyFrameLimit
  , smartProxyDecoder
  , parseSmartProxyFrames
  , PinnedProxyLogMode (..)
  , PinnedProxyLogEntry (..)
  , emitPinnedProxyTrafficLog
  , PinnedRequest (..)
  , PinnedRequestScanner
  , initialPinnedRequestScanner
  , scanPinnedRequests
  , PinnedResponseResult (..)
  , PinnedResponseState
  , pinnedResponseFrameLimit
  , initialPinnedResponseState
  , pinnedResponseStateWithLimit
  , pinnedResponseIdle
  , parsePinnedResponses
  ) where

import           Control.Concurrent                                   (MVar,
                                                                       forkIO,
                                                                       newEmptyMVar,
                                                                       putMVar,
                                                                       takeMVar)
import           Control.Concurrent.Async                             (cancel,
                                                                       waitCatch,
                                                                       waitEitherCatch,
                                                                       withAsync)
import           Control.Exception                                    (SomeException,
                                                                       bracket,
                                                                       finally,
                                                                       throwIO,
                                                                       try)
import           Control.Monad                                        (forever,
                                                                       void,
                                                                       when)
import qualified Data.ByteString                                      as BS
import qualified Data.ByteString.Builder                              as Builder
import qualified Data.ByteString.Char8                                as BS8
import qualified Data.ByteString.Lazy                                 as LBS
import           Data.Char                                            (toUpper)
import           Data.Either                                          (isRight)
import           Data.Foldable                                        (toList)
import           Data.IORef                                           (IORef,
                                                                       atomicModifyIORef',
                                                                       newIORef,
                                                                       readIORef)
import           Data.List                                            (foldl')
import qualified Data.Map.Strict                                      as Map
import           Data.Sequence                                        ((|>))
import qualified Data.Sequence                                        as Seq
import           Database.Redis.Client                                (Client (..),
                                                                       ConnectionStatus (..))
import           Database.Redis.Cluster                               (NodeAddress (..))
import           Database.Redis.Cluster.Client                        (ClusterClient,
                                                                       clusterMasterAddresses,
                                                                       connectClusterNode,
                                                                       forwardClusterFrame)
import           Database.Redis.Cluster.Internal.ClientImplementation (RedirectionInfo (..),
                                                                       parseRedirectionError)
import           Database.Redis.Resp                                  (DecodeError (..),
                                                                       DecodeLimit (..),
                                                                       Decoder,
                                                                       Encodable (encode),
                                                                       RespData (..),
                                                                       RespFrame (..),
                                                                       feedDecoder,
                                                                       finishDecoder,
                                                                       newDecoder,
                                                                       renderDecodeError,
                                                                       respFrameGrammar,
                                                                       respValueGrammar)
import           Network.Socket                                       (Family (..),
                                                                       SockAddr (..),
                                                                       Socket,
                                                                       SocketOption (..),
                                                                       SocketType (..),
                                                                       bind,
                                                                       defaultProtocol,
                                                                       listen,
                                                                       setSocketOption,
                                                                       socket,
                                                                       tupleToHostAddress)
import qualified Network.Socket                                       as S
import           Network.Socket.ByteString                            (recv,
                                                                       sendAll)
import           System.IO                                            (BufferMode (LineBuffering),
                                                                       hFlush,
                                                                       hSetBuffering,
                                                                       stdout)
import           System.Timeout                                       (timeout)
import           Text.Printf                                          (printf)

data PinnedProxyLogMode
  = PinnedProxyLifecycleOnly
  | PinnedProxyVerboseTraffic
  deriving (Eq, Show)

data PinnedProxyLogEntry = PinnedProxyLogEntry
  { pinnedProxyLogMessage :: String
  , pinnedProxyLogFlush   :: Bool
  }
  deriving (Eq, Show)

type PinnedProxyLogSink = PinnedProxyLogEntry -> IO ()

data PinnedProxyTransferStats = PinnedProxyTransferStats
  { pinnedProxyClientChunks :: !Int
  , pinnedProxyClientBytes  :: !Int
  , pinnedProxyRedisChunks  :: !Int
  , pinnedProxyRedisBytes   :: !Int
  }
  deriving (Eq, Show)

emptyPinnedProxyTransferStats :: PinnedProxyTransferStats
emptyPinnedProxyTransferStats =
  PinnedProxyTransferStats
    { pinnedProxyClientChunks = 0
    , pinnedProxyClientBytes = 0
    , pinnedProxyRedisChunks = 0
    , pinnedProxyRedisBytes = 0
    }

stdoutPinnedProxyLogSink :: PinnedProxyLogSink
stdoutPinnedProxyLogSink entry = do
  putStrLn (pinnedProxyLogMessage entry)
  when (pinnedProxyLogFlush entry) $
    hFlush stdout

emitPinnedProxyLog :: PinnedProxyLogSink -> Bool -> String -> IO ()
emitPinnedProxyLog sink shouldFlush message =
  sink
    PinnedProxyLogEntry
      { pinnedProxyLogMessage = message
      , pinnedProxyLogFlush = shouldFlush
      }

emitPinnedProxyTrafficLog ::
  PinnedProxyLogMode ->
  PinnedProxyLogSink ->
  NodeAddress ->
  String ->
  BS.ByteString ->
  IO ()
emitPinnedProxyTrafficLog logMode sink addr direction payload =
  case logMode of
    PinnedProxyLifecycleOnly -> pure ()
    PinnedProxyVerboseTraffic ->
      emitPinnedProxyLog sink False $
        printf "[Pinned %s:%d] %s %d bytes preview=%s"
          (nodeHost addr)
          (nodePort addr)
          direction
          (BS.length payload)
          (renderPinnedProxyPayloadPreview payload)

renderPinnedProxyPayloadPreview :: BS.ByteString -> String
renderPinnedProxyPayloadPreview payload =
  let previewLimit = 96
      preview = show (BS.take previewLimit payload)
  in if BS.length payload > previewLimit
       then preview ++ "..."
       else preview

recordPinnedProxyClientChunk ::
  IORef PinnedProxyTransferStats ->
  BS.ByteString ->
  IO ()
recordPinnedProxyClientChunk statsRef payload =
  atomicModifyIORef' statsRef $ \stats ->
    ( stats
        { pinnedProxyClientChunks = pinnedProxyClientChunks stats + 1
        , pinnedProxyClientBytes = pinnedProxyClientBytes stats + BS.length payload
        }
    , ()
    )

recordPinnedProxyRedisChunk ::
  IORef PinnedProxyTransferStats ->
  BS.ByteString ->
  IO ()
recordPinnedProxyRedisChunk statsRef payload =
  atomicModifyIORef' statsRef $ \stats ->
    ( stats
        { pinnedProxyRedisChunks = pinnedProxyRedisChunks stats + 1
        , pinnedProxyRedisBytes = pinnedProxyRedisBytes stats + BS.length payload
        }
    , ()
    )

formatPinnedProxyTransferStats :: PinnedProxyTransferStats -> String
formatPinnedProxyTransferStats stats =
  printf
    "client=%d chunks/%d bytes redis=%d chunks/%d bytes"
    (pinnedProxyClientChunks stats)
    (pinnedProxyClientBytes stats)
    (pinnedProxyRedisChunks stats)
    (pinnedProxyRedisBytes stats)

-- | Smart proxy mode: Makes cluster appear as single Redis instance
-- Creates single listening socket and routes commands to appropriate nodes
serveSmartProxy :: (Client client) =>
  ClusterClient client ->
  IO ()
serveSmartProxy clusterClient = do
  hSetBuffering stdout LineBuffering
  bracket (socket AF_INET Stream defaultProtocol) S.close $ \sock -> do
    setSocketOption sock ReuseAddr 1
    bind sock (SockAddrInet 6379 (tupleToHostAddress (127, 0, 0, 1)))
    listen sock 1024
    putStrLn "Smart proxy listening on localhost:6379"
    putStrLn "Cluster will appear as single Redis instance to clients"
    hFlush stdout

    -- Accept connections in a loop
    forever $ do
      (clientSock, clientAddr) <- S.accept sock
      printf "Accepted connection from %s\n" (show clientAddr)
      hFlush stdout

      -- Handle each client in a separate thread
      void $ forkIO $
        finally
          (handleSmartProxyClient clusterClient clientSock)
          (S.close clientSock)

-- | Handle a single client connection in smart proxy mode
handleSmartProxyClient :: (Client client) =>
  ClusterClient client ->
  Socket ->
  IO ()
handleSmartProxyClient clusterClient clientSock = do
  loop smartProxyDecoder
  where
    loop decoder = do
      -- Receive data from client
      dat <- recv clientSock 4096
      if BS.null dat
        then do
          when (not $ isRight $ finishDecoder decoder) $
            putStrLn "Client disconnected with incomplete RESP command"
          putStrLn "Client disconnected"
        else
          case parseSmartProxyFrames decoder dat of
            SmartProxyFrames commands nextDecoder -> do
              mapM_ executeCommand commands
              loop nextDecoder
            SmartProxyFrameError commands err -> do
              mapM_ executeCommand commands
              printf "Failed to parse RESP: %s\n" err
              sendError $ "ERR Failed to parse command: " ++ err

    executeCommand respData =
      forwardClusterFrame clusterClient respData >>= sendResponse

    sendError message =
      sendResponse $ RespError (BS8.pack message)

    sendResponse response =
      sendAll clientSock (LBS.toStrict $ Builder.toLazyByteString $ encode response)

-- | Maximum number of bytes in one client request frame.  This bounds retained
-- TCP stream state independently of the fixed-size socket reads.
smartProxyFrameLimit :: Int
smartProxyFrameLimit = 1024 * 1024

-- | Results from draining all complete RESP request frames in a TCP chunk.
-- On failure, the preceding complete frames remain available to preserve stream
-- ordering, while the caller must terminate the connection without using bytes
-- after the invalid frame.
data SmartProxyFrameResult
  = SmartProxyFrames ![RespData] !(Decoder RespData)
  | SmartProxyFrameError ![RespData] !String

-- | A request decoder at a frame boundary, bounded by 'smartProxyFrameLimit'.
smartProxyDecoder :: Decoder RespData
smartProxyDecoder = newDecoder respValueGrammar (MaxFrameBytes smartProxyFrameLimit)

-- | Feed a TCP chunk to the request decoder and extract every complete RESP
-- frame.  The returned decoder holds any incomplete frame for the next read.
parseSmartProxyFrames ::
  Decoder RespData ->
  BS.ByteString ->
  SmartProxyFrameResult
parseSmartProxyFrames decoder chunk =
  case feedDecoder decoder chunk of
    (frames, Right next) -> SmartProxyFrames frames next
    (frames, Left (DecodeLimitExceeded limit)) ->
      SmartProxyFrameError frames ("request frame exceeds " ++ show limit ++ " byte limit")
    (frames, Left err) ->
      SmartProxyFrameError frames ("invalid RESP frame: " ++ renderDecodeError err)

-- | Pinned proxy mode: One listener per cluster node
-- Each listener forwards to its corresponding cluster node
servePinnedProxy :: (Client client) =>
  ClusterClient client ->
  IO ()
servePinnedProxy = servePinnedProxyWith PinnedProxyLifecycleOnly

servePinnedProxyWith :: (Client client) =>
  PinnedProxyLogMode ->
  ClusterClient client ->
  IO ()
servePinnedProxyWith logMode clusterClient = do
  hSetBuffering stdout LineBuffering

  masters <- clusterMasterAddresses clusterClient

  when (null masters) $ do
    putStrLn "ERROR: No master nodes found in cluster topology"
    throwIO (userError "No master nodes in cluster")

  emitPinnedProxyLog
    stdoutPinnedProxyLogSink
    True
    (printf "Pinned proxy mode: Creating %d listeners for cluster nodes" (length masters))

  -- Create a listener for each master node
  mvars <- mapM (createPinnedListener logMode stdoutPinnedProxyLogSink clusterClient) masters

  emitPinnedProxyLog
    stdoutPinnedProxyLogSink
    True
    "All pinned listeners started. Press Ctrl+C to stop."

  -- Wait for all threads to complete (they won't unless there's an error)
  mapM_ takeMVar mvars

-- | Create a listener for a specific cluster node
createPinnedListener :: (Client client) =>
  PinnedProxyLogMode ->
  PinnedProxyLogSink ->
  ClusterClient client ->
  NodeAddress ->
  IO (MVar ())
createPinnedListener logMode logSink clusterClient addr = do
  mvar <- newEmptyMVar
  let localPort = nodePort addr

  void $ forkIO $ do
    result <- try $ bracket (socket AF_INET Stream defaultProtocol) S.close $ \sock -> do
      setSocketOption sock ReuseAddr 1
      bind sock (SockAddrInet (fromIntegral localPort) (tupleToHostAddress (127, 0, 0, 1)))
      listen sock 1024
      emitPinnedProxyLog
        logSink
        True
        (printf "Pinned listener on localhost:%d -> %s:%d"
          localPort (nodeHost addr) (nodePort addr))

      -- Accept connections for this node
      forever $ do
        (clientSock, clientAddr) <- S.accept sock
        emitPinnedProxyLog
          logSink
          True
          (printf "[Port %d] Accepted connection from %s" localPort (show clientAddr))

        -- Create dedicated connection for this pinned listener
        -- This is intentionally NOT using the connection pool because:
        -- 1. Pinned listeners maintain long-lived, persistent connections
        -- 2. Each listener needs its own connection tied to its lifecycle
        -- 3. Connection lifetime matches listener lifetime (closed when listener stops)
        redisConn <- connectClusterNode clusterClient addr
        statsRef <- newIORef emptyPinnedProxyTransferStats

        -- Handle forwarding in a separate thread
        void $ forkIO $ do
          result <- try $ forwardPinnedConnection logMode logSink statsRef clientSock redisConn addr
          stats <- readIORef statsRef
          case result of
            Left (e :: SomeException) -> do
              emitPinnedProxyLog
                logSink
                True
                (printf "[Port %d] Forwarding error: %s (%s)"
                  localPort
                  (show e)
                  (formatPinnedProxyTransferStats stats))
            Right _ -> do
              emitPinnedProxyLog
                logSink
                True
                (printf "[Port %d] Forwarding completed normally (%s)"
                  localPort
                  (formatPinnedProxyTransferStats stats))
          finally
            (do
              S.close clientSock
              close redisConn)
            (return ())

    case result of
      Left (e :: SomeException) -> do
        emitPinnedProxyLog
          logSink
          True
          (printf "Pinned listener on port %d failed: %s" localPort (show e))
        putMVar mvar ()
      Right _ -> putMVar mvar ()

  return mvar

-- | Forward traffic bidirectionally between client and cluster node.
-- Client bytes are forwarded unchanged; a copy is scanned to learn which
-- request each reply answers, so only topology replies and MOVED/ASK errors
-- are rewritten.  Completed replies are rewritten independently of TCP or TLS
-- chunking.
forwardPinnedConnection :: (Client client) =>
  PinnedProxyLogMode ->
  PinnedProxyLogSink ->
  IORef PinnedProxyTransferStats ->
  Socket ->
  client 'Connected ->
  NodeAddress ->
  IO ()
forwardPinnedConnection logMode logSink statsRef clientSock redisConn addr = do
  emitPinnedProxyLog
    logSink
    True
    (printf "[Pinned %s:%d] Starting forwarding loop" (nodeHost addr) (nodePort addr))
  expectedReplies <- newIORef Seq.empty
  withAsync (copyClientToRedis expectedReplies (Just initialPinnedRequestScanner)) $ \toRedis ->
    withAsync (copyRedisToClient expectedReplies initialPinnedResponseState) $ \toClient -> do
      result <- waitEitherCatch toRedis toClient
      case result of
        Left (Left err)  -> cancel toClient >> throwIO err
        Right (Left err) -> cancel toRedis >> throwIO err
        Left (Right ())  -> do
          -- Redis connections are persistent, so an upstream EOF cannot mark
          -- the last reply.  Drain briefly after client write-side EOF, then
          -- cancel the blocked reader to bound connection/task lifetime.
          drained <- timeout halfCloseDrainMicros (waitCatch toClient)
          case drained of
            Just (Left err) -> throwIO err
            _               -> cancel toClient
        Right (Right ()) -> cancel toRedis
  where
    copyClientToRedis expectedReplies scanner = do
      dat <- recv clientSock 4096
      if BS.null dat
        then pure ()
        else do
          recordPinnedProxyClientChunk statsRef dat
          emitPinnedProxyTrafficLog logMode logSink addr "client->redis" dat
          -- Requests are queued before their bytes reach Redis, so a reply
          -- can never be read before the request it answers is known.
          nextScanner <- case scanner of
            Nothing -> pure Nothing
            Just current -> do
              let (requests, continued) = scanPinnedRequests current dat
              atomicModifyIORef' expectedReplies $ \queue ->
                (foldl (|>) queue requests, ())
              pure continued
          send redisConn (LBS.fromStrict dat)
          copyClientToRedis expectedReplies nextScanner

    copyRedisToClient expectedReplies pending = do
      response <- receive redisConn
      if BS.null response
        then pure ()
        else do
          recordPinnedProxyRedisChunk statsRef response
          emitPinnedProxyTrafficLog logMode logSink addr "redis->client" response
          queued <- readIORef expectedReplies
          let (result, answered) = parsePinnedResponses (toList queued) pending response
          -- Only this thread removes entries, so dropping the answered prefix
          -- is safe while the client thread appends.
          atomicModifyIORef' expectedReplies $ \queue -> (Seq.drop answered queue, ())
          case result of
            PinnedResponses output nextPending -> do
              sendAll clientSock output
              copyRedisToClient expectedReplies nextPending
            PinnedResponseLimitExceeded output -> do
              sendAll clientSock output
              throwIO $ userError "pinned response exceeds 512 MiB compatibility limit"
            PinnedResponseMalformed output -> do
              sendAll clientSock output
              throwIO $ userError "pinned response contains malformed RESP framing"

halfCloseDrainMicros :: Int
halfCloseDrainMicros = 100000

-- | Maximum bulk payload accepted in one pinned response.  RESP framing bytes
-- are allowed in addition to this Redis payload limit.
pinnedResponseFrameLimit :: Int
pinnedResponseFrameLimit = 512 * 1024 * 1024

data PinnedResponseResult
  = PinnedResponses !BS.ByteString !PinnedResponseState
  | PinnedResponseLimitExceeded !BS.ByteString
  | PinnedResponseMalformed !BS.ByteString

-- | Where the pinned response stream is: decoding frames, or forwarding a
-- line that does not start with a RESP type until its newline.
data PinnedResponseState
  = PinnedFraming !Int !(Decoder RespFrame)
  | PinnedSkippingLine !Int

initialPinnedResponseState :: PinnedResponseState
initialPinnedResponseState = pinnedResponseStateWithLimit pinnedResponseFrameLimit

-- | A state with an injected payload limit for boundary tests.  The frame
-- may also hold the largest legal top-level bulk header and its terminators,
-- so a maximum Redis payload is accepted.
pinnedResponseStateWithLimit :: Int -> PinnedResponseState
pinnedResponseStateWithLimit payloadLimit = pinnedFramingState frameLimit
  where
    frameLimit = payloadLimit + length (show payloadLimit) + 5

pinnedFramingState :: Int -> PinnedResponseState
pinnedFramingState frameLimit =
  PinnedFraming frameLimit (newDecoder respFrameGrammar (MaxFrameBytes frameLimit))

-- | True when no partial response is retained.
pinnedResponseIdle :: PinnedResponseState -> Bool
pinnedResponseIdle (PinnedFraming _ decoder) = isRight (finishDecoder decoder)
pinnedResponseIdle (PinnedSkippingLine _)    = False

-- | Forward complete response frames.  Each reply is matched with the request
-- it answers, taken in order from the given expected replies; the second
-- result is how many of them were answered.  Only replies to CLUSTER SLOTS,
-- NODES and SHARDS and MOVED/ASK errors are rewritten; every other frame,
-- including RESP3 pushes and values outside 'RespData', is forwarded
-- byte-for-byte.  A line that does not start with a RESP type is forwarded
-- up to its newline.  Any other malformed frame terminates the connection
-- rather than allowing line resynchronization to reinterpret bytes that might
-- be payload.
parsePinnedResponses ::
  [PinnedRequest] ->
  PinnedResponseState ->
  BS.ByteString ->
  (PinnedResponseResult, Int)
parsePinnedResponses expected state chunk =
  case state of
    PinnedFraming frameLimit decoder -> frame frameLimit 0 expected BS.empty decoder chunk
    PinnedSkippingLine frameLimit -> skipLine frameLimit 0 expected BS.empty chunk
  where
    frame frameLimit answered requests output decoder input =
      let (frames, result) = feedDecoder decoder input
          (answered', requests', output') = foldl' forward (answered, requests, output) frames
       in case result of
            Right next ->
              (PinnedResponses output' (PinnedFraming frameLimit next), answered')
            Left (DecodeUnknownType rest) ->
              skipLine frameLimit answered' requests' output' rest
            Left (DecodeLimitExceeded _) ->
              (PinnedResponseLimitExceeded output', answered')
            Left _ ->
              (PinnedResponseMalformed output', answered')

    skipLine frameLimit answered requests output input =
      case BS.elemIndex 10 input of
        Just newline ->
          let consumed = newline + 1
           in frame frameLimit answered requests (output <> BS.take consumed input)
                (newDecoder respFrameGrammar (MaxFrameBytes frameLimit))
                (BS.drop consumed input)
        Nothing ->
          (PinnedResponses (output <> input) (PinnedSkippingLine frameLimit), answered)

    -- A push is out-of-band and answers no request.
    forward (answered, requests, output) (RespFrame bytes value)
      | BS.take 1 bytes == ">" = (answered, requests, output <> bytes)
      | otherwise =
          let (request, laterRequests, nextAnswered) = answer answered requests
           in ( nextAnswered
              , laterRequests
              , output <> maybe bytes (rewritePinnedReply request bytes) value
              )

    -- A reply with no queued request (a RESP2 Pub/Sub message, or anything
    -- after tracking stopped) is never treated as a topology reply.
    answer answered requests =
      case requests of
        request : laterRequests -> (request, laterRequests, answered + 1)
        []                      -> (PinnedOtherRequest, [], answered)

-- | What the pinned proxy needs to know about one client request.
data PinnedRequest
  = PinnedClusterSlots
  | PinnedClusterNodes
  | PinnedClusterShards
  | PinnedOtherRequest
  | PinnedStopTracking
    -- ^ The request breaks the one-reply-per-request order (Pub/Sub, MONITOR,
    -- CLIENT REPLY) or could not be framed.  Later replies are not matched
    -- with requests, so none of them is treated as a topology reply.
  deriving (Eq, Show)

-- | Streaming scanner for client request frames.  It keeps only the first two
-- arguments of the current request, truncated, so large values are skipped
-- without being buffered.
data PinnedRequestScanner = PinnedRequestScanner
  { scannerPhase     :: !ScanPhase
  , scannerArgsLeft  :: !Int
  , scannerArguments :: ![BS.ByteString]
  }

data ScanPhase
  = AwaitArrayHeader !BS.ByteString
  | AwaitBulkHeader !BS.ByteString
  | InBulkPayload !Int !BS.ByteString

initialPinnedRequestScanner :: PinnedRequestScanner
initialPinnedRequestScanner = PinnedRequestScanner (AwaitArrayHeader BS.empty) 0 []

-- | Classify every request completed by a chunk of client bytes.  The scanner
-- is 'Nothing' once tracking has stopped; the last request is then
-- 'PinnedStopTracking'.  Inline commands and malformed frames stop tracking.
scanPinnedRequests ::
  PinnedRequestScanner ->
  BS.ByteString ->
  ([PinnedRequest], Maybe PinnedRequestScanner)
scanPinnedRequests initial = go [] initial
  where
    go requests scanner input
      | BS.null input = (reverse requests, Just scanner)
      | otherwise =
          case scannerPhase scanner of
            AwaitArrayHeader partial ->
              readHeader requests partial input (\line -> scanner { scannerPhase = AwaitArrayHeader line }) $
                \line rest -> case parseHeader '*' line of
                  Just count
                    | count <= 0 -> go requests (scanner { scannerPhase = AwaitArrayHeader BS.empty }) rest
                    | otherwise ->
                        go requests (PinnedRequestScanner (AwaitBulkHeader BS.empty) count []) rest
                  Nothing -> stop requests
            AwaitBulkHeader partial ->
              readHeader requests partial input (\line -> scanner { scannerPhase = AwaitBulkHeader line }) $
                \line rest -> case parseHeader '$' line of
                  Just size
                    | size >= 0 && size <= pinnedResponseFrameLimit ->
                        go requests (scanner { scannerPhase = InBulkPayload (size + 2) BS.empty }) rest
                  _ -> stop requests
            InBulkPayload remaining captured ->
              let (taken, rest) = BS.splitAt remaining input
                  stillNeeded = remaining - BS.length taken
                  captured'
                    | length (scannerArguments scanner) < 2 =
                        BS.take capturedArgumentLimit
                          (captured <> BS.take capturedArgumentLimit taken)
                    | otherwise = captured
               in if stillNeeded > 0
                    then go requests (scanner { scannerPhase = InBulkPayload stillNeeded captured' }) rest
                    else
                      let argument = BS.take (BS.length captured' - trailingCRLF captured') captured'
                          arguments = scannerArguments scanner ++ [argument | length (scannerArguments scanner) < 2]
                          argsLeft = scannerArgsLeft scanner - 1
                       in if argsLeft > 0
                            then go requests (PinnedRequestScanner (AwaitBulkHeader BS.empty) argsLeft arguments) rest
                            else
                              let request = classifyPinnedRequest arguments
                               in if request == PinnedStopTracking
                                    then (reverse (request : requests), Nothing)
                                    else go (request : requests) initialPinnedRequestScanner rest

    stop requests = (reverse (PinnedStopTracking : requests), Nothing)

    readHeader requests partial input waiting continue =
      case BS.elemIndex 10 input of
        Just newline ->
          continue (partial <> BS.take (newline + 1) input) (BS.drop (newline + 1) input)
        Nothing
          | BS.length partial + BS.length input > headerLimit -> stop requests
          | otherwise -> (reverse requests, Just (waiting (partial <> input)))

    -- An argument of up to 16 bytes is captured with its CRLF.  A longer one
    -- is truncated; it is never compared in full, so a coincidental trailing
    -- CRLF does not matter.
    trailingCRLF bytes
      | "\r\n" `BS.isSuffixOf` bytes = 2
      | otherwise = 0

    parseHeader marker line = do
      body <- BS.stripPrefix (BS8.singleton marker) line
      digits <- BS.stripSuffix "\r\n" body
      (value, trailing) <- BS8.readInt digits
      if BS.null trailing then Just value else Nothing

    headerLimit = 32
    capturedArgumentLimit = 18

classifyPinnedRequest :: [BS.ByteString] -> PinnedRequest
classifyPinnedRequest arguments =
  case map (BS8.map toUpper) arguments of
    ["CLUSTER", "SLOTS"]  -> PinnedClusterSlots
    ["CLUSTER", "NODES"]  -> PinnedClusterNodes
    ["CLUSTER", "SHARDS"] -> PinnedClusterShards
    ["CLIENT", "REPLY"]   -> PinnedStopTracking
    command : _
      | command `elem` orderBreakingCommands -> PinnedStopTracking
    _ -> PinnedOtherRequest
  where
    orderBreakingCommands =
      [ "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE"
      , "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE"
      , "MONITOR"
      ]

-- | Rewrite one complete reply for the request it answers.  Untouched replies
-- are returned as their original bytes.
rewritePinnedReply :: PinnedRequest -> BS.ByteString -> RespData -> BS.ByteString
rewritePinnedReply request original reply =
  case (request, reply) of
    (_, RespError message) ->
      maybe original (encodeReply . RespError) (rewriteRedirection message)
    (PinnedClusterSlots, RespArray ranges) ->
      encodeReply $ RespArray (map rewriteSlotRange ranges)
    (PinnedClusterNodes, RespBulkString text) ->
      encodeReply $ RespBulkString (rewriteClusterNodesText text)
    (PinnedClusterShards, _) ->
      encodeReply $ rewriteShardEndpoints reply
    _ -> original
  where
    encodeReply = LBS.toStrict . Builder.toLazyByteString . encode

-- | MOVED/ASK errors keep their slot and port, with the host replaced by the
-- local listener address.
rewriteRedirection :: BS.ByteString -> Maybe BS.ByteString
rewriteRedirection message =
  case (parseRedirectionError "MOVED" message, parseRedirectionError "ASK" message) of
    (Just redirection, _) -> Just $ redirect "MOVED" redirection
    (_, Just redirection) -> Just $ redirect "ASK" redirection
    _                     -> Nothing
  where
    redirect kind redirection =
      kind <> " " <> BS8.pack (show $ redirSlot redirection)
        <> " 127.0.0.1:" <> BS8.pack (show $ redirPort redirection)

-- | CLUSTER SLOTS: @[start, end, node, node...]@ where each node starts with
-- its endpoint.  An unknown endpoint (empty or @?@) is left as is.
rewriteSlotRange :: RespData -> RespData
rewriteSlotRange (RespArray (start : end : nodes)) =
  RespArray (start : end : map rewriteNode nodes)
  where
    rewriteNode (RespArray (RespBulkString endpoint : details))
      | knownEndpoint endpoint = RespArray (RespBulkString "127.0.0.1" : details)
    rewriteNode node = node
rewriteSlotRange other = other

-- | CLUSTER SHARDS: rewrite the values of endpoint fields in every key/value
-- list or map.
rewriteShardEndpoints :: RespData -> RespData
rewriteShardEndpoints reply =
  case reply of
    RespArray items -> RespArray (rewritePairs (map rewriteShardEndpoints items))
    RespMap fields ->
      RespMap $ Map.mapWithKey rewriteField (Map.map rewriteShardEndpoints fields)
    other -> other
  where
    rewritePairs (RespBulkString key : RespBulkString value : rest)
      | isEndpointField key && knownEndpoint value =
          RespBulkString key : RespBulkString "127.0.0.1" : rewritePairs rest
    rewritePairs (key : value : rest) = key : value : rewritePairs rest
    rewritePairs rest = rest

    rewriteField (RespBulkString key) (RespBulkString value)
      | isEndpointField key && knownEndpoint value = RespBulkString "127.0.0.1"
    rewriteField _ value = value

    isEndpointField key = key `elem` ["endpoint", "ip", "hostname"]

knownEndpoint :: BS.ByteString -> Bool
knownEndpoint endpoint = not (BS.null endpoint) && endpoint /= "?"

-- | Rewrite CLUSTER NODES response text
rewriteClusterNodesText :: BS.ByteString -> BS.ByteString
rewriteClusterNodesText bs =
  let text = BS8.unpack bs
      textLines = lines text
      rewritten = map rewriteClusterNodesLine textLines
  in BS8.pack (unlines rewritten)

-- | Rewrite a single line from CLUSTER NODES
rewriteClusterNodesLine :: String -> String
rewriteClusterNodesLine line =
  let parts = words line
  in case parts of
       (nodeId:hostPort:rest) ->
         case break (== ':') hostPort of
           (_, '@':_) ->
             -- Format: host:port@cport
             case break (== '@') hostPort of
               (hp, cport) ->
                 case break (== ':') hp of
                   (_, ':':port) ->
                     nodeId ++ " 127.0.0.1:" ++ port ++ cport ++ " " ++ unwords rest
                   _ -> line
           (_, ':':port) ->
             -- Format: host:port
             nodeId ++ " 127.0.0.1:" ++ port ++ " " ++ unwords rest
           _ -> line
       _ -> line

-- End of ClusterTunnel module
