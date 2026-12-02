{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies      #-}

-- | Standalone multiplexed Redis client.
--
-- Wraps a single 'Multiplexer' for standalone (non-cluster) Redis, providing
-- pipelined throughput without cluster mode. Implements 'RedisCommands' so all
-- existing commands work transparently.
--
-- Use 'withStandaloneClient' for automatic resource management (recommended):
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runStandaloneClient
--                       , withStandaloneClient )
-- import qualified Database.Redis as Redis
--
-- main :: IO ()
-- main =
--   withStandaloneClient defaultStandaloneConfig $ \\client -> do
--     result <- runStandaloneClient client $ do
--       (_ :: Bool) <- Redis.set \"key\" \"value\"
--       Redis.get \"key\"
--     print (result :: Either RedisClientError ByteString)
-- @
--
-- @since 0.1.0.0
module Database.Redis.Standalone
  ( -- * Configuration
    StandaloneConfig (..)
  , defaultStandaloneConfig
    -- * Client type
  , StandaloneClient
  , StandaloneCommandClient
    -- * Lifecycle
  , createStandaloneClient
  , createStandaloneClientFromConfig
  , closeStandaloneClient
    -- * Bracket-style lifecycle (recommended)
  , withStandaloneClient
  , runRedis
    -- * Running commands
  , runStandaloneClient
  ) where

import           Control.Exception                   (SomeAsyncException,
                                                      SomeException, bracket,
                                                      fromException, mask,
                                                      onException, throwIO, try)
import           Control.Monad                       ((<=<))
import           Control.Monad.Catch                 (MonadCatch (..),
                                                      MonadThrow (..))
import           Control.Monad.IO.Class              (MonadIO (..))
import           Control.Monad.Reader                (MonadReader (..), ReaderT,
                                                      runReaderT)
import           Data.IORef                          (IORef, atomicWriteIORef,
                                                      newIORef, readIORef)
import           Database.Redis.Client               (Client, PlainTextClient)
import           Database.Redis.Cluster              (NodeAddress (..))
import           Database.Redis.Command              (RedisCommands (..),
                                                      commandDescriptorFrame,
                                                      encodeCommandBuilder)
import           Database.Redis.Connector            (Connector,
                                                      clusterPlaintextConnector)
import           Database.Redis.Env                  (HasRedis (..),
                                                      RedisBackend (..))
import           Database.Redis.Internal.Connector   (ConnectionPhase (ConnectorSetup),
                                                      ConnectionSetup (..),
                                                      boundConnector,
                                                      connectBounded)
import           Database.Redis.Internal.Multiplexer (Multiplexer,
                                                      MultiplexerException (..),
                                                      createMultiplexerFromConnector,
                                                      destroyMultiplexer,
                                                      submitCommand)
import           Database.Redis.RedisError           (RedisClientError (..),
                                                      RedisLifecycleFailure (..),
                                                      tryRedisClient)


-- | Configuration for a standalone Redis client.
data StandaloneConfig client = StandaloneConfig
  { standaloneNodeAddress       :: !NodeAddress       -- ^ Redis node to connect to.
  , standaloneConnector         :: !(Connector client) -- ^ Connection factory (plaintext or TLS).
  , standaloneMultiplexerCount  :: !Int                -- ^ Number of multiplexers to create (default: 1).
  , standaloneConnectionTimeout :: !Int               -- ^ Setup deadline in seconds for connecting, including TLS (default: 5). Pass an untimed connector; the client applies this deadline once.
  }

-- | Default configuration connecting to @localhost:6379@ over plaintext with
-- 1 multiplexer and a 5-second connection deadline.
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- defaultExample :: IO (Either RedisClientError ByteString)
-- defaultExample =
--   runRedis defaultStandaloneConfig $ do
--     (_ :: Bool) <- Redis.set \"key\" \"value\"
--     Redis.get \"key\"
-- @
defaultStandaloneConfig :: StandaloneConfig PlainTextClient
defaultStandaloneConfig = StandaloneConfig
  { standaloneNodeAddress      = NodeAddress "localhost" 6379
  , standaloneConnector        = clusterPlaintextConnector
  , standaloneMultiplexerCount = 1
  , standaloneConnectionTimeout = defaultStandaloneConnectionTimeout
  }

defaultStandaloneConnectionTimeout :: Int
defaultStandaloneConnectionTimeout = 5

