{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Replacing a dead multiplexer, and the rule that a command with an
-- unknown outcome is never resubmitted (ADR-0012). Every multiplexer here
-- runs over a scripted transport, and the backoff delay is recorded rather
-- than slept.
module Main (main) where

import           Control.Concurrent                     (forkIO, killThread,
                                                         threadDelay)
import           Control.Concurrent.Chan                (Chan, newChan,
                                                         readChan, writeChan)
import           Control.Concurrent.MVar                (MVar, newEmptyMVar,
                                                         putMVar, readMVar,
                                                         takeMVar, tryPutMVar)
import           Control.Exception                      (SomeAsyncException,
                                                         SomeException,
                                                         fromException, throwIO,
                                                         toException, try)
import           Control.Monad                          (forM_, replicateM,
                                                         void, when)
import           Control.Monad.IO.Class                 (liftIO)
import           Data.ByteString                        (ByteString)
import qualified Data.ByteString                        as BS
import qualified Data.ByteString.Builder                as Builder
import qualified Data.ByteString.Lazy                   as LBS
import           Data.IORef                             (IORef,
                                                         atomicModifyIORef',
                                                         newIORef, readIORef)
import           Database.Redis.Client                  (Client,
                                                         ConnectionStatus (..))
import qualified Database.Redis.Client                  as Client
import           Database.Redis.Internal.Multiplexer    (Delivery (..),
                                                         Multiplexer,
                                                         MultiplexerStats (..),
                                                         commandDelivery,
                                                         createMultiplexer,
                                                         destroyMultiplexer,
                                                         isMultiplexerAlive)
import           Database.Redis.Internal.NodeConnection
import           Database.Redis.Resp                    (RespData (..))
import           System.Timeout                         (timeout)
import           Test.Hspec

-- ---------------------------------------------------------------------------
-- Scripted transport
-- ---------------------------------------------------------------------------

-- | One transport. Sends are recorded; while a send gate is installed, each
-- send waits on it. Replies are fed by the test.
data FakeConn = FakeConn
  { fakeSent       :: !(IORef [ByteString])
  , fakeSendSignal :: !(MVar ())
  , fakeSendGate   :: !(IORef (Maybe (MVar (Either SomeException ()))))
  , fakeReplies    :: !(MVar (Either SomeException ByteString))
  , fakeCloseCount :: !(IORef Int)
  , fakeMux        :: !(MVar Multiplexer)
  }

data FakeClient (a :: ConnectionStatus) where
  FakeConnected :: !FakeConn -> FakeClient 'Connected

instance Client FakeClient where
  connect = error "FakeClient: connect not supported"
  close (FakeConnected conn) =
    liftIO $ atomicModifyIORef' (fakeCloseCount conn) $ \n -> (n + 1, ())
  send (FakeConnected conn) bytes = liftIO $ do
    gate <- readIORef (fakeSendGate conn)
    void $ tryPutMVar (fakeSendSignal conn) ()
    case gate of
      Nothing -> return ()
      Just g  -> takeMVar g >>= either throwIO return
    atomicModifyIORef' (fakeSent conn) $ \old ->
      (old ++ [LBS.toStrict bytes], ())
  receive (FakeConnected conn) =
    liftIO $ takeMVar (fakeReplies conn) >>= either throwIO return

-- | Opens a multiplexer per call, after running the hook with the 1-based
-- attempt number; the hook may block or throw to simulate an outage.
data FakeServer = FakeServer
  { serverOpens       :: !(IORef Int)
  , serverConnections :: !(Chan FakeConn)
  , serverOpen        :: !(IO Multiplexer)
  }

newFakeServer :: (Int -> IO ()) -> IO FakeServer
newFakeServer beforeOpen = do
  opens <- newIORef 0
  connections <- newChan
  let open = do
        attempt <- atomicModifyIORef' opens $ \n -> (n + 1, n + 1)
        beforeOpen attempt
        conn <- FakeConn
          <$> newIORef [] <*> newEmptyMVar <*> newIORef Nothing
          <*> newEmptyMVar <*> newIORef 0 <*> newEmptyMVar
        let client = FakeConnected conn
        mux <- createMultiplexer client (Client.receive client)
        putMVar (fakeMux conn) mux
        writeChan connections conn
        return mux
  return $ FakeServer opens connections open

-- | A node connection over a new fake server, and its first transport.
newConnection
  :: Maybe ReconnectPolicy
  -> (Int -> IO ())
  -> (Int -> IO ())
  -> IO (NodeConnection, FakeServer, FakeConn)
newConnection policy delay beforeOpen = do
  server <- newFakeServer beforeOpen
  mux <- serverOpen server
  conn0 <- within $ readChan (serverConnections server)
  connection <- newNodeConnection policy delay (serverOpen server) mux
  return (connection, server, conn0)

-- | Kill a transport's multiplexer behind the node connection's back, as a
-- transport failure with nothing in flight would.
killTransport :: FakeConn -> IO ()
killTransport conn = do
  mux <- readMVar (fakeMux conn)
  destroyMultiplexer mux
  isMultiplexerAlive mux `shouldReturn` False

reply :: FakeConn -> ByteString -> IO ()
reply conn bytes = putMVar (fakeReplies conn) (Right bytes)

-- ---------------------------------------------------------------------------
-- Tests
-- ---------------------------------------------------------------------------

main :: IO ()
main = hspec $ do
  backoffSpec
  reconnectSpec
  deliverySpec
  exhaustionSpec
  lifecycleSpec

backoffSpec :: Spec
backoffSpec = describe "backoffDelays" $ do
  it "doubles the delay up to the cap, one fewer than the attempts" $ do
    backoffDelays (policyOf 100 1000 6 StayDead)
      `shouldBe` [100, 200, 400, 800, 1000]
    backoffDelays (policyOf 100 1000 1 StayDead) `shouldBe` []
    backoffDelays (policyOf 100 1000 0 StayDead) `shouldBe` []

  it "waits the exact delay sequence between failed attempts, including the cap" $ do
    delays <- newIORef []
    let recordDelay d = atomicModifyIORef' delays $ \ds -> (ds ++ [d], ())
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 100 300 5 StayDead) recordDelay
      (\attempt -> when (attempt > 1) $ throwIO refused)
    killTransport conn0

    result <- try $ submit connection [command "PING"]
    isRefused result `shouldBe` True
    readIORef delays `shouldReturn` [100, 200, 300, 300]
    readIORef (serverOpens server) `shouldReturn` 6
    close connection

  it "retries a failed connection attempt after its backoff" $ do
    delays <- newIORef []
    let recordDelay d = atomicModifyIORef' delays $ \ds -> (ds ++ [d], ())
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 1000 4000 3 StayDead) recordDelay
      (\attempt -> when (attempt == 2) $ throwIO refused)
    killTransport conn0

    result <- submitInBackground connection
    conn1 <- within $ readChan (serverConnections server)
    reply conn1 "+PONG\r\n"
    within (takeMVar result) `shouldReturnRight` [RespSimpleString "PONG"]
    readIORef delays `shouldReturn` [1000]
    readIORef (serverOpens server) `shouldReturn` 3
    close connection

