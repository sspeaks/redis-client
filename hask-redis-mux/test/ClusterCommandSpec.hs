{-# LANGUAGE CPP               #-}
{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ViewPatterns      #-}

module Main (main) where

import           ClusterFakeNode
import           Control.Concurrent                                   (forkFinally,
                                                                       forkIO,
                                                                       killThread,
                                                                       threadDelay)
import           Control.Concurrent.MVar                              (newEmptyMVar,
                                                                       newMVar,
                                                                       putMVar,
                                                                       takeMVar,
                                                                       tryTakeMVar)
import           Control.Concurrent.STM                               (TVar,
                                                                       atomically,
                                                                       check,
                                                                       modifyTVar',
                                                                       newTVarIO,
                                                                       readTVar,
                                                                       readTVarIO)
import           Control.Exception                                    (SomeAsyncException,
                                                                       SomeException,
                                                                       finally,
                                                                       fromException,
                                                                       throwIO,
                                                                       toException,
                                                                       try)
import qualified Control.Exception                                    as Exception
import           Control.Monad                                        (forM_,
                                                                       replicateM_,
                                                                       void,
                                                                       when)
import           Control.Monad.IO.Class                               (liftIO)
import           Data.ByteString                                      (ByteString)
import qualified Data.ByteString                                      as BS
import qualified Data.ByteString.Builder                              as Builder
import qualified Data.ByteString.Char8                                as BS8
import qualified Data.ByteString.Lazy                                 as LBS
import           Data.IORef                                           (IORef,
                                                                       atomicModifyIORef',
                                                                       modifyIORef',
                                                                       newIORef,
                                                                       readIORef)
import           Data.List                                            (isInfixOf)
import qualified Data.Map.Strict                                      as Map
import           Data.Time.Clock                                      (getCurrentTime)
import           Data.Word                                            (Word16)
import           Database.Redis.Client                                (Client (..),
                                                                       ConnectionStatus (..))
import           Database.Redis.Cluster                               (ClusterNode (..),
                                                                       ClusterTopology,
                                                                       NodeAddress (..),
                                                                       SlotRange (..),
                                                                       calculateSlot,
                                                                       findNodeAddressForSlot,
                                                                       topologyNodes)
import           Database.Redis.Cluster.Client
import           Database.Redis.Cluster.ConnectionPool                (PoolConfig (..),
                                                                       createPool)
import           Database.Redis.Cluster.Internal.ClientImplementation (ClusterClient (..),
                                                                       RawClusterRoute (..),
                                                                       RedirectionInfo (..),
                                                                       assembleClusterClient,
                                                                       createClusterClientWithFactories,
                                                                       executeKeyedClusterCommandUsingDelay,
                                                                       executeKeylessClusterCommandUsingDelay,
                                                                       executeRawClusterCommand,
                                                                       executeRawClusterCommandUsingDelay,
                                                                       forwardClusterFrameWith,
                                                                       parseRedirectionError,
                                                                       runClusterCommandClientUsingDelay)
import           Database.Redis.Cluster.Internal.Topology             (applyMoved,
                                                                       commitRefresh,
                                                                       findNodeForSlot,
                                                                       fromSlotRanges)
import           Database.Redis.Command                               (ClientReplyValues (..),
                                                                       CommandDescriptor (..),
                                                                       GeoRadiusFlag (..),
                                                                       GeoUnit (..))
import           Database.Redis.Connector                             (ConnectionPhase (..),
                                                                       ConnectionSetupException (..))
import           Database.Redis.Internal.Connector                    (withConnectionTimeout)
import           Database.Redis.Internal.Multiplexer                  (Delivery (..),
                                                                       MultiplexerException (..),
                                                                       commandDelivery)
import           Database.Redis.Internal.MultiplexPool                (closeMultiplexPool,
                                                                       createMultiplexPool)
import           Database.Redis.Resp                                  (Encodable (..),
                                                                       RespData (..))
import           GHC.Clock                                            (getMonotonicTimeNSec)
import           System.Timeout                                       (timeout)
import           Test.Hspec

main :: IO ()
main = hspec spec

spec :: Spec
spec = do
  describe "Redirection error parsing" $ do
    describe "MOVED error parsing" $ do
      it "parses valid MOVED error" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.1:6381"
        result `shouldBe` Just (RedirectionInfo 3999 "127.0.0.1" 6381)

      it "parses MOVED error with different slot" $ do
        let result = parseRedirectionError "MOVED" "MOVED 12345 192.168.1.100:7000"
        result `shouldBe` Just (RedirectionInfo 12345 "192.168.1.100" 7000)

      it "handles MOVED error with hostname containing colons" $ do
        -- IPv6 addresses would need special handling
        -- For now, test that we handle hostnames correctly
        let result = parseRedirectionError "MOVED" "MOVED 3999 redis-node-1.example.com:6381"
        result `shouldBe` Just (RedirectionInfo 3999 "redis-node-1.example.com" 6381)

      it "returns Nothing for malformed MOVED error" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999"
        result `shouldBe` Nothing

      it "returns Nothing for MOVED with invalid slot" $ do
        let result = parseRedirectionError "MOVED" "MOVED notanumber 127.0.0.1:6381"
        result `shouldBe` Nothing

      it "returns Nothing for MOVED with invalid port" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.1:notaport"
        result `shouldBe` Nothing

      it "returns Nothing for MOVED with missing colon" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.16381"
        result `shouldBe` Nothing

    describe "ASK error parsing" $ do
      it "parses valid ASK error" $ do
        let result = parseRedirectionError "ASK" "ASK 3999 127.0.0.1:6381"
        result `shouldBe` Just (RedirectionInfo 3999 "127.0.0.1" 6381)

      it "parses ASK error with different slot" $ do
        let result = parseRedirectionError "ASK" "ASK 8765 10.0.0.1:6379"
        result `shouldBe` Just (RedirectionInfo 8765 "10.0.0.1" 6379)

      it "returns Nothing for malformed ASK error" $ do
        let result = parseRedirectionError "ASK" "ASK 3999"
        result `shouldBe` Nothing

      it "returns Nothing for wrong error type prefix" $ do
        let result = parseRedirectionError "ASK" "MOVED 3999 127.0.0.1:6381"
        result `shouldBe` Nothing

    describe "Edge cases" $ do
      it "handles slot 0" $ do
        let result = parseRedirectionError "MOVED" "MOVED 0 127.0.0.1:6379"
        result `shouldBe` Just (RedirectionInfo 0 "127.0.0.1" 6379)

      it "handles slot 16383 (max)" $ do
        let result = parseRedirectionError "MOVED" "MOVED 16383 127.0.0.1:6379"
        result `shouldBe` Just (RedirectionInfo 16383 "127.0.0.1" 6379)

      it "handles high port numbers" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.1:65535"
        result `shouldBe` Just (RedirectionInfo 3999 "127.0.0.1" 65535)

      it "handles hostname instead of IP" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 redis-node-1:6379"
        result `shouldBe` Just (RedirectionInfo 3999 "redis-node-1" 6379)

      it "returns Nothing for extra whitespace" $ do
        let result = parseRedirectionError "MOVED" "MOVED  3999  127.0.0.1:6381  "
        -- Tighter parsing rejects non-standard formatting (Redis never produces this)
        result `shouldBe` Nothing

      it "rejects port 0" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.1:0"
        result `shouldBe` Nothing

      it "rejects negative and out-of-range slots" $ do
        parseRedirectionError "MOVED" "MOVED -1 127.0.0.1:6379"
          `shouldBe` Nothing
        parseRedirectionError "MOVED" "MOVED 16384 127.0.0.1:6379"
          `shouldBe` Nothing

      it "returns Nothing for extra fields after host:port" $ do
        let result = parseRedirectionError "MOVED" "MOVED 3999 127.0.0.1:6381 extra-data"
        -- Tighter parsing rejects trailing data (Redis never produces this)
        result `shouldBe` Nothing

  describe "failure classification in the cluster runner" $ do
    let deadMultiplexerError =
          RedisTransportError $ toException $ MultiplexerDead "boom"

    it "reports a dead multiplexer at the runner boundary as a transport failure" $
      withFakeCluster testClusterConfig (mkTopology node1) [] $ \_ client -> do
        result <- runClusterCommandClientUsingDelay noDelay client
          (liftIO $ throwIO $ MultiplexerDead "boom")
        (result :: Either RedisClientError ()) `shouldBe` Left deadMultiplexerError

    it "classifies a dead multiplexer in the attempt loop the same way" $
      withFakeCluster (retryTestConfig 1 1) (mkTopology node1)
        [onNode node1 ["GET", "k"] [notSentFailure $ MultiplexerDead "boom"]] $
        \_ client -> do
          result <- runClusterCommandClientUsingDelay noDelay client
            (get "k")
          result `shouldBe`
            Left (RedisClusterError $ RedisRetryExhausted 1 deadMultiplexerError)

    it "classifies a dead multiplexer with an unknown outcome the same way, without retrying" $
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["GET", "k"] [thrownFailure $ MultiplexerDead "boom"]] $
        \fake client -> do
          result <- runClusterCommandClientUsingDelay noDelay client
            (get "k")
          result `shouldBe` Left deadMultiplexerError
          fakeCalls fake `shouldReturn` [FakeCall node1 FrameChannel ["GET", "k"]]

    it "classifies a parse failure in the attempt loop as a protocol failure" $
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["GET", "k"] [thrownFailure $ MultiplexerParseError "bad frame"]] $
        \_ client -> do
          result <- runClusterCommandClientUsingDelay noDelay client
            (get "k")
          result `shouldBe`
            Left (RedisProtocolError $ RedisParseFailure "bad frame")

  describe "cluster reply classification on a fake node" $ do
    let classify response = do
          result <- withFakeCluster (retryTestConfig 1 1) (mkTopology node1)
            [onNode node1 ["GET", "k"] [respond response]] $ \_ client ->
              executeKeyedClusterCommandUsingDelay noDelay client "k" ["GET", "k"]
          return $ case result of
            Left (RedisClusterError (RedisRetryExhausted _ cause)) -> Left cause
            other                                                  -> other
        ordinary message =
          classify (RespError message)
            `shouldReturn` Left (RedisServerError message)

    it "classifies all supported Redis Cluster error tokens" $ do
      classify (RespError "MOVED 3999 127.0.0.1:6381")
        `shouldReturn` Left (RedisClusterError $ RedisMoved 3999 "127.0.0.1" 6381)
      classify (RespError "ASK 3999 127.0.0.1:6381")
        `shouldReturn` Left (RedisClusterError $ RedisAsk 3999 "127.0.0.1" 6381)
      classify (RespError "TRYAGAIN Slot is migrating")
        `shouldReturn` Left (RedisClusterError $ RedisTryAgain "TRYAGAIN Slot is migrating")
      classify (RespError "CLUSTERDOWN The cluster is down")
        `shouldReturn` Left (RedisClusterError $ RedisClusterDown "CLUSTERDOWN The cluster is down")
      classify (RespError "CROSSSLOT Keys do not hash to one slot")
        `shouldReturn` Left (RedisClusterError $ RedisCrossSlot "CROSSSLOT Keys do not hash to one slot")

    it "requires an exact case-sensitive token boundary" $
      mapM_ ordinary
        [ "TRYAGAINLY not the cluster token"
        , "TRYAGAIN\twrong delimiter"
        , "tryagain wrong case"
        , "CLUSTERDOWNTIME different token"
        , "CROSSSLOTTERY different token"
        , "MOVEDLY 1 127.0.0.1:6379"
        , "ASKED 1 127.0.0.1:6379"
        , "MASTERDOWN Link with MASTER is down"
        , "AUTH required"
        ]

    it "preserves malformed redirects and ordinary server errors verbatim" $
      mapM_ ordinary
        [ "MOVED invalid payload"
        , "MOVED 3999"
        , "ASK 3999"
        , "WRONGTYPE full server cause"
        , "ERR unknown command"
        , "ERR"
        , ""
        ]

    it "passes non-error replies through unchanged" $
      forM_
        [ RespBulkString "value"
        , RespSimpleString "OK"
        , RespInteger 42
        ] $ \response ->
          classify response `shouldReturn` Right response

  describe "RedisClientError rendering" $
    it "renders a connection setup timeout without credentials" $ do
      let timeoutError =
            ConnectionSetupTimeout PlaintextConnectionSetup node1 5
          err = RedisTransportError $ toException timeoutError
      show err `shouldContain` "PlaintextConnectionSetup"
      show err `shouldContain` "127.0.0.1"

  describe "ClusterConfig" $ do
    it "creates valid cluster config" $ do
      let poolConfig = PoolConfig
            { maxConnectionsPerNode = 1,
              connectionTimeout = 5000,
              poolAuthentication = Nothing
            }
          config = ClusterConfig
            { clusterSeedNode = NodeAddress "127.0.0.1" 7000,
              clusterPoolConfig = poolConfig,
              clusterMaxRetries = 3,
              clusterRetryDelay = 100000,
              clusterTopologyRefreshInterval = 600,
              clusterMultiplexerCount = 1,
              clusterAuthentication = Nothing
            }
      clusterMaxRetries config `shouldBe` 3
      clusterRetryDelay config `shouldBe` 100000
      clusterTopologyRefreshInterval config `shouldBe` 600

  describe "RedirectionInfo" $ do
    it "creates valid redirection info" $ do
      let redir = RedirectionInfo 3999 "127.0.0.1" 6381
      redirSlot redir `shouldBe` 3999
      redirHost redir `shouldBe` "127.0.0.1"
      redirPort redir `shouldBe` 6381

    it "shows redirection info correctly" $ do
      let redir = RedirectionInfo 3999 "127.0.0.1" 6381
      show redir `shouldContain` "3999"
      show redir `shouldContain` "127.0.0.1"
      show redir `shouldContain` "6381"

    it "compares redirection info for equality" $ do
      let redir1 = RedirectionInfo 3999 "127.0.0.1" 6381
          redir2 = RedirectionInfo 3999 "127.0.0.1" 6381
          redir3 = RedirectionInfo 4000 "127.0.0.1" 6381
      redir1 `shouldBe` redir2
      redir1 `shouldNotBe` redir3

  askRedirectSpec
  askRedirectAdditionalSpec
  askRedirectSuccessSpec
  movedRedirectSpec
  clusterLifecycleSpec
  clusterAuthenticationSpec
  clusterErrorClassificationSpec
  rawFrameIdentitySpec
  frameForwardingSpec
  rawDispatchReliabilitySpec
  publicValidatedDispatchSpec
  masterFanOutSpec

-- ---------------------------------------------------------------------------
-- Mock client (same pattern as MultiplexPoolSpec)
-- ---------------------------------------------------------------------------

data MockClient (a :: ConnectionStatus) where
  MockConnected :: !(IORef ByteString)   -- sendBuf
               -> !(IORef [ByteString]) -- recvQueue
               -> !(IORef Int)          -- closeCount
               -> MockClient 'Connected

instance Client MockClient where
  connect = error "MockClient: connect not supported"
  close (MockConnected _ _ closeCount) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send (MockConnected sendBuf _ _) lbs = liftIO $ do
    let !bs = LBS.toStrict lbs
    atomicModifyIORef' sendBuf $ \old -> (old <> bs, ())
  receive (MockConnected sRef recvQueue _) = liftIO $ recvLoop sRef recvQueue

recvLoop :: IORef ByteString -> IORef [ByteString] -> IO ByteString
recvLoop sRef recvQueue = do
  mChunk <- atomicModifyIORef' recvQueue $ \xs ->
    case xs of
      []     -> ([], Nothing)
      (y:ys) -> (ys, Just y)
  case mChunk of
    Just chunk -> return chunk
    Nothing -> do
      threadDelay 1000
      recvLoop sRef recvQueue

