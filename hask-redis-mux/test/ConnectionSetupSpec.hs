{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           Control.Concurrent                    (threadDelay)
import           Control.Concurrent.MVar               (MVar, newEmptyMVar,
                                                        putMVar, takeMVar)
import           Control.Exception                     (IOException,
                                                        SomeException, bracket,
                                                        finally, fromException,
                                                        throwIO, try)
import           Control.Monad                         (forM_, unless)
import           Control.Monad.IO.Class                (liftIO)
import           Data.ByteString                       (ByteString)
import           Data.Either                           (isRight)
import           Data.IORef                            (IORef,
                                                        atomicModifyIORef',
                                                        newIORef, readIORef)
import           Data.List.NonEmpty                    (NonEmpty (..))
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionPhase (..),
                                                        ConnectionStatus (..))
import           Database.Redis.Client.ConnectionSetup (PlaintextSetupOperations (..),
                                                        TLSSetupOperations (..),
                                                        runPlaintextSetup,
                                                        runTLSSetup)
import           Database.Redis.Cluster                (NodeAddress (..))
import           Database.Redis.Cluster.Client         (Authentication (..),
                                                        AuthenticationFailed (..))
import           Database.Redis.Connector              (ConnectionSetupException (..),
                                                        connectNode,
                                                        connectPlaintext)
import           Database.Redis.Internal.Connector     (ConnectionSupervisor (..),
                                                        withConnectionTimeoutSupervised)
import           Database.Redis.Standalone             (StandaloneClient,
                                                        StandaloneConfig (..),
                                                        closeStandaloneClient,
                                                        createStandaloneClientFromConfig,
                                                        defaultStandaloneConfig)
import           GHC.Clock                             (getMonotonicTimeNSec)
import           Network.Socket                        (Family (AF_INET),
                                                        SockAddr (SockAddrInet),
                                                        SocketType (Stream))
import qualified Network.Socket                        as Socket
import           System.Timeout                        (timeout)
import           Test.Hspec

data TestClient (status :: ConnectionStatus) where
  TestConnected :: IORef Int -> TestClient 'Connected

instance Show (TestClient status) where
  show _ = "TestClient"

instance Client TestClient where
  connect = error "TestClient: connect is not supported"
  close = abort
  abort (TestConnected closes) =
    liftIO $ increment closes
  send _ _ = return ()
  receive _ = return (mempty :: ByteString)

-- | A transport that answers from a script of encoded replies and counts
-- aborts and graceful closes separately.
data ReplyClient (status :: ConnectionStatus) where
  ReplyConnected
    :: IORef [ByteString] -> IORef Int -> IORef Int -> ReplyClient 'Connected

instance Show (ReplyClient status) where
  show _ = "ReplyClient"

instance Client ReplyClient where
  connect = error "ReplyClient: connect is not supported"
  close (ReplyConnected _ _ closes) = liftIO $ increment closes
  abort (ReplyConnected _ aborts _) = liftIO $ increment aborts
  send _ _ = return ()
  receive (ReplyConnected replies _ _) = liftIO $ do
    next <- atomicModifyIORef' replies $ \case
      []          -> ([], Nothing)
      reply : rest -> (rest, Just reply)
    maybe (fail "ReplyClient: no scripted reply") return next

data Counters = Counters
  { socketCloses  :: IORef Int
  , contextCloses :: IORef Int
  }

