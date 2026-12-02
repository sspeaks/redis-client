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
--       Redis.set \"key\" \"value\"
--       Redis.get \"key\"
--     print (result :: Either RedisClientError (Maybe ByteString))
-- @
--
-- @since 0.1.0.0
module Database.Redis.Standalone
  ( -- * Configuration
    StandaloneConfig (..)
  , defaultStandaloneConfig
    -- * Credentials
  , Authentication (..)
  , AuthenticationFailed (..)
  , RuntimeAuthenticationUnsupported (..)
    -- * Opt-in reconnect
  , StandaloneReconnect (..)
  , defaultStandaloneReconnect
  , reconnectBackoffDelays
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
    -- * Failures
  , isConnectionLost
  ) where

import           Control.Concurrent                  (threadDelay)
import           Control.Concurrent.MVar             (MVar, modifyMVar, newMVar)
import           Control.Exception                   (SomeAsyncException,
                                                      SomeException, bracket,
                                                      fromException, mask,
                                                      onException, throwIO,
                                                      toException, try)
import           Control.Monad                       ((<=<))
import           Control.Monad.Catch                 (MonadCatch (..),
                                                      MonadThrow (..))
import           Control.Monad.IO.Class              (MonadIO (..))
import           Control.Monad.Reader                (MonadReader (..), ReaderT,
                                                      runReaderT)
