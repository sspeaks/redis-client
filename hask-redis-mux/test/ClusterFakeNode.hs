{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE GADTs               #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | A scripted fake cluster behind the node-transport port.
--
-- Each node is a pure script from a command to a reply. The fake answers
-- synchronously, records every command it receives, and never opens a
-- connection, so tests of the cluster attempt loop (redirects, retries,
-- topology refresh) need no timing or sequencing.
module ClusterFakeNode
  ( -- * Fake cluster
    FakeCluster
  , FakeConnection
  , FakeReply
  , NodeScript
  , newFakeCluster
  , withCallHook
  , fakeNodeTransport
  , fakeClusterClient
    -- * Recorded calls
  , FakeCall (..)
  , FakeChannel (..)
  , fakeCalls
  , callsTo
  , callArguments
    -- * Rule scripts
  , Rule
  , onNode
  , onAnyNode
  , onNodeAnyCommand
  , onEveryCommand
  , scriptedCluster
    -- * Replies
  , respond
  , transportFailure
  , unknownOutcomeFailure
  , thrownFailure
  , notSentFailure
  ) where

import           Control.Exception                                    (Exception,
                                                                       throwIO,
                                                                       toException)
import           Control.Monad.IO.Class                               (liftIO)
import qualified Control.Monad.State                                  as State
import           Data.ByteString                                      (ByteString)
import qualified Data.ByteString                                      as BS
import qualified Data.ByteString.Builder                              as Builder
import qualified Data.ByteString.Lazy                                 as LBS
import           Data.IORef                                           (IORef,
                                                                       atomicModifyIORef',
                                                                       newIORef,
                                                                       readIORef)
import           Database.Redis.Client                                (Client (..),
                                                                       ConnectionStatus (..))
import           Database.Redis.Cluster                               (ClusterTopology,
                                                                       NodeAddress)
import           Database.Redis.Cluster.Internal.ClientImplementation (Asking (..),
                                                                       ClusterClient,
                                                                       ClusterConfig,
                                                                       NodeTransport (..),
                                                                       newClusterClientWithTransport)
import           Database.Redis.Command.Internal                      (ClientState (..),
                                                                       RedisCommandClient (..))
import           Database.Redis.Internal.Multiplexer                  (Delivery (..),
                                                                       withDelivery)
import           Database.Redis.RedisError                            (RedisClientError (..),
                                                                       tryRedisClient)
import           Database.Redis.Resp                                  (Encodable (..),
                                                                       RespData (..),
                                                                       parseStrict)

-- | What a node answers: a RESP reply, or a transport failure.
type FakeReply = Either RedisClientError RespData

-- | A pure node script: the node, the command it received and the script
-- state, to the reply and the next state.
type NodeScript s = NodeAddress -> [ByteString] -> s -> (FakeReply, s)

-- | How a command reached the fake node.
data FakeChannel
  = FrameChannel   -- ^ 'sendFrame': the multiplexed frame path.
  | SessionChannel -- ^ 'withNodeSession': a sequential pooled session.
  deriving (Eq, Show)

-- | One command received by a fake node.
data FakeCall = FakeCall
  { callNode    :: !NodeAddress
  , callChannel :: !FakeChannel
  , callArgs    :: ![ByteString]
  }
  deriving (Eq, Show)

data FakeCluster s = FakeCluster
  { fakeScript :: NodeScript s
  , fakeState  :: IORef s
  , fakeLog    :: IORef [FakeCall]
  , fakeHook   :: FakeCall -> IO ()
  }

newFakeCluster :: NodeScript s -> s -> IO (FakeCluster s)
newFakeCluster script initial = do
  state <- newIORef initial
  calls <- newIORef []
  return $ FakeCluster script state calls (const $ return ())

-- | Run an action as each call arrives, after it is recorded and before the
-- node answers. Tests use it to block a node to observe cancellation.
withCallHook :: (FakeCall -> IO ()) -> FakeCluster s -> FakeCluster s
withCallHook hook fake = fake { fakeHook = hook }

-- | Every call received so far, oldest first.
fakeCalls :: FakeCluster s -> IO [FakeCall]
fakeCalls = fmap reverse . readIORef . fakeLog

-- | The arguments of every call a node received, oldest first.
callsTo :: NodeAddress -> [FakeCall] -> [[ByteString]]
callsTo address calls =
  [callArgs call | call <- calls, callNode call == address]

-- | The arguments of every call, oldest first.
callArguments :: [FakeCall] -> [[ByteString]]
callArguments = map callArgs

exchange :: FakeCluster s -> FakeChannel -> NodeAddress -> [ByteString] -> IO FakeReply
exchange fake channel address arguments = do
  let call = FakeCall address channel arguments
  atomicModifyIORef' (fakeLog fake) $ \calls -> (call : calls, ())
  fakeHook fake call
  atomicModifyIORef' (fakeState fake) $ \state ->
    let (answer, next) = fakeScript fake address arguments state
    in (next, answer)

-- | The fake adapter of the node-transport port.
fakeNodeTransport :: FakeCluster s -> NodeTransport FakeConnection
fakeNodeTransport fake =
  NodeTransport
    { sendFrame = \address asking frame ->
        tryRedisClient $
          case frameArguments (builderBytes frame) of
            Left message -> throwIO $ malformedFrame message
            Right arguments ->
              case asking of
                WithoutAsking ->
                  exchange fake FrameChannel address arguments >>= answerOrThrow
                WithAsking -> do
                  _ <- exchange fake FrameChannel address ["ASKING"]
                    >>= answerOrThrow
                  exchange fake FrameChannel address arguments >>= answerOrThrow
    , withNodeSession = \address action -> do
        pending <- newIORef BS.empty
        let connection =
              FakeConnection (exchange fake SessionChannel address) pending
        tryRedisClient $
          State.evalStateT
            (unRedisCommandClient action)
            (ClientState connection BS.empty)
    }

-- | Raise a scripted failure the way a real transport does: a transport
-- failure throws its raw cause, so the production classifier sees what a
-- socket or multiplexer would have thrown.
answerOrThrow :: FakeReply -> IO RespData
answerOrThrow (Right value)                      = return value
answerOrThrow (Left (RedisTransportError cause)) = throwIO cause
answerOrThrow (Left failure)                     = throwIO failure

-- | A cluster client whose every node is served by the fake.
fakeClusterClient
  :: ClusterConfig
  -> ClusterTopology
  -> FakeCluster s
  -> IO (ClusterClient FakeConnection)
fakeClusterClient config topology fake =
  newClusterClientWithTransport config topology (fakeNodeTransport fake)

-- | The connection a fake session runs on. Each sent frame is answered at
-- once; 'receive' returns the pending replies.
data FakeConnection (status :: ConnectionStatus) where
  FakeConnection
    :: ([ByteString] -> IO FakeReply)
    -> IORef ByteString
    -> FakeConnection 'Connected

instance Client FakeConnection where
  connect _ = liftIO $ throwIO $ userError "fake node: connect is not supported"
  close _ = return ()
  send (FakeConnection answer pending) bytes = liftIO $
    case frameArguments (LBS.toStrict bytes) of
      Left message -> throwIO $ malformedFrame message
      Right arguments -> do
        value <- answer arguments >>= answerOrThrow
        atomicModifyIORef' pending $ \queued ->
          (queued <> builderBytes (encode value), ())
  receive (FakeConnection _ pending) = liftIO $ do
    queued <- atomicModifyIORef' pending $ \current -> (BS.empty, current)
    if BS.null queued
      then throwIO $ userError "fake node: receive with no pending reply"
      else return queued

builderBytes :: Builder.Builder -> ByteString
builderBytes = LBS.toStrict . Builder.toLazyByteString

frameArguments :: ByteString -> Either String [ByteString]
frameArguments bytes = do
  frame <- parseStrict bytes
  case frame of
    RespArray items -> traverse bulk items
    other           -> Left $ "expected an array frame, got " ++ show other
  where
    bulk (RespBulkString argument) = Right argument
    bulk other = Left $ "expected a bulk string argument, got " ++ show other

malformedFrame :: String -> RedisClientError
malformedFrame message =
  RedisTransportError $ toException $ userError $ "fake node: " ++ message

-- | A scripted reply rule: a node (or any node) and a command (or any
-- command), with the replies to give it in order. The last reply repeats.
data Rule = Rule
  { ruleNode    :: Maybe NodeAddress
  , ruleCommand :: Maybe [ByteString]
  , ruleReplies :: [FakeReply]
  }

-- | Replies from one node to one exact command.
onNode :: NodeAddress -> [ByteString] -> [FakeReply] -> Rule
onNode address command = Rule (Just address) (Just command)

-- | Replies from every node to one exact command.
onAnyNode :: [ByteString] -> [FakeReply] -> Rule
onAnyNode command = Rule Nothing (Just command)

-- | Replies from one node to every command, @ASKING@ included.
onNodeAnyCommand :: NodeAddress -> [FakeReply] -> Rule
onNodeAnyCommand address = Rule (Just address) Nothing

-- | Replies from every node to every command, @ASKING@ included.
onEveryCommand :: [FakeReply] -> Rule
onEveryCommand = Rule Nothing Nothing

-- | A fake cluster answering from rules. The first rule matching the node
-- and the exact command answers. @ASKING@ is answered @+OK@ unless a rule
-- says otherwise; any other unscripted command gets an @ERR@ reply.
scriptedCluster :: [Rule] -> IO (FakeCluster [Rule])
scriptedCluster = newFakeCluster answer
  where
    answer address arguments rules =
      case break (matches address arguments) rules of
        (before, rule : after) ->
          case ruleReplies rule of
            [] -> (unscripted arguments, rules)
            [final] -> (final, rules)
            next : remaining ->
              (next, before ++ rule { ruleReplies = remaining } : after)
        (_, []) -> (unscripted arguments, rules)

    matches address arguments rule =
      maybe True (== address) (ruleNode rule)
        && maybe True (== arguments) (ruleCommand rule)

    unscripted ["ASKING"] = respond $ RespSimpleString "OK"
    unscripted arguments =
      respond $ RespError $
        "ERR fake node: unscripted " <> BS.intercalate " " arguments

respond :: RespData -> FakeReply
respond = Right

-- | An unreachable node: the transport failed before the command was sent,
-- as a refused connection does, so the keyed retry policy may retry it.
transportFailure :: String -> FakeReply
transportFailure = notSentFailure . userError

-- | The transport failed after the command may have reached Redis. The
-- client never resubmits it (ADR-0012).
unknownOutcomeFailure :: String -> FakeReply
unknownOutcomeFailure message =
  Left $ RedisTransportError $
    withDelivery OutcomeUnknown $ toException $ userError message

-- | A node whose transport throws this exception, as a socket or
-- multiplexer would.
thrownFailure :: (Exception failure) => failure -> FakeReply
thrownFailure = Left . RedisTransportError . toException

-- | Like 'thrownFailure', for a command the multiplexer never sent.
notSentFailure :: (Exception failure) => failure -> FakeReply
notSentFailure =
  Left . RedisTransportError . withDelivery NotSent . toException
