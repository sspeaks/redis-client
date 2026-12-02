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
-- Modules with @Internal@ in their name are not part of the supported
-- interface and are not re-exported here (ADR-0010).
--
-- __Standalone usage with bracket pattern (recommended):__
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
--
-- import Database.Redis ( defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- main :: IO ()
-- main = do
--   result <- runRedis defaultStandaloneConfig $ do
--     Redis.set \"mykey\" \"myvalue\"
--     Redis.get \"mykey\"
--   print result
-- @
--
-- __Result types:__ each command returns its reply's natural type, such as
-- @()@ for @set@, @Maybe ByteString@ for @get@ and 'Integer' for @incr@.
-- Commands that return stored values also have an @…As@ variant that decodes
-- the reply to any 'FromResp' type:
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
--
-- import Data.Text (Text)
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- typedReturns :: IO (Either RedisClientError (Integer, Maybe ByteString, Maybe Text))
-- typedReturns =
--   runRedis defaultStandaloneConfig $ do
--     Redis.set \"counter\" \"42\"
--     n <- Redis.incr \"counter\"
--     bs <- Redis.get \"counter\"
--     mt <- Redis.getAs \"missing\"
--     return (n, bs, mt)
-- @
--
-- __Credentials:__ a client authenticates every connection it opens,
-- including each reconnect, with the credentials in its config: set
-- @standaloneAuthentication = Just (Password \"secret\")@ in
-- 'StandaloneConfig', or 'clusterAuthentication' in 'ClusterConfig'
-- (ADR-0011). Runtime @auth@ is rejected on standalone and cluster clients
-- with 'RuntimeAuthenticationUnsupported'.
--
-- __Cluster usage with bracket pattern:__
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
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
-- clusterExample :: IO (Either RedisClientError (Maybe ByteString))
-- clusterExample =
--   withClusterClient exampleClusterConfig clusterPlaintextConnector $ \\client ->
--     runClusterCommandClient client $ do
--       Redis.set \"{example}:key\" \"myvalue\"
--       Redis.get \"{example}:key\"
--
-- exampleClusterConfig :: ClusterConfig
-- exampleClusterConfig = ClusterConfig
--   { clusterSeedNode = NodeAddress \"localhost\" 7000
--   , clusterPoolConfig = PoolConfig
--       { maxConnectionsPerNode = 2
--       , connectionTimeout = 5
--       , poolAuthentication = Nothing
--       }
--   , clusterMaxRetries = 3
--   , clusterRetryDelay = 100000
--   , clusterTopologyRefreshInterval = 600
--   , clusterMultiplexerCount = 1
--   , clusterAuthentication = Nothing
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
import           Database.Redis.Cluster.Client         (ClusterClient,
                                                        ClusterCommandClient,
                                                        ClusterConfig (..),
                                                        closeClusterClient,
                                                        clusterTopologySnapshot,
                                                        createClusterClient,
                                                        forEachMaster,
                                                        refreshTopology,
                                                        runClusterCommandClient,
                                                        withClusterClient)
import           Database.Redis.Cluster.ConnectionPool (ConnectionPool (..),
                                                        ConnectionPoolException (..),
                                                        ConnectionPoolStats (..),
                                                        PoolConfig (..),
                                                        closePool, createPool,
                                                        getConnectionPoolStats,
                                                        withConnection)
import           Database.Redis.Command                (ClientReplyModeUnsupported (..),
                                                        ClientReplyUncertainWrite (..),
                                                        ClientReplyValues (..),
                                                        ClientState,
                                                        RedisClientError (..),
                                                        RedisClusterFailure (..),
                                                        RedisCommandClient,
                                                        RedisCommands (..),
                                                        RedisLifecycleFailure (..),
                                                        RedisProtocolFailure (..),
                                                        convertResp,
                                                        encodeBulkArg,
                                                        encodeCommand,
                                                        encodeCommandBuilder,
                                                        tryRedisClient)
import           Database.Redis.Connector              (Authentication (..),
                                                        AuthenticationFailed (..),
                                                        ConnectionPhase (..),
                                                        ConnectionSetupException (..),
                                                        Connector,
                                                        RuntimeAuthenticationUnsupported (..),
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
                                                        isConnectionLost,
                                                        runRedis,
                                                        runStandaloneClient,
                                                        withStandaloneClient)