import           Data.IORef                          (IORef, atomicModifyIORef',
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
import           Database.Redis.Internal.Connector   (Authentication (..),
                                                      AuthenticationFailed (..),
                                                      ConnectionPhase (ConnectorSetup),
                                                      ConnectionSetup (..),
                                                      RuntimeAuthenticationUnsupported (..),
                                                      boundConnector,
                                                      connectBounded)
import           Database.Redis.Internal.Multiplexer (Multiplexer,
                                                      MultiplexerException (..),
                                                      createMultiplexerFromConnector,
                                                      destroyMultiplexer,
                                                      isMultiplexerAlive,
                                                      submitCommand)
import           Database.Redis.RedisError           (RedisClientError (..),
                                                      RedisLifecycleFailure (..),
                                                      tryRedisClient)


-- | Configuration for a standalone Redis client.
data StandaloneConfig client = StandaloneConfig
  { standaloneNodeAddress       :: !NodeAddress       -- ^ Redis node to connect to.
  , standaloneConnector         :: !(Connector client) -- ^ Connection factory (plaintext or TLS).
  , standaloneConnectionTimeout :: !Int               -- ^ Setup deadline in seconds for connecting, including TLS (default: 5). Pass an untimed connector; the client applies this deadline once.
  , standaloneReconnect         :: !(Maybe StandaloneReconnect)
    -- ^ Opt-in reconnect after a transport failure (default: 'Nothing', no
    -- reconnect). See 'StandaloneReconnect'.
  , standaloneAuthentication    :: !(Maybe Authentication)
    -- ^ Credentials the client authenticates with on every connection it
    -- opens, before the first command: when it is created and after each
    -- reconnect (default: 'Nothing', no authentication). Authentication
    -- runs within 'standaloneConnectionTimeout'. A rejected credential fails
    -- with 'AuthenticationFailed'. Runtime 'Database.Redis.Command.auth' is
    -- rejected on a standalone client (ADR-0011).
    --
    -- @since 0.3.0.0
  }

-- | Opt-in reconnect policy for a standalone client (ADR-0009).
--
-- Without it, a standalone client whose connection fails stays dead
-- (ADR-0007). With it, the client replaces a dead connection, but only
-- between commands:
--
-- * The command that saw the failure still returns
--   @Left ('RedisTransportError' _)@. Nothing is retried, so the caller still
--   learns that a write may or may not have run.
-- * The next command that finds the connection dead reconnects before it
--   runs. Concurrent callers wait for that one reconnect; the dead transport
--   is closed exactly once.
-- * The first attempt is immediate. Each later attempt waits
--   'reconnectBaseDelay', doubling after each failure up to
--   'reconnectMaxDelay' (see 'reconnectBackoffDelays'). Callers wait while
--   the attempts run.
-- * If 'reconnectMaxAttempts' attempts fail, the reconnecting command returns
--   the last connection failure and the client stays dead: later commands
--   return 'RedisTransportError', as a client without this option does,
--   until it is closed.
-- * Cancellation never reconnects, and 'closeStandaloneClient' stays
--   terminal: later commands return 'RedisClientClosed'.
--
-- @since 0.3.0.0
data StandaloneReconnect = StandaloneReconnect
  { reconnectBaseDelay   :: !Int
    -- ^ Microseconds before the second attempt; doubles after each failure.
  , reconnectMaxDelay    :: !Int
    -- ^ Upper bound, in microseconds, on the delay between attempts.
  , reconnectMaxAttempts :: !Int
    -- ^ Connection attempts per outage before the client stays dead.
  }
  deriving (Eq, Show)

-- | 100 ms base delay, 5 s maximum delay, 10 attempts: about 21 s of
-- retrying before the client gives up.
--
-- @
-- import Database.Redis ( PlainTextClient
--                       , StandaloneConfig (..)
--                       , defaultStandaloneConfig
--                       , defaultStandaloneReconnect )
--
-- reconnectingConfig :: StandaloneConfig PlainTextClient
-- reconnectingConfig =
--   defaultStandaloneConfig
--     { standaloneReconnect = Just defaultStandaloneReconnect }
-- @
defaultStandaloneReconnect :: StandaloneReconnect
defaultStandaloneReconnect = StandaloneReconnect
  { reconnectBaseDelay   = 100000
  , reconnectMaxDelay    = 5000000
  , reconnectMaxAttempts = 10
  }

-- | The delays, in microseconds, before the second and each later attempt.
--
-- >>> reconnectBackoffDelays (StandaloneReconnect 100 1000 6)
-- [100,200,400,800,1000]
reconnectBackoffDelays :: StandaloneReconnect -> [Int]
reconnectBackoffDelays policy =
  take (reconnectMaxAttempts policy - 1) $ iterate double (bound base)
  where
    maxDelay = max 0 (reconnectMaxDelay policy)
    base = max 0 (reconnectBaseDelay policy)
    bound = min maxDelay
    double delay
      | delay > maxDelay `div` 2 = maxDelay
      | otherwise = delay * 2

-- | Default configuration connecting to @localhost:6379@ over plaintext with
-- 1 multiplexer, a 5-second connection deadline and no reconnect.
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- defaultExample :: IO (Either RedisClientError (Maybe ByteString))
-- defaultExample =
--   runRedis defaultStandaloneConfig $ do
--     Redis.set \"key\" \"value\"
--     Redis.get \"key\"
-- @
defaultStandaloneConfig :: StandaloneConfig PlainTextClient
defaultStandaloneConfig = StandaloneConfig
  { standaloneNodeAddress      = NodeAddress "localhost" 6379
  , standaloneConnector        = clusterPlaintextConnector
  , standaloneConnectionTimeout = defaultStandaloneConnectionTimeout
  , standaloneReconnect        = Nothing
  , standaloneAuthentication   = Nothing
  }

defaultStandaloneConnectionTimeout :: Int
defaultStandaloneConnectionTimeout = 5

-- | A standalone Redis client backed by a multiplexer.
data StandaloneClient = StandaloneClient
  { standaloneMux         :: !(IORef Multiplexer)
    -- ^ The current multiplexer. Only an opt-in reconnect replaces it.
  , standaloneClosed      :: !(IORef Bool)
    -- ^ Set once 'closeStandaloneClient' runs. It tells a user close apart
    -- from a transport failure, which also leaves the multiplexer dead.
  , standaloneReconnector :: !(Maybe Reconnector)
  }

-- | Replaces a dead multiplexer when the client opted in to reconnecting.
data Reconnector = Reconnector
  { reconnectorPolicy  :: !StandaloneReconnect
  , reconnectorConnect :: !(IO Multiplexer)
  , reconnectorState   :: !(MVar ReconnectState)
    -- ^ Held while reconnecting, so concurrent callers reconnect once.
  }

data ReconnectState
  = ReconnectAvailable
  | ReconnectExhausted
    -- ^ The attempts ran out; the client stays dead until closed.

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
    , standaloneConnectionTimeout = defaultStandaloneConnectionTimeout
    , standaloneReconnect = Nothing
    , standaloneAuthentication = Nothing
    }

