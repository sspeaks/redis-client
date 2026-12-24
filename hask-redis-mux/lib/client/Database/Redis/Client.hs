{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE OverloadedStrings #-}

-- | TCP and TLS transport layer for Redis connections.
--
-- The 'Client' typeclass uses a type-level 'ConnectionStatus' parameter to enforce
-- connection state at compile time: you can only 'send' and 'receive' on a
-- @client \'Connected@, and only 'connect' a @client \'NotConnected@. This prevents
-- use-after-close and send-before-connect bugs statically.
--
-- @since 0.1.0.0
module Database.Redis.Client
  ( Client (..)
  , CleanupRegistrar
  , ConnectionPhase (..)
  , PhaseSetter
  , connectPlaintextWithCleanup
  , connectPlaintextWithPhases
  , connectTLSWithCleanup
  , connectTLSWithPhases
  , serve
  , PlainTextClient (NotConnectedPlainTextClient)
  , TLSClient (NotConnectedTLSClient, NotConnectedTLSClientWithHostname, TLSTunnel)
  , ConnectionStatus (..)
  ) where

import           Control.Concurrent                    (forkIO, newEmptyMVar,
                                                        putMVar, takeMVar)
import           Control.Concurrent.Async              (cancel, waitEitherCatch,
                                                        withAsync)
import           Control.Exception                     (IOException, bracket,
                                                        catch, finally, throwIO,
                                                        try)
import           Control.Monad                         (void)
import           Control.Monad.IO.Class
import qualified Data.ByteString                       as BS
import qualified Data.ByteString.Lazy                  as LBS
import           Data.Default.Class                    (def)
import           Data.IORef                            (atomicModifyIORef',
                                                        newIORef)
import           Data.IP                               (toHostAddress)
import           Data.Kind                             (Type)
import           Data.List                             (unsnoc)
import           Data.List.NonEmpty                    (NonEmpty (..), nonEmpty)
import           Data.Word                             (Word32)
import           Database.Redis.Client.ConnectionSetup (CleanupRegistrar,
                                                        ConnectionPhase (..),
                                                        PhaseSetter,
                                                        PlaintextSetupOperations (..),
                                                        TLSSetupOperations (..),
                                                        runPlaintextSetup,
                                                        runTLSSetup)
import           Database.Redis.Client.TLSConfig       (parseTLSVerificationBypass,
                                                        tlsInsecureEnvironmentVariable,
                                                        validateServerCertificate)
import           Network.Socket                        (AddrInfo (..),
                                                        Family (AF_INET),
                                                        HostAddress,
                                                        SockAddr (SockAddrInet),
                                                        Socket,
                                                        SocketOption (..),
                                                        SocketType (Stream),
                                                        defaultHints,
                                                        defaultProtocol,
                                                        getAddrInfo,
                                                        setSocketOption, socket,
                                                        tupleToHostAddress)
import qualified Network.Socket                        as S
import           Network.Socket.ByteString             (recv, sendMany)
import           Network.Socket.ByteString.Lazy        (sendAll)
import           Network.TLS                           (ClientHooks (..),
                                                        ClientParams (..),
                                                        Context, Shared (..),
                                                        Supported (..),
                                                        Version (..), bye,
                                                        contextNew,
                                                        defaultParamsClient,
                                                        handshake, recvData,
                                                        sendData)
import           Network.TLS.Extra                     (ciphersuite_strong)
import           Prelude                               hiding (getContents)
import           System.Environment                    (lookupEnv)
import           System.IO                             (BufferMode (LineBuffering),
                                                        hFlush, hPutStrLn,
                                                        hSetBuffering, stderr,
                                                        stdout)
import           System.Timeout                        (timeout)
import           System.X509.Unix                      (getSystemCertificateStore)
import           Text.Printf                           (printf)
import           Text.Read                             (readMaybe)

receiveTimeoutMicroseconds :: Int
receiveTimeoutMicroseconds = 300 * 1000000

-- | Connection lifecycle phase, used as a DataKinds-promoted type parameter
-- to statically track whether a client is connected.
data ConnectionStatus = Connected | NotConnected | Server

-- | Transport abstraction indexed by 'ConnectionStatus'. The type parameter
-- ensures that 'send' and 'receive' can only be called on a connected client,
-- and 'connect' can only be called on a not-yet-connected client.
class Client (client :: ConnectionStatus -> Type) where
  connect :: (MonadIO m) => client 'NotConnected -> m (client 'Connected)
  close :: (MonadIO m) => client 'Connected -> m ()
  -- | Abort a failed or timed-out setup without graceful protocol shutdown.
  abort :: (MonadIO m) => client 'Connected -> m ()
  abort = close
  send :: (MonadIO m) => client 'Connected -> LBS.ByteString -> m ()
  -- | Send multiple strict ByteString chunks via vectored I/O (writev).
  -- Default implementation falls back to 'send' with lazy concatenation.
  -- PlainTextClient overrides with sendMany for zero-copy vectored I/O.
  sendChunks :: (MonadIO m) => client 'Connected -> [BS.ByteString] -> m ()
  sendChunks conn chunks = send conn (LBS.fromChunks chunks)
  receive :: (MonadIO m, MonadFail m) => client 'Connected -> m BS.ByteString
  -- | The phase a connection-setup timeout reports for this transport when
  -- no finer phase is known: 'PlaintextConnectionSetup' for
  -- 'PlainTextClient', 'TLSConnectionSetup' for 'TLSClient'. Other
  -- transports default to 'ConnectorSetup'.
  connectionSetupPhase :: proxy client -> ConnectionPhase
  connectionSetupPhase _ = ConnectorSetup