main :: IO ()
main = hspec $ do
  describe "one setup deadline per client" $ do
    it "bounds a standalone client's connector by its configured deadline" $ do
      never <- newEmptyMVar :: IO (MVar ())
      let config = defaultStandaloneConfig
            { standaloneNodeAddress = testNode
            , standaloneConnector = \_ -> do
                takeMVar never
                error "unreachable" :: IO (TestClient 'Connected)
            , standaloneConnectionTimeout = 1
            }
      standaloneConnectionTimeout defaultStandaloneConfig `shouldBe` 5
      outcome <- timeout 3000000 $ try $
        createStandaloneClientFromConfig config
        :: IO (Maybe (Either SomeException StandaloneClient))
      case outcome of
        Nothing -> expectationFailure "standalone setup was not bounded"
        Just (Right client) -> do
          closeStandaloneClient client
          expectationFailure "stalled connector unexpectedly connected"
        Just (Left err) ->
          fromException err `shouldBe`
            Just (ConnectionSetupTimeout ConnectorSetup testNode 1)

    it "bounds a stalled connector opened with connectNode" $ do
      never <- newEmptyMVar :: IO (MVar ())
      let connector _ = do
            takeMVar never
            error "unreachable" :: IO (TestClient 'Connected)
      outcome <- timeout 3000000 $ try $
        connectNode 1 Nothing connector testNode
      case outcome of
        Just (Left err) ->
          fromException err `shouldBe`
            Just (ConnectionSetupTimeout ConnectorSetup testNode 1)
        Just (Right _) ->
          expectationFailure "stalled connector unexpectedly connected"
        Nothing -> expectationFailure "connectNode was not bounded"

    it "aborts a connectNode connection whose AUTH is rejected, once" $ do
      replies <- newIORef ["-WRONGPASS invalid password\r\n"]
      aborts <- newIORef 0
      closes <- newIORef 0
      result <- try $ connectNode 5
        (Just $ Password "rejected-secret")
        (const $ return $ ReplyConnected replies aborts closes)
        testNode
      case result of
        Left err -> do
          fromException err `shouldBe`
            Just (AuthenticationFailed testNode)
          show err `shouldNotContain` "rejected-secret"
        Right _ -> expectationFailure "rejected AUTH unexpectedly connected"
      awaitExpected aborts 1
      readIORef aborts `shouldReturn` 1
      readIORef closes `shouldReturn` 0

    it "names the library after AUTH and tolerates servers without CLIENT SETINFO" $ do
      replies <- newIORef
        [ "+OK\r\n"
        , "-ERR unknown subcommand 'SETINFO'\r\n"
        , "-ERR unknown subcommand 'SETINFO'\r\n"
        ]
      aborts <- newIORef 0
      closes <- newIORef 0
      conn <- connectNode 5
        (Just $ ACL "acl-user" "acl-secret")
        (const $ return $ ReplyConnected replies aborts closes)
        testNode
      readIORef replies `shouldReturn` []
      close conn
      readIORef aborts `shouldReturn` 0
      readIORef closes `shouldReturn` 1
  describe "host name resolution" $ do
    -- "LOCALHOST" has no dot and, unlike "localhost", is not special-cased,
    -- so it goes through the same lookup as a Docker Compose service name.
    it "connects to a host name without a dot" $
      withLoopbackListener $ \port ->
        bracket (connectPlaintext "LOCALHOST" port) close $ const $ return ()

    -- A label over 63 characters is refused without asking a name server.
    it "names the host that has no address" $ do
      let unresolvable = replicate 64 'a'
      connectPlaintext unresolvable 6379
        `shouldThrow` errorCall ("no IPv4 address found for: " ++ unresolvable)

    it "says that an IPv6 address is not usable" $
      connectPlaintext "::1" 6379
        `shouldThrow` errorCall "no IPv4 address found for: ::1"

    it "connects to localhost written with a trailing dot" $
      withLoopbackListener $ \port ->
        bracket (connectPlaintext "localhost." port) close $
          const $ return ()

  describe "a host name with several addresses" $ do
    it "tries each address until one accepts, closing refused sockets" $ do
      forM_ [plaintextAttempts, tlsAttempts] $ \attempts -> do
        (tried, closes, result) <- attempts [3]
        result `shouldSatisfy` isRight
        tried `shouldBe` [1, 2, 3]
        closes `shouldBe` 2

    it "stops at the first address that accepts" $ do
      forM_ [plaintextAttempts, tlsAttempts] $ \attempts -> do
        (tried, closes, result) <- attempts [1, 2, 3]
        result `shouldSatisfy` isRight
        tried `shouldBe` [1]
        closes `shouldBe` 0

    it "reports the last refusal when no address accepts" $ do
      forM_ [plaintextAttempts, tlsAttempts] $ \attempts -> do
        (tried, closes, result) <- attempts []
        either show (const "connected") result
          `shouldBe` "user error (address 3 refused)"
        tried `shouldBe` [1, 2, 3]
        closes `shouldBe` 3

  describe "production plaintext setup deadline" $
    mapM_ plaintextTimeoutCase
      [ (DNSResolution, 0)
      , (SocketCreation, 0)
      , (SocketConfiguration, 1)
      , (TCPConnection, 1)
      ]
  describe "production TLS setup deadline" $
    mapM_ tlsTimeoutCase
      [ (DNSResolution, 0, 0)
      , (SocketCreation, 0, 0)
      , (SocketConfiguration, 1, 0)
      , (TCPConnection, 1, 0)
      , (TLSContextCreation, 1, 0)
      , (TLSHandshake, 1, 1)
      ]
  describe "production TLS synchronous failure" $
    it "closes the context and socket exactly once after handshake failure" $ do
      counters <- newCounters
      started <- newEmptyMVar
      release <- newEmptyMVar
      let operations =
            (tlsOperations counters Authentication started release)
              { tlsRunHandshake =
                  const $ throwIO $ userError "injected TLS handshake failure"
              }
      runTLSSetup
        (const $ return ())
        localTestCleanup
        operations
        `shouldThrow` anyIOException
      readIORef (socketCloses counters) `shouldReturn` 1
      readIORef (contextCloses counters) `shouldReturn` 1

-- | Set up a connection to a host with the addresses 1, 2 and 3, where only
-- the given ones accept. Returns the addresses tried, in order, the number of
-- sockets closed and the outcome.
plaintextAttempts, tlsAttempts
  :: [Int] -> IO ([Int], Int, Either IOException (TestClient 'Connected))
plaintextAttempts accepting = withAttempts $ \counters tried -> do
  started <- newEmptyMVar
  release <- newEmptyMVar
  runPlaintextSetup (const $ return ()) localTestCleanup
    (plaintextOperations counters Authentication started release)
      { plaintextResolve = return $ 1 :| [2, 3]
      , plaintextConnectSocket = const $ acceptOnly accepting tried
      }
tlsAttempts accepting = withAttempts $ \counters tried -> do
  started <- newEmptyMVar
  release <- newEmptyMVar
  runTLSSetup (const $ return ()) localTestCleanup
    (tlsOperations counters Authentication started release)
      { tlsResolve = return $ 1 :| [2, 3]
      , tlsConnectSocket = const $ acceptOnly accepting tried
      }

withAttempts
  :: (Counters -> IORef [Int] -> IO a)
  -> IO ([Int], Int, Either IOException a)
withAttempts setup = do
  counters <- newCounters
  tried <- newIORef []
  result <- try $ setup counters tried
  (,,) <$> (reverse <$> readIORef tried)
       <*> readIORef (socketCloses counters)
       <*> pure result

acceptOnly :: [Int] -> IORef [Int] -> Int -> IO ()
acceptOnly accepting tried address = do
  atomicModifyIORef' tried $ \earlier -> (address : earlier, ())
  unless (address `elem` accepting) $
    throwIO $ userError $ "address " <> show address <> " refused"

-- | Listen on an ephemeral loopback port. The kernel completes connections
-- from the backlog, so nothing needs to accept them.
withLoopbackListener :: (Int -> IO a) -> IO a
withLoopbackListener action =
  bracket (Socket.socket AF_INET Stream Socket.defaultProtocol) Socket.close $
    \listener -> do
      Socket.bind listener $
        SockAddrInet 0 $ Socket.tupleToHostAddress (127, 0, 0, 1)
      Socket.listen listener 1
      port <- Socket.socketPort listener
      action $ fromIntegral port

plaintextTimeoutCase :: (ConnectionPhase, Int) -> Spec
plaintextTimeoutCase (stalledPhase, expectedSocketCloses) =
  it ("bounds and cleans " <> show stalledPhase) $ do
    counters <- newCounters
    started <- newEmptyMVar
    release <- newEmptyMVar
    workerFinished <- newEmptyMVar
    let operations = plaintextOperations
          counters stalledPhase started release
        connector supervisor _ =
          runPlaintextSetup
            (setConnectionPhase supervisor)
            (registerSetupCleanup supervisor)
            operations
            `finally` putMVar workerFinished ()
    assertTimeout stalledPhase counters expectedSocketCloses 0
      workerFinished $ withConnectionTimeoutSupervised
        1 DNSResolution connector testNode

tlsTimeoutCase :: (ConnectionPhase, Int, Int) -> Spec
tlsTimeoutCase
    (stalledPhase, expectedSocketCloses, expectedContextCloses) =
  it ("bounds and cleans " <> show stalledPhase) $ do
    counters <- newCounters
    started <- newEmptyMVar
    release <- newEmptyMVar
    workerFinished <- newEmptyMVar
    let operations = tlsOperations
          counters stalledPhase started release
        connector supervisor _ =
          runTLSSetup
            (setConnectionPhase supervisor)
            (registerSetupCleanup supervisor)
            operations
            `finally` putMVar workerFinished ()
    assertTimeout stalledPhase counters
      expectedSocketCloses expectedContextCloses workerFinished $
        withConnectionTimeoutSupervised
          1 DNSResolution connector testNode

assertTimeout
  :: ConnectionPhase
  -> Counters
  -> Int
  -> Int
  -> MVar ()
  -> IO (TestClient 'Connected)
  -> Expectation
assertTimeout expectedPhase counters expectedSocketCloses
    expectedContextCloses workerFinished action = do
  startedAt <- getMonotonicTimeNSec
  result <- try action :: IO (Either SomeException (TestClient 'Connected))
  finishedAt <- getMonotonicTimeNSec
  let elapsed =
        fromIntegral (finishedAt - startedAt) / 1000000000 :: Double
  result `shouldSatisfy` \case
    Left err ->
      case fromExceptionTimeout err of
        Just timeoutError ->
          connectionTimeoutPhase timeoutError == expectedPhase
            && connectionTimeoutEndpoint timeoutError == testNode
        Nothing -> False
    Right _ -> False
  elapsed `shouldSatisfy` \seconds ->
    seconds >= 0.75 && seconds < 2.5
  timeout 1000000 (takeMVar workerFinished) `shouldReturn` Just ()
  awaitExpected (socketCloses counters) expectedSocketCloses
  awaitExpected (contextCloses counters) expectedContextCloses
  readIORef (socketCloses counters) `shouldReturn` expectedSocketCloses
  readIORef (contextCloses counters) `shouldReturn` expectedContextCloses

fromExceptionTimeout :: SomeException -> Maybe ConnectionSetupException
fromExceptionTimeout = fromException

plaintextOperations
  :: Counters
  -> ConnectionPhase
  -> MVar ()
  -> MVar ()
  -> PlaintextSetupOperations Int Int (TestClient 'Connected)
plaintextOperations counters stalledPhase started release =
  PlaintextSetupOperations
    { plaintextResolve = stall DNSResolution $ return $ 1 :| []
    , plaintextOpenSocket = stall SocketCreation $ return 2
    , plaintextConfigureSocket =
        \_ -> stall SocketConfiguration $ return ()
    , plaintextConnectSocket =
        \_ _ -> stall TCPConnection $ return ()
    , plaintextCloseSocket = const $ increment $ socketCloses counters
    , plaintextConnected = \_ _ _ ->
        TestConnected $ socketCloses counters
    }
  where
    stall :: ConnectionPhase -> IO a -> IO a
    stall phase = stallAt stalledPhase phase started release

tlsOperations
  :: Counters
  -> ConnectionPhase
  -> MVar ()
  -> MVar ()
  -> TLSSetupOperations Int Int () Int (TestClient 'Connected)
tlsOperations counters stalledPhase started release =
  TLSSetupOperations
    { tlsResolve = stall DNSResolution $ return $ 1 :| []
    , tlsOpenSocket = stall SocketCreation $ return 2
    , tlsConfigureSocket =
        \_ -> stall SocketConfiguration $ return ()
    , tlsConnectSocket =
        \_ _ -> stall TCPConnection $ return ()
    , tlsCloseSocket = const $ increment $ socketCloses counters
    , tlsLoadStore = return ()
    , tlsCreateContext =
        \_ _ -> stall TLSContextCreation $ return 3
    , tlsCloseContext = const $ increment $ contextCloses counters
    , tlsRunHandshake =
        \_ -> stall TLSHandshake $ return ()
    , tlsConnected = \_ _ _ _ ->
        TestConnected $ socketCloses counters
    }
  where
    stall :: ConnectionPhase -> IO a -> IO a
    stall phase = stallAt stalledPhase phase started release

stallAt
  :: ConnectionPhase
  -> ConnectionPhase
  -> MVar ()
  -> MVar ()
  -> IO a
  -> IO a
stallAt selected current started release action
  | selected == current = putMVar started () >> takeMVar release >> action
  | otherwise = action

newCounters :: IO Counters
newCounters =
  Counters <$> newIORef 0 <*> newIORef 0

increment :: IORef Int -> IO ()
increment ref =
  atomicModifyIORef' ref $ \count -> (count + 1, ())

localTestCleanup :: IO () -> IO (IO ())
localTestCleanup cleanup = do
  finalized <- newIORef False
  return $ do
    shouldRun <- atomicModifyIORef' finalized $ \done ->
      (True, not done)
    if shouldRun then cleanup else return ()

awaitExpected :: IORef Int -> Int -> IO ()
awaitExpected _ 0 = return ()
awaitExpected ref expected =
  timeout 1000000 loop `shouldReturn` Just ()
  where
    loop = do
      actual <- readIORef ref
      if actual == expected
        then return ()
        else threadDelay 1000 >> loop

testNode :: NodeAddress
testNode = NodeAddress "redis.test" 6379
