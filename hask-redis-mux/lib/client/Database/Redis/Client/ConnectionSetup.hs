module Database.Redis.Client.ConnectionSetup
  ( ConnectionPhase (..)
  , PhaseSetter
  , CleanupRegistrar
  , PlaintextSetupOperations (..)
  , TLSSetupOperations (..)
  , runPlaintextSetup
  , runTLSSetup
  ) where

import           Control.Exception  (IOException, finally, mask, onException,
                                     throwIO, try)
import           Data.List.NonEmpty (NonEmpty (..))

-- | The production connection phase active when a setup deadline expires.
data ConnectionPhase
  = DNSResolution
  | SocketCreation
  | SocketConfiguration
  | TCPConnection
  | TLSContextCreation
  | TLSHandshake
  | Authentication
  | PlaintextConnectionSetup
  | TLSConnectionSetup
  | ConnectorSetup
    -- ^ A connector of unknown transport, which reports no finer phase, was
    -- still running.
  deriving (Eq, Show)

type PhaseSetter = ConnectionPhase -> IO ()
type CleanupRegistrar = IO () -> IO (IO ())

data PlaintextSetupOperations socket address connected = PlaintextSetupOperations
  { plaintextResolve         :: IO (NonEmpty address)
    -- ^ Every address of the host, in the order to try them.
  , plaintextOpenSocket      :: IO socket
  , plaintextConfigureSocket :: socket -> IO ()
  , plaintextConnectSocket   :: socket -> address -> IO ()
  , plaintextCloseSocket     :: socket -> IO ()
  , plaintextConnected       :: socket -> address -> IO () -> connected
  }

data TLSSetupOperations socket address store context connected = TLSSetupOperations
  { tlsResolve         :: IO (NonEmpty address)
    -- ^ Every address of the host, in the order to try them.
  , tlsOpenSocket      :: IO socket
  , tlsConfigureSocket :: socket -> IO ()
  , tlsConnectSocket   :: socket -> address -> IO ()
  , tlsCloseSocket     :: socket -> IO ()
  , tlsLoadStore       :: IO store
  , tlsCreateContext   :: socket -> store -> IO context
  , tlsCloseContext    :: context -> IO ()
  , tlsRunHandshake    :: context -> IO ()
  , tlsConnected       :: socket -> address -> context -> IO () -> connected
  }

runPlaintextSetup
  :: PhaseSetter
  -> CleanupRegistrar
  -> PlaintextSetupOperations socket address connected
  -> IO connected
runPlaintextSetup setPhase registerCleanup operations =
  mask $ \restore -> do
    setPhase DNSResolution
    addresses <- restore $ plaintextResolve operations
    (sock, address, cleanup) <-
      connectFirst restore setPhase registerCleanup SocketOperations
        { openSocket = plaintextOpenSocket operations
        , configureSocket = plaintextConfigureSocket operations
        , connectSocket = plaintextConnectSocket operations
        , closeSocket = plaintextCloseSocket operations
        }
        addresses
    return $ plaintextConnected operations sock address cleanup

runTLSSetup
  :: PhaseSetter
  -> CleanupRegistrar
  -> TLSSetupOperations socket address store context connected
  -> IO connected
runTLSSetup setPhase registerCleanup operations =
  mask $ \restore -> do
    setPhase DNSResolution
    addresses <- restore $ tlsResolve operations
    (sock, address, socketCleanup) <-
      connectFirst restore setPhase registerCleanup SocketOperations
        { openSocket = tlsOpenSocket operations
        , configureSocket = tlsConfigureSocket operations
        , connectSocket = tlsConnectSocket operations
        , closeSocket = tlsCloseSocket operations
        }
        addresses
    restore (do
      setPhase TLSContextCreation
      store <- tlsLoadStore operations
      context <- tlsCreateContext operations sock store
      contextCleanup <- registerCleanup $
        tlsCloseContext operations context `finally` socketCleanup
      (do
          setPhase TLSHandshake
          tlsRunHandshake operations context
          return $
            tlsConnected operations sock address context contextCleanup)
        `onException` contextCleanup)
      `onException` socketCleanup

data SocketOperations socket address = SocketOperations
  { openSocket      :: IO socket
  , configureSocket :: socket -> IO ()
  , connectSocket   :: socket -> address -> IO ()
  , closeSocket     :: socket -> IO ()
  }

-- | Connect to the first address that accepts. An address that refuses, or is
-- reported unreachable, has its socket closed before the next one is tried;
-- when none accepts, the last failure is thrown. All addresses share the
-- caller's deadline.
--
-- Call this with asynchronous exceptions masked, passing the function that
-- restores them.
connectFirst
  :: (forall a. IO a -> IO a)
  -> PhaseSetter
  -> CleanupRegistrar
  -> SocketOperations socket address
  -> NonEmpty address
  -> IO (socket, address, IO ())
connectFirst restore setPhase registerCleanup operations = go
  where
    go (address :| others) = do
      setPhase SocketCreation
      sock <- restore $ openSocket operations
      cleanup <- registerCleanup $ closeSocket operations sock
      result <- restore (do
        setPhase SocketConfiguration
        configureSocket operations sock
        setPhase TCPConnection
        try $ connectSocket operations sock address)
        `onException` cleanup
      case (result, others) of
        (Right (), _) -> return (sock, address, cleanup)
        (Left (_ :: IOException), next : rest) -> cleanup >> go (next :| rest)
        (Left failure, []) -> cleanup >> throwIO failure
