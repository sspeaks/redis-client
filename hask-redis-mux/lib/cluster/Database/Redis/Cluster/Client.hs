{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE PatternSynonyms     #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Cluster-aware Redis command client with automatic slot routing and
-- redirection handling.
--
-- 'ClusterClient' is abstract. Read its current topology with
-- 'clusterTopologySnapshot', run one command on every master with
-- 'forEachMaster', and open a dedicated connection to one node with
-- 'connectClusterNode'. Protocol adapters that forward client RESP frames use
-- 'forwardClusterFrame'.
module Database.Redis.Cluster.Client
  ( ClusterClient
  , ClusterCommandClient
  , RedisClientError (..)
  , RedisClusterFailure (..)
  , RedisLifecycleFailure (..)
  , RedisProtocolFailure (..)
  , ClusterError
  , pattern MovedError
  , pattern AskError
  , pattern ClusterDownError
  , pattern TryAgainError
  , pattern CrossSlotError
  , pattern RedisCommandError
  , pattern MaxRetriesExceeded
  , pattern TopologyError
  , pattern ConnectionError
  , pattern ConnectionTimeoutError
  , pattern ClusterAuthenticationError
  , pattern ClusterClientClosed
  , ClusterConfig (..)
  , ClusterAuthentication (..)
  , ClusterAuthenticationException (..)
  , ClusterRuntimeAuthenticationUnsupported (..)
  , createClusterClient
  , createClusterClientWithAuthentication
  , createClusterClientWithBoundedConnector
  , createClusterClientWithFactories
  , closeClusterClient
  , withClusterClient
  , withClusterClientAuthentication
  , refreshTopology
  , clusterTopologySnapshot
  , runClusterCommandClient
  , executeKeyedClusterCommand
  , executeKeyedClusterCommandUsingDelay
  , executeKeylessClusterCommand
  , executeKeylessClusterCommandUsingDelay
  , forEachMaster
  , forwardClusterFrame
  , clusterMasterAddresses
  , connectClusterNode
  , module RedisCommandClient
  , RedirectionInfo (..)
  , parseRedirectionError
  ) where

import           Control.Concurrent                                   (forkIOWithUnmask,
                                                                       killThread)
import           Control.Concurrent.MVar                              (newEmptyMVar,
                                                                       putMVar,
                                                                       readMVar)
import           Control.Concurrent.STM                               (readTVarIO)
import           Control.Exception                                    (SomeException,
                                                                       mask,
                                                                       onException,
                                                                       throwIO,
                                                                       try)
import           Control.Monad                                        (forM)
import           Data.ByteString                                      (ByteString)
import           Data.List                                            (sort)
import           Database.Redis.Client                                (Client,
                                                                       ConnectionStatus (..))
import           Database.Redis.Cluster                               (ClusterNode (..),
                                                                       ClusterTopology,
                                                                       NodeAddress)
import           Database.Redis.Cluster.Internal.ClientImplementation
import qualified Database.Redis.Command                               as RedisCommandClient
import           Database.Redis.Resp                                  (RespData)

-- | The client's current cluster topology. This is a read-only snapshot: it
-- does not refresh the topology and later refreshes do not change it.
clusterTopologySnapshot :: ClusterClient client -> IO ClusterTopology
clusterTopologySnapshot = readTVarIO . clusterTopology

-- | Addresses of the master nodes in the client's current topology.
clusterMasterAddresses :: ClusterClient client -> IO [NodeAddress]
clusterMasterAddresses client =
  map nodeAddress . masterNodes <$> clusterTopologySnapshot client

-- | Open a dedicated connection to one cluster node, using the same connector,
-- connection deadline and authentication as the client's pooled connections.
-- The caller owns the connection and must close it.
connectClusterNode ::
  ClusterClient client ->
  NodeAddress ->
  IO (client 'Connected)
connectClusterNode = clusterConnector

-- | Run one command on every master in the client's current topology and
-- collect each master's result, sorted by 'NodeAddress'.
--
-- * The masters come from the current topology snapshot. The topology is
--   not refreshed first; call 'refreshTopology' beforehand if needed.
-- * The command is sent to all masters concurrently, one request each.
-- * Every master's result is collected; one master failing does not stop the
--   others.
-- * The command targets a node, not a slot, so there are no redirects or
--   retries. A @MOVED@, @ASK@ or other error reply is returned as that
--   master's 'Left'.
--
-- If the caller is interrupted, outstanding requests are cancelled before
-- the exception propagates.
--
-- @
-- results <- forEachMaster client [\"DBSIZE\"]
-- @
forEachMaster
  :: (Client client)
  => ClusterClient client
  -> [ByteString]
  -> IO [(NodeAddress, Either RedisClientError RespData)]
forEachMaster client command = do
  masters <- sort <$> clusterMasterAddresses client
  replies <- concurrentlyCollect
    [ classifyExecutedResult
        <$> sendFrame transport address WithoutAsking frame
    | address <- masters
    ]
  return $ zip masters replies
  where
    transport = clusterNodeTransport client
    frame = encodeCommandBuilder command

-- | Run every action on its own thread and wait for all of them, in order.
-- If the caller is interrupted, the outstanding threads are killed before
-- the exception propagates. An exception from an action is rethrown once
-- every action has finished.
concurrentlyCollect :: [IO a] -> IO [a]
concurrentlyCollect actions = mask $ \restore -> do
  workers <- forM actions $ \action -> do
    outcome <- newEmptyMVar
    thread <- forkIOWithUnmask $ \unmask ->
      try (unmask action) >>= putMVar outcome
    return (thread, outcome)
  outcomes <- restore (mapM (readMVar . snd) workers)
    `onException` mapM_ (killThread . fst) workers
  mapM (either (\(err :: SomeException) -> throwIO err) return) outcomes