-- | Create a standalone client from a 'StandaloneConfig'. Connecting, and
-- authenticating with 'standaloneAuthentication' when set, is bounded by
-- 'standaloneConnectionTimeout'; a connector still running at the deadline
-- fails with 'Database.Redis.Connector.ConnectionSetupTimeout'. Every
-- reconnect opens its connection the same way.
createStandaloneClientFromConfig
  :: (Client client)
  => StandaloneConfig client
  -> IO StandaloneClient
createStandaloneClientFromConfig config = do
  -- The reconnector opens connections through this same action, so a
  -- reconnected connection is authenticated before its first command.
  let connectMux = createMultiplexerFromConnector
        (connectBounded $ boundConnector setup $ standaloneConnector config)
        (standaloneNodeAddress config)
  mux <- connectMux
  newStandaloneClient mux
    ((\policy -> (policy, connectMux)) <$> standaloneReconnect config)
  where
    setup = ConnectionSetup
      { setupTimeoutSeconds = standaloneConnectionTimeout config
      , setupPhase = ConnectorSetup
      , setupAuthentication = standaloneAuthentication config
      }

newStandaloneClient
  :: Multiplexer
  -> Maybe (StandaloneReconnect, IO Multiplexer)
  -> IO StandaloneClient
newStandaloneClient mux reconnectSetup =
  (do
    muxRef <- newIORef mux
    closed <- newIORef False
    reconnector <- traverse newReconnector reconnectSetup
    return $ StandaloneClient muxRef closed reconnector)
    `onException` closeStandaloneMux mux
  where
    newReconnector (policy, connectMux) =
      Reconnector policy connectMux <$> newMVar ReconnectAvailable

-- | Close the standalone client, destroying the underlying multiplexer.
-- The owned plaintext or TLS transport is closed exactly once. Closure is
-- terminal and idempotent; later commands fail with 'RedisClientClosed'
-- instead of reconnecting.
--
-- Consider using 'withStandaloneClient' instead for automatic cleanup.
closeStandaloneClient :: StandaloneClient -> IO ()
closeStandaloneClient client = do
  -- Set the flag before reading the multiplexer: a reconnect installs its
  -- multiplexer before checking the flag, so one of the two closes it.
  atomicModifyIORef' (standaloneClosed client) $ const (True, ())
  readIORef (standaloneMux client) >>= closeStandaloneMux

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
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runStandaloneClient
--                       , withStandaloneClient )
-- import qualified Database.Redis as Redis
--
-- bracketExample :: IO (Either RedisClientError (Maybe ByteString))
-- bracketExample =
--   withStandaloneClient defaultStandaloneConfig $ \\client ->
--     runStandaloneClient client $ do
--       Redis.set \"key\" \"value\"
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
--
-- import Database.Redis ( ByteString
--                       , RedisClientError (..)
--                       , defaultStandaloneConfig
--                       , runRedis )
-- import qualified Database.Redis as Redis
--
-- runRedisExample :: IO (Either RedisClientError (Maybe ByteString))
-- runRedisExample =
--   runRedis defaultStandaloneConfig $ do
--     Redis.set \"key\" \"value\"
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
-- 'RedisTransportError' and the client does not reconnect, unless it opted
-- in with 'standaloneReconnect'.
runStandaloneClient
  :: StandaloneClient
  -> StandaloneCommandClient a
  -> IO (Either RedisClientError a)
runStandaloneClient client (StandaloneCommandClient action) =
  tryRedisClient (runReaderT action client)
    >>= either (fmap Left . standaloneFailure client) (pure . Right)