createLifecycleConnector
  :: RespData
  -> IO (NodeAddress -> IO (MockClient 'Connected), IORef Int, IORef Int)
createLifecycleConnector response = do
  connectionCount <- newIORef 0
  closeCount <- newIORef 0
  let connector _ = do
        sendBuf <- newIORef BS.empty
        recvQueue <- newIORef [encodeResp response]
        atomicModifyIORef' connectionCount $ \count -> (count + 1, ())
        return $ MockConnected sendBuf recvQueue closeCount
  return (connector, connectionCount, closeCount)

encodeResp :: RespData -> ByteString
encodeResp = LBS.toStrict . Builder.toLazyByteString . encode

-- | Build a test topology where all 16384 slots map to a single node.
mkTopology :: NodeAddress -> IO ClusterTopology
mkTopology addr =
  topologyFromRanges
    [("test-node-id-1", addr)]
    [SlotRange 0 16383 "test-node-id-1" []]

-- | Build a test topology from node addresses and slot ranges.
topologyFromRanges
  :: [(ByteString, NodeAddress)]
  -> [SlotRange]
  -> IO ClusterTopology
topologyFromRanges addresses ranges = do
  now <- getCurrentTime
  either fail return $ fromSlotRanges now addresses ranges

mkTwoMasterTopology
  :: NodeAddress
  -> NodeAddress
  -> IO ClusterTopology
mkTwoMasterTopology firstAddress secondAddress =
  topologyFromRanges
    [("test-node-id-1", firstAddress), ("test-node-id-2", secondAddress)]
    [ SlotRange 0 8191 "test-node-id-1" []
    , SlotRange 8192 16383 "test-node-id-2" []
    ]

validClusterSlots :: RespData
validClusterSlots =
  RespArray
    [ RespArray
        [ RespInteger 0
        , RespInteger 16383
        , RespArray
            [ RespBulkString "127.0.0.1"
            , RespInteger 6379
            , RespBulkString "test-node-id-1"
            ]
        ]
    ]

testPoolConfig :: PoolConfig
testPoolConfig = PoolConfig
  { maxConnectionsPerNode = 1
  , connectionTimeout     = 5000
  , poolAuthentication    = Nothing
  }

testClusterConfig :: ClusterConfig
testClusterConfig = ClusterConfig
  { clusterSeedNode                = node1
  , clusterPoolConfig              = testPoolConfig
  , clusterMaxRetries              = 5
  , clusterRetryDelay              = 1000
  , clusterTopologyRefreshInterval = 600
  , clusterMultiplexerCount = 1
  , clusterAuthentication          = Nothing
  }

-- | Build a ClusterClient backed by a mock connector and a given topology.
mkClusterClient
  :: (NodeAddress -> IO (MockClient 'Connected))
  -> ClusterTopology
  -> IO (ClusterClient MockClient)
mkClusterClient connector topo = do
  topoVar   <- newTVarIO topo
  pool      <- createPool testPoolConfig connector
  muxPool   <- createMultiplexPool connector 1
  refreshLk <- newMVar ()
  return $ assembleClusterClient topoVar pool testClusterConfig connector refreshLk muxPool

type PublicCommandRecord =
  (NodeAddress, IORef ByteString, ByteString -> IO ())

createPublicCommandConnector
  :: IO
       ( NodeAddress -> IO (MockClient 'Connected)
       , IORef [PublicCommandRecord]
       )
createPublicCommandConnector = do
  records <- newIORef []
  let connector address = do
        sendBuf <- newIORef BS.empty
        recvQueue <- newIORef []
        closeCount <- newIORef 0
        let addRecv response =
              atomicModifyIORef' recvQueue $ \xs -> (xs ++ [response], ())
        atomicModifyIORef' records $ \xs -> (xs ++ [(address, sendBuf, addRecv)], ())
        return $ MockConnected sendBuf recvQueue closeCount
  return (connector, records)

awaitPublicCommand :: IORef [PublicCommandRecord] -> IO (Maybe PublicCommandRecord)
awaitPublicCommand records = timeout 1000000 wait
  where
    wait = do
      observed <- readIORef records
      case observed of
        record : _ -> return record
        []         -> threadDelay 1000 >> wait

awaitPublicWire :: IORef ByteString -> ByteString -> IO (Maybe ByteString)
awaitPublicWire sent expected = timeout 1000000 wait
  where
    wait = do
      observed <- readIORef sent
      if observed == expected
        then return observed
        else threadDelay 1000 >> wait

publicValidatedDispatchSpec :: Spec
publicValidatedDispatchSpec =
  describe "public validated cluster command dispatch" $ do
    it "routes accepted typed commands to the selected node with exact wire frames" $ do
      let oneKey = "{public}:one"
          twoKeys = ["{public}:one", "{public}:two"]
      forM_
        [ (["UNLINK", oneKey], unlink [oneKey])
        , (["UNLINK"] ++ twoKeys, unlink twoKeys)
        , (["PFCOUNT", oneKey], pfcount [oneKey])
        , (["PFCOUNT"] ++ twoKeys, pfcount twoKeys)
        ] $ \(frame, command) ->
          assertPublicValidatedCommand frame (RespInteger 1) command
      forM_
        [ (["SDIFF", oneKey], sdiff [oneKey])
        , (["SDIFF"] ++ twoKeys, sdiff twoKeys)
        , (["SINTER", oneKey], sinter [oneKey])
        , (["SINTER"] ++ twoKeys, sinter twoKeys)
        , (["SUNION", oneKey], sunion [oneKey])
        , (["SUNION"] ++ twoKeys, sunion twoKeys)
        ] $ \(frame, command) ->
          assertPublicValidatedCommand frame (RespArray []) command
      assertPublicValidatedCommand
        ["MGET", "{public}:one", "{public}:two"]
        (RespArray [RespNullBulkString, RespNullBulkString])
        (mget ["{public}:one", "{public}:two"])
      assertPublicValidatedCommand
        ["MSET", "{public}:one", "one", "{public}:two", "two"]
        (RespSimpleString "OK")
        (bulkSet [("{public}:one", "one"), ("{public}:two", "two")])
      assertPublicValidatedCommand
        ["GETEX", "{public}:key", "PXAT", "123"]
        RespNullBulkString
        (getex "{public}:key" ["PXAT", "123"])
      assertPublicValidatedCommand
        ["ZINCRBY", "{public}:scores", "1.5", "member"]
        (RespBulkString "1.5")
        (zincrby "{public}:scores" 1.5 "member")
      assertPublicValidatedCommand
        ["ZCOUNT", "{public}:scores", "(+inf", "(Infinity"]
        (RespInteger 0)
        (zcount "{public}:scores" "(+inf" "(Infinity")
      assertPublicValidatedCommand
        [ "ZRANGESTORE", "{public}:destination", "{public}:source", "-inf"
        , "+inf", "LIMIT", "0", "1", "REV", "BYSCORE"
        ]
        (RespInteger 0)
        (zrangestore "{public}:destination" "{public}:source" "-inf" "+inf"
          ["LIMIT", "0", "1", "REV", "BYSCORE"])
      assertPublicValidatedCommand
        [ "GEORADIUS", "{public}:source", "0.0", "0.0", "1.0", "KM"
        , "STORE", "{public}:destination"
        ]
        (RespInteger 0)
        (georadius "{public}:source" 0 0 1 Kilometers [GeoRadiusStore "{public}:destination"])

    it "rejects malformed options and cross-slot typed multi-key commands before sending" $ do
      forM_
        [ void (unlink ["{one}:first", "{two}:second"])
        , void (pfcount ["{one}:first", "{two}:second"])
        , void (sdiff ["{one}:first", "{two}:second"])
        , void (sinter ["{one}:first", "{two}:second"])
        , void (sunion ["{one}:first", "{two}:second"])
        ] $ assertPublicRejectedCommand
          "CROSSSLOT Keys in request don't hash to the same slot"
      assertPublicRejectedCommand "CROSSSLOT Keys in request don't hash to the same slot"
        (mget ["{one}:first", "{two}:second"])
      assertPublicRejectedCommand "CROSSSLOT Keys in request don't hash to the same slot"
        (bulkSet [("{one}:first", "one"), ("{two}:second", "two")])
      assertPublicRejectedCommand "GETEX has malformed arguments"
        (getex "{public}:key" ["EX"])
      assertPublicRejectedCommand "ZCOUNT has malformed arguments"
        (zcount "{public}:scores" "(nan" "3")
      assertPublicRejectedCommand "ZCOUNT has malformed arguments"
        (zcount "{public}:scores" "1tail" "3")
      assertPublicRejectedCommand
        "ZRANGESTORE has malformed arguments"
        (zrangestore "{public}:destination" "{public}:source" "-inf" "+inf" ["LIMIT", "0"])
      assertPublicRejectedCommand "CROSSSLOT Keys in request don't hash to the same slot"
        (rename "{one}:source" "{two}:destination")
      assertPublicRejectedCommand "CROSSSLOT Keys in request don't hash to the same slot"
        (georadius "{public}:source" 0 0 1 Kilometers [GeoRadiusStore "{other}:destination"])

    it "rejects empty required-key commands before selecting a master" $ do
      forM_
        [ ("UNLINK", void (unlink []))
        , ("PFCOUNT", void (pfcount []))
        , ("SDIFF", void (sdiff []))
        , ("SINTER", void (sinter []))
        , ("SUNION", void (sunion []))
        ] $ \(commandName, command) ->
          assertPublicRejectedCommand
            (commandName ++ " has invalid arity: expected 2 argument(s), got 1")
            command

assertPublicValidatedCommand
  :: [ByteString]
  -> RespData
  -> ClusterCommandClient MockClient a
  -> IO ()
assertPublicValidatedCommand frame reply command = do
  (connector, records) <- createPublicCommandConnector
  topology <- mkTopology node2
  client <- mkClusterClient connector topology
  completed <- newEmptyMVar
  _ <- forkIO $
    runClusterCommandClient client command >>= putMVar completed
  record <- awaitPublicCommand records
  case record of
    Nothing -> expectationFailure "typed command did not reach the mock transport"
    Just (address, sent, addRecv) -> do
      address `shouldBe` node2
      awaitPublicWire sent (commandBytes frame) `shouldReturn` Just (commandBytes frame)
      addRecv (encodeResp reply)
  result <- timeout 1000000 (takeMVar completed)
  case result of
    Just (Right _) -> pure ()
    Just (Left failure) ->
      expectationFailure $ "typed command failed: " ++ show failure
    Nothing -> expectationFailure "typed command did not receive its response"
  closeMultiplexPool $ clusterMultiplexPool client

assertPublicRejectedCommand
  :: (Show a)
  => String
  -> ClusterCommandClient MockClient a
  -> IO ()
assertPublicRejectedCommand expectedFailure command = do
  (connector, records) <- createPublicCommandConnector
  topology <- mkTopology node2
  client <- mkClusterClient connector topology
  result <- runClusterCommandClient client command
  result `shouldSatisfy`
    either (isInfixOf expectedFailure . show) (const False)
  recordCount <- length <$> readIORef records
  recordCount `shouldBe` 0
  closeMultiplexPool $ clusterMultiplexPool client


clusterLifecycleSpec :: Spec
clusterLifecycleSpec = describe "Cluster client lifecycle" $ do
  it "closes the discovery connection when topology parsing fails" $ do
    (connector, connectionCount, closeCount) <-
      createLifecycleConnector (RespSimpleString "not cluster slots")

    result <- try (createClusterClient testClusterConfig connector)
      :: IO (Either SomeException (ClusterClient MockClient))
    case result of
      Left _  -> return ()
      Right _ -> expectationFailure "Expected topology parsing failure"
    readIORef connectionCount `shouldReturn` 1
    readIORef closeCount `shouldReturn` 1

  it "does not make a successful direct MOVED retry depend on refresh validation" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [ onNode node1 ["GET", "key"] [respond $ RespError "MOVED 3999 127.0.0.2:6380"]
      , onNode node2 ["GET", "key"] [respond $ RespBulkString "redirected-value"]
      , onAnyNode ["CLUSTER", "SLOTS"] [respond incompleteClusterSlots]
      ] $ \fake client -> do
        executeKeyedClusterCommandUsingDelay noDelay client "key" ["GET", "key"]
          `shouldReturn` Right (RespBulkString "redirected-value")
        fakeCalls fake `shouldReturn`
          [ FakeCall node1 FrameChannel ["GET", "key"]
          , FakeCall node2 FrameChannel ["GET", "key"]
          , FakeCall node2 SessionChannel ["CLUSTER", "SLOTS"]
          , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
          ]

  it "returns a connection refresh validation failure as RedisTopologyFailure without retrying" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [ onNode node1 ["GET", "key"]
          [transportFailure "injected command connection failure"]
      , onAnyNode ["CLUSTER", "SLOTS"] [respond incompleteClusterSlots]
      ] $ \fake client -> do
        outcome <- executeKeyedClusterCommandUsingDelay noDelay client "key" ["GET", "key"]
        case outcome of
          Left (RedisClusterError (RedisTopologyFailure err)) ->
            err `shouldContain` "does not cover slot 101"
          other ->
            expectationFailure $
              "Expected immediate RedisTopologyFailure after connection refresh, got: "
                ++ show other
        fakeCalls fake `shouldReturn`
          [ FakeCall node1 FrameChannel ["GET", "key"]
          , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
          ]

  it "closes the discovery pool when later initialization fails" $ do
    (connector, connectionCount, closeCount) <-
      createLifecycleConnector validClusterSlots
    let failMuxCreation _ _ =
          throwIO $ userError "injected multiplexer pool initialization failure"

    result <- try $
      createClusterClientWithFactories
        failMuxCreation testClusterConfig connector
      :: IO (Either SomeException (ClusterClient MockClient))
    case result of
      Left _  -> return ()
      Right _ -> expectationFailure "Expected multiplexer pool initialization failure"
    readIORef connectionCount `shouldReturn` 1
    readIORef closeCount `shouldReturn` 1

  it "closes once and keeps both cluster pools terminal" $ do
    (connector, connectionCount, closeCount) <-
      createLifecycleConnector validClusterSlots
    client <- createClusterClient testClusterConfig connector

    closeClusterClient client
    closeClusterClient client
    readIORef connectionCount `shouldReturn` 1
    readIORef closeCount `shouldReturn` 1

    keyless <- executeKeylessClusterCommand client
      rawPing
    keyless `shouldBe` Left (RedisLifecycleError RedisClientClosed)
    keyed <- executeKeyedClusterCommand client "key" ["GET", "key"]
    keyed `shouldBe` Left (RedisLifecycleError RedisClientClosed)
    readIORef connectionCount `shouldReturn` 1
    readIORef closeCount `shouldReturn` 1

  it "bounds retries while failed TLS/AUTH cleanup is still unwinding" $ do
    attempts <- newIORef (0 :: Int)
    closeCount <- newIORef (0 :: Int)
    cleanupFinished <- newIORef (0 :: Int)
    cleanupRelease <- newEmptyMVar
    stalled <- newEmptyMVar
    topology <- mkTopology node1
    topologyVar <- newTVarIO topology
    refreshLock <- newMVar ()
    let retryConfig = testClusterConfig
          { clusterPoolConfig =
              testPoolConfig
                { connectionTimeout = 1
                }
          , clusterMaxRetries = 2
          , clusterRetryDelay = 1000
          }
        connector _ = do
          atomicModifyIORef' attempts $ \count -> (count + 1, ())
          _ <- Exception.onException
            (takeMVar stalled)
            (do
              atomicModifyIORef' closeCount $ \count -> (count + 1, ())
              takeMVar cleanupRelease
              atomicModifyIORef' cleanupFinished $ \count ->
                (count + 1, ()))
          sendBuf <- newIORef BS.empty
          recvQueue <- newIORef []
          return $ MockConnected sendBuf recvQueue closeCount
        boundedConnector =
          withConnectionTimeout 1 TLSConnectionSetup connector

    discoveryPool <- createPool testPoolConfig connector
    muxPool <- createMultiplexPool boundedConnector 1
    let client = assembleClusterClient
          topologyVar discoveryPool retryConfig connector refreshLock muxPool
    started <- getMonotonicTimeNSec
    result <- executeKeyedClusterCommand client "key" ["GET", "key"]
    finished <- getMonotonicTimeNSec
    let elapsedSeconds =
          fromIntegral (finished - started) / 1000000000 :: Double

    result `shouldSatisfy` \case
      Left (RedisClusterError (RedisRetryExhausted _ _)) -> True
      _                           -> False
    elapsedSeconds `shouldSatisfy` \elapsed ->
      elapsed >= 1.5 && elapsed < 4
    readIORef attempts `shouldReturn` 2
    timeout 1000000 (awaitIORefValue closeCount 2)
      `shouldReturn` Just ()
    replicateM_ 2 $ putMVar cleanupRelease ()
    timeout 1000000 (awaitIORefValue cleanupFinished 2)
      `shouldReturn` Just ()
    readIORef closeCount `shouldReturn` 2
    closeClusterClient client
    readIORef closeCount `shouldReturn` 2

  it "keeps synchronous connection failures inside the retry bound" $ do
    attempts <- newIORef (0 :: Int)
    topology <- mkTopology node1
    topologyVar <- newTVarIO topology
    refreshLock <- newMVar ()
    let retryConfig = testClusterConfig
          { clusterMaxRetries = 2
          , clusterRetryDelay = 1000
          }
        connector :: NodeAddress -> IO (MockClient 'Connected)
        connector _ = do
          atomicModifyIORef' attempts $ \count -> (count + 1, ())
          throwIO $ userError "injected connection failure"

    discoveryPool <- createPool testPoolConfig connector
    muxPool <- createMultiplexPool connector 1
    let client = assembleClusterClient
          topologyVar discoveryPool retryConfig connector refreshLock muxPool
    result <- executeKeyedClusterCommand client "key" ["GET", "key"]

    result `shouldSatisfy` \case
      Left (RedisClusterError (RedisRetryExhausted _ _)) -> True
      _                           -> False
    readIORef attempts `shouldReturn` 4
    closeClusterClient client

  it "rethrows caller cancellation instead of retrying it" $ do
    attempts <- newIORef (0 :: Int)
    closeCount <- newIORef (0 :: Int)
    connectorStarted <- newEmptyMVar
    stalled <- newEmptyMVar
    topology <- mkTopology node1
    topologyVar <- newTVarIO topology
    refreshLock <- newMVar ()
    let retryConfig = testClusterConfig
          { clusterPoolConfig =
              testPoolConfig { connectionTimeout = 5 }
          , clusterMaxRetries = 3
          }
        connector _ = do
          atomicModifyIORef' attempts $ \count -> (count + 1, ())
          putMVar connectorStarted ()
          _ <- Exception.onException
            (takeMVar stalled)
            (atomicModifyIORef' closeCount $ \count -> (count + 1, ()))
          sendBuf <- newIORef BS.empty
          recvQueue <- newIORef []
          return $ MockConnected sendBuf recvQueue closeCount
        boundedConnector =
          withConnectionTimeout 5 PlaintextConnectionSetup connector

    discoveryPool <- createPool testPoolConfig connector
    muxPool <- createMultiplexPool boundedConnector 1
    let client = assembleClusterClient
          topologyVar discoveryPool retryConfig connector refreshLock muxPool
    finished <- newEmptyMVar
    owner <- forkFinally
      (executeKeyedClusterCommand client "key" ["GET", "key"])
      (putMVar finished)
    timeout 1000000 (takeMVar connectorStarted) `shouldReturn` Just ()
    killThread owner
    outcome <- timeout 1000000 (takeMVar finished)
    case outcome of
      Just (Left err) ->
        (Exception.fromException err :: Maybe SomeAsyncException)
          `shouldSatisfy` \case
            Just _  -> True
            Nothing -> False
      _ -> expectationFailure "caller cancellation was not rethrown"
    readIORef attempts `shouldReturn` 1
    timeout 1000000 (awaitIORefValue closeCount 1)
      `shouldReturn` Just ()
    readIORef closeCount `shouldReturn` 1
    closeClusterClient client

awaitIORefValue :: IORef Int -> Int -> IO ()
awaitIORefValue ref expected = do
  actual <- readIORef ref
  if actual == expected
    then return ()
    else threadDelay 1000 >> awaitIORefValue ref expected

-- ---------------------------------------------------------------------------
-- ASK redirect integration tests
-- ---------------------------------------------------------------------------

node1, node2, node3 :: NodeAddress
node1 = NodeAddress "127.0.0.1" 6379
node2 = NodeAddress "127.0.0.2" 6380
node3 = NodeAddress "127.0.0.3" 6381

askRedirectSpec :: Spec
askRedirectSpec = describe "ASK redirect (executeKeyedClusterCommand)" $ do
  it "on ASK error, retries with ASKING paired to the command at the redirected node" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [ onNode node1 ["GET", "mykey"] [respond $ RespError "ASK 3999 127.0.0.2:6380"]
      , onNode node2 ["GET", "mykey"] [respond $ RespBulkString "myvalue"]
      ] $ \fake client -> do
        executeKeyedClusterCommand client "mykey" ["GET", "mykey"]
          `shouldReturn` Right (RespBulkString "myvalue")
        fakeCalls fake `shouldReturn`
          [ FakeCall node1 FrameChannel ["GET", "mykey"]
          , FakeCall node2 FrameChannel ["ASKING"]
          , FakeCall node2 FrameChannel ["GET", "mykey"]
          ]
        topology <- readTVarIO $ clusterTopology client
        findNodeAddressForSlot topology (calculateSlot "mykey")
          `shouldBe` Just node1

-- ---------------------------------------------------------------------------
-- Per-connection cluster authentication
-- ---------------------------------------------------------------------------

data AuthMockClient (status :: ConnectionStatus) where
  AuthMockConnected
    :: !(IORef ByteString)
    -> !(TVar Int)
    -> !(IORef [IO ByteString])
    -> !(IORef Int)
    -> !(IORef Int)
    -> AuthMockClient 'Connected

instance Client AuthMockClient where
  connect = error "AuthMockClient: connect not supported"
  close (AuthMockConnected _ _ _ closes _) =
    liftIO $ incrementRef closes
  abort (AuthMockConnected _ _ _ _ aborts) =
    liftIO $ incrementRef aborts
  send (AuthMockConnected sent sendCount _ _ _) lbs =
    liftIO $ do
      atomicModifyIORef' sent $ \old ->
        (old <> LBS.toStrict lbs, ())
      atomically $ modifyTVar' sendCount (+ 1)
  receive (AuthMockConnected _ _ script _ _) =
    liftIO $ nextScriptedReceive script

data AuthConnectionRecord = AuthConnectionRecord
  { authRecordAddress   :: !NodeAddress
  , authRecordIndex     :: !Int
  , authRecordSent      :: !(IORef ByteString)
  , authRecordSendCount :: !(TVar Int)
  , authRecordCloses    :: !(IORef Int)
  , authRecordAborts    :: !(IORef Int)
  }

type AuthScript = NodeAddress -> Int -> IO [IO ByteString]

createAuthMockConnector
  :: AuthScript
  -> IO
      ( NodeAddress -> IO (AuthMockClient 'Connected)
      , IO [AuthConnectionRecord]
      )
createAuthMockConnector scriptFor =
  createAuthMockConnectorWithSendCount $ \address index _ ->
    scriptFor address index

createAuthMockConnectorWithSendCount
  :: (NodeAddress -> Int -> TVar Int -> IO [IO ByteString])
  -> IO
      ( NodeAddress -> IO (AuthMockClient 'Connected)
      , IO [AuthConnectionRecord]
      )
createAuthMockConnectorWithSendCount scriptFor = do
  counts <- newIORef Map.empty
  records <- newIORef []
  let connector addr = do
        index <- atomicModifyIORef' counts $ \current ->
          let index = Map.findWithDefault 0 addr current
          in (Map.insert addr (index + 1) current, index)
        sent <- newIORef BS.empty
        sendCount <- newTVarIO 0
        script <- scriptFor addr index sendCount >>= newIORef
        closes <- newIORef 0
        aborts <- newIORef 0
        let record = AuthConnectionRecord
              addr index sent sendCount closes aborts
        atomicModifyIORef' records $ \existing ->
          (existing ++ [record], ())
        return $ AuthMockConnected sent sendCount script closes aborts
  return (connector, readIORef records)

nextScriptedReceive :: IORef [IO ByteString] -> IO ByteString
nextScriptedReceive script = do
  next <- atomicModifyIORef' script $ \case
    []       -> ([], Nothing)
    (x : xs) -> (xs, Just x)
  case next of
    Just action -> action
    Nothing     -> throwIO $ userError "Mock response script exhausted"

data PostWriteFailureClient (status :: ConnectionStatus) where
  PostWriteFailureConnected
    :: !(IORef ByteString)
    -> !(TVar Int)
    -> !(IO ByteString)
    -> !(IORef Int)
    -> PostWriteFailureClient 'Connected

instance Client PostWriteFailureClient where
  connect = error "PostWriteFailureClient: connect not supported"
  close (PostWriteFailureConnected _ _ _ closes) =
    liftIO $ incrementRef closes
  send (PostWriteFailureConnected sent sendCount _ _) lbs =
    liftIO $ do
      atomicModifyIORef' sent $ \old ->
        (old <> LBS.toStrict lbs, ())
      atomically $ modifyTVar' sendCount (+ 1)
  receive (PostWriteFailureConnected _ _ receiveAction _) =
    liftIO receiveAction

data PostWriteFailureRecord = PostWriteFailureRecord
  { postWriteRecordAddress   :: !NodeAddress
  , postWriteRecordIndex     :: !Int
  , postWriteRecordSent      :: !(IORef ByteString)
  , postWriteRecordSendCount :: !(TVar Int)
  , postWriteRecordCloses    :: !(IORef Int)
  }

createPostWriteFailureConnector
  :: IO
      ( NodeAddress -> IO (PostWriteFailureClient 'Connected)
      , IO [PostWriteFailureRecord]
      )
createPostWriteFailureConnector = do
  connectionCount <- newIORef (0 :: Int)
  records <- newIORef []
  let connector address = do
        index <- atomicModifyIORef' connectionCount $ \count ->
          (count + 1, count)
        sent <- newIORef BS.empty
        sendCount <- newTVarIO 0
        closes <- newIORef 0
        let receiveAction
              | index == 0 =
                  waitForSendCount sendCount 1 >> replyWith twoMasterClusterSlots
              | index == 1 = do
                  waitForSendCount sendCount 1
                  throwIO $ userError "injected transport failure after raw write"
              | otherwise = do
                  waitForSendCount sendCount 1
                  replyWith $ RespSimpleString "OK"
            record =
              PostWriteFailureRecord address index sent sendCount closes
        atomicModifyIORef' records $ \existing ->
          (existing ++ [record], ())
        return $ PostWriteFailureConnected sent sendCount receiveAction closes
  return (connector, readIORef records)

incrementRef :: IORef Int -> IO ()
incrementRef ref =
  atomicModifyIORef' ref $ \count -> (count + 1, ())

replyWith :: RespData -> IO ByteString
replyWith = return . encodeResp

replyAfterSendCount :: TVar Int -> Int -> RespData -> IO ByteString
replyAfterSendCount sendCount expected response = do
  waitForSendCount sendCount expected
  replyWith response

waitForSendCount :: TVar Int -> Int -> IO ()
waitForSendCount sendCount expected =
  atomically $ do
    sentCommands <- readTVar sendCount
    check $ sentCommands >= expected

commandBytes :: [ByteString] -> ByteString
commandBytes =
  LBS.toStrict . Builder.toLazyByteString . encodeCommandBuilder

authCommandFor :: Authentication -> ByteString
authCommandFor = commandBytes . authCommandArguments

-- | What a successfully authenticated connection sends before its first
-- command: the authentication command, then the library's name and version.
authSetupFor :: Authentication -> ByteString
authSetupFor credentials =
  authCommandFor credentials
    <> commandBytes ["CLIENT", "SETINFO", "LIB-NAME", "hask-redis-mux"]
    <> commandBytes
      [ "CLIENT", "SETINFO", "LIB-VER"
      , BS8.pack CURRENT_PACKAGE_VERSION
      ]

-- | Replies for authentication and the two @CLIENT SETINFO@ commands.
authenticatedReplies :: RespData -> [IO ByteString]
authenticatedReplies authReply =
  [ replyWith authReply
  , replyWith $ RespSimpleString "OK"
  , replyWith $ RespSimpleString "OK"
  ]

authCommandArguments :: Authentication -> [ByteString]
authCommandArguments (Password password) =
  ["AUTH", password]
authCommandArguments (ACL username password) =
  ["HELLO", "2", "AUTH", username, password]

recordSentBytes :: AuthConnectionRecord -> IO ByteString
recordSentBytes = readIORef . authRecordSent

findAuthRecord
  :: [AuthConnectionRecord]
  -> NodeAddress
  -> Int
  -> AuthConnectionRecord
findAuthRecord records addr index =
  case [record | record <- records
               , authRecordAddress record == addr
               , authRecordIndex record == index] of
    [record] -> record
    _        -> error $ "Missing connection record for " ++ show (addr, index)

countOccurrences :: ByteString -> ByteString -> Int
countOccurrences needle = go 0
  where
    go count haystack
      | BS.null needle = count
      | otherwise =
          case BS.breakSubstring needle haystack of
            (_, suffix) | BS.null suffix -> count
            (_, suffix) ->
              go (count + 1) $ BS.drop (BS.length needle) suffix

twoMasterClusterSlots :: RespData
twoMasterClusterSlots =
  RespArray
    [ slotRange 0 8191 node1 "node-1"
    , slotRange 8192 16383 node2 "node-2"
    ]
  where
    slotRange start end addr nodeId =
      RespArray
        [ RespInteger start
        , RespInteger end
        , RespArray
            [ RespBulkString $ BS.pack $ map (fromIntegral . fromEnum) $
                nodeHost addr
            , RespInteger $ fromIntegral $ nodePort addr
            , RespBulkString nodeId
            ]
        ]

singleMasterClusterSlots :: NodeAddress -> ByteString -> RespData
singleMasterClusterSlots addr nodeId =
  RespArray
    [ RespArray
        [ RespInteger 0
        , RespInteger 16383
        , RespArray
            [ RespBulkString $ BS.pack $ map (fromIntegral . fromEnum) $
                nodeHost addr
            , RespInteger $ fromIntegral $ nodePort addr
            , RespBulkString nodeId
            ]
        ]
    ]

keyForSlotRange :: (Word16 -> Bool) -> ByteString
keyForSlotRange predicate = findKey (0 :: Int)
  where
    findKey number
      | predicate (calculateSlot candidate) = candidate
      | otherwise = findKey (number + 1)
      where
        candidate = BS8.pack $ "auth-key-" ++ show number

clusterAuthenticationSpec :: Spec
clusterAuthenticationSpec =
  describe "per-connection cluster authentication" $ do
    it "authenticates the seed with AUTH before topology discovery" $ do
      let credentials = Password "password-secret"
      (connector, getRecords) <- createAuthMockConnector $ \_ _ ->
        return
          [ replyWith $ RespSimpleString "OK"
          , replyWith $ RespSimpleString "OK"
          , replyWith $ RespSimpleString "OK"
          , replyWith validClusterSlots
          ]
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      records <- getRecords
      let seedRecord = findAuthRecord records node1 0
      awaitCommandCount seedRecord ["CLUSTER", "SLOTS"] 1
      sent <- recordSentBytes seedRecord
      sent `shouldBe`
        authSetupFor credentials <> commandBytes ["CLUSTER", "SLOTS"]
      closeClusterClient client

    it "authenticates ACL users with HELLO 2 before topology discovery" $ do
      let credentials = ACL "acl-user" "acl-password-secret"
      (connector, getRecords) <- createAuthMockConnector $ \_ _ ->
        return
          [ replyWith $ RespArray
              [ RespBulkString "proto", RespInteger 2 ]
          , replyWith $ RespSimpleString "OK"
          , replyWith $ RespSimpleString "OK"
          , replyWith validClusterSlots
          ]
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      records <- getRecords
      let seedRecord = findAuthRecord records node1 0
      awaitCommandCount seedRecord ["CLUSTER", "SLOTS"] 1
      sent <- recordSentBytes seedRecord
      sent `shouldBe`
        authSetupFor credentials <> commandBytes ["CLUSTER", "SLOTS"]
      closeClusterClient client

    it "initializes pooled and keyed connections once across two masters" $ do
      let credentials = Password "multi-master-secret"
          key1 = keyForSlotRange (< 8192)
          key2 = keyForSlotRange (>= 8192)
          script addr index
            | addr == node1 && index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith twoMasterClusterSlots
                  , replyWith $ RespSimpleString "PONG"
                  ]
            | addr == node1 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespBulkString "node-one"
                  ]
            | otherwise =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespBulkString "node-two"
                  ]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      executeKeyedClusterCommand client key1 ["GET", key1]
        `shouldReturn` Right (RespBulkString "node-one")
      executeKeyedClusterCommand client key2 ["GET", key2]
        `shouldReturn` Right (RespBulkString "node-two")
      executeKeylessClusterCommand client rawPing
        `shouldReturn` Right (RespSimpleString "PONG")
      records <- getRecords
      length records `shouldBe` 3
      mapM_ (\record -> do
          awaitCommandCount record
            (if authRecordAddress record == node1 && authRecordIndex record == 0
              then ["PING"]
              else ["GET", if authRecordAddress record == node1 then key1 else key2])
            1
          sent <- recordSentBytes record
          countOccurrences (authCommandFor credentials) sent `shouldBe` 1
          BS.isPrefixOf (authCommandFor credentials) sent `shouldBe` True
        ) records
      closeClusterClient client

    it "authenticates ASK targets before ASKING and the redirected command" $ do
      let credentials = Password "ask-secret"
          key = "ask-key"
          script addr index
            | addr == node1 && index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith validClusterSlots
                  ]
            | addr == node1 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespError "ASK 3999 127.0.0.2:6380"
                  ]
            | otherwise =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespBulkString "ask-value"
                  ]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      executeKeyedClusterCommand client key ["GET", key]
        `shouldReturn` Right (RespBulkString "ask-value")
      records <- getRecords
      let targetRecord = findAuthRecord records node2 0
      awaitCommandCount targetRecord ["GET", key] 1
      sent <- recordSentBytes targetRecord
      sent `shouldBe`
        authSetupFor credentials
          <> commandBytes ["ASKING"]
          <> commandBytes ["GET", key]
      closeClusterClient client

    it "authenticates a direct MOVED target and its refresh connection" $ do
      let credentials = Password "moved-secret"
          key = "moved-key"
          script addr index
            | addr == node1 && index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ singleMasterClusterSlots node1 "node-1"
                  ]
            | addr == node1 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespError "MOVED 3999 127.0.0.2:6380"
                  ]
            | index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespBulkString "moved-value"
                  ]
            | otherwise =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ singleMasterClusterSlots node2 "node-2"
                  ]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      executeKeyedClusterCommand client key ["GET", key]
        `shouldReturn` Right (RespBulkString "moved-value")
      records <- getRecords
      let targetRecord = findAuthRecord records node2 0
      awaitCommandCount targetRecord ["GET", key] 1
      targetSent <- recordSentBytes targetRecord
      targetSent `shouldBe`
        authSetupFor credentials <> commandBytes ["GET", key]
      let refreshRecord = findAuthRecord records node2 1
      awaitCommandCount refreshRecord ["CLUSTER", "SLOTS"] 1
      refreshSent <- recordSentBytes refreshRecord
      refreshSent `shouldBe`
        authSetupFor credentials <> commandBytes ["CLUSTER", "SLOTS"]
      closeClusterClient client

    it "reapplies authentication after a failed multiplexer is replaced" $ do
      let credentials = Password "replacement-secret"
          key = "replacement-key"
          script _addr index
            | index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith validClusterSlots
                  , replyWith validClusterSlots
                  ]
            | index == 1 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , throwIO $ userError "worker receive failed"
                  ]
            | otherwise =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespBulkString "replacement-value"
                  ]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      -- The GET may have run, so it is not resubmitted (ADR-0012); the
      -- next command replaces the failed multiplexer.
      failed <- executeKeyedClusterCommand client key ["GET", key]
      case failed of
        Left (RedisTransportError cause) ->
          commandDelivery cause `shouldBe` Just OutcomeUnknown
        other -> expectationFailure $
          "Expected an unknown-outcome transport failure, got: " ++ show other
      executeKeyedClusterCommand client key ["GET", key]
        `shouldReturn` Right (RespBulkString "replacement-value")
      records <- getRecords
      length records `shouldBe` 3
      mapM_ (\record -> do
          awaitCommandCount record (authCommandArguments credentials) 1
          sent <- recordSentBytes record
          BS.isPrefixOf (authCommandFor credentials) sent `shouldBe` True
        ) records
      closeClusterClient client

    it "reapplies authentication after a pooled connection is discarded" $ do
      let credentials = Password "pool-reconnect-secret"
          script _ index
            | index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith validClusterSlots
                  ]
            | otherwise =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "PONG"
                  ]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      _ <- executeKeylessClusterCommand client $
        liftIO $ throwIO $ userError "discard pooled connection"
      executeKeylessClusterCommand client rawPing
        `shouldReturn` Right (RespSimpleString "PONG")
      records <- getRecords
      length records `shouldBe` 2
      mapM_ (\record -> do
          awaitCommandCount record (authCommandArguments credentials) 1
          sent <- recordSentBytes record
          BS.isPrefixOf (authCommandFor credentials) sent `shouldBe` True
        ) records
      closeClusterClient client

    it "retains the initialized connector for pinned library-owned paths" $ do
      let credentials = Password "pinned-secret"
          script addr _
            | addr == node1 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith validClusterSlots
                  ]
            | otherwise =
                return $ authenticatedReplies $ RespSimpleString "OK"
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      pinned <- clusterConnector client node2
      records <- getRecords
      let pinnedRecord = findAuthRecord records node2 0
      awaitCommandCount pinnedRecord (authCommandArguments credentials) 1
      sent <- recordSentBytes pinnedRecord
      sent `shouldBe` authSetupFor credentials
      close pinned
      closeClusterClient client

    it "returns a typed redacted failure and aborts rejected AUTH once" $ do
      let secret = "rejected-auth-secret"
          credentials = Password secret
      (connector, getRecords) <- createAuthMockConnector $ \_ _ ->
        return [replyWith $ RespError $ "WRONGPASS " <> secret]
      result <- try $ createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
        :: IO (Either SomeException (ClusterClient AuthMockClient))
      case result of
        Left err ->
          case fromException err of
            Just (AuthenticationFailed endpoint) ->
              do
                endpoint `shouldBe` node1
                show err `shouldNotContain` BS8.unpack secret
            Nothing -> expectationFailure $
              "Expected AuthenticationFailed, got: " ++ show err
        Right _ ->
          expectationFailure "Rejected AUTH unexpectedly created a client"
      records <- getRecords
      let record = findAuthRecord records node1 0
      readIORef (authRecordCloses record) `shouldReturn` 0
      readIORef (authRecordAborts record) `shouldReturn` 1

    it "returns a typed redacted error when a new keyed connection rejects AUTH" $ do
      let secret = "keyed-auth-secret"
          credentials = Password secret
          key = "keyed-auth-key"
          script _ index
            | index == 0 =
                return
                  [ replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith $ RespSimpleString "OK"
                  , replyWith validClusterSlots
                  ]
            | otherwise =
                return [replyWith $ RespError $ "WRONGPASS " <> secret]
      (connector, getRecords) <- createAuthMockConnector script
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      result <- executeKeyedClusterCommand client key ["GET", key]
      case result of
        Left (RedisTransportError
              (fromException -> Just (AuthenticationFailed endpoint))) -> do
          endpoint `shouldBe` node1
          show result `shouldNotContain` BS8.unpack secret
        other -> expectationFailure $
          "Expected a AuthenticationFailed transport error, got: " ++ show other
      records <- getRecords
      let record = findAuthRecord records node1 1
      readIORef (authRecordCloses record) `shouldReturn` 0
      readIORef (authRecordAborts record) `shouldReturn` 1
      closeClusterClient client

    it "bounds stalled authentication and aborts the transport once" $ do
      started <- newEmptyMVar
      stalled <- newEmptyMVar
      workerFinished <- newEmptyMVar
      let secret = "timeout-auth-secret"
          credentials = Password secret
          timeoutConfig = testClusterConfig
            { clusterPoolConfig = testPoolConfig
                { connectionTimeout = 1 }
            }
          stalledReply =
            (putMVar started () >> takeMVar stalled)
              `finally` putMVar workerFinished ()
      (connector, getRecords) <- createAuthMockConnector $ \_ _ ->
        return [stalledReply]
      result <- try $ createClusterClient
        timeoutConfig { clusterAuthentication = Just credentials }
        connector
        :: IO (Either SomeException (ClusterClient AuthMockClient))
      case result of
        Left err ->
          case fromException err of
            Just timeoutError ->
              do
                connectionTimeoutPhase timeoutError
                  `shouldBe` Authentication
                show err `shouldNotContain` BS8.unpack secret
            Nothing -> expectationFailure $
              "Expected ConnectionSetupTimeout, got: " ++ show err
        Right _ ->
          expectationFailure "Stalled AUTH unexpectedly created a client"
      timeout 1000000 (takeMVar started) `shouldReturn` Just ()
      timeout 1000000 (takeMVar workerFinished) `shouldReturn` Just ()
      records <- getRecords
      let record = findAuthRecord records node1 0
      timeout 1000000 (awaitIORefValue (authRecordAborts record) 1)
        `shouldReturn` Just ()
      readIORef (authRecordCloses record) `shouldReturn` 0
      readIORef (authRecordAborts record) `shouldReturn` 1

    it "rejects runtime cluster auth without touching a connection" $ do
      let credentials = Password "construction-secret"
      (connector, getRecords) <- createAuthMockConnector $ \_ _ ->
        return
          [ replyWith $ RespSimpleString "OK"
          , replyWith $ RespSimpleString "OK"
          , replyWith $ RespSimpleString "OK"
          , replyWith validClusterSlots
          ]
      client <- createClusterClient
        testClusterConfig { clusterAuthentication = Just credentials }
        connector
      recordsBefore <- getRecords
      sentBefore <- recordSentBytes $ findAuthRecord recordsBefore node1 0
      result <- runClusterCommandClient client
        (auth "ignored-user" "ignored-secret")
      case result of
        Left (RedisLifecycleError (RedisUnsupportedOperation cause)) ->
          fromException cause
            `shouldBe` Just RuntimeAuthenticationUnsupported
        _ -> expectationFailure "runtime AUTH was not a typed lifecycle error"
      recordsAfter <- getRecords
      sentAfter <- recordSentBytes $ findAuthRecord recordsAfter node1 0
      sentAfter `shouldBe` sentBefore
      closeClusterClient client

    it "rejects runtime CLIENT REPLY OFF and SKIP without touching a connection" $ do
      topology <- mkTopology node1
      client <- mkClusterClient
        (\_ -> error "CLIENT REPLY mode must not acquire a cluster connection")
        topology
      forM_ [OFF, SKIP] $ \mode -> do
        result <- runClusterCommandClient client
          (clientReply mode :: ClusterCommandClient MockClient (Maybe RespData))
        case result of
          Left (RedisLifecycleError (RedisUnsupportedOperation cause)) ->
            fromException cause `shouldBe` Just (ClientReplyModeUnsupported mode)
          _ -> expectationFailure "CLIENT REPLY rejection was not typed"
      closeClusterClient client

