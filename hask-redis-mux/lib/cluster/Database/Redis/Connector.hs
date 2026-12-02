{-# LANGUAGE DataKinds  #-}
{-# LANGUAGE RankNTypes #-}

-- | Connector factories for creating Redis connections.
--
-- The 'Connector' type alias represents a function that creates a connected
-- client for a given 'NodeAddress'. Connector values are passed to
-- 'ClusterCommandClient.createClusterClient' and related functions.
--
-- Connectors here are untimed. Each client applies its own setup deadline,
-- and authentication when configured, exactly once around the connector it
-- is given: cluster clients use @connectionTimeout@ from their pool settings
-- and standalone clients use @standaloneConnectionTimeout@.
--
-- @
-- {-# LANGUAGE DataKinds #-}
--
-- import Database.Redis
--
-- plaintextConnection :: IO (PlainTextClient 'Connected)
-- plaintextConnection =
--   connectPlaintext \"localhost\" 6379
--
-- tlsClusterExample :: IO ()
-- tlsClusterExample =
--   withClusterClient exampleClusterConfig
--       (clusterTLSConnector \"redis.example.com\") $ \\_ ->
--     return ()
--
-- exampleClusterConfig :: ClusterConfig
-- exampleClusterConfig = ClusterConfig
--   { clusterSeedNode = NodeAddress \"redis.example.com\" 6380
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
module Database.Redis.Connector
  ( -- * Connector type
    Connector
  , ConnectionPhase (..)
  , ConnectionSetupException (..)
    -- * Credentials
  , Authentication (..)
  , AuthenticationFailed (..)
  , RuntimeAuthenticationUnsupported (..)
    -- * Standalone connections
  , connectPlaintext
  , connectPlaintextWithTimeout
  , connectTLS
  , connectTLSWithTimeout
  , connectNode
    -- * Cluster connector factories
  , clusterPlaintextConnector
  , clusterTLSConnector
  ) where

import           Database.Redis.Client             (Client (connect),
                                                    ConnectionStatus (..),
                                                    PlainTextClient (NotConnectedPlainTextClient),
                                                    TLSClient (NotConnectedTLSClient, NotConnectedTLSClientWithHostname),
                                                    connectPlaintextWithCleanup,
                                                    connectTLSWithCleanup)
import           Database.Redis.Cluster            (NodeAddress (..))
import           Database.Redis.Internal.Connector (Authentication (..),
                                                    AuthenticationFailed (..),
                                                    ConnectionPhase (..),
                                                    ConnectionSetup (..),
                                                    ConnectionSetupException (..),
                                                    ConnectionSupervisor (..),
                                                    Connector,
                                                    RuntimeAuthenticationUnsupported (..),
                                                    boundConnector,
                                                    connectBounded,
                                                    withConnectionTimeoutSupervised)

-- | Open one connection to a node with the setup the library's own clients
-- use: the connector, then authentication when credentials are given, all
-- under one deadline in seconds. A connection that fails authentication or
-- outlives the deadline is aborted, and the call throws
-- 'AuthenticationFailed' or
-- 'ConnectionSetupTimeout'. The caller owns the returned connection and must
-- close it.
--
-- Pass an untimed connector such as 'clusterPlaintextConnector' or
-- 'clusterTLSConnector'.
connectNode
  :: (Client client)
  => Int
  -> Maybe Authentication
  -> Connector client
  -> NodeAddress
  -> IO (client 'Connected)
connectNode seconds authentication connector =
  connectBounded $ boundConnector
    ConnectionSetup
      { setupTimeoutSeconds = seconds
      , setupPhase = ConnectorSetup
      , setupAuthentication = authentication
      }
    connector

-- | Connect a plaintext client to a specific host and port.
--
-- @
-- {-# LANGUAGE DataKinds #-}
--
-- import Database.Redis
--
-- plaintextConnection :: IO (PlainTextClient 'Connected)
-- plaintextConnection =
--   connectPlaintext \"localhost\" 6379
-- @
connectPlaintext :: String -> Int -> IO (PlainTextClient 'Connected)
connectPlaintext host port =
  connect $ NotConnectedPlainTextClient host (Just port)

-- | Deadline-safe plaintext helper. Prefer this over 'connectPlaintext' when
-- calling the connector directly outside a configured pool.
connectPlaintextWithTimeout
  :: Int
  -> String
  -> Int
  -> IO (PlainTextClient 'Connected)
connectPlaintextWithTimeout seconds host port =
  withConnectionTimeoutSupervised seconds DNSResolution
    (\supervisor _ ->
      connectPlaintextWithCleanup
        (setConnectionPhase supervisor)
        (registerSetupCleanup supervisor)
        host
        (Just port))
    (NodeAddress host port)

-- | Connect a TLS client to a specific host and port.
--
-- @
-- {-# LANGUAGE DataKinds #-}
--
-- import Database.Redis
--
-- tlsConnection :: IO (TLSClient 'Connected)
-- tlsConnection =
--   connectTLS \"redis.example.com\" 6380
-- @
connectTLS :: String -> Int -> IO (TLSClient 'Connected)
connectTLS host port =
  connect $ NotConnectedTLSClient host (Just port)

-- | Deadline-safe TLS helper. Prefer this over 'connectTLS' when calling the
-- connector directly outside a configured pool.
connectTLSWithTimeout
  :: Int
  -> String
  -> Int
  -> IO (TLSClient 'Connected)
connectTLSWithTimeout seconds host port =
  withConnectionTimeoutSupervised seconds DNSResolution
    (\supervisor _ ->
      connectTLSWithCleanup
        (setConnectionPhase supervisor)
        (registerSetupCleanup supervisor)
        host host (Just port))
    (NodeAddress host port)

-- | Create a cluster connector for plaintext connections.
-- Each cluster node will be connected to using its advertised address.
--
-- @
-- import Database.Redis
--
-- plaintextClusterExample :: IO ()
-- plaintextClusterExample =
--   withClusterClient exampleClusterConfig clusterPlaintextConnector $ \\_ ->
--     return ()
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
clusterPlaintextConnector :: Connector PlainTextClient
clusterPlaintextConnector addr =
  connect $ NotConnectedPlainTextClient (nodeHost addr) (Just $ nodePort addr)

-- | Create a cluster connector for TLS connections.
-- The @certHostname@ is used for TLS certificate validation, while each
-- node's advertised address is used for the network connection. This is
-- needed because @CLUSTER SLOTS@ often returns IP addresses that don't
-- match the TLS certificate's hostname.
--
-- @
-- import Database.Redis
--
-- tlsClusterExample :: IO ()
-- tlsClusterExample =
--   withClusterClient exampleClusterConfig
--       (clusterTLSConnector \"redis.example.com\") $ \\_ ->
--     return ()
--
-- exampleClusterConfig :: ClusterConfig
-- exampleClusterConfig = ClusterConfig
--   { clusterSeedNode = NodeAddress \"redis.example.com\" 6380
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
clusterTLSConnector :: String -> Connector TLSClient
clusterTLSConnector certHostname addr =
  connect $ NotConnectedTLSClientWithHostname certHostname (nodeHost addr) (Just $ nodePort addr)