reconnectSpec :: Spec
reconnectSpec = describe "Replacing a dead multiplexer" $ do
  it "reconnects once and destroys the dead multiplexer once for concurrent callers" $ do
    entered <- newEmptyMVar
    gate <- newEmptyMVar :: IO (MVar ())
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 StayDead) noDelay
      (\attempt -> when (attempt == 2) $ putMVar entered () >> readMVar gate)
    killTransport conn0

    let callers = 8 :: Int
    results <- replicateM callers (submitInBackground connection)
    within $ takeMVar entered
    -- Let the other callers find the dead multiplexer and queue behind
    -- the reconnect in progress.
    threadDelay 50000
    putMVar gate ()
    conn1 <- within $ readChan (serverConnections server)
    forM_ [1 .. callers] $ \_ -> reply conn1 "+PONG\r\n"
    forM_ results $ \result ->
      within (takeMVar result) `shouldReturnRight` [RespSimpleString "PONG"]

    readIORef (serverOpens server) `shouldReturn` 2
    readIORef (fakeCloseCount conn0) `shouldReturn` 1
    close connection
    readIORef (fakeCloseCount conn0) `shouldReturn` 1
    readIORef (fakeCloseCount conn1) `shouldReturn` 1

  it "never replaces a multiplexer without a policy" $ do
    (connection, server, conn0) <- newConnection Nothing noDelay noHook
    killTransport conn0
    result <- try $ submit connection [command "PING"]
    deliveryOf result `shouldBe` Just NotSent
    readIORef (serverOpens server) `shouldReturn` 1
    close connection

  it "does not reconnect when a caller is cancelled" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 StayDead) noDelay noHook
    cancelled <- forkIO $ void $ submit connection [command "CANCELLED"]
    within $ takeMVar (fakeSendSignal conn0)
    killThread cancelled

    next <- submitInBackground connection
    reply conn0 "+CANCELLED\r\n"
    reply conn0 "+PONG\r\n"
    within (takeMVar next) `shouldReturnRight` [RespSimpleString "PONG"]
    readIORef (serverOpens server) `shouldReturn` 1
    readIORef (fakeCloseCount conn0) `shouldReturn` 0
    close connection

  it "rethrows cancellation during a reconnect and lets the next caller reconnect" $ do
    entered <- newEmptyMVar
    gate <- newEmptyMVar :: IO (MVar ())
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 StayDead) noDelay
      (\attempt -> when (attempt == 2) $ putMVar entered () >> readMVar gate)
    killTransport conn0

    outcome <- newEmptyMVar
    reconnecting <- forkIO $
      try (submit connection [command "PING"]) >>= putMVar outcome
    within $ takeMVar entered
    killThread reconnecting
    cancelledResult <- within $ takeMVar outcome
    isCancellation cancelledResult `shouldBe` True

    next <- submitInBackground connection
    conn1 <- within $ readChan (serverConnections server)
    reply conn1 "+PONG\r\n"
    within (takeMVar next) `shouldReturnRight` [RespSimpleString "PONG"]
    readIORef (serverOpens server) `shouldReturn` 3
    readIORef (fakeCloseCount conn0) `shouldReturn` 1
    close connection