-- | Plain TCP client. Construct with 'NotConnectedPlainTextClient' providing
-- a hostname and optional port (defaults to 6379).
data PlainTextClient (a :: ConnectionStatus) where
  NotConnectedPlainTextClient :: String -> Maybe Int -> PlainTextClient 'NotConnected
  ConnectedPlainTextClient :: String -> Word32 -> Socket -> IO () -> PlainTextClient 'Connected

instance Client PlainTextClient where
  connectionSetupPhase _ = PlaintextConnectionSetup
  connect :: (MonadIO m) => PlainTextClient 'NotConnected -> m (PlainTextClient 'Connected)
  connect (NotConnectedPlainTextClient hostname port) =
    liftIO $ connectPlaintextWithPhases (const $ return ()) hostname port

  close :: (MonadIO m) => PlainTextClient 'Connected -> m ()
  close (ConnectedPlainTextClient _ _ _ cleanup) = liftIO cleanup

  abort (ConnectedPlainTextClient _ _ _ cleanup) = liftIO cleanup

  send :: (MonadIO m) => PlainTextClient 'Connected -> LBS.ByteString -> m ()
  send (ConnectedPlainTextClient _ _ sock _) dat = liftIO $ sendAll sock dat

  sendChunks :: (MonadIO m) => PlainTextClient 'Connected -> [BS.ByteString] -> m ()
  sendChunks (ConnectedPlainTextClient _ _ sock _) chunks = liftIO $ sendMany sock chunks

  receive :: (MonadIO m, MonadFail m) => PlainTextClient 'Connected -> m BS.ByteString
  receive (ConnectedPlainTextClient _ _ sock _) = do
    -- Post-connect receive deadline; independent of PoolConfig.connectionTimeout.
    val <- liftIO $ timeout receiveTimeoutMicroseconds $ recv sock 16384
    case val of
      Nothing -> fail "recv socket timeout (plaintext)"
      Just v  -> return v

-- | TLS-encrypted client. Construct with 'NotConnectedTLSClient' (hostname + optional port,
-- defaults to 6380) or 'NotConnectedTLSClientWithHostname' when the TLS certificate
-- hostname differs from the connection address (common in cluster mode).
-- Set @REDIS_CLIENT_TLS_INSECURE=1@ to skip certificate validation.
data TLSClient (a :: ConnectionStatus) where
  NotConnectedTLSClient :: String -> Maybe Int -> TLSClient 'NotConnected
  -- | TLS client with separate hostname for certificate validation
  -- This is useful for cluster mode where CLUSTER SLOTS returns IP addresses
  -- but we need to use the original hostname for TLS certificate validation
  NotConnectedTLSClientWithHostname :: String -> String -> Maybe Int -> TLSClient 'NotConnected
  ConnectedTLSClient :: String -> Word32 -> Socket -> Context -> IO () -> TLSClient 'Connected
  TLSTunnel :: TLSClient 'Connected -> TLSClient 'Server

