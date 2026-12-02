-- | Stable convenience facade for common standalone and cluster workflows.
--
-- Import this single module for both standalone and cluster Redis usage.
-- The lifecycle and configuration entry points exported here are the
-- recommended starting point for application code. Advanced connection,
-- pooling, and raw-command APIs remain available from their named modules.
--
-- Import the names you use unqualified and this module again qualified,
-- @import qualified Database.Redis as Redis@, for the commands. Command
-- functions are named after Redis commands, so @get@ would otherwise clash
-- with @get@ from "Control.Monad.State"; @Redis.get@ keeps the Redis name.
--
-- The legacy top-level package library still exposes the internal multiplexing
-- modules for source compatibility, but this facade does not re-export them.
--
-- __Standalone usage with bracket pattern (recommended):__
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- main :: IO ()
-- main = do
--   result <- runRedis defaultStandaloneConfig $ do
--     (_ :: Bool) <- Redis.set \"mykey\" \"myvalue\"
--     (val :: ByteString) <- Redis.get \"mykey\"
--     return val
--   print result
-- @
--
-- __Typed returns via 'FromResp':__
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Data.Text (Text)
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- typedReturns :: IO (Either RedisClientError (Integer, ByteString, Maybe Text))
-- typedReturns =
--   runRedis defaultStandaloneConfig $ do
--     (_ :: Bool) <- Redis.set \"counter\" \"42\"
--     (n :: Integer) <- Redis.get \"counter\"
--     (bs :: ByteString) <- Redis.get \"counter\"
--     (mt :: Maybe Text) <- Redis.get \"missing\"
--     return (n, bs, mt)
-- @
--
-- __Cluster usage with bracket pattern:__
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , ClusterConfig (..)
--                       , NodeAddress (..)
--                       , PoolConfig (..)
--                       , RedisClientError (..)
--                       , clusterPlaintextConnector
--                       , runClusterCommandClient
--                       , withClusterClient )
-- import qualified Database.Redis as Redis
--
-- clusterExample :: IO (Either RedisClientError ByteString)
-- clusterExample =
--   withClusterClient exampleClusterConfig clusterPlaintextConnector $ \\client ->
--     runClusterCommandClient client $ do
--       (_ :: Bool) <- Redis.set \"{example}:key\" \"myvalue\"
--       Redis.get \"{example}:key\"
--
-- exampleClusterConfig :: ClusterConfig
-- exampleClusterConfig = ClusterConfig
--   { clusterSeedNode = NodeAddress \"localhost\" 7000
--   , clusterPoolConfig = PoolConfig
--       { maxConnectionsPerNode = 2
--       , connectionTimeout = 5
--       , maxRetries = 3
--       , useTLS = False
--       }
--   , clusterMaxRetries = 3
--   , clusterRetryDelay = 100000
--   , clusterTopologyRefreshInterval = 600
--   , clusterMultiplexerCount = 1
--   }
-- @
--
-- @since 0.1.0.0
module Database.Redis
  ( -- * RESP Protocol
    module Database.Redis.Resp
    -- * Transport
  , module Database.Redis.Client
    -- * Redis Commands
  , module Database.Redis.Command
    -- * FromResp conversion
  , module Database.Redis.FromResp
    -- * Cluster
  , module Database.Redis.Cluster
  , module Database.Redis.Cluster.Client
  , module Database.Redis.Cluster.ConnectionPool
    -- * Standalone Multiplexed Client
  , module Database.Redis.Standalone
    -- * Connection Helpers
  , module Database.Redis.Connector
    -- * Application environments
    -- | The commands for an application's own monad stack live in
    -- "Database.Redis.Env"; import that module qualified for them.
  , module Database.Redis.Env
    -- * ByteString (re-exported for convenience)
  , ByteString
  ) where

import           Data.ByteString                       (ByteString)
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionStatus (..),
                                                        PlainTextClient (..),
                                                        TLSClient (..))
import           Database.Redis.Cluster                (ClusterNode (..),
                                                        ClusterTopology,
                                                        NodeAddress (..),
                                                        NodeRole (..),
                                                        SlotRange (..),
                                                        topologyNodes,
                                                        topologyUpdateTime)
import           Database.Redis.Cluster.Client         (ClusterAuthentication (..),
                                                        ClusterAuthenticationException (..),
                                                        ClusterClient,
                                                        ClusterCommandClient,
                                                        ClusterConfig (..),
                                                        ClusterRuntimeAuthenticationUnsupported (..),
                                                        closeClusterClient,
                                                        clusterTopologySnapshot,
                                                        createClusterClient,
                                                        createClusterClientWithAuthentication,
                                                        forEachMaster,
                                                        refreshTopology,
                                                        runClusterCommandClient,
                                                        withClusterClient,
                                                        withClusterClientAuthentication)
import           Database.Redis.Cluster.ConnectionPool (ConnectionPool (..),
                                                        ConnectionPoolException (..),
                                                        ConnectionPoolStats (..),
                                                        PoolConfig (..),
                                                        closePool, createPool,
                                                        createPoolWithAuthentication,
                                                        getConnectionPoolStats,
                                                        withConnection)
import           Database.Redis.Command                (ClientReplyModeUnsupported (..),
                                                        ClientReplyUncertainWrite (..),
                                                        ClientReplyValues (..),
                                                        ClientState (..),
                                                        RedisClientError (..),
                                                        RedisClusterFailure (..),
                                                        RedisCommandClient (..),
                                                        RedisCommands (..),
                                                        RedisLifecycleFailure (..),
                                                        RedisProtocolFailure (..),
                                                        convertResp,
                                                        encodeBulkArg,
                                                        encodeCommand,
                                                        encodeCommandBuilder,
                                                        encodeGetBuilder,
                                                        encodeSetBuilder,
                                                        parseManyWith,
                                                        parseWith, showBS,
                                                        tryRedisClient)
import           Database.Redis.Connector              (ConnectionPhase (..),
                                                        ConnectionSetupException (..),
                                                        Connector,
                                                        clusterPlaintextConnector,
                                                        clusterTLSConnector,
                                                        connectNode,
                                                        connectPlaintext,
                                                        connectPlaintextWithTimeout,
                                                        connectTLS,
                                                        connectTLSWithTimeout)
import           Database.Redis.Env                    (HasRedis (..),
                                                        RedisBackend (..),
                                                        tryRedis)
import           Database.Redis.FromResp               (FromResp (..))
import           Database.Redis.Resp                   (Encodable (..),
                                                        RespData (..),
                                                        parseRespData,
                                                        parseStrict)
import           Database.Redis.Standalone             (StandaloneClient,
                                                        StandaloneCommandClient,
                                                        StandaloneConfig (..),
                                                        StandaloneReconnect (..),
                                                        closeStandaloneClient,
                                                        createStandaloneClient,
                                                        createStandaloneClientFromConfig,
                                                        defaultStandaloneConfig,
                                                        defaultStandaloneReconnect,
                                                        reconnectBackoffDelays,
                                                        runRedis,
                                                        runStandaloneClient,
                                                        withStandaloneClient)
