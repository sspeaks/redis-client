{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs     #-}

-- | Pool of 'Multiplexer's for cluster-mode usage.
--
-- Manages one or more node connections per node, matching the
-- StackExchange.Redis architecture. Each node connection replaces its own
-- dead multiplexer (see "Database.Redis.Internal.NodeConnection") until the
-- pool is closed.
--
-- @
-- pool <- createMultiplexPool connector 1
-- resp <- submitToNode pool nodeAddr cmdBytes
-- closeMultiplexPool pool
-- @
--
-- @since 0.1.0.0
module Database.Redis.Internal.MultiplexPool
  ( MultiplexPool
  , MultiplexPoolException (..)
  , createMultiplexPool
  , createMultiplexPoolWithHandoffHook
  , submitToNode
  , submitToNodeWithAsking
  , submitToNodeAsync
  , ResponseChannel
  , awaitResponse
  , getMultiplexPoolMuxStats
  , closeMultiplexPool
  ) where

import           Control.Concurrent.MVar                (MVar, modifyMVar,
                                                         newMVar)
import           Control.Exception                      (Exception (..),
                                                         SomeAsyncException,
                                                         SomeException, catch,
                                                         fromException, mask_,
                                                         throwIO, try)
import qualified Data.ByteString.Builder                as Builder
import           Data.IORef                             (IORef,
                                                         atomicModifyIORef',
                                                         atomicWriteIORef,
                                                         newIORef, readIORef)
import           Data.Map.Strict                        (Map)
import qualified Data.Map.Strict                        as Map
import           Data.Typeable                          (Typeable)
import           Data.Vector                            (Vector)
import qualified Data.Vector                            as V
import           Database.Redis.Client                  (Client,
                                                         ConnectionStatus (..))
import           Database.Redis.Cluster                 (NodeAddress (..))
import           Database.Redis.Connector               (Connector)
import           Database.Redis.Internal.Multiplexer    (Delivery (..),
                                                         Multiplexer,
                                                         MultiplexerStats,
                                                         ResponseChannel,
                                                         awaitResponse,
                                                         createMultiplexerFromConnectorWithHandoffHook,
                                                         destroyMultiplexer,
                                                         withDelivery)
import           Database.Redis.Internal.NodeConnection (AfterExhaustion (..),
                                                         NodeConnection,
                                                         ReconnectPolicy (..),
                                                         newNodeConnection)
import qualified Database.Redis.Internal.NodeConnection as NodeConnection
import           Database.Redis.RedisError              (RedisClientError (..),
                                                         RedisFailure (..),
                                                         RedisLifecycleFailure (..),
                                                         SomeRedisFailure,
                                                         redisFailureFromException,
                                                         redisFailureToException)
import           Database.Redis.Resp                    (RespData)

-- | Exception thrown when a terminally closed multiplexer pool is used.
data MultiplexPoolException = MultiplexPoolClosed
  deriving (Eq, Show, Typeable)

instance Exception MultiplexPoolException where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure MultiplexPoolException where
  redisFailure MultiplexPoolClosed = RedisLifecycleError RedisClientClosed

-- | Per-node multiplexer group with its own round-robin counter.
-- Keeping the counter per-node eliminates cross-node CAS contention
-- on the shared counter that existed before.
data NodeMuxes = NodeMuxes
  { nmConnections :: !(Vector NodeConnection)
  , nmCounter     :: !(IORef Int)
  }

-- | A pool of node connections, N per node address (round-robin selected).
-- Uses IORef for fast lock-free reads on the hot path, with an MVar guarding
-- only the creation of a node's entry and closing the pool.
data MultiplexPool client = MultiplexPool
  { poolNodesRef    :: !(IORef (Map NodeAddress NodeMuxes))  -- fast reads
  , poolNodesLock   :: !(MVar ())                            -- guards creation and close
  , poolClosed      :: !(IORef Bool)                         -- terminal state
  , poolConnector   :: !(Connector client)
  , poolHandoffHook :: !(client 'Connected -> IO ())
  , poolMuxCount    :: !Int                                  -- multiplexers per node
  }

-- | Create a new empty multiplexer pool.
-- Multiplexers are created lazily when a node is first accessed.
-- @muxCount@ controls how many multiplexers are created per node.
createMultiplexPool
  :: (Client client)
  => Connector client
  -> Int
  -> IO (MultiplexPool client)
createMultiplexPool connector muxCnt =
  createMultiplexPoolWithHandoffHook connector (const $ return ()) muxCnt

-- | Create a pool with an action run after each connector returns and before
-- multiplexer ownership is installed. The hook is intended for deterministic
-- lifecycle testing and must not retain the connected client.
createMultiplexPoolWithHandoffHook
  :: (Client client)
  => Connector client
  -> (client 'Connected -> IO ())
  -> Int
  -> IO (MultiplexPool client)
createMultiplexPoolWithHandoffHook connector handoffHook muxCnt = do
  nodesRef <- newIORef Map.empty
  nodesLock <- newMVar ()
  closed <- newIORef False
  return $
    MultiplexPool nodesRef nodesLock closed connector handoffHook
      (max 1 muxCnt)

-- | Submit a pre-encoded RESP command (as a Builder) to a node.
-- Creates the node's connections on demand if the node hasn't been seen
-- before. A dead multiplexer is replaced before submitting, and a command
-- that was never sent is resubmitted once; one whose outcome is unknown is
-- not (ADR-0012).
submitToNode
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> Builder.Builder
  -> IO RespData
submitToNode pool addr cmdBuilder = do
  conn <- getNodeConnection pool addr
  responses <- NodeConnection.submit conn [cmdBuilder]
  case responses of
    [resp] -> return resp
    _      -> fail "submitToNode: expected one response"
{-# INLINE submitToNode #-}

-- | Submit an ASKING command followed by a real command atomically to a node.
-- Both commands are enqueued in a single atomic operation so no other command
-- can be interleaved between them on the same connection. The ASKING response
-- is discarded; only the real command's response is returned. The pair is
-- resubmitted only when the real command was never sent; resending ASKING is
-- harmless.
submitToNodeWithAsking
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> Builder.Builder  -- ^ ASKING command builder
  -> Builder.Builder  -- ^ The actual command builder
  -> IO RespData
submitToNodeWithAsking pool addr askingBuilder cmdBuilder = do
  conn <- getNodeConnection pool addr
  responses <- NodeConnection.submit conn [askingBuilder, cmdBuilder]
  case responses of
    [_, resp] -> return resp
    _         -> fail "submitToNodeWithAsking: expected two responses"
{-# INLINE submitToNodeWithAsking #-}

-- | Async version of submitToNode: enqueue the command and return its
-- 'ResponseChannel'. Caller must later call 'awaitResponse' on it.
submitToNodeAsync
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> Builder.Builder
  -> IO ResponseChannel
submitToNodeAsync pool addr cmdBuilder = do
  conn <- getNodeConnection pool addr
  NodeConnection.submitAsync conn cmdBuilder
{-# INLINE submitToNodeAsync #-}

getMultiplexPoolMuxStats :: MultiplexPool client -> IO [MultiplexerStats]
getMultiplexPoolMuxStats pool = do
  nodes <- readIORef (poolNodesRef pool)
  mapM NodeConnection.stats $
    concatMap (V.toList . nmConnections) (Map.elems nodes)

-- | Get or create the connections for a node, round-robin among N.
-- Uses readIORef for the common path (lock-free, no MVar overhead).
-- Per-node counter eliminates cross-node CAS contention.
-- When only 1 connection per node, skips the counter entirely.
getNodeConnection
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> IO NodeConnection
getNodeConnection pool addr = do
  ensurePoolOpen pool
  m <- readIORef (poolNodesRef pool)
  case Map.lookup addr m of
    Just nm -> pickConnection nm
    Nothing -> modifyMVar (poolNodesLock pool) $ \() -> do
      ensurePoolOpen pool
      -- Double-check after acquiring lock
      m' <- readIORef (poolNodesRef pool)
      case Map.lookup addr m' of
        Just nm -> do
          conn <- pickConnection nm
          return ((), conn)
        Nothing -> do
          nm <- createNodeConnections pool addr
          atomicWriteIORef (poolNodesRef pool) (Map.insert addr nm m')
          return ((), V.head (nmConnections nm))
{-# INLINE getNodeConnection #-}

-- | Pick a node connection using round-robin.
-- Fast path: a single connection skips the atomic counter entirely.
pickConnection :: NodeMuxes -> IO NodeConnection
pickConnection nm
  | V.length (nmConnections nm) == 1 =
      return $! V.unsafeHead (nmConnections nm)
  | otherwise = do
      idx <- atomicModifyIORef' (nmCounter nm) (\n -> (n + 1, n))
      return $! nmConnections nm
        `V.unsafeIndex` (idx `mod` V.length (nmConnections nm))
{-# INLINE pickConnection #-}

-- | The cluster pool's node connections make one attempt with no delay and
-- try again on the next command: the keyed retry policy already backs off
-- and refreshes the topology (ADR-0012).
poolReconnectPolicy :: ReconnectPolicy
poolReconnectPolicy = ReconnectPolicy
  { reconnectPolicyBaseDelay = 0
  , reconnectPolicyMaxDelay = 0
  , reconnectPolicyMaxAttempts = 1
  , afterExhaustion = TryAgainOnNextSubmit
  }

-- | Open one multiplexer for a node. A failure to connect means no command
-- was sent, so an unclassified one (a refused connection, say) carries
-- 'NotSent' and the keyed retry policy retries it, as it did before
-- ADR-0012. Classified setup failures, such as a deadline or a rejected
-- credential, keep their own type and their own retry rule.
openMultiplexer
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> IO Multiplexer
openMultiplexer pool addr =
  createMultiplexerFromConnectorWithHandoffHook
    (poolConnector pool) addr (poolHandoffHook pool)
    `catch` \failure -> throwIO $
      case fromException failure of
        Just (_ :: SomeRedisFailure) -> failure
        Nothing                      -> withDelivery NotSent failure

-- | Create N node connections for a node, bundled with a per-node counter.
createNodeConnections
  :: (Client client)
  => MultiplexPool client
  -> NodeAddress
  -> IO NodeMuxes
createNodeConnections pool addr = do
  conns <- mask_ $ createAll [] (poolMuxCount pool)
  counter <- newIORef 1 `catch` \(e :: SomeException) -> do
    closeConnections conns
    throwIO e
  return $ NodeMuxes (V.fromList $ reverse conns) counter
  where
    open = openMultiplexer pool addr
    createAll acc 0 = return acc
    createAll acc remaining = do
      result <- try $ do
        mux <- open
        newNodeConnection (Just poolReconnectPolicy) (const $ return ()) open mux
          `catch` \(e :: SomeException) -> do
            destroyQuietly mux
            throwIO e
      case result of
        Right conn -> createAll (conn : acc) (remaining - 1)
        Left (e :: SomeException) -> do
          closeConnections acc
          throwIO e

-- | Tear down all node connections and their owned transports across all
-- nodes. Closure is terminal and idempotent; later submissions throw
-- 'MultiplexPoolClosed' rather than reconnecting.
closeMultiplexPool
  :: MultiplexPool client
  -> IO ()
closeMultiplexPool pool = do
  conns <- modifyMVar (poolNodesLock pool) $ \() -> do
    alreadyClosed <- readIORef (poolClosed pool)
    m <- readIORef (poolNodesRef pool)
    if alreadyClosed
      then return ((), [])
      else do
        atomicWriteIORef (poolClosed pool) True
        atomicWriteIORef (poolNodesRef pool) Map.empty
        return ((), concatMap (V.toList . nmConnections) $ Map.elems m)
  closeConnections conns

ensurePoolOpen :: MultiplexPool client -> IO ()
ensurePoolOpen pool = do
  closed <- readIORef (poolClosed pool)
  if closed then throwIO MultiplexPoolClosed else return ()

closeConnections :: [NodeConnection] -> IO ()
closeConnections =
  mapM_ (\conn -> NodeConnection.close conn `catch` ignoreSync)

destroyQuietly :: Multiplexer -> IO ()
destroyQuietly mux = destroyMultiplexer mux `catch` ignoreSync

ignoreSync :: SomeException -> IO ()
ignoreSync failure =
  case fromException failure of
    Just async -> throwIO (async :: SomeAsyncException)
    Nothing    -> return ()