instance Client TLSClient where
  connectionSetupPhase _ = TLSConnectionSetup
  connect :: (MonadIO m) => TLSClient 'NotConnected -> m (TLSClient 'Connected)
  connect (NotConnectedTLSClient hostname port) =
    liftIO $ connectTLSWithPhases (const $ return ()) hostname hostname port

  connect (NotConnectedTLSClientWithHostname certHostname targetAddress port) =
    liftIO $ connectTLSWithPhases
      (const $ return ()) certHostname targetAddress port

  close :: (MonadIO m) => TLSClient 'Connected -> m ()
  close (ConnectedTLSClient _ _ _ ctx cleanup) =
    liftIO $ bye ctx `finally` cleanup

  abort (ConnectedTLSClient _ _ _ _ cleanup) = liftIO cleanup

  send :: (MonadIO m) => TLSClient 'Connected -> LBS.ByteString -> m ()
  send (ConnectedTLSClient _ _ _ ctx _) dat = liftIO $ sendData ctx dat

  receive :: (MonadIO m, MonadFail m) => TLSClient 'Connected -> m BS.ByteString
  receive (ConnectedTLSClient _ _ _ ctx _) = do
    -- Post-connect receive deadline; independent of PoolConfig.connectionTimeout.
    val <- liftIO $ timeout receiveTimeoutMicroseconds $ recvData ctx
    case val of
      Nothing -> fail "recv socket timeout (TLS)"
      Just v  -> return v