-- | A standalone Redis client backed by a multiplexer.
data StandaloneClient = StandaloneClient
  { standaloneMux    :: !Multiplexer
  , standaloneClosed :: !(IORef Bool)
    -- ^ Set once 'closeStandaloneClient' runs. It tells a user close apart
    -- from a transport failure, which also leaves the multiplexer dead.
  }

-- | Create a standalone multiplexed client by connecting to a single Redis node.
-- This is the simple API; for more control, use 'createStandaloneClientFromConfig'.
-- Connecting is bounded by the default 5-second deadline.
--
-- Consider using 'withStandaloneClient' instead for automatic cleanup.
createStandaloneClient
  :: (Client client)
  => Connector client
  -> NodeAddress
  -> IO StandaloneClient
createStandaloneClient connector addr =
  createStandaloneClientFromConfig StandaloneConfig
    { standaloneNodeAddress = addr
    , standaloneConnector = connector
    , standaloneMultiplexerCount = 1
    , standaloneConnectionTimeout = defaultStandaloneConnectionTimeout
    }

-- | Create a standalone client from a 'StandaloneConfig'. Connecting is
-- bounded by 'standaloneConnectionTimeout'; a connector still running at the
-- deadline fails with 'Database.Redis.Connector.ConnectionSetupTimeout'.
createStandaloneClientFromConfig
  :: (Client client)
  => StandaloneConfig client
  -> IO StandaloneClient
createStandaloneClientFromConfig config = do
  mux <- createMultiplexerFromConnector
    (connectBounded $ boundConnector setup $ standaloneConnector config)
    (standaloneNodeAddress config)
  newStandaloneClient mux
  where
    setup = ConnectionSetup
      { setupTimeoutSeconds = standaloneConnectionTimeout config
      , setupPhase = ConnectorSetup
      , setupAuthentication = Nothing
      }

newStandaloneClient :: Multiplexer -> IO StandaloneClient
newStandaloneClient mux = do
  closed <- newIORef False
    `onException` closeStandaloneMux mux
  return $ StandaloneClient mux closed

-- | Close the standalone client, destroying the underlying multiplexer.
-- The owned plaintext or TLS transport is closed exactly once. Closure is
-- terminal and idempotent; later commands fail with 'RedisClientClosed'
-- instead of reconnecting.
--
-- Consider using 'withStandaloneClient' instead for automatic cleanup.
closeStandaloneClient :: StandaloneClient -> IO ()
closeStandaloneClient client = do
  atomicWriteIORef (standaloneClosed client) True
  closeStandaloneMux (standaloneMux client)

closeStandaloneMux :: Multiplexer -> IO ()
closeStandaloneMux = destroyMultiplexer

-- | Bracket-style resource management for standalone clients.
--
-- Creates a client, runs the given action, and ensures the client is closed
-- even if an exception occurs. Prefer this over manual 'createStandaloneClientFromConfig'
-- and 'closeStandaloneClient'. After the callback returns, the client and its
-- transport are permanently closed.
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runStandaloneClient
--                       , withStandaloneClient )
-- import qualified Database.Redis as Redis
--
-- bracketExample :: IO (Either RedisClientError ByteString)
-- bracketExample =
--   withStandaloneClient defaultStandaloneConfig $ \\client ->
--     runStandaloneClient client $ do
--       (_ :: Bool) <- Redis.set \"key\" \"value\"
--       Redis.get \"key\"
-- @
withStandaloneClient
  :: (Client client)
  => StandaloneConfig client
  -> (StandaloneClient -> IO a)
  -> IO a
withStandaloneClient config =
  bracket (createStandaloneClientFromConfig config) closeStandaloneClient

-- | Convenience function that creates a client, runs commands, and closes
-- the client in one step.
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE ScopedTypeVariables #-}
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- runRedisExample :: IO (Either RedisClientError ByteString)
-- runRedisExample =
--   runRedis defaultStandaloneConfig $ do
--     (_ :: Bool) <- Redis.set \"key\" \"value\"
--     Redis.get \"key\"
-- @
runRedis
  :: (Client client)
  => StandaloneConfig client
  -> StandaloneCommandClient a
  -> IO (Either RedisClientError a)