movedRedirectSpec :: Spec
movedRedirectSpec =
  describe "MOVED redirect recovery" $ do
    it "retries the authoritative target and patches the next route" $ do
      let key = "moved-direct-key"
          slot = calculateSlot key
      withFakeCluster testClusterConfig (mkTopology node1)
        [ onNode node1 ["GET", key] [respond $ movedResponse slot node2]
        , onNode node2 ["GET", key]
            [ respond $ RespBulkString "first-value"
            , respond $ RespBulkString "second-value"
            ]
        , onNode node2 ["CLUSTER", "SLOTS"]
            [respond $ singleMasterClusterSlots node2 "node-2"]
        , onNode node1 ["CLUSTER", "SLOTS"] [transportFailure "seed unavailable"]
        ] $ \fake client -> do
          executeKeyedClusterCommand client key ["GET", key]
            `shouldReturn` Right (RespBulkString "first-value")
          updated <- readTVarIO $ clusterTopology client
          findNodeAddressForSlot updated slot `shouldBe` Just node2
          findNodeForSlot updated slot `shouldBe` Just "node-2"
          Map.size (topologyNodes updated) `shouldBe` 1
          length
            [ ()
            | node <- Map.elems $ topologyNodes updated
            , range <- nodeSlotsServed node
            , slot >= slotStart range
            , slot <= slotEnd range
            ]
            `shouldBe` 1

          executeKeyedClusterCommand client key ["GET", key]
            `shouldReturn` Right (RespBulkString "second-value")
          fakeCalls fake `shouldReturn`
            [ FakeCall node1 FrameChannel ["GET", key]
            , FakeCall node2 FrameChannel ["GET", key]
            , FakeCall node2 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node2 FrameChannel ["GET", key]
            ]

    it "refreshes from an alternate known master when target and seed refresh fail" $ do
      let key = keyForSlotRange (< 8192)
          slot = calculateSlot key
      withFakeCluster testClusterConfig (mkTwoMasterTopology node1 node3)
        [ onNode node1 ["GET", key] [respond $ movedResponse slot node2]
        , onNode node2 ["GET", key] [respond $ RespBulkString "redirected-value"]
        , onNode node3 ["CLUSTER", "SLOTS"]
            [respond $ singleMasterClusterSlots node2 "node-2"]
        , onAnyNode ["CLUSTER", "SLOTS"]
            [transportFailure "refresh candidate unavailable"]
        ] $ \fake client -> do
          executeKeyedClusterCommand client key ["GET", key]
            `shouldReturn` Right (RespBulkString "redirected-value")
          updated <- readTVarIO $ clusterTopology client
          findNodeAddressForSlot updated slot `shouldBe` Just node2
          fakeCalls fake `shouldReturn`
            [ FakeCall node1 FrameChannel ["GET", key]
            , FakeCall node2 FrameChannel ["GET", key]
            , FakeCall node2 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node3 SessionChannel ["CLUSTER", "SLOTS"]
            ]

    it "returns a bounded typed failure when target and refresh candidates fail" $ do
      let key = "bounded-moved-key"
          slot = calculateSlot key
      withFakeCluster (retryTestConfig 3 1000) (mkTopology node1)
        [ onNode node1 ["GET", key]
            [ respond $ movedResponse slot node2
            , transportFailure "all redirected paths unavailable"
            ]
        , onEveryCommand [transportFailure "all redirected paths unavailable"]
        ] $ \fake client -> do
          outcome <- executeKeyedClusterCommandUsingDelay noDelay client key ["GET", key]
          outcome `shouldSatisfy` \case
            Left (RedisClusterError (RedisRetryExhausted _ _)) -> True
            _                           -> False
          calls <- fakeCalls fake
          length [() | call <- calls, callArgs call == ["GET", key]]
            `shouldBe` 3
          calls `shouldBe`
            [ FakeCall node1 FrameChannel ["GET", key]
            , FakeCall node2 FrameChannel ["GET", key]
            , FakeCall node2 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node2 FrameChannel ["GET", key]
            , FakeCall node2 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            ]

    it "bounds repeated MOVED replies without refreshing through ASKING" $ do
      let key = "repeated-moved-key"
          slot = calculateSlot key
      withFakeCluster (retryTestConfig 3 1000) (mkTopology node1)
        [ onNode node1 ["GET", key] [respond $ movedResponse slot node2]
        , onNode node2 ["GET", key] [respond $ movedResponse slot node3]
        , onNode node3 ["GET", key] [respond $ movedResponse slot node2]
        ] $ \fake client -> do
          result <- executeKeyedClusterCommand client key ["GET", key]
          case result of
            Left (RedisClusterError (RedisRetryExhausted attempts lastError)) -> do
              attempts `shouldBe` 3
              show lastError `shouldContain` "RedisMoved"
            other -> expectationFailure $
              "Expected MOVED retry exhaustion, got: " ++ show other
          fakeCalls fake `shouldReturn`
            [ FakeCall node1 FrameChannel ["GET", key]
            , FakeCall node2 FrameChannel ["GET", key]
            , FakeCall node3 FrameChannel ["GET", key]
            ]
          finalTopology <- readTVarIO $ clusterTopology client
          findNodeAddressForSlot finalTopology slot `shouldBe` Just node2

    it "keeps MOVED routes learned while a stale snapshot was fetched" $ do
      let firstKey = "concurrent-moved-one"
          firstSlot = calculateSlot firstKey
          secondKey = nextDifferentSlotKey firstSlot 0
          secondSlot = calculateSlot secondKey
      staleTopology <- mkTopology node1
      let current =
            applyMoved secondSlot node3 $ applyMoved firstSlot node2 staleTopology
          committed = commitRefresh [] staleTopology current
      findNodeAddressForSlot committed firstSlot `shouldBe` Just node2
      findNodeAddressForSlot committed secondSlot `shouldBe` Just node3