-- | Connect to a TLS server, using certHostname for certificate validation
-- and targetAddress for the actual network connection.
connectPlaintextWithPhases
  :: PhaseSetter
  -> String
  -> Maybe Int
  -> IO (PlainTextClient 'Connected)
connectPlaintextWithPhases setPhase hostname port =
  connectPlaintextWithCleanup setPhase localCleanupRegistrar hostname port

connectPlaintextWithCleanup
  :: PhaseSetter
  -> CleanupRegistrar
  -> String
  -> Maybe Int
  -> IO (PlainTextClient 'Connected)
connectPlaintextWithCleanup setPhase registerCleanup hostname port =
  runPlaintextSetup setPhase registerCleanup PlaintextSetupOperations
    { plaintextResolve = resolve hostname
    , plaintextOpenSocket = socket AF_INET Stream defaultProtocol
    , plaintextConfigureSocket = configureSocket
    , plaintextConnectSocket = \sock ipCorrectEndian ->
        S.connect sock
          (SockAddrInet (maybe 6379 fromIntegral port) ipCorrectEndian)
    , plaintextCloseSocket = S.close
    , plaintextConnected = \sock ipCorrectEndian cleanup ->
        ConnectedPlainTextClient hostname ipCorrectEndian sock cleanup
    }
    `catch` \(e :: IOException) -> do
      printf "Wasn't able to connect to the server: %s...\n" (show e)
      putStrLn "Tried to use a plain text socket on port 6379. Did you mean to use TLS on port 6380?"
      throwIO e

connectTLSWithPhases
  :: PhaseSetter
  -> String
  -> String
  -> Maybe Int
  -> IO (TLSClient 'Connected)
connectTLSWithPhases setPhase certHostname targetAddress port =
  connectTLSWithCleanup
    setPhase localCleanupRegistrar certHostname targetAddress port

connectTLSWithCleanup
  :: PhaseSetter
  -> CleanupRegistrar
  -> String
  -> String
  -> Maybe Int
  -> IO (TLSClient 'Connected)
connectTLSWithCleanup setPhase registerCleanup
    certHostname targetAddress port = do
  setPhase TLSContextCreation
  insecureValue <- lookupEnv tlsInsecureEnvironmentVariable
  allowInsecure <-
    case parseTLSVerificationBypass insecureValue of
      Left message -> ioError $ userError message
      Right value  -> pure value
  if allowInsecure
    then hPutStrLn stderr $
      "WARNING: TLS CERTIFICATE VERIFICATION IS DISABLED for "
        ++ show certHostname
        ++ ". The server identity will not be verified."
    else pure ()
  runTLSSetup setPhase registerCleanup TLSSetupOperations
    { tlsResolve = resolve targetAddress
    , tlsOpenSocket = socket AF_INET Stream defaultProtocol
    , tlsConfigureSocket = configureSocket
    , tlsConnectSocket = \sock ipCorrectEndian ->
        S.connect sock
          (SockAddrInet (maybe 6380 fromIntegral port) ipCorrectEndian)
    , tlsCloseSocket = S.close
    , tlsLoadStore = getSystemCertificateStore
    , tlsCreateContext = \sock store ->
        contextNew sock $ tlsClientParams allowInsecure store
    , tlsCloseContext = const $ return ()
    , tlsRunHandshake = handshake
    , tlsConnected = \sock ipCorrectEndian context cleanup ->
        ConnectedTLSClient
          certHostname ipCorrectEndian sock context cleanup
    }
  where
    tlsClientParams allowInsecure store =
      let baseParams =
            (defaultParamsClient tlsName "redis-server")
              { clientSupported =
                  def
                    { supportedVersions = [TLS13, TLS12]
                    , supportedCiphers = ciphersuite_strong
                    }
              , clientShared =
                  def
                    { sharedCAStore = store
                    }
              }
      in if allowInsecure
           then baseParams
             { clientHooks =
                 def {onServerCertificate = \_ _ _ _ -> pure []}
             }
           else baseParams
             { clientHooks = def {onServerCertificate = validateServerCertificate}
             }

    -- Certificates and SNI (RFC 6066) name a host without the trailing dot
    -- that marks a fully qualified DNS name.
    tlsName = withoutTrailingDot certHostname

localCleanupRegistrar :: CleanupRegistrar
localCleanupRegistrar cleanup = do
  finalized <- newIORef False
  return $ do
    shouldRun <- atomicModifyIORef' finalized $ \done ->
      (True, not done)
    if shouldRun then cleanup else return ()

-- | Start a local TCP proxy on @localhost:6379@ that forwards traffic through an
-- existing TLS connection. Useful for tunneling plain-text Redis tools over TLS.
serve :: (MonadIO m) => TLSClient 'Server -> m ()
serve (TLSTunnel redisClient) = liftIO $ do
  hSetBuffering stdout LineBuffering
  bracket (socket AF_INET Stream defaultProtocol) S.close $ \sock -> do
    setSocketOption sock ReuseAddr 1
    S.bind sock (SockAddrInet 6379 (tupleToHostAddress (127, 0, 0, 1)))
    S.listen sock 1024
    putStrLn "Listening on localhost:6379"
    hFlush stdout
    (clientSock, _) <- S.accept sock
    putStrLn "Accepted connection"
    hFlush stdout
    void $
      finally
        (forwardTunnelConnection clientSock redisClient)
        (S.close clientSock)
  where
    -- A client EOF ends its session rather than attempting a TLS half-close:
    -- tls exposes no safe send-side shutdown for an established Context.
    forwardTunnelConnection client redis =
      withAsync (copyClientToRedis client redis) $ \toRedis ->
        withAsync (copyRedisToClient redis client) $ \toClient -> do
          result <- waitEitherCatch toRedis toClient
          cancel toRedis
          cancel toClient
          case result of
            Left (Left err)  -> throwIO err
            Right (Left err) -> throwIO err
            Left (Right ())  -> pure ()
            Right (Right ()) -> pure ()

    copyClientToRedis client redis = do
      dat <- recv client 4096
      if BS.null dat
        then pure ()
        else send redis (LBS.fromStrict dat) >> copyClientToRedis client redis

    copyRedisToClient redis client = do
      receivedData <- receive redis
      if BS.null receivedData
        then pure ()
        else sendAll client (LBS.fromStrict receivedData) >> copyRedisToClient redis client

-- | Create a TCP socket with standard options (NoDelay, KeepAlive) and resolve the hostname.
configureSocket :: Socket -> IO ()
configureSocket sock = do
  setSocketOption sock NoDelay 1
  setSocketOption sock KeepAlive 1

-- | Resolve a hostname or IP address string to its IPv4 addresses, in the
-- order to try them. Handles @\"localhost\"@ and dotted-quad IPv4 literals
-- itself, and asks the system resolver for every other name. That covers names
-- without a dot (such as a Docker Compose service), the hosts file and DNS
-- search domains. IPv6 is not supported.
resolve :: String -> IO (NonEmpty HostAddress)
resolve address
  | withoutTrailingDot address == "localhost" =
      return $ tupleToHostAddress (127, 0, 0, 1) :| []
  | Just ip <- readMaybe address = return $ toHostAddress ip :| []
  | otherwise = do
      result <- systemLookup address
      let hosts = [host | Right infos <- [result]
                        , AddrInfo {addrAddress = SockAddrInet _ host} <- infos]
      case nonEmpty hosts of
        Just addresses -> return addresses
        Nothing -> errorWithoutStackTrace $
          "no IPv4 address found for: " ++ address

-- | Drop the dot that marks a DNS name as fully qualified.
withoutTrailingDot :: String -> String
withoutTrailingDot name =
  case unsnoc name of
    Just (bare, '.') -> bare
    _                -> name

-- | Look up a name's IPv4 addresses with the system resolver.
--
-- The lookup blocks in foreign code, where an asynchronous exception cannot
-- reach it. It runs on its own thread so that a caller's timeout or
-- cancellation takes effect at once; an abandoned lookup ends by itself.
systemLookup :: String -> IO (Either IOException [AddrInfo])
systemLookup address = do
  outcome <- newEmptyMVar
  void $ forkIO $
    try (getAddrInfo (Just hints) (Just address) Nothing) >>= putMVar outcome
  takeMVar outcome
  where
    hints = defaultHints {addrFamily = AF_INET, addrSocketType = Stream}