deliverySpec :: Spec
deliverySpec = describe "Resubmitting a failed command (ADR-0012)" $ do
  it "resubmits a NotSent command once on the new multiplexer" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 StayDead) noDelay noHook
    sendGate <- newEmptyMVar
    atomicModifyIORef' (fakeSendGate conn0) $ const (Just sendGate, ())

    written <- submitInBackgroundCommand connection (command "INCR")
    within $ takeMVar (fakeSendSignal conn0)
    queued <- submitInBackgroundCommand connection (command "GET")
    within $ waitUntil $ (> 0) . statsCurrentQueuedCommands <$> stats connection
    putMVar sendGate (Left sendFailure)

    writtenResult <- within $ takeMVar written
    deliveryOf writtenResult `shouldBe` Just OutcomeUnknown
    conn1 <- within $ readChan (serverConnections server)
    reply conn1 "$5\r\nvalue\r\n"
    within (takeMVar queued) `shouldReturnRight` [RespBulkString "value"]

    readIORef (fakeSent conn1) `shouldReturn` [commandBytes "GET"]
    readIORef (serverOpens server) `shouldReturn` 2
    close connection

  it "rethrows an OutcomeUnknown failure without reopening or resending" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 TryAgainOnNextSubmit) noDelay noHook
    result <- submitInBackgroundCommand connection (command "INCR")
    within $ takeMVar (fakeSendSignal conn0)
    within $ waitUntil $ (== 1) . length <$> readIORef (fakeSent conn0)
    putMVar (fakeReplies conn0) (Left recvFailure)

    failed <- within $ takeMVar result
    deliveryOf failed `shouldBe` Just OutcomeUnknown
    -- Give a wrongly resubmitting caller time to reopen.
    threadDelay 50000
    readIORef (serverOpens server) `shouldReturn` 1
    readIORef (fakeSent conn0) `shouldReturn` [commandBytes "INCR"]
    close connection

exhaustionSpec :: Spec
exhaustionSpec = describe "After the attempts run out" $ do
  it "StayDead keeps the dead multiplexer and makes no more attempts" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 2 StayDead) noDelay
      (\attempt -> when (attempt > 1) $ throwIO refused)
    killTransport conn0

    first <- try $ submit connection [command "PING"]
    isRefused first `shouldBe` True
    readIORef (serverOpens server) `shouldReturn` 3

    later <- try $ submit connection [command "PING"]
    deliveryOf later `shouldBe` Just NotSent
    isRefused later `shouldBe` False
    readIORef (serverOpens server) `shouldReturn` 3
    close connection

  it "TryAgainOnNextSubmit starts a fresh round on the next submit" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 2 TryAgainOnNextSubmit) noDelay
      (\attempt -> when (attempt > 1 && attempt < 6) $ throwIO refused)
    killTransport conn0

    first <- try $ submit connection [command "PING"]
    isRefused first `shouldBe` True
    readIORef (serverOpens server) `shouldReturn` 3

    second <- try $ submit connection [command "PING"]
    isRefused second `shouldBe` True
    readIORef (serverOpens server) `shouldReturn` 5

    third <- submitInBackground connection
    conn1 <- within $ readChan (serverConnections server)
    reply conn1 "+PONG\r\n"
    within (takeMVar third) `shouldReturnRight` [RespSimpleString "PONG"]
    readIORef (serverOpens server) `shouldReturn` 6
    close connection

