{-# LANGUAGE CPP                 #-}
{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RankNTypes          #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Connection setup shared by every client in this library.
--
-- 'boundConnector' is the one place a connection-setup deadline is applied.
-- It wraps a raw 'Connector' once, and authenticates inside the same
-- supervised attempt, so connect, TLS and authentication share one deadline.
-- The result is a 'BoundedConnector', which no public constructor accepts, so
-- a bounded connector cannot be bounded a second time.
--
-- Not re-exported from any non-@.Internal@ module, except for the names that
-- "Database.Redis.Connector" and "Database.Redis.Cluster.Client" list.
module Database.Redis.Internal.Connector
  ( -- * Connectors
    Connector
  , BoundedConnector
  , connectBounded
    -- * The setup decision point
  , ConnectionSetup (..)
  , boundConnector
    -- * Authentication
  , Authentication (..)
  , AuthenticationFailed (..)
  , RuntimeAuthenticationUnsupported (..)
  , authenticateConnection
  , clientLibraryName
  , clientLibraryVersion
    -- * Deadline supervision
  , ConnectionPhase (..)
  , ConnectionSupervisor (..)
  , ConnectionSetupException (..)
  , withConnectionTimeout
  , withConnectionTimeoutPhased
  , withConnectionTimeoutSupervised
  ) where

import           Control.Concurrent              (ThreadId, forkIOWithUnmask,
                                                  throwTo)
import           Control.Concurrent.STM          (TVar, atomically, check,
                                                  newTVarIO, orElse, readTVar,
                                                  registerDelay, retry,
                                                  writeTVar)
import           Control.Exception               (Exception (..),
                                                  SomeAsyncException,
                                                  SomeException, mask,
                                                  onException, throwIO, try)
import           Control.Monad                   (void)
import qualified Control.Monad.State             as State
import           Data.ByteString                 (ByteString)
import qualified Data.ByteString.Char8           as BS8
import           Data.IORef                      (atomicModifyIORef', newIORef)
import           Data.Maybe                      (isNothing)
import           Data.Typeable                   (Typeable)
import           Database.Redis.Client           (CleanupRegistrar,
                                                  Client (abort),
                                                  ConnectionPhase (..),
                                                  ConnectionStatus (..),
                                                  PhaseSetter)
import           Database.Redis.Cluster          (NodeAddress (..))
import           Database.Redis.Command          (CommandDescriptor (..),
                                                  CommandRoute (..),
                                                  executeCommandDescriptor)
import qualified Database.Redis.Command          as RedisCommand
import           Database.Redis.Command.Internal (ClientState (..),
                                                  RedisCommandClient (..))
import           Database.Redis.RedisError       (RedisClientError (..),
                                                  RedisFailure (..),
                                                  redisFailureFromException,
                                                  redisFailureToException)
import           Database.Redis.Resp             (RespData (..))

-- | A function that creates a connected client for a given node address.
-- Used throughout the cluster layer to establish connections on demand.
type Connector client = NodeAddress -> IO (client 'Connected)

-- | A connector whose every call already runs under one setup deadline and,
-- when configured, authenticates before returning. Only 'boundConnector'
-- builds one.
newtype BoundedConnector client = BoundedConnector (Connector client)

-- | Open one connection through a bounded connector.
connectBounded :: BoundedConnector client -> Connector client
connectBounded (BoundedConnector connector) = connector

-- | What every physical connection gets during setup.
data ConnectionSetup = ConnectionSetup
  { setupTimeoutSeconds :: !Int
    -- ^ Wall-clock deadline for connect, TLS and authentication together.
  , setupPhase          :: !ConnectionPhase
    -- ^ The phase reported if the raw connector is still running at the
    -- deadline.
  , setupAuthentication :: !(Maybe Authentication)
    -- ^ Credentials applied to the connection before it is returned.
  }

-- | Apply the setup deadline, and authentication when configured, to a raw
-- connector. This is the only place the library decides a setup deadline.
--
-- A transport that fails authentication or outlives the deadline is aborted
-- once and never returned.
boundConnector
  :: (Client client)
  => ConnectionSetup
  -> Connector client
  -> BoundedConnector client
boundConnector setup connector =
  BoundedConnector $
    withConnectionTimeoutSupervised (setupTimeoutSeconds setup)
      (setupPhase setup) $ \supervisor addr ->
        case setupAuthentication setup of
          Nothing -> connector addr
          Just authentication -> do
            conn <- connector addr
            cleanup <- registerConnectedTransport supervisor conn
            setConnectionPhase supervisor Authentication
            (authenticateConnection authentication addr conn >> return conn)
              `onException` cleanup

-- | Credentials a client applies once to every physical connection it opens,
-- before the connection is used for anything else (ADR-0011). That covers
-- the standalone client's connection and each connection an opt-in
-- reconnect opens, and every cluster connection used for topology
-- discovery, pooling, multiplexing or redirects.
--
-- Password authentication sends @AUTH password@. ACL authentication sends
-- @HELLO 2 AUTH username password@, explicitly retaining RESP2.
--
-- 'Show' redacts the credentials.
--
-- @since 0.3.0.0
data Authentication
  = Password !ByteString
    -- ^ The password of the default user.
  | ACL !ByteString !ByteString
    -- ^ An ACL user name and its password.
  deriving (Eq)

instance Show Authentication where
  show (Password _) = "Password <redacted>"
  show (ACL _ _)    = "ACL <redacted> <redacted>"

-- | Authentication failed for a physical connection. The server response and
-- credentials are intentionally omitted. It is classified as a
-- 'RedisTransportError', whether the connection was opened at construction
-- or by a reconnect.
--
-- @since 0.3.0.0
newtype AuthenticationFailed
  = AuthenticationFailed NodeAddress
  deriving (Eq, Show)

instance Exception AuthenticationFailed where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure AuthenticationFailed where
  redisFailure = RedisTransportError . toException

-- | Runtime @auth@ is unsupported on a multiplexed client, standalone or
-- cluster, because Redis credentials belong to a connection that every
-- caller shares and that the client may replace (ADR-0011). Configure
-- credentials in the client's config instead. A client reports it as the
-- cause of 'Database.Redis.RedisError.RedisUnsupportedOperation'.
--
-- @since 0.3.0.0
data RuntimeAuthenticationUnsupported
  = RuntimeAuthenticationUnsupported
  deriving (Eq, Show)

instance Exception RuntimeAuthenticationUnsupported

-- | The library name sent with @CLIENT SETINFO LIB-NAME@.
clientLibraryName :: ByteString
clientLibraryName = "hask-redis-mux"

-- | The library version sent with @CLIENT SETINFO LIB-VER@.
clientLibraryVersion :: ByteString
clientLibraryVersion = BS8.pack CURRENT_PACKAGE_VERSION

-- | Authenticate one connection, then name the library with
-- @CLIENT SETINFO@.
--
-- A rejected credential, or any synchronous failure while authenticating,
-- throws 'AuthenticationFailed' for the endpoint without the server
-- response or the credentials. Asynchronous exceptions are rethrown.
-- An error reply to @CLIENT SETINFO@, as from a server older than Redis 7.2,
-- is ignored.
authenticateConnection
  :: (Client client)
  => Authentication
  -> NodeAddress
  -> client 'Connected
  -> IO ()
authenticateConnection authentication addr conn = do
  outcome <- try $ State.evalStateT
    (unRedisCommandClient setupCommands)
    (ClientState conn BS8.empty)
  case outcome of
    Right True -> return ()
    Right False -> throwIO $ AuthenticationFailed addr
    Left (err :: SomeException) ->
      case fromException err of
        Just async -> throwIO (async :: SomeAsyncException)
        Nothing    -> throwIO $ AuthenticationFailed addr
  where
    setupCommands = do
      response <- authenticationCommand
      case response of
        RespError _ -> return False
        _ -> do
          -- Read the raw replies: an error reply here is not a failure.
          _ <- executeCommandDescriptor $
            setInfo ["LIB-NAME", clientLibraryName]
          _ <- executeCommandDescriptor $
            setInfo ["LIB-VER", clientLibraryVersion]
          return True
    setInfo attribute =
      CommandDescriptor (["CLIENT", "SETINFO"] ++ attribute) CommandKeyless
    authenticationCommand =
      case authentication of
        Password password ->
          RedisCommand.authenticatePassword password
        ACL username password ->
          RedisCommand.authenticateACL username password

-- | Hooks exposed to a production connector running under a deadline.
--
-- Register a connected transport before potentially blocking authentication.
-- If the deadline expires in that phase, the supervisor atomically claims and
-- aborts that transport while independently requesting worker cancellation.
data ConnectionSupervisor client = ConnectionSupervisor
  { setConnectionPhase         :: PhaseSetter
  , registerSetupCleanup       :: CleanupRegistrar
  , registerConnectedTransport :: client 'Connected -> IO (IO ())
  }

-- | A connection setup attempt exceeded its configured wall-clock deadline.
-- The endpoint and transport phase are retained without including connector
-- arguments or credentials.
data ConnectionSetupException = ConnectionSetupTimeout
  { connectionTimeoutPhase    :: !ConnectionPhase
  , connectionTimeoutEndpoint :: !NodeAddress
  , connectionTimeoutSeconds  :: !Int
  }
  deriving (Eq, Show, Typeable)

instance Exception ConnectionSetupException where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure ConnectionSetupException where
  redisFailure = RedisTransportError . toException

-- | Bound one complete connector action by a wall-clock deadline in seconds.
-- For the built-in plaintext connector this covers DNS, socket setup, and TCP
-- connect. For TLS it additionally covers certificate-store/context setup and
-- the TLS handshake.
withConnectionTimeout
  :: (Client client)
  => Int
  -> ConnectionPhase
  -> Connector client
  -> Connector client
withConnectionTimeout seconds phase connector =
  withConnectionTimeoutPhased seconds phase (const connector)

-- | Supervise a connector in a worker while it reports the active production
-- phase. Caller return at the deadline does not depend on asynchronous
-- interruption of that worker. A stop request is still sent so interruptible
-- setup unwinds and closes its owned resources promptly; any connection
-- returned after the deadline is abortively closed instead of escaping.
withConnectionTimeoutPhased
  :: (Client client)
  => Int
  -> ConnectionPhase
  -> (PhaseSetter -> Connector client)
  -> Connector client
withConnectionTimeoutPhased seconds initialPhase phasedConnector addr
  = withConnectionTimeoutSupervised seconds initialPhase
      (\supervisor ->
        phasedConnector (setConnectionPhase supervisor)) addr

-- | Supervise setup with both phase reporting and active ownership tracking.
-- The latter is required for authenticated setup: once a transport has been
-- created, register it before AUTH so expiry can abort the socket immediately.
withConnectionTimeoutSupervised
  :: (Client client)
  => Int
  -> ConnectionPhase
  -> (ConnectionSupervisor client -> Connector client)
  -> Connector client
withConnectionTimeoutSupervised seconds initialPhase supervisedConnector addr
  | seconds <= 0 =
      throwIO $ ConnectionSetupTimeout initialPhase addr seconds
  | otherwise = mask $ \restore -> do
      state <- newTVarIO $ AttemptRunning Nothing
      phase <- newTVarIO initialPhase
      worker <- forkIOWithUnmask $ \unmask -> do
        let supervisor = ConnectionSupervisor
              { setConnectionPhase = atomically . writeTVar phase
              , registerSetupCleanup = registerAttemptCleanup state
              , registerConnectedTransport =
                  registerAttemptTransport state
              }
        outcome <- try $ unmask $ supervisedConnector supervisor addr
        disposition <- atomically $ do
          current <- readTVar state
          case current of
            AttemptRunning _ -> do
              writeTVar state $ AttemptFinished outcome
              return $ AttemptDelivered $ case outcome of
                Left _  -> attemptCleanup current
                Right _ -> Nothing
            AttemptExpired discardLate ->
              return $ if discardLate
                then AttemptDiscarded
                else AttemptAlreadyCleaned
            AttemptFinished _ -> return AttemptDiscarded
        case (disposition, outcome) of
          (AttemptDiscarded, Right conn) -> abort conn
          (AttemptDelivered cleanup, _)  ->
            mapM_ requestCleanup cleanup
          _ -> return ()
      timer <- registerDelay $ secondsToMicroseconds seconds
      outcome <- restore (awaitAttempt state phase timer)
        `onException` abandonAttempt state worker
      case outcome of
        AttemptCompleted (Right conn) -> return conn
        AttemptCompleted (Left err)   -> throwIO err
        AttemptDeadline expiredPhase owned -> do
          mapM_ requestCleanup owned
          requestWorkerStop worker
          throwIO $ ConnectionSetupTimeout expiredPhase addr seconds

data AttemptState client
  = AttemptRunning (Maybe (IO ()))
  | AttemptFinished (Either SomeException (client 'Connected))
  | AttemptExpired Bool

data AttemptOutcome client
  = AttemptCompleted (Either SomeException (client 'Connected))
  | AttemptDeadline ConnectionPhase (Maybe (IO ()))

data AttemptDisposition
  = AttemptDelivered (Maybe (IO ()))
  | AttemptDiscarded
  | AttemptAlreadyCleaned

attemptCleanup :: AttemptState client -> Maybe (IO ())
attemptCleanup (AttemptRunning cleanup) = cleanup
attemptCleanup _                        = Nothing

data SetupWorkerCancelled = SetupWorkerCancelled
  deriving (Show, Typeable)

instance Exception SetupWorkerCancelled

awaitAttempt
  :: TVar (AttemptState client)
  -> TVar ConnectionPhase
  -> TVar Bool
  -> IO (AttemptOutcome client)
awaitAttempt state phase timer = atomically $
  awaitFinished `orElse` awaitDeadline
  where
    awaitFinished = do
      current <- readTVar state
      case current of
        AttemptFinished outcome -> return $ AttemptCompleted outcome
        _                       -> retry
    awaitDeadline = do
      expired <- readTVar timer
      check expired
      currentPhase <- readTVar phase
      current <- readTVar state
      case current of
        AttemptRunning owned -> do
          writeTVar state $ AttemptExpired $ isNothing owned
          return $ AttemptDeadline currentPhase owned
        _ -> retry

abandonAttempt
  :: (Client client)
  => TVar (AttemptState client)
  -> ThreadId
  -> IO ()
abandonAttempt state worker = do
  cleanup <- atomically $ do
    current <- readTVar state
    let (discardLate, transport) = case current of
          AttemptRunning currentOwned ->
            (isNothing currentOwned, currentOwned)
          AttemptFinished (Right conn) -> (False, Just $ abort conn)
          _                            -> (True, Nothing)
    writeTVar state $ AttemptExpired discardLate
    return transport
  mapM_ requestCleanup cleanup
  requestWorkerStop worker

registerAttemptTransport
  :: (Client client)
  => TVar (AttemptState client)
  -> client 'Connected
  -> IO (IO ())
registerAttemptTransport state conn = do
  registerAttemptCleanup state $ abort conn

registerAttemptCleanup
  :: TVar (AttemptState client)
  -> IO ()
  -> IO (IO ())
registerAttemptCleanup state cleanup = do
  finalized <- newIORef False
  let cleanupOnce = do
        shouldRun <- atomicModifyIORef' finalized $ \done ->
          (True, not done)
        if shouldRun then cleanup else return ()
  expired <- atomically $ do
    current <- readTVar state
    case current of
      AttemptRunning _ -> do
        writeTVar state $ AttemptRunning $ Just cleanupOnce
        return False
      AttemptExpired _ -> do
        writeTVar state $ AttemptExpired False
        return True
      AttemptFinished _ -> return True
  if expired
    then do
      requestCleanup cleanupOnce
      throwIO SetupWorkerCancelled
    else return cleanupOnce

requestWorkerStop :: ThreadId -> IO ()
requestWorkerStop worker = void $ forkIOWithUnmask $ \_ ->
  throwTo worker SetupWorkerCancelled

requestCleanup :: IO () -> IO ()
requestCleanup cleanup = void $ forkIOWithUnmask $ \unmask ->
  void (try (unmask cleanup) :: IO (Either SomeException ()))

secondsToMicroseconds :: Int -> Int
secondsToMicroseconds seconds =
  fromInteger $ min (toInteger (maxBound :: Int)) (toInteger seconds * 1000000)