movedResponse :: Word16 -> NodeAddress -> RespData
movedResponse slot address =
  RespError $ BS8.pack $
    "MOVED " ++ show slot ++ " "
      ++ nodeHost address ++ ":" ++ show (nodePort address)

nextDifferentSlotKey :: Word16 -> Int -> ByteString
nextDifferentSlotKey slot index
  | calculateSlot candidate /= slot = candidate
  | otherwise = nextDifferentSlotKey slot $ index + 1
  where
    candidate = BS8.pack $ "concurrent-moved-key-" ++ show index

askRedirectAdditionalSpec :: Spec
askRedirectAdditionalSpec = describe "additional ASK redirect behaviour" $ do
  it "ASK redirect does NOT trigger topology refresh" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [ onNode node1 ["SET", "testkey", "val"]
          [respond $ RespError "ASK 100 127.0.0.2:6380"]
      , onNode node2 ["SET", "testkey", "val"] [respond $ RespSimpleString "OK"]
      ] $ \fake client -> do
        executeKeyedClusterCommand client "testkey" ["SET", "testkey", "val"]
          `shouldReturn` Right (RespSimpleString "OK")
        calls <- fakeCalls fake
        [call | call <- calls, callArgs call == ["CLUSTER", "SLOTS"]]
          `shouldBe` []
        calls `shouldBe`
          [ FakeCall node1 FrameChannel ["SET", "testkey", "val"]
          , FakeCall node2 FrameChannel ["ASKING"]
          , FakeCall node2 FrameChannel ["SET", "testkey", "val"]
          ]

  it "keeps routing later commands to the slot owner after an ASK" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [ onNode node1 ["GET", "migrating"]
          [ respond $ RespError "ASK 100 127.0.0.2:6380"
          , respond $ RespBulkString "from-owner"
          ]
      , onNode node2 ["GET", "migrating"] [respond $ RespBulkString "from-target"]
      ] $ \fake client -> do
        executeKeyedClusterCommand client "migrating" ["GET", "migrating"]
          `shouldReturn` Right (RespBulkString "from-target")
        executeKeyedClusterCommand client "migrating" ["GET", "migrating"]
          `shouldReturn` Right (RespBulkString "from-owner")
        fakeCalls fake `shouldReturn`
          [ FakeCall node1 FrameChannel ["GET", "migrating"]
          , FakeCall node2 FrameChannel ["ASKING"]
          , FakeCall node2 FrameChannel ["GET", "migrating"]
          , FakeCall node1 FrameChannel ["GET", "migrating"]
          ]