runRedis config action = mask $ \restore -> do
  created <- try $ restore $ createStandaloneClientFromConfig config
  case created of
    Left (setupFailure :: SomeException) ->
      rethrowAsyncOr $ RedisLifecycleError $ RedisSetupFailure setupFailure
    Right client -> do
      -- Cancellation is rethrown by the runner; close before it propagates.
      outcome <- restore (runStandaloneClient client action)
        `onException` (try (closeStandaloneClient client)
                         :: IO (Either SomeException ()))
      cleanup <- try $ closeStandaloneClient client
      case (outcome, cleanup) of
        (_, Right ()) -> pure outcome
        (Left primary, Left cleanupFailure) ->
          rethrowAsyncOr $ RedisLifecycleError $
            RedisActionCleanupFailure primary cleanupFailure
        (Right _, Left cleanupFailure) ->
          rethrowAsyncOr $ RedisLifecycleError $
            RedisCleanupFailure cleanupFailure

-- | Monad for executing Redis commands on a standalone client.
newtype StandaloneCommandClient a = StandaloneCommandClient
  { unStandaloneCommandClient :: ReaderT StandaloneClient IO a }

-- | Run Redis commands against the standalone client.
--
-- Failures are classified like every other runner. After the client is
-- closed, a command reports 'RedisClientClosed'. A transport failure also
-- leaves the multiplexer dead, but it is not a close: later commands report
-- 'RedisTransportError' and the client does not reconnect.
runStandaloneClient
  :: StandaloneClient
  -> StandaloneCommandClient a
  -> IO (Either RedisClientError a)
runStandaloneClient client (StandaloneCommandClient action) =
  tryRedisClient (runReaderT action client)
    >>= either (fmap Left . standaloneFailure client) (pure . Right)

-- | A dead multiplexer is a transport failure unless the caller closed the
-- client (ADR-0007).
standaloneFailure :: StandaloneClient -> RedisClientError -> IO RedisClientError
standaloneFailure client failure =
  case failure of
    RedisTransportError cause
      | Just (MultiplexerDead _) <- fromException cause -> do
          closed <- readIORef (standaloneClosed client)
          pure $ if closed
            then RedisLifecycleError RedisClientClosed
            else failure
    _ -> pure failure

rethrowAsyncOr :: RedisClientError -> IO (Either RedisClientError a)
rethrowAsyncOr redisError =
  case redisError of
    RedisLifecycleError (RedisSetupFailure cause) -> check cause
    RedisLifecycleError (RedisCleanupFailure cause) -> check cause
    RedisLifecycleError (RedisActionCleanupFailure _ cause) -> check cause
    _ -> pure $ Left redisError
  where
    check cause =
      case fromException cause of
        Just async -> throwIO (async :: SomeAsyncException)
        Nothing    -> pure $ Left redisError

instance Functor StandaloneCommandClient where
  fmap f (StandaloneCommandClient r) = StandaloneCommandClient (fmap f r)

instance Applicative StandaloneCommandClient where
  pure = StandaloneCommandClient . pure
  StandaloneCommandClient f <*> StandaloneCommandClient r = StandaloneCommandClient (f <*> r)

instance Monad StandaloneCommandClient where
  StandaloneCommandClient r >>= f = StandaloneCommandClient (r >>= \a -> unStandaloneCommandClient (f a))

instance MonadIO StandaloneCommandClient where
  liftIO = StandaloneCommandClient . liftIO

instance MonadFail StandaloneCommandClient where
  fail = StandaloneCommandClient . liftIO . Prelude.fail

instance MonadReader StandaloneClient StandaloneCommandClient where
  ask = StandaloneCommandClient ask
  local f (StandaloneCommandClient r) = StandaloneCommandClient (local f r)

instance MonadThrow StandaloneCommandClient where
  throwM = liftIO . throwIO

instance MonadCatch StandaloneCommandClient where
  catch (StandaloneCommandClient r) handler =
    StandaloneCommandClient $
      catch r (unStandaloneCommandClient . handler)

-- | The standalone backend: send the frame through the multiplexer and throw
-- a failure as the 'RedisClientError' 'runStandaloneClient' would return.
instance RedisBackend StandaloneClient where
  runDescriptor client descriptor =
    tryRedisClient (submitCommand (standaloneMux client) frame)
      >>= either (throwIO <=< standaloneFailure client) pure
    where
      frame = encodeCommandBuilder (commandDescriptorFrame descriptor)

-- | A standalone client is its own environment, so the commands in
-- "Database.Redis.Env" run inside 'runStandaloneClient'.
instance HasRedis StandaloneClient where
  type RedisClientOf StandaloneClient = StandaloneClient
  redisClient = id

instance RedisCommands StandaloneCommandClient where
  interpretCommandDescriptor descriptor = do
    client <- ask
    liftIO $ runDescriptor client descriptor
