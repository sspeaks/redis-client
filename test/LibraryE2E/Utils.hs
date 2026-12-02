{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}

module LibraryE2E.Utils
  ( -- * Client creation
    createTestClient
  , createTestClientWith
  , createOutageTestClient
  , defaultTestConfig
  , defaultPoolConfig
  , testConnector
    -- * Command helpers
  , runCmd
  , flushAllNodes
  , runOnStoppedNode
    -- * Docker node management
  , withStoppedNode
  , withStoppedNodes
  , waitForClusterReady
  , nodeOutageScenario
  , NodeOutageScenario (..)
    -- * Constants
  , seedNode
  ) where

import           Control.Exception                     (bracket, throwIO)
import           Control.Monad                         (unless, void)
import           Control.Monad.IO.Class                (liftIO)
import qualified Control.Monad.State                   as State
import qualified Data.ByteString                       as BS
import qualified Data.ByteString.Lazy                  as LBS
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionStatus (Connected),
                                                        PlainTextClient (NotConnectedPlainTextClient))
import           Database.Redis.Cluster                (NodeAddress (..))
import           Database.Redis.Cluster.Client         (ClusterClient,
                                                        ClusterCommandClient,
                                                        ClusterConfig (..),
                                                        RedisClientError (..),
                                                        RedisProtocolFailure (..),
                                                        clusterTopologySnapshot,
                                                        createClusterClient,
                                                        executeKeyedClusterCommand,
                                                        forEachMaster,
                                                        runClusterCommandClient)
import           Database.Redis.Cluster.ConnectionPool (PoolConfig (..))
import           Database.Redis.Command                (RedisCommandClient,
                                                        RedisCommands (..),
                                                        encodeCommand)
import           Database.Redis.Command.Internal       (ClientState (..),
                                                        RedisCommandClient (..),
                                                        parseWith)
import           Database.Redis.Connector              (Connector,
                                                        clusterPlaintextConnector)
import           Database.Redis.Resp                   (RespData (..))
import           LibraryE2E.NodeLifecycle
import           LibraryE2E.NodeTargeting              (NodeOutageScenario (..),
                                                        dockerNodeTarget,
                                                        resolveNodeOutageScenario)
import           System.Process                        (readProcessWithExitCode)
import           System.Timeout                        (timeout)

-- | Seed node for cluster discovery
seedNode :: NodeAddress
seedNode = NodeAddress "redis1.local" 6379

-- | Default pool config for tests
defaultPoolConfig :: PoolConfig
defaultPoolConfig = PoolConfig
  { maxConnectionsPerNode = 4
  , connectionTimeout     = 5000
  , poolAuthentication    = Nothing
  }

-- | Default cluster config for tests
defaultTestConfig :: ClusterConfig
defaultTestConfig = ClusterConfig
  { clusterSeedNode                = seedNode
  , clusterPoolConfig              = defaultPoolConfig
  , clusterMaxRetries              = 3
  , clusterRetryDelay              = 100000  -- 100ms
  , clusterTopologyRefreshInterval = 600     -- 10 minutes
  , clusterMultiplexerCount = 1
  , clusterAuthentication          = Nothing
  }

-- | Plaintext connector for tests
testConnector :: Connector PlainTextClient
testConnector = clusterPlaintextConnector

-- | Create a test client with default config
createTestClient :: IO (ClusterClient PlainTextClient)
createTestClient = createClusterClient defaultTestConfig testConnector

-- | Create a test client with custom config modifier
createTestClientWith :: (ClusterConfig -> ClusterConfig) -> IO (ClusterClient PlainTextClient)
createTestClientWith f = createClusterClient (f defaultTestConfig) testConnector

createOutageTestClient :: IO (ClusterClient PlainTextClient)
createOutageTestClient = createTestClientWith $ \config -> config
  { clusterMaxRetries = 2
  , clusterRetryDelay = 10000
  , clusterPoolConfig = (clusterPoolConfig config)
      { connectionTimeout = 1
      }
  }

-- | Run a cluster command using the test connector
runCmd :: ClusterClient PlainTextClient -> ClusterCommandClient PlainTextClient a -> IO a
runCmd client command =
  runClusterCommandClient client command >>= either throwIO pure

-- | Flush all keys on every master node, ignoring per-node failures.
flushAllNodes :: ClusterClient PlainTextClient -> IO ()
flushAllNodes client = void $ forEachMaster client ["FLUSHALL"]