-- ---------------------------------------------------------------------------
-- Cluster error classification and retry policy
-- ---------------------------------------------------------------------------

data ExpectedPathError
  = ImmediateError RedisClientError
  | ExhaustedWith String

data ProtocolFailure
  = ParseFailure
  | ConnectionClosed
  deriving Show

data ProtocolFailurePath
  = NormalKeyedPath
  | MovedTargetPath
  | AskingTargetPath
  | RawKeyedPath
  deriving (Eq, Show)

clusterErrorReplies :: [(String, RespData, ExpectedPathError)]
clusterErrorReplies =
  [ ( "MOVED"
    , RespError "MOVED 3999 127.0.0.2:6380"
    , ExhaustedWith "RedisMoved"
    )
  , ( "ASK"
    , RespError "ASK 3999 127.0.0.2:6380"
    , ExhaustedWith "RedisAsk"
    )
  , ( "TRYAGAIN"
    , RespError "TRYAGAIN migration still converging"
    , ExhaustedWith "RedisTryAgain"
    )
  , ( "CLUSTERDOWN"
    , RespError "CLUSTERDOWN cluster state is not ok"
    , ExhaustedWith "RedisClusterDown"
    )
  , ( "CROSSSLOT"
    , RespError "CROSSSLOT keys span slots"
    , ImmediateError $ RedisClusterError $ RedisCrossSlot "CROSSSLOT keys span slots"
    )
  , ( "ordinary Redis error"
    , RespError "WRONGTYPE full server cause"
    , ImmediateError $ RedisServerError "WRONGTYPE full server cause"
    )
  ]

assertPathError
  :: ExpectedPathError
  -> Either RedisClientError RespData
  -> Expectation
assertPathError (ImmediateError expected) actual =
  actual `shouldBe` Left expected
assertPathError (ExhaustedWith expectedCause) actual =
  case actual of
    Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
      message `shouldContain` expectedCause
    other -> expectationFailure $
      "Expected retry exhaustion containing "
        ++ show expectedCause ++ ", got: " ++ show other

retryTestConfig :: Int -> Int -> ClusterConfig
retryTestConfig attempts delay =
  testClusterConfig
    { clusterMaxRetries = attempts
    , clusterRetryDelay = delay
    }

runNormalErrorPath
  :: RespData
  -> IO (Either RedisClientError RespData)
runNormalErrorPath response =
  withFakeCluster (retryTestConfig 1 1) (mkTopology node1)
    [onNode node1 ["GET", "classification-key"] [respond response]] $ \_ client ->
      executeKeyedClusterCommandUsingDelay
        noDelay
        client
        "classification-key"
        ["GET", "classification-key"]

runRedirectTargetErrorPath
  :: Bool
  -> RespData
  -> IO (Either RedisClientError RespData)
runRedirectTargetErrorPath useAsking response = do
  let initialRedirect
        | useAsking = RespError "ASK 3999 127.0.0.2:6380"
        | otherwise = RespError "MOVED 3999 127.0.0.2:6380"
  withFakeCluster (retryTestConfig 2 1) (mkTopology node1)
    [ onNode node1 ["GET", "classification-key"] [respond initialRedirect]
    , onNode node2 ["GET", "classification-key"] [respond response]
    ] $ \fake client -> do
      result <- executeKeyedClusterCommandUsingDelay
        noDelay
        client
        "classification-key"
        ["GET", "classification-key"]
      calls <- fakeCalls fake
      callsTo node2 calls `shouldBe`
        [["ASKING"] | useAsking] ++ [["GET", "classification-key"]]
      return result

protocolFailureActions :: ProtocolFailure -> [IO ByteString]
protocolFailureActions ParseFailure =
  [return "+OK\rX"]
protocolFailureActions ConnectionClosed =
  [return BS.empty]

assertProtocolFailure
  :: ProtocolFailure
  -> Either RedisClientError RespData
  -> Expectation
assertProtocolFailure ParseFailure result =
  case result of
    Left (RedisProtocolError (RedisParseFailure message)) ->
      message `shouldSatisfy` (not . null)
    other ->
      expectationFailure $
        "Expected RedisParseFailure, got: " ++ show other
assertProtocolFailure ConnectionClosed result =
  result `shouldBe` Left (RedisProtocolError RedisConnectionClosed)

runProtocolFailurePath
  :: ProtocolFailurePath
  -> ProtocolFailure
  -> IO (Either RedisClientError RespData)
runProtocolFailurePath path failure = do
  let key = "protocol-failure-key"
      redirect useAsking
        | useAsking = RespError "ASK 3999 127.0.0.2:6380"
        | otherwise = RespError "MOVED 3999 127.0.0.2:6380"
      script address index
        | address == node1 && index == 0 =
            return [replyWith validClusterSlots]
        | path == MovedTargetPath
        , address == node1 =
            return [replyWith $ redirect False]
        | path == AskingTargetPath
        , address == node1 =
            return [replyWith $ redirect True]
        | otherwise =
            return $ protocolFailureActions failure
  (connector, _) <- createAuthMockConnector script
  client <- createClusterClient (retryTestConfig 2 1) connector
  result <- case path of
    RawKeyedPath ->
      executeRawClusterCommand
        client
        (RawRouteByKey key)
        (RespArray [RespBulkString "GET", RespBulkString key])
    _ ->
      executeKeyedClusterCommand client key ["GET", key]
  closeClusterClient client
  return result