-- | Whether a command failed because the client lost its connection to
-- Redis: the transport failed, and the client did not close it.
--
-- A standalone client without 'standaloneReconnect' stays disconnected
-- after such a failure, and every later command fails the same way
-- (ADR-0007); create a new client to reconnect. A client the caller closed
-- reports 'RedisClientClosed' instead, for which this is 'False'.
isConnectionLost :: RedisClientError -> Bool
isConnectionLost (RedisTransportError cause)
  | Just (MultiplexerDead _) <- fromException cause = True
isConnectionLost _ = False

-- | A dead multiplexer is a transport failure unless the caller closed the
-- client (ADR-0007).
standaloneFailure :: StandaloneClient -> RedisClientError -> IO RedisClientError
standaloneFailure client failure
  | isConnectionLost failure = do
      closed <- readIORef (standaloneClosed client)
      pure $ if closed
        then RedisLifecycleError RedisClientClosed
        else failure
  | otherwise = pure failure

-- | The multiplexer a command runs on. An opted-in client replaces a dead
-- one first; any other client runs on what it has.
currentMultiplexer :: StandaloneClient -> IO Multiplexer
currentMultiplexer client = do
  mux <- readIORef (standaloneMux client)
  case standaloneReconnector client of
    Nothing -> return mux
    Just reconnector -> do
      alive <- isMultiplexerAlive mux
      if alive then return mux else reconnect client reconnector

-- | Replace the dead multiplexer, once for all callers waiting on the lock.
-- Returns the multiplexer to run on: a new one, or the dead one when the
-- client is closed or gave up. Throws the last connection failure when this
-- caller used up the attempts.
reconnect :: StandaloneClient -> Reconnector -> IO Multiplexer
reconnect client reconnector = do
  outcome <- modifyMVar (reconnectorState reconnector) $ \state -> do
    current <- readIORef (standaloneMux client)
    alive <- isMultiplexerAlive current
    closed <- readIORef (standaloneClosed client)
    case state of
      _ | alive || closed -> return (state, Right current)
      ReconnectExhausted -> return (state, Right current)
      ReconnectAvailable -> do
        -- Destroying is idempotent, so a racing close is harmless.
        closeStandaloneMux current
        attempt current Nothing attempts
  either throwIO return outcome
  where
    policy = reconnectorPolicy reconnector
    -- The first attempt is immediate; each later one waits its backoff.
    attempts = take (reconnectMaxAttempts policy)
      (Nothing : map Just (reconnectBackoffDelays policy))
    attempt dead lastFailure [] =
      return (ReconnectExhausted, maybe (Right dead) Left lastFailure)
    attempt dead _ (delay : rest) = do
      mapM_ threadDelay delay
      closed <- readIORef (standaloneClosed client)
      if closed
        then return (ReconnectAvailable, Right dead)
        else mask $ \restore -> do
          connected <- try $ restore $ reconnectorConnect reconnector
          case connected of
            Left (failure :: SomeException)
              | Just async <- fromException failure ->
                  throwIO (async :: SomeAsyncException)
              | otherwise -> restore $ attempt dead (Just failure) rest
            Right mux -> do
              atomicModifyIORef' (standaloneMux client) $ const (mux, ())
              closedSince <- readIORef (standaloneClosed client)
              if closedSince then closeStandaloneMux mux else return ()
              return (ReconnectAvailable, Right mux)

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
    tryRedisClient (currentMultiplexer client >>= (`submitCommand` frame))
      >>= either (throwIO <=< standaloneFailure client) pure
    where
      frame = encodeCommandBuilder (commandDescriptorFrame descriptor)

-- | A standalone client is its own environment, so the commands in
-- "Database.Redis.Env" run inside 'runStandaloneClient'.
instance HasRedis StandaloneClient where
  type RedisClientOf StandaloneClient = StandaloneClient
  redisClient = id

-- | Runtime 'auth' is rejected (ADR-0011): the connection is shared by every
-- caller and a reconnect replaces it. Set 'standaloneAuthentication' instead.
instance RedisCommands StandaloneCommandClient where
  interpretCommandDescriptor descriptor = do
    client <- ask
    liftIO $ runDescriptor client descriptor
  auth _ _ = liftIO $ throwIO $ RedisLifecycleError $
    RedisUnsupportedOperation $
      toException RuntimeAuthenticationUnsupported