withStoppedNode :: Int -> IO a -> IO a
withStoppedNode node action = do
  target <- requireNodeTarget node
  withStoppedNodeUsing nodeLifecycleOperations target action

withStoppedNodes :: [Int] -> IO a -> IO a
withStoppedNodes nodes action = do
  targets <- mapM requireNodeTarget nodes
  withStoppedNodesUsing nodeLifecycleOperations targets action

nodeOutageScenario
  :: ClusterClient PlainTextClient
  -> Int
  -> IO NodeOutageScenario
nodeOutageScenario client node = do
  topology <- clusterTopologySnapshot client
  target <- requireNodeTarget node
  either (throwIO . userError) return $
    resolveNodeOutageScenario 100000 target topology

nodeLifecycleOperations :: NodeLifecycleOps
nodeLifecycleOperations = NodeLifecycleOps
  { stopNodeOperation =
      runNodeCommandUsing readProcessWithExitCode StopNode
  , startNodeOperation =
      runNodeCommandUsing readProcessWithExitCode StartNode
  , waitNodeReady = waitForNodeReady 30
  }

requireNodeTarget :: Int -> IO NodeTarget
requireNodeTarget =
  either (throwIO . userError) return . dockerNodeTarget

-- | Wait for the cluster to become ready after a node restart.
-- Polls node 1 for PONG and a complete healthy cluster view.
waitForClusterReady :: Int -> IO ()
waitForClusterReady maxWaitSeconds = do
  target <- requireNodeTarget 1
  waitForNodeReady maxWaitSeconds target

waitForNodeReady :: Int -> NodeTarget -> IO ()
waitForNodeReady maxWaitSeconds =
  waitForReadinessUsing maxWaitSeconds probeNode

probeNode :: NodeTarget -> IO ()
probeNode target =
  bracket
    (connect $ NotConnectedPlainTextClient
      (targetHost target) (Just $ targetPort target))
    close $ \connection -> do
      pingResponse <- runDirect connection ping
      unless (pingResponse == "PONG") $
        throwIO $ userError $ "Unexpected PING response: "
          ++ show pingResponse
      clusterInfo <- runRaw connection ["CLUSTER", "INFO"]
      case clusterInfo of
        RespBulkString payload -> do
          unless ("cluster_state:ok" `BS.isInfixOf` payload) $
            throwIO $ userError "Cluster state is not ok"
          unless ("cluster_slots_assigned:16384" `BS.isInfixOf` payload) $
            throwIO $ userError "Cluster slot coverage is incomplete"
          unless ("cluster_known_nodes:5" `BS.isInfixOf` payload) $
            throwIO $ userError "Restarted node has not rejoined all peers"
        other ->
          throwIO $ userError $ "Unexpected CLUSTER INFO response: "
            ++ show other

runDirect
  :: PlainTextClient 'Connected
  -> RedisCommandClient PlainTextClient a
  -> IO a
runDirect connection command =
  State.evalStateT
    (unRedisCommandClient command)
    (ClientState connection BS.empty)

runRaw
  :: PlainTextClient 'Connected
  -> [BS.ByteString]
  -> IO RespData
runRaw connection arguments = runDirect connection $ RedisCommandClient $ do
  ClientState connected _ <- State.get
  liftIO $ send connected $ LBS.fromStrict $ encodeCommand arguments
  parseWith $ liftIO $ receive connected

-- | Run a keyed command against a stopped node, each attempt bounded to ten
-- seconds. An idle connection to the node only notices the stop once a
-- command has been written to it, so that command fails with an unknown
-- outcome and the client returns the failure instead of resubmitting it
-- (ADR-0012). In that case the command runs once more, as a caller would,
-- and the result of that second attempt is returned.
runOnStoppedNode
  :: ClusterClient PlainTextClient
  -> BS.ByteString
  -> [BS.ByteString]
  -> IO (Maybe (Either RedisClientError RespData))
runOnStoppedNode client key args = do
  first <- attempt
  case first of
    Just (Left (RedisProtocolError RedisConnectionClosed)) -> attempt
    Just (Left (RedisTransportError _))                    -> attempt
    _                                                      -> return first
  where
    attempt = timeout 10000000 $ executeKeyedClusterCommand client key args