clusterErrorClassificationSpec :: Spec
clusterErrorClassificationSpec =
  describe "cluster error execution and retry policy" $ do
    describe "multiplexer protocol failures" $ do
      forM_
        [ NormalKeyedPath
        , MovedTargetPath
        , AskingTargetPath
        , RawKeyedPath
        ] $ \path ->
          forM_ [ParseFailure, ConnectionClosed] $ \failure ->
            it
              ( "classifies " ++ show failure ++ " on "
                  ++ show path
              ) $ do
                runProtocolFailurePath path failure
                  >>= assertProtocolFailure failure

    describe "identical classification across execution paths" $ do
      forM_ clusterErrorReplies $ \(label, reply, expected) -> do
        it ("classifies " ++ label ++ " on the normal slot path") $ do
          runNormalErrorPath reply >>= assertPathError expected

        it ("classifies " ++ label ++ " on a direct MOVED target") $ do
          runRedirectTargetErrorPath False reply >>= assertPathError expected

        it ("classifies " ++ label ++ " on an ASK target") $ do
          runRedirectTargetErrorPath True reply >>= assertPathError expected

    describe "transport failures (ADR-0012)" $ do
      it "returns an unknown-outcome failure after one attempt, without refreshing the topology" $
        withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
          [ onNode node1 ["INCR", "counter"]
              [ unknownOutcomeFailure "reset after write"
              , respond $ RespInteger 2
              ]
          , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
          ] $ \fake client -> do
            outcome <- executeKeyedClusterCommandUsingDelay
              noDelay client "counter" ["INCR", "counter"]
            case outcome of
              Left (RedisTransportError cause) ->
                commandDelivery cause `shouldBe` Just OutcomeUnknown
              other -> expectationFailure $
                "Expected RedisTransportError after one attempt, got: "
                  ++ show other
            fakeCalls fake `shouldReturn`
              [FakeCall node1 FrameChannel ["INCR", "counter"]]

      it "retries a command that was never sent, after refreshing the topology" $
        withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
          [ onNode node1 ["INCR", "counter"]
              [ notSentFailure $ MultiplexerDead "refused at admission"
              , respond $ RespInteger 1
              ]
          , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
          ] $ \fake client -> do
            executeKeyedClusterCommandUsingDelay
              noDelay client "counter" ["INCR", "counter"]
              `shouldReturn` Right (RespInteger 1)
            fakeCalls fake `shouldReturn`
              [ FakeCall node1 FrameChannel ["INCR", "counter"]
              , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
              , FakeCall node1 FrameChannel ["INCR", "counter"]
              ]

    it "retries TRYAGAIN on the same route with exact exponential delays" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 7) (mkTopology node1)
        [ onNode node1 ["GET", "tryagain-key"]
            [ respond $ RespError "TRYAGAIN first"
            , respond $ RespError "TRYAGAIN second"
            , respond $ RespBulkString "value"
            ]
        ] $ \fake client -> do
          executeKeyedClusterCommandUsingDelay
            recordDelay client "tryagain-key" ["GET", "tryagain-key"]
            `shouldReturn` Right (RespBulkString "value")
          readIORef delays `shouldReturn` [7, 14]
          fakeCalls fake `shouldReturn`
            replicate 3 (FakeCall node1 FrameChannel ["GET", "tryagain-key"])

    it "exhausts TRYAGAIN after exactly the configured total attempts" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 9) (mkTopology node1)
        [ onNode node1 ["GET", "tryagain-exhaust-key"]
            [ respond $ RespError "TRYAGAIN first"
            , respond $ RespError "TRYAGAIN second"
            , respond $ RespError "TRYAGAIN final cause"
            ]
        ] $ \fake client -> do
          result <- executeKeyedClusterCommandUsingDelay
            recordDelay client
            "tryagain-exhaust-key"
            ["GET", "tryagain-exhaust-key"]
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "TRYAGAIN final cause"
            other -> expectationFailure $
              "Expected TRYAGAIN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [9, 18]
          fakeCalls fake `shouldReturn`
            replicate 3
              (FakeCall node1 FrameChannel ["GET", "tryagain-exhaust-key"])

    it "saturates exponential backoff instead of overflowing Int" $ do
      (delays, recordDelay) <- delayRecorder
      let initialDelay = maxBound `div` 2 + 1
      withFakeCluster (retryTestConfig 3 initialDelay) (mkTopology node1)
        [ onNode node1 ["GET", "overflow-key"]
            [ respond $ RespError "TRYAGAIN first"
            , respond $ RespError "TRYAGAIN second"
            , respond $ RespBulkString "value"
            ]
        ] $ \_ client -> do
          executeKeyedClusterCommandUsingDelay
            recordDelay client "overflow-key" ["GET", "overflow-key"]
            `shouldReturn` Right (RespBulkString "value")
          readIORef delays `shouldReturn` [initialDelay, maxBound]

    it "refreshes and backs off CLUSTERDOWN within the attempt budget" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 5) (mkTopology node1)
        [ onNode node1 ["GET", "clusterdown-key"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespBulkString "recovered"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ] $ \fake client -> do
          executeKeyedClusterCommandUsingDelay
            recordDelay client "clusterdown-key" ["GET", "clusterdown-key"]
            `shouldReturn` Right (RespBulkString "recovered")
          readIORef delays `shouldReturn` [5, 10]
          fakeCalls fake `shouldReturn`
            [ FakeCall node1 FrameChannel ["GET", "clusterdown-key"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 FrameChannel ["GET", "clusterdown-key"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 FrameChannel ["GET", "clusterdown-key"]
            ]

    it "bounds CLUSTERDOWN exhaustion and preserves the final cause" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 6) (mkTopology node1)
        [ onNode node1 ["GET", "clusterdown-exhaust-key"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ] $ \fake client -> do
          result <- executeKeyedClusterCommandUsingDelay
            recordDelay client
            "clusterdown-exhaust-key"
            ["GET", "clusterdown-exhaust-key"]
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [6, 12]
          fakeCalls fake `shouldReturn`
            [ FakeCall node1 FrameChannel ["GET", "clusterdown-exhaust-key"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 FrameChannel ["GET", "clusterdown-exhaust-key"]
            , FakeCall node1 SessionChannel ["CLUSTER", "SLOTS"]
            , FakeCall node1 FrameChannel ["GET", "clusterdown-exhaust-key"]
            ]

    it "returns CROSSSLOT immediately without retry or delay" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 5 11) (mkTopology node1)
        [ onNode node1 ["GET", "crossslot-key"]
            [respond $ RespError "CROSSSLOT permanent"]
        ] $ \fake client -> do
          executeKeyedClusterCommandUsingDelay
            recordDelay client "crossslot-key" ["GET", "crossslot-key"]
            `shouldReturn` Left (RedisClusterError $ RedisCrossSlot "CROSSSLOT permanent")
          readIORef delays `shouldReturn` []
          fakeCalls fake `shouldReturn`
            [FakeCall node1 FrameChannel ["GET", "crossslot-key"]]

    it "keeps cancellation responsive during retry backoff" $ do
      delayStarted <- newEmptyMVar
      blockDelay <- newEmptyMVar
      finished <- newEmptyMVar
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["GET", "cancel-key"] [respond $ RespError "TRYAGAIN wait"]]
        $ \_ client -> do
          owner <- forkFinally
            (executeKeyedClusterCommandUsingDelay
              (\_ -> putMVar delayStarted () >> takeMVar blockDelay)
              client
              "cancel-key"
              ["GET", "cancel-key"])
            (putMVar finished)
          timeout 1000000 (takeMVar delayStarted) `shouldReturn` Just ()
          killThread owner
          outcome <- timeout 1000000 (takeMVar finished)
          outcome `shouldSatisfy` isAsyncFailure

    it "retries keyless TRYAGAIN with exact attempts and delays" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 4) (mkTopology node1)
        [ onNode node1 ["PING"]
            [ respond $ RespError "TRYAGAIN first"
            , respond $ RespError "TRYAGAIN second"
            , respond $ RespSimpleString "PONG"
            ]
        ] $ \fake client -> do
          executeKeylessClusterCommandUsingDelay recordDelay client rawPing
            `shouldReturn` Right (RespSimpleString "PONG")
          readIORef delays `shouldReturn` [4, 8]
          fakeCalls fake `shouldReturn`
            replicate 3 (FakeCall node1 SessionChannel ["PING"])

    it "retries CLIENT REPLY ON TRYAGAIN with the runner's injected delay" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 4) (mkTopology node1)
        [ onNode node1 ["CLIENT", "REPLY", "ON"]
            [ respond $ RespError "TRYAGAIN first"
            , respond $ RespError "TRYAGAIN second"
            , respond $ RespSimpleString "OK"
            ]
        ] $ \fake client -> do
          runClusterCommandClientUsingDelay recordDelay client
            (clientReply ON :: ClusterCommandClient FakeConnection (Maybe RespData))
            `shouldReturn` Right (Just (RespSimpleString "OK"))
          readIORef delays `shouldReturn` [4, 8]
          fakeCalls fake `shouldReturn`
            replicate 3 (FakeCall node1 SessionChannel ["CLIENT", "REPLY", "ON"])

    it "refreshes and recovers keyless CLUSTERDOWN within the attempt budget" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 5) (mkTopology node1)
        [ onNode node1 ["PING"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespSimpleString "PONG"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ] $ \fake client -> do
          executeKeylessClusterCommandUsingDelay recordDelay client rawPing
            `shouldReturn` Right (RespSimpleString "PONG")
          readIORef delays `shouldReturn` [5, 10]
          fakeCalls fake `shouldReturn`
            map (FakeCall node1 SessionChannel)
              [ ["PING"], ["CLUSTER", "SLOTS"]
              , ["PING"], ["CLUSTER", "SLOTS"]
              , ["PING"]
              ]

    it "exhausts keyless CLUSTERDOWN with the final command cause" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 6) (mkTopology node1)
        [ onNode node1 ["PING"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ] $ \_ client -> do
          result <- executeKeylessClusterCommandUsingDelay recordDelay client rawPing
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected keyless CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [6, 12]

    it "keeps keyed CLUSTERDOWN retries after invalid refresh topology" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 7) (mkTopology node1)
        [ onNode node1 ["GET", "invalid-refresh-key"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"]
            [ respond $ RespSimpleString "invalid topology"
            , respond $ RespSimpleString "still invalid topology"
            ]
        ] $ \_ client -> do
          result <- executeKeyedClusterCommandUsingDelay
            recordDelay client
            "invalid-refresh-key"
            ["GET", "invalid-refresh-key"]
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected keyed CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [7, 14]

    it "keeps keyless CLUSTERDOWN retries after invalid refresh topology" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 8) (mkTopology node1)
        [ onNode node1 ["PING"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"]
            [ respond $ RespSimpleString "invalid topology"
            , respond $ RespSimpleString "still invalid topology"
            ]
        ] $ \_ client -> do
          result <- executeKeylessClusterCommandUsingDelay recordDelay client rawPing
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected keyless CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [8, 16]

    it "treats keyed CLUSTERDOWN refresh IO failures as best effort" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 9) (mkTopology node1)
        [ onNode node1 ["GET", "io-refresh-key"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"]
            [ transportFailure "refresh IO failure one"
            , transportFailure "refresh IO failure two"
            ]
        ] $ \_ client -> do
          result <- executeKeyedClusterCommandUsingDelay
            recordDelay client
            "io-refresh-key"
            ["GET", "io-refresh-key"]
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected keyed CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [9, 18]

    it "treats keyless CLUSTERDOWN refresh IO failures as best effort" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 10) (mkTopology node1)
        [ onNode node1 ["PING"]
            [ respond $ RespError "CLUSTERDOWN first"
            , respond $ RespError "CLUSTERDOWN second"
            , respond $ RespError "CLUSTERDOWN final cause"
            ]
        , onAnyNode ["CLUSTER", "SLOTS"]
            [ transportFailure "refresh IO failure one"
            , transportFailure "refresh IO failure two"
            ]
        ] $ \_ client -> do
          result <- executeKeylessClusterCommandUsingDelay recordDelay client rawPing
          case result of
            Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) ->
              message `shouldContain` "CLUSTERDOWN final cause"
            other -> expectationFailure $
              "Expected keyless CLUSTERDOWN exhaustion, got: " ++ show other
          readIORef delays `shouldReturn` [10, 20]

    it "keeps cancellation responsive during keyless backoff" $ do
      delayStarted <- newEmptyMVar
      blockDelay <- newEmptyMVar
      finished <- newEmptyMVar
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["PING"] [respond $ RespError "TRYAGAIN wait"]]
        $ \_ client -> do
          owner <- forkFinally
            (executeKeylessClusterCommandUsingDelay
              (\_ -> putMVar delayStarted () >> takeMVar blockDelay)
              client
              rawPing)
            (putMVar finished)
          timeout 1000000 (takeMVar delayStarted) `shouldReturn` Just ()
          killThread owner
          outcome <- timeout 1000000 (takeMVar finished)
          outcome `shouldSatisfy` isAsyncFailure

    it "releases keyless CLUSTERDOWN refresh ownership on cancellation" $ do
      refreshStarted <- newEmptyMVar
      blockRefresh <- newEmptyMVar
      finished <- newEmptyMVar
      scripted <- scriptedCluster
        [ onNode node1 ["PING"] [respond $ RespError "CLUSTERDOWN wait"]
        , onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ]
      let fake = flip withCallHook scripted $ \call ->
            when (callArgs call == ["CLUSTER", "SLOTS"]) $
              putMVar refreshStarted () >> takeMVar blockRefresh
      topology <- mkTopology node1
      client <- fakeClusterClient (retryTestConfig 3 1) topology fake
      owner <- forkFinally
        (executeKeylessClusterCommandUsingDelay noDelay client rawPing)
        (putMVar finished)
      timeout 1000000 (takeMVar refreshStarted) `shouldReturn` Just ()
      killThread owner
      outcome <- timeout 1000000 (takeMVar finished)
      outcome `shouldSatisfy` isAsyncFailure
      refreshToken <- tryTakeMVar $ clusterRefreshLock client
      refreshToken `shouldBe` Just ()
      putMVar (clusterRefreshLock client) ()
      closeClusterClient client

    forM_
      [ ( "MOVED"
        , RespError "MOVED 3999 127.0.0.2:6380"
        , RedisClusterError $ RedisMoved 3999 "127.0.0.2" 6380
        )
      , ( "ASK"
        , RespError "ASK 3999 127.0.0.2:6380"
        , RedisClusterError $ RedisAsk 3999 "127.0.0.2" 6380
        )
      ] $ \(label, response, expected) ->
        it ("returns keyless " ++ label ++ " without following the redirect") $ do
          (delays, recordDelay) <- delayRecorder
          withFakeCluster (retryTestConfig 3 11) (mkTopology node1)
            [onNode node1 ["PING"] [respond response]] $ \fake client -> do
              executeKeylessClusterCommandUsingDelay recordDelay client rawPing
                `shouldReturn` Left expected
              readIORef delays `shouldReturn` []
              fakeCalls fake `shouldReturn`
                [FakeCall node1 SessionChannel ["PING"]]

    it "returns keyless CROSSSLOT immediately without retry or delay" $ do
      (delays, recordDelay) <- delayRecorder
      withFakeCluster (retryTestConfig 3 12) (mkTopology node1)
        [onNode node1 ["PING"] [respond $ RespError "CROSSSLOT keyless permanent"]]
        $ \fake client -> do
          executeKeylessClusterCommandUsingDelay recordDelay client rawPing
            `shouldReturn` Left (RedisClusterError $ RedisCrossSlot "CROSSSLOT keyless permanent")
          readIORef delays `shouldReturn` []
          fakeCalls fake `shouldReturn`
            [FakeCall node1 SessionChannel ["PING"]]

    it "returns ordinary server errors as low-level Left values" $ do
      let serverError = "ERR complete server explanation"
          secret = "credential-like-command-argument"
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["GET", secret] [respond $ RespError serverError]]
        $ \_ client -> do
          result <- executeKeyedClusterCommand client secret ["GET", secret]
          result `shouldBe` Left (RedisServerError serverError)
          show result `shouldNotContain` BS8.unpack secret

    it "does not make ordinary errors success-shaped in the typed API" $ do
      let serverError = "WRONGTYPE full typed cause"
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["GET", "typed-error-key"] [respond $ RespError serverError]]
        $ \_ client -> do
          result <- runClusterCommandClient client
            (get "typed-error-key"
              :: ClusterCommandClient FakeConnection (Maybe ByteString))
          case result of
            Left (RedisServerError message) -> message `shouldBe` serverError
            Left err -> expectationFailure $ "Unexpected typed error: " ++ show err
            Right _  -> expectationFailure "Typed cluster error returned success"

    it "classifies ordinary errors from the low-level keyless API" $ do
      let serverError = "NOSCRIPT full keyless cause"
      withFakeCluster (retryTestConfig 3 1) (mkTopology node1)
        [onNode node1 ["PING"] [respond $ RespError serverError]]
        $ \_ client ->
          executeKeylessClusterCommand client
            rawPing
            `shouldReturn` Left (RedisServerError serverError)

-- | PING as a raw reply, for the low-level keyless API.
rawPing :: (Client client) => RedisCommandClient client RespData
rawPing = interpretCommandDescriptor (CommandDescriptor ["PING"] CommandKeyless) >>= convertResp

awaitCommandCount
  :: AuthConnectionRecord
  -> [ByteString]
  -> Int
  -> IO ()
awaitCommandCount record command expected = do
  observed <- timeout 5000000 await
  case observed of
    Just () -> return ()
    Nothing ->
      expectationFailure $
        "Timed out waiting for " ++ show expected ++ " sends of " ++ show command
  where
    await = do
      observed <- readTVarIO $ authRecordSendCount record
      sent <- recordSentBytes record
      if countOccurrences (commandBytes command) sent >= expected
        then return ()
        else do
          atomically $ do
            current <- readTVar $ authRecordSendCount record
            check $ current > observed
          await

askRedirectSuccessSpec :: Spec
askRedirectSuccessSpec = describe "successful command without ASK redirection" $ do
  it "successful command without redirection returns directly" $
    withFakeCluster testClusterConfig (mkTopology node1)
      [onNode node1 ["GET", "key1"] [respond $ RespBulkString "directvalue"]]
      $ \fake client -> do
        executeKeyedClusterCommand client "key1" ["GET", "key1"]
          `shouldReturn` Right (RespBulkString "directvalue")
        fakeCalls fake `shouldReturn`
          [FakeCall node1 FrameChannel ["GET", "key1"]]