lifecycleSpec :: Spec
lifecycleSpec = describe "Closing" $ do
  it "is terminal and idempotent, and later submits never reconnect" $ do
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 TryAgainOnNextSubmit) noDelay noHook
    isClosed connection `shouldReturn` False
    close connection
    close connection
    isClosed connection `shouldReturn` True
    result <- try $ submit connection [command "PING"]
    deliveryOf result `shouldBe` Just NotSent
    readIORef (serverOpens server) `shouldReturn` 1
    readIORef (fakeCloseCount conn0) `shouldReturn` 1

  it "wins over a racing reconnect and leaves no multiplexer open" $ do
    entered <- newEmptyMVar
    gate <- newEmptyMVar :: IO (MVar ())
    (connection, server, conn0) <- newConnection
      (Just $ policyOf 0 0 3 TryAgainOnNextSubmit) noDelay
      (\attempt -> when (attempt == 2) $ putMVar entered () >> readMVar gate)
    killTransport conn0

    reconnecting <- submitInBackground connection
    within $ takeMVar entered
    close connection
    putMVar gate ()
    conn1 <- within $ readChan (serverConnections server)
    result <- within $ takeMVar reconnecting
    either (const True) (const False) result `shouldBe` True

    within $ waitUntil $ (== 1) <$> readIORef (fakeCloseCount conn1)
    readIORef (fakeCloseCount conn0) `shouldReturn` 1
    later <- try $ submit connection [command "PING"]
    either (const True) (const False) (later :: Either SomeException [RespData])
      `shouldBe` True
    readIORef (serverOpens server) `shouldReturn` 2
    readIORef (fakeCloseCount conn1) `shouldReturn` 1

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

policyOf :: Int -> Int -> Int -> AfterExhaustion -> ReconnectPolicy
policyOf base cap attempts exhaustion = ReconnectPolicy
  { reconnectPolicyBaseDelay = base
  , reconnectPolicyMaxDelay = cap
  , reconnectPolicyMaxAttempts = attempts
  , afterExhaustion = exhaustion
  }

noDelay :: Int -> IO ()
noDelay _ = return ()

noHook :: Int -> IO ()
noHook _ = return ()

refused :: IOError
refused = userError "connection refused"

sendFailure :: SomeException
sendFailure = toException $ userError "send failed"

recvFailure :: SomeException
recvFailure = toException $ userError "recv failed"

command :: ByteString -> Builder.Builder
command = Builder.byteString . commandBytes

commandBytes :: ByteString -> ByteString
commandBytes name =
  "*1\r\n$" <> BS.pack (map (fromIntegral . fromEnum) (show (BS.length name)))
    <> "\r\n" <> name <> "\r\n"

submitInBackground
  :: NodeConnection -> IO (MVar (Either SomeException [RespData]))
submitInBackground connection =
  submitInBackgroundCommand connection (command "PING")

submitInBackgroundCommand
  :: NodeConnection
  -> Builder.Builder
  -> IO (MVar (Either SomeException [RespData]))
submitInBackgroundCommand connection builder = do
  result <- newEmptyMVar
  _ <- forkIO $ try (submit connection [builder]) >>= putMVar result
  return result

deliveryOf :: Either SomeException a -> Maybe Delivery
deliveryOf = either commandDelivery (const Nothing)

isRefused :: Either SomeException a -> Bool
isRefused (Left failure) = show failure == show refused
isRefused (Right _)      = False

isCancellation :: Either SomeException a -> Bool
isCancellation (Left failure) =
  maybe False (const True) (fromException failure :: Maybe SomeAsyncException)
isCancellation (Right _) = False

shouldReturnRight
  :: (Show a, Eq a) => IO (Either SomeException a) -> a -> Expectation
shouldReturnRight action expected = do
  result <- action
  case result of
    Right value  -> value `shouldBe` expected
    Left failure -> expectationFailure $ "expected success, got " ++ show failure

waitUntil :: IO Bool -> IO ()
waitUntil condition = do
  done <- condition
  if done then return () else threadDelay 1000 >> waitUntil condition

within :: IO a -> IO a
within action = do
  result <- timeout 5000000 action
  maybe (throwIO $ userError "timed out waiting for the test fixture") return result
