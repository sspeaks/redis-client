{-# LANGUAGE OverloadedStrings #-}

module ClusterSetup
  ( createPlaintextConnector
  , createTLSConnector
  , clusterConfigFromState
  , createClusterClientFromState
  , createClusterClientFromStateWithMuxCount
  , flushAllClusterNodes
  ) where

import           AppConfig                             (RunState (..),
                                                        enforcePlaintextAuthenticationPolicy,
                                                        runStateAuthentication)
import           Control.Exception                     (throwIO)
import           Control.Monad                         (forM)
import           Data.Maybe                            (fromMaybe)
import           Database.Redis.Client                 (Client, PlainTextClient,
                                                        TLSClient)
import           Database.Redis.Cluster                (NodeAddress (..))
import           Database.Redis.Cluster.Client         (ClusterClient,
                                                        ClusterConfig (..),
                                                        createClusterClient,
                                                        createClusterClientWithAuthentication,
                                                        forEachMaster)
import           Database.Redis.Cluster.ConnectionPool (PoolConfig (PoolConfig))
import qualified Database.Redis.Cluster.ConnectionPool as CP
import           Database.Redis.Connector              (Connector,
                                                        clusterPlaintextConnector,
                                                        clusterTLSConnector)
import           Text.Printf                           (printf)

-- | Create cluster connector for plaintext connections
createPlaintextConnector :: RunState -> Connector PlainTextClient
createPlaintextConnector state addr = do
  enforcePlaintextAuthenticationPolicy state
  clusterPlaintextConnector addr

-- | Create cluster connector for TLS connections
-- Uses the original seed hostname for TLS certificate validation to avoid
-- hostname mismatch errors when CLUSTER SLOTS returns IP addresses
createTLSConnector :: RunState -> Connector TLSClient
createTLSConnector state = clusterTLSConnector (host state)

-- | Create a cluster client from RunState
createClusterClientFromState :: (Client client) =>
  RunState ->
  Connector client ->
  IO (ClusterClient client)
createClusterClientFromState state =
  createClusterClientFromStateWithMuxCount state 1

clusterConfigFromState :: RunState -> ClusterConfig
clusterConfigFromState state =
  let defaultPort = if useTLS state then 6380 else 6379
      seedNode = NodeAddress (host state) (fromMaybe defaultPort (port state))
      poolConfig = PoolConfig
        { CP.maxConnectionsPerNode = 10
        , CP.connectionTimeout = 300
        , CP.maxRetries = 3
        , CP.useTLS = useTLS state
        }
  in ClusterConfig
      { clusterSeedNode = seedNode
      , clusterPoolConfig = poolConfig
      , clusterMaxRetries = 3
      , clusterRetryDelay = 100000
      , clusterTopologyRefreshInterval = 600
      , clusterMultiplexerCount = 1
      }

-- | Create a cluster client with the given number of multiplexers per node.
-- Connection deadlines and authentication are the library's own.
createClusterClientFromStateWithMuxCount :: (Client client) =>
  RunState ->
  Int ->
  Connector client ->
  IO (ClusterClient client)
createClusterClientFromStateWithMuxCount state requestedMuxCount connector =
  case runStateAuthentication state of
    Nothing -> createClusterClient clusterCfg connector
    Just authentication ->
      createClusterClientWithAuthentication clusterCfg authentication connector
  where
    clusterCfg = (clusterConfigFromState state)
      { clusterMultiplexerCount = max 1 requestedMuxCount }

-- | Flush all master nodes in a cluster. Every master is flushed even when
-- another fails; any failure is reported and then raised.
flushAllClusterNodes :: (Client client) => ClusterClient client -> IO ()
flushAllClusterNodes clusterClient = do
  putStrLn "Flushing all master nodes in cluster..."
  results <- forEachMaster clusterClient ["FLUSHALL"]
  failures <- fmap concat $ forM results $ \(addr, result) ->
    case result of
      Right _ -> do
        printf "  Flushed node %s:%d\n" (nodeHost addr) (nodePort addr)
        return []
      Left err -> do
        printf "  Failed to flush node %s:%d: %s\n"
          (nodeHost addr) (nodePort addr) (show err)
        return [err]
  case failures of
    []      -> putStrLn "All master nodes flushed successfully"
    err : _ -> throwIO err