rawFrameIdentitySpec :: Spec
rawFrameIdentitySpec =
  describe "raw RESP cluster execution preserves encoded frames" $ do
    it "preserves nested arrays, integers, nulls, binary data, and empty bulk strings" $ do
      forM_ rawFrames $ \frame -> do
        let script address index sendCount =
              return $
                if address == node1 && index == 0
                  then
                    [replyAfterSendCount sendCount 1 validClusterSlots]
                  else
                    [replyAfterSendCount sendCount 1 $
                      RespSimpleString "OK"]
        (connector, getRecords) <- createAuthMockConnectorWithSendCount script
        client <- createClusterClient (retryTestConfig 1 1) connector
        executeRawClusterCommand client (RawRouteByKey "raw-key") frame
          `shouldReturn` Right (RespSimpleString "OK")
        records <- getRecords
        map (\record -> (authRecordAddress record, authRecordIndex record)) records
          `shouldBe` [(node1, 0), (node1, 1)]
        mapM (readTVarIO . authRecordSendCount) records
          `shouldReturn` [1, 1]
        let commandRecord = findAuthRecord records node1 1
        recordSentBytes commandRecord
          `shouldReturn` encodeResp frame
        closeClusterClient client

    it "reuses the raw frame on MOVED and does not prefix it with ASKING" $ do
      let key = "raw-moved-key"
          expectedSlot = 7582
          frame = rawFrame
          script address index sendCount
            | address == node1 && index == 0 =
                return
                  [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
            | address == node1 =
                return
                  [replyAfterSendCount sendCount 1 $
                    movedResponse expectedSlot node2]
            | address == node2 && index == 0 =
                return
                  [replyAfterSendCount sendCount 1 $ RespSimpleString "OK"]
            | otherwise =
                return
                  [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 1) connector
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn` Right (RespSimpleString "OK")
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1), (node2, 0), (node2, 1)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [1, 1, 1, 1]
      let sourceRecord = findAuthRecord records node1 1
          targetRecord = findAuthRecord records node2 0
      recordSentBytes sourceRecord
        `shouldReturn` encodeResp frame
      recordSentBytes targetRecord
        `shouldReturn` encodeResp frame
      closeClusterClient client

    it "sends ASKING separately before the unchanged raw frame on ASK" $ do
      let key = "raw-ask-source"
          expectedSlot = 6594
          frame = rawFrame
          script address index sendCount
            | address == node1 && index == 0 =
                return
                  [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
            | address == node1 =
                return
                  [replyAfterSendCount sendCount 1 $ RespError $
                    "ASK " <> BS8.pack (show expectedSlot)
                      <> " 127.0.0.2:6380"]
            | otherwise =
                return
                  [ replyAfterSendCount sendCount 1 $ RespSimpleString "OK"
                  , replyAfterSendCount sendCount 1 $ RespSimpleString "OK"
                  ]
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 1) connector
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn` Right (RespSimpleString "OK")
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1), (node2, 0)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [1, 1, 1]
      let sourceRecord = findAuthRecord records node1 1
          targetRecord = findAuthRecord records node2 0
      recordSentBytes sourceRecord `shouldReturn` encodeResp frame
      recordSentBytes targetRecord
        `shouldReturn` commandBytes ["ASKING"] <> encodeResp frame
      closeClusterClient client

    it "keeps the identical raw frame through TRYAGAIN and keyless retries" $ do
      delays <- newIORef []
      let frame = rawFrame
          script address index sendCount =
            return $
              if address == node1 && index == 0
                then
                  [ replyAfterSendCount sendCount 1 twoMasterClusterSlots
                  , replyAfterSendCount sendCount 2 $
                      RespError "TRYAGAIN first"
                  , replyAfterSendCount sendCount 3 $
                      RespError "TRYAGAIN second"
                  , replyAfterSendCount sendCount 4 $
                      RespSimpleString "OK"
                  ]
                else []
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 3 1) connector
      executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen ->
          (seen ++ [delay], ()))
        client
        RawRouteKeyless
        frame
        `shouldReturn` Right (RespSimpleString "OK")
      readIORef delays `shouldReturn` [1, 2]
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0)]
      let record = findAuthRecord records node1 0
      readTVarIO (authRecordSendCount record) `shouldReturn` 4
      recordSentBytes record
        `shouldReturn`
          commandBytes ["CLUSTER", "SLOTS"]
            <> encodeResp frame <> encodeResp frame <> encodeResp frame
      closeClusterClient client

    it "refreshes and reuses a keyed frame through CLUSTERDOWN" $ do
      delays <- newIORef []
      let key = "raw-clusterdown-low"
          expectedSlot = 7039
          script address index sendCount =
            return $
              if address == node1 && index == 1
                then
                  [ replyAfterSendCount sendCount 1 $ RespError "CLUSTERDOWN unavailable"
                  , replyAfterSendCount sendCount 2 $ RespSimpleString "OK"
                  ]
                else if address == node1 && index == 0
                then
                  [ replyAfterSendCount sendCount 1 twoMasterClusterSlots
                  , replyAfterSendCount sendCount 2 twoMasterClusterSlots
                  ]
                else []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 5) connector
      executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen ->
          (seen ++ [delay], ()))
        client (RawRouteByKey key) rawFrame
        `shouldReturn` Right (RespSimpleString "OK")
      readIORef delays `shouldReturn` [5]
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1)]
      let discoveryRecord = findAuthRecord records node1 0
          commandRecord = findAuthRecord records node1 1
      readTVarIO (authRecordSendCount discoveryRecord) `shouldReturn` 2
      readTVarIO (authRecordSendCount commandRecord) `shouldReturn` 2
      recordSentBytes commandRecord
        `shouldReturn` encodeResp rawFrame <> encodeResp rawFrame
      recordSentBytes discoveryRecord
        `shouldReturn`
          commandBytes ["CLUSTER", "SLOTS"]
            <> commandBytes ["CLUSTER", "SLOTS"]
      closeClusterClient client

    it "refreshes and reuses a keyless frame through CLUSTERDOWN" $ do
      delays <- newIORef []
      let script address index sendCount =
            return
              $ if address == node1 && index == 0
                then
                  [ replyAfterSendCount sendCount 1 twoMasterClusterSlots
                  , replyAfterSendCount sendCount 2 $
                      RespError "CLUSTERDOWN unavailable"
                  , replyAfterSendCount sendCount 3 twoMasterClusterSlots
                  , replyAfterSendCount sendCount 4 $
                      RespSimpleString "OK"
                  ]
                else []
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 6) connector
      executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen ->
          (seen ++ [delay], ()))
        client RawRouteKeyless rawFrame
        `shouldReturn` Right (RespSimpleString "OK")
      readIORef delays `shouldReturn` [6]
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0)]
      let record = findAuthRecord records node1 0
      readTVarIO (authRecordSendCount record) `shouldReturn` 4
      recordSentBytes record
        `shouldReturn`
          commandBytes ["CLUSTER", "SLOTS"] <> encodeResp rawFrame
            <> commandBytes ["CLUSTER", "SLOTS"] <> encodeResp rawFrame
      closeClusterClient client

    it "does not resubmit a raw frame after a transport failure following its write, and reconnects for the next" $ do
      let key = "raw-reconnect-low"
          expectedSlot = 5979
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createPostWriteFailureConnector
      client <- createClusterClient (retryTestConfig 2 7) connector
      failed <- executeRawClusterCommand client (RawRouteByKey key) rawFrame
      case failed of
        Left (RedisTransportError cause) ->
          commandDelivery cause `shouldBe` Just OutcomeUnknown
        other -> expectationFailure $
          "Expected an unknown-outcome transport failure, got: " ++ show other
      length <$> getRecords `shouldReturn` 2
      executeRawClusterCommand client (RawRouteByKey key) rawFrame
        `shouldReturn` Right (RespSimpleString "OK")
      records <- getRecords
      case records of
        [discovery, firstAttempt, reconnectedAttempt] -> do
          map postWriteRecordAddress records
            `shouldBe` [node1, node1, node1]
          postWriteRecordIndex discovery `shouldBe` 0
          postWriteRecordIndex firstAttempt `shouldBe` 1
          postWriteRecordIndex reconnectedAttempt `shouldBe` 2
          readTVarIO (postWriteRecordSendCount discovery) `shouldReturn` 1
          readTVarIO (postWriteRecordSendCount firstAttempt) `shouldReturn` 1
          readTVarIO (postWriteRecordSendCount reconnectedAttempt) `shouldReturn` 1
          readIORef (postWriteRecordSent discovery)
            `shouldReturn` commandBytes ["CLUSTER", "SLOTS"]
          readIORef (postWriteRecordSent firstAttempt)
            `shouldReturn` encodeResp rawFrame
          readIORef (postWriteRecordSent reconnectedAttempt)
            `shouldReturn` encodeResp rawFrame
          firstFrame <- readIORef $ postWriteRecordSent firstAttempt
          secondFrame <- readIORef $ postWriteRecordSent reconnectedAttempt
          firstFrame `shouldBe` secondFrame
          timeout 1000000 (awaitIORefValue (postWriteRecordCloses firstAttempt) 1)
            `shouldReturn` Just ()
          readIORef (postWriteRecordCloses discovery) `shouldReturn` 0
          readIORef (postWriteRecordCloses reconnectedAttempt) `shouldReturn` 0
          closeClusterClient client
          mapM (readIORef . postWriteRecordCloses) records
            `shouldReturn` [1, 1, 1]
        _ ->
          expectationFailure $
            "Expected discovery, failed, and reconnected transports; got "
              ++ show (length records)

    it "retries after connection setup timeout before any raw write" $ do
      delays <- newIORef []
      connectorCalls <- newIORef (0 :: Int)
      requestedAddresses <- newIORef []
      let key = "raw-timeout-low"
          expectedSlot = 4198
      (baseConnector, getRecords) <-
        createAuthMockConnectorWithSendCount $ \address index sendCount ->
          return $
            if address == node1 && index == 0
              then
                [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
              else
                [replyAfterSendCount sendCount 1 $ RespSimpleString "OK"]
      let timeoutError =
            ConnectionSetupTimeout PlaintextConnectionSetup node1 1
          connector address = do
            atomicModifyIORef' requestedAddresses $ \addresses ->
              (addresses ++ [address], ())
            call <- atomicModifyIORef' connectorCalls $ \count ->
              (count + 1, count)
            if call == 1
              then throwIO timeoutError
              else baseConnector address
      calculateSlot key `shouldBe` expectedSlot
      client <- createClusterClient (retryTestConfig 2 8) connector
      executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen ->
          (seen ++ [delay], ()))
        client (RawRouteByKey key) rawFrame
        `shouldReturn` Right (RespSimpleString "OK")
      readIORef delays `shouldReturn` [8]
      readIORef connectorCalls `shouldReturn` 3
      readIORef requestedAddresses `shouldReturn` [node1, node1, node1]
      records <- getRecords
      length records `shouldBe` 2
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1)]
      mapM (readTVarIO . authRecordSendCount) records `shouldReturn` [1, 1]
      assertRawFrameCopies records rawFrame 1
      closeClusterClient client

rawDispatchReliabilitySpec :: Spec
rawDispatchReliabilitySpec =
  describe "raw RESP dispatch retry reliability" $ do
    it "keeps a keyed binary frame, slot route, and retry schedule stable through TRYAGAIN" $ do
      delays <- newIORef []
      let key = "{raw-retry}:key"
          expectedSlot = 14438
          frame =
            RespArray
              [ RespBulkString "SET"
              , RespBulkString key
              , RespBulkString "\NUL\255value"
              , RespBulkString "PX"
              , RespBulkString "10"
              ]
          script address index sendCount =
            return $
              case (address, index) of
                (address', 0)
                  | address' == node1 ->
                      [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
                  | address' == node2 ->
                      [ replyAfterSendCount sendCount 1 $ RespError "TRYAGAIN one"
                      , replyAfterSendCount sendCount 2 $ RespError "TRYAGAIN two"
                      , replyAfterSendCount sendCount 3 $ RespSimpleString "OK"
                      ]
                _ -> []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 3 3) connector
      executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen -> (seen ++ [delay], ()))
        client
        (RawRouteByKey key)
        frame
        `shouldReturn` Right (RespSimpleString "OK")
      readIORef delays `shouldReturn` [3, 6]
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node2, 0)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [1, 3]
      let commandRecord = findAuthRecord records node2 0
      recordSentBytes commandRecord
        `shouldReturn` encodeResp frame <> encodeResp frame <> encodeResp frame
      closeClusterClient client

    it "rejects an authenticated transport before dispatching or retrying a raw frame" $ do
      let credentials = Password "test-only-password"
          key = "authenticated-raw-key"
          expectedSlot = 5865
          frame = rawFrame
          script address index sendCount =
            return $
              case (address, index) of
                (address', 0)
                  | address' == node1 ->
                      [ replyAfterSendCount sendCount 1 $
                          RespSimpleString "OK"
                      , replyAfterSendCount sendCount 2 $
                          RespSimpleString "OK"
                      , replyAfterSendCount sendCount 3 $
                          RespSimpleString "OK"
                      , replyAfterSendCount sendCount 4 twoMasterClusterSlots
                      ]
                (address', 1)
                  | address' == node1 ->
                      [replyAfterSendCount sendCount 1 $
                        RespError "WRONGPASS invalid username-password pair"]
                _ -> []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient
        (retryTestConfig 3 1) { clusterAuthentication = Just credentials }
        connector
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn`
          Left
            (RedisTransportError $ toException $ AuthenticationFailed node1)
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [4, 1]
      let discoveryRecord = findAuthRecord records node1 0
          rejectedRecord = findAuthRecord records node1 1
      recordSentBytes discoveryRecord
        `shouldReturn`
          authSetupFor credentials <> commandBytes ["CLUSTER", "SLOTS"]
      recordSentBytes rejectedRecord
        `shouldReturn` authCommandFor credentials
      closeClusterClient client

    it "keeps ASKING paired with each raw attempt so no response slot is orphaned" $ do
      let key = "raw-ask-source"
          expectedSlot = 6594
          frame = rawFrame
          ask = RespError $
            "ASK " <> BS8.pack (show expectedSlot) <> " 127.0.0.2:6380"
          script address index sendCount =
            return $
              case (address, index) of
                (_, 0) | address == node1 ->
                  [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
                (_, 1) | address == node1 ->
                  [ replyAfterSendCount sendCount 1 ask
                  , replyAfterSendCount sendCount 2 ask
                  ]
                (_, 0) | address == node2 ->
                  [ replyAfterSendCount sendCount 1 $ RespSimpleString "OK"
                  , replyAfterSendCount sendCount 1 $ RespSimpleString "first"
                  , replyAfterSendCount sendCount 2 $ RespSimpleString "OK"
                  , replyAfterSendCount sendCount 2 $ RespSimpleString "second"
                  ]
                _ -> []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 1) connector
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn` Right (RespSimpleString "first")
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn` Right (RespSimpleString "second")
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1), (node2, 0)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [1, 2, 2]
      let sourceRecord = findAuthRecord records node1 1
          targetRecord = findAuthRecord records node2 0
      recordSentBytes sourceRecord
        `shouldReturn` encodeResp frame <> encodeResp frame
      recordSentBytes targetRecord
        `shouldReturn`
          commandBytes ["ASKING"] <> encodeResp frame
            <> commandBytes ["ASKING"] <> encodeResp frame
      closeClusterClient client

    it "propagates the terminal raw retry error after the exact attempt budget" $ do
      delays <- newIORef []
      let key = "{raw-retry}:terminal"
          expectedSlot = 14438
          frame = rawFrame
          script address index sendCount =
            return $
              case (address, index) of
                (address', 0)
                  | address' == node1 ->
                      [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
                  | address' == node2 ->
                      [ replyAfterSendCount sendCount 1 $
                          RespError "TRYAGAIN first"
                      , replyAfterSendCount sendCount 2 $
                          RespError "TRYAGAIN final"
                      ]
                _ -> []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 2 4) connector
      result <- executeRawClusterCommandUsingDelay
        (\delay -> atomicModifyIORef' delays $ \seen -> (seen ++ [delay], ()))
        client
        (RawRouteByKey key)
        frame
      result `shouldSatisfy` \case
        Left (RedisClusterError (RedisRetryExhausted _ (show -> message))) -> "TRYAGAIN final" `isInfixOf` message
        _ -> False
      readIORef delays `shouldReturn` [4]
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node2, 0)]
      mapM (readTVarIO . authRecordSendCount) records
        `shouldReturn` [1, 2]
      let commandRecord = findAuthRecord records node2 0
      recordSentBytes commandRecord
        `shouldReturn` encodeResp frame <> encodeResp frame
      closeClusterClient client

    it "cancels an in-flight raw dispatch without retrying and tears down its transport" $ do
      commandWritten <- newEmptyMVar
      releaseCommand <- newEmptyMVar
      finished <- newEmptyMVar
      let key = "raw-cancel-low"
          expectedSlot = 4920
          frame = rawFrame
          script address index sendCount =
            return $
              case (address, index) of
                (address', 0)
                  | address' == node1 ->
                      [replyAfterSendCount sendCount 1 twoMasterClusterSlots]
                (address', 1)
                  | address' == node1 ->
                      [ waitForSendCount sendCount 1
                          >> putMVar commandWritten ()
                          >> takeMVar releaseCommand
                      ]
                _ -> []
      calculateSlot key `shouldBe` expectedSlot
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 3 1) connector
      owner <- forkFinally
        (executeRawClusterCommand client (RawRouteByKey key) frame)
        (putMVar finished)
      takeMVar commandWritten
      recordsBeforeCancel <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record))
        recordsBeforeCancel
        `shouldBe` [(node1, 0), (node1, 1)]
      let commandRecord = findAuthRecord recordsBeforeCancel node1 1
      readTVarIO (authRecordSendCount commandRecord) `shouldReturn` 1
      recordSentBytes commandRecord `shouldReturn` encodeResp frame
      killThread owner
      outcome <- takeMVar finished
      outcome `shouldSatisfy` \case
        Left err ->
          case fromException err :: Maybe SomeAsyncException of
            Just _  -> True
            Nothing -> False
        Right _ -> False
      closeClusterClient client
      records <- getRecords
      map (\record -> (authRecordAddress record, authRecordIndex record)) records
        `shouldBe` [(node1, 0), (node1, 1)]
      mapM (readIORef . authRecordCloses) records `shouldReturn` [1, 1]
      mapM (readIORef . authRecordAborts) records `shouldReturn` [0, 0]
      executeRawClusterCommand client (RawRouteByKey key) frame
        `shouldReturn` Left (RedisLifecycleError RedisClientClosed)
      recordsAfterClosedDispatch <- getRecords
      length recordsAfterClosedDispatch `shouldBe` length records

assertRawFrameCopies :: [AuthConnectionRecord] -> RespData -> Int -> Expectation
assertRawFrameCopies records frame expected = do
  sent <- BS.concat <$> mapM recordSentBytes records
  countOccurrences (encodeResp frame) sent `shouldBe` expected

frameForwardingSpec :: Spec
frameForwardingSpec =
  describe "forwardClusterFrame" $ do
    it "returns a Redis error reply from the owning node byte-for-byte" $ do
      let wrongType =
            "WRONGTYPE Operation against a key holding the wrong kind of value"
          frame = forwardedCommand ["LPUSH", "raw-key", "value"]
          script address index sendCount =
            return $
              if address == node1 && index == 0
                then [replyAfterSendCount sendCount 1 validClusterSlots]
                else [replyAfterSendCount sendCount 1 $ RespError wrongType]
      (connector, getRecords) <- createAuthMockConnectorWithSendCount script
      client <- createClusterClient (retryTestConfig 1 1) connector
      reply <- forwardClusterFrame client frame
      encodeResp reply `shouldBe` "-" <> wrongType <> "\r\n"
      records <- getRecords
      recordSentBytes (findAuthRecord records node1 1)
        `shouldReturn` encodeResp frame
      closeClusterClient client

    it "returns keyless server error replies verbatim" $ do
      let frame = forwardedCommand ["PING", "payload"]
      reply <- forwardClusterFrameWith
        (\route original -> do
          route `shouldBe` RawRouteKeyless
          original `shouldBe` frame
          pure $ Left $ RedisServerError "NOPERM this user has no permissions")
        frame
      reply `shouldBe` RespError "NOPERM this user has no permissions"

    it "passes successful replies through unchanged" $ do
      let frame = forwardedCommand ["GET", "profile:key"]
      reply <- forwardClusterFrameWith
        (\route _ -> do
          route `shouldBe` RawRouteByKey "profile:key"
          pure $ Right $ RespBulkString "v1.2 host:6379")
        frame
      reply `shouldBe` RespBulkString "v1.2 host:6379"

    it "renders server cluster errors in Redis' own format" $ do
      let frame = forwardedCommand ["GET", "profile:key"]
          renderedFor errorValue =
            forwardClusterFrameWith (\_ _ -> pure $ Left errorValue) frame
      renderedFor (RedisClusterError $ RedisMoved 3999 "10.0.0.5" 6381)
        `shouldReturn` RespError "MOVED 3999 10.0.0.5:6381"
      renderedFor (RedisClusterError $ RedisAsk 3999 "10.0.0.5" 6381)
        `shouldReturn` RespError "ASK 3999 10.0.0.5:6381"
      renderedFor (RedisClusterError $ RedisTryAgain "TRYAGAIN Multiple keys")
        `shouldReturn` RespError "TRYAGAIN Multiple keys"
      renderedFor (RedisClusterError $ RedisClusterDown "CLUSTERDOWN The cluster is down")
        `shouldReturn` RespError "CLUSTERDOWN The cluster is down"
      renderedFor
        (RedisClusterError $ RedisRetryExhausted 3 $
          RedisClusterError $ RedisTryAgain "TRYAGAIN Multiple keys")
        `shouldReturn` RespError "TRYAGAIN Multiple keys"

    it "renders local failures as single-line ERR replies" $ do
      let frame = forwardedCommand ["GET", "profile:key"]
          renderedFor errorValue =
            forwardClusterFrameWith (\_ _ -> pure $ Left errorValue) frame
      renderedFor (RedisClusterError $ RedisTopologyFailure "No master nodes available")
        `shouldReturn` RespError "ERR No master nodes available"
      renderedFor (RedisClusterError $ RedisTopologyFailure "first\r\nsecond")
        `shouldReturn` RespError "ERR first  second"
      renderedFor (RedisLifecycleError RedisClientClosed)
        `shouldReturn` RespError "ERR Redis client is closed"
      renderedFor (RedisProtocolError $ RedisParseFailure "bad\r\nframe")
        `shouldReturn` RespError "ERR RedisParseFailure \"bad\\r\\nframe\""

    it "answers cross-slot, grammar, and non-bulk frames locally without dispatch" $ do
      let rejected =
            [ ( forwardedCommand ["MGET", "first", "second"]
              , "CROSSSLOT Keys in request don't hash to the same slot"
              )
            , ( forwardedCommand ["GET"]
              , "ERR GET has invalid arity: expected 2 argument(s), got 1"
              )
            , ( forwardedCommand ["DOESNOTEXIST", "key"]
              , "ERR unknown command"
              )
            , ( forwardedCommand ["MSET", "one", "value", "two"]
              , "ERR MSET has malformed arguments"
              )
            , ( RespArray [RespBulkString "GET", RespInteger 1]
              , "ERR Expected array command with bulk string arguments"
              )
            , ( RespArray []
              , "ERR Expected array command with bulk string arguments"
              )
            , ( RespSimpleString "GET"
              , "ERR Expected array command with bulk string arguments"
              )
            ]
      forM_ rejected $ \(frame, expected) -> do
        dispatches <- newIORef (0 :: Int)
        reply <- forwardClusterFrameWith
          (\_ _ -> do
            modifyIORef' dispatches (+ 1)
            pure $ Right $ RespSimpleString "unexpected")
          frame
        reply `shouldBe` RespError expected
        readIORef dispatches `shouldReturn` 0

    it "routes keyed, multi-key, and keyless frames with the generated grammar" $ do
      let expectRoute frame expected = do
            observed <- newIORef []
            _ <- forwardClusterFrameWith
              (\route original -> do
                modifyIORef' observed (<> [(route, original)])
                pure $ Right $ RespSimpleString "OK")
              frame
            readIORef observed `shouldReturn` [(expected, frame)]
      expectRoute
        (forwardedCommand ["sEt", "\NUL{binary}\255", "value", "NX"])
        (RawRouteByKey "\NUL{binary}\255")
      expectRoute
        (forwardedCommand ["EVAL", "return 1", "2", "{slot}:one", "{slot}:two"])
        (RawRouteByKey "{slot}:one")
      expectRoute
        (forwardedCommand ["MGET", "{slot}:one", "{slot}:two"])
        (RawRouteByKey "{slot}:one")
      expectRoute (forwardedCommand ["PING"]) RawRouteKeyless

forwardedCommand :: [ByteString] -> RespData
forwardedCommand = RespArray . map RespBulkString

rawFrame :: RespData
rawFrame =
  RespArray
    [ RespBulkString "EVAL"
    , RespArray
        [ RespBulkString ""
        , RespInteger (-17)
        , RespNullBulkString
        , RespBulkString "\NUL\255"
        ]
    ]

rawFrames :: [RespData]
rawFrames =
  [ rawFrame
  , RespInteger 42
  , RespNullBulkString
  , RespBulkString ""
  , RespBulkString "\NUL\255"
  ]

-- ---------------------------------------------------------------------------
-- Fake-node helpers
-- ---------------------------------------------------------------------------

-- | Run an action against a client whose nodes are all served by a scripted
-- fake, then close the client.
withFakeCluster
  :: ClusterConfig
  -> IO ClusterTopology
  -> [Rule]
  -> (FakeCluster [Rule] -> ClusterClient FakeConnection -> IO a)
  -> IO a
withFakeCluster config makeTopology rules action = do
  fake <- scriptedCluster rules
  topology <- makeTopology
  client <- fakeClusterClient config topology fake
  action fake client `finally` closeClusterClient client

noDelay :: Int -> IO ()
noDelay _ = return ()

-- | A retry delay action that records each delay instead of sleeping.
delayRecorder :: IO (IORef [Int], Int -> IO ())
delayRecorder = do
  delays <- newIORef []
  return
    ( delays
    , \delay -> atomicModifyIORef' delays $ \seen -> (seen ++ [delay], ())
    )

isAsyncFailure :: Maybe (Either SomeException a) -> Bool
isAsyncFailure (Just (Left err)) =
  case fromException err :: Maybe SomeAsyncException of
    Just _  -> True
    Nothing -> False
isAsyncFailure _ = False

-- | A CLUSTER SLOTS reply that leaves most slots uncovered.
incompleteClusterSlots :: RespData
incompleteClusterSlots =
  RespArray
    [ RespArray
        [ RespInteger 0
        , RespInteger 100
        , RespArray
            [ RespBulkString "127.0.0.1"
            , RespInteger 6379
            , RespBulkString "partial-node"
            ]
        ]
    ]

-- ---------------------------------------------------------------------------
-- Master fan-out and topology snapshots
-- ---------------------------------------------------------------------------

-- | Masters at node3 and node1 (node IDs in the opposite order to their
-- addresses) and a replica at node2.
fanOutTopology :: IO ClusterTopology
fanOutTopology = do
  let firstId = "a-master-at-node3"
      secondId = "b-master-at-node1"
      replicaId = "c-replica-at-node2"
  topologyFromRanges
    [(firstId, node3), (secondId, node1), (replicaId, node2)]
    [ SlotRange 0 8191 firstId [replicaId]
    , SlotRange 8192 16383 secondId []
    ]

masterFanOutSpec :: Spec
masterFanOutSpec = describe "forEachMaster" $ do
  it "sends the command once to every master and returns replies in address order" $
    withFakeCluster testClusterConfig fanOutTopology
      [ onNode node1 ["DBSIZE"] [respond $ RespInteger 1]
      , onNode node3 ["DBSIZE"] [respond $ RespInteger 3]
      ] $ \fake client -> do
        results <- forEachMaster client ["DBSIZE"]
        map (fmap (either (const Nothing) Just)) results `shouldBe`
          [ (node1, Just $ RespInteger 1)
          , (node3, Just $ RespInteger 3)
          ]
        calls <- fakeCalls fake
        length calls `shouldBe` 2
        callsTo node1 calls `shouldBe` [["DBSIZE"]]
        callsTo node3 calls `shouldBe` [["DBSIZE"]]
        callsTo node2 calls `shouldBe` []
        map callChannel calls `shouldBe` [FrameChannel, FrameChannel]

  it "collects each node's failure without failing fast, retrying or redirecting" $
    withFakeCluster testClusterConfig fanOutTopology
      [ onNode node1 ["FLUSHALL"]
          [respond $ RespError "MOVED 3999 127.0.0.2:6380"]
      , onNode node3 ["FLUSHALL"] [transportFailure "node3 is down"]
      ] $ \fake client -> do
        results <- forEachMaster client ["FLUSHALL"]
        map fst results `shouldBe` [node1, node3]
        case map snd results of
          [ Left (RedisClusterError (RedisMoved 3999 "127.0.0.2" 6380))
            , Left (RedisTransportError _)
            ] -> return ()
          other -> expectationFailure $
            "unexpected per-node results: " ++ show other
        calls <- fakeCalls fake
        callArguments calls `shouldBe` [["FLUSHALL"], ["FLUSHALL"]]

  it "uses the current topology without refreshing a stale one" $
    withFakeCluster testClusterConfig { clusterTopologyRefreshInterval = 0 }
      fanOutTopology
      [ onAnyNode ["PING"] [respond $ RespSimpleString "PONG"]
      ] $ \fake client -> do
        results <- forEachMaster client ["PING"]
        map fst results `shouldBe` [node1, node3]
        calls <- fakeCalls fake
        callArguments calls `shouldBe` [["PING"], ["PING"]]

  it "returns no results when the topology has no masters" $ do
    let noMasters = topologyFromRanges [] []
    withFakeCluster testClusterConfig noMasters [] $ \fake client -> do
      forEachMaster client ["PING"] `shouldReturn` []
      fakeCalls fake `shouldReturn` []

  it "sends to every master concurrently" $ do
    arrived <- newTVarIO (0 :: Int)
    let barrier _ = do
          atomically $ modifyTVar' arrived (+ 1)
          atomically $ readTVar arrived >>= check . (>= 2)
    fake <- withCallHook barrier <$>
      scriptedCluster [onAnyNode ["PING"] [respond $ RespSimpleString "PONG"]]
    topology <- fanOutTopology
    client <- fakeClusterClient testClusterConfig topology fake
    results <- timeout 2000000 (forEachMaster client ["PING"])
      `finally` closeClusterClient client
    fmap (map fst) results `shouldBe` Just [node1, node3]

  it "cancels outstanding node requests when the caller is interrupted" $ do
    cancelled <- newEmptyMVar
    let block _ =
          threadDelay maxBound `Exception.onException` putMVar cancelled ()
    fake <- withCallHook block <$>
      scriptedCluster [onAnyNode ["PING"] [respond $ RespSimpleString "PONG"]]
    topology <- fanOutTopology
    client <- fakeClusterClient testClusterConfig topology fake
    interrupted <- timeout 50000 (forEachMaster client ["PING"])
      `finally` closeClusterClient client
    fmap (map fst) interrupted `shouldBe` Nothing
    replicateM_ 2 $
      timeout 2000000 (takeMVar cancelled) `shouldReturn` Just ()

  describe "clusterTopologySnapshot" $ do
    it "returns the topology the client was given" $
      withFakeCluster testClusterConfig fanOutTopology [] $ \_ client -> do
        snapshot <- clusterTopologySnapshot client
        Map.keys (topologyNodes snapshot) `shouldBe`
          ["a-master-at-node3", "b-master-at-node1", "c-replica-at-node2"]

    it "reflects a completed topology refresh" $
      withFakeCluster testClusterConfig (mkTopology node2)
        [ onAnyNode ["CLUSTER", "SLOTS"] [respond validClusterSlots]
        ] $ \_ client -> do
          initial <- clusterTopologySnapshot client
          map nodeAddress (Map.elems $ topologyNodes initial)
            `shouldBe` [node2]
          refreshTopology client >>= either throwIO return
          refreshed <- clusterTopologySnapshot client
          map nodeAddress (Map.elems $ topologyNodes refreshed)
            `shouldBe` [node1]
