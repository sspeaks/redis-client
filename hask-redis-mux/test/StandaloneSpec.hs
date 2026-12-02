{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           Control.Concurrent                    (forkFinally, forkIO,
                                                        killThread, threadDelay)
import           Control.Concurrent.Chan               (Chan, newChan, readChan,
                                                        writeChan)
import           Control.Concurrent.MVar               (MVar, newEmptyMVar,
                                                        putMVar, readMVar,
                                                        takeMVar, tryPutMVar,
                                                        tryTakeMVar)
import           Control.Exception                     (SomeException,
                                                        displayException,
                                                        fromException, throwIO,
                                                        toException, try)
import           Control.Monad                         (forM_, void, when)
import           Control.Monad.IO.Class                (liftIO)
import qualified Control.Monad.State                   as State
import           Data.ByteString                       (ByteString)
import qualified Data.ByteString                       as BS
import qualified Data.ByteString.Builder               as Builder
import qualified Data.ByteString.Lazy                  as LBS
import           Data.IORef                            (IORef,
                                                        atomicModifyIORef',
                                                        newIORef, readIORef)
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionStatus (..))
import           Database.Redis.Cluster                (NodeAddress (..))
import           Database.Redis.Cluster.ConnectionPool (ConnectionPoolException (..))
import           Database.Redis.Command                (ClientReplyModeUnsupported (..),
                                                        ClientReplyUncertainWrite (..),
                                                        ClientReplyValues (..),
                                                        RedisCommands (..),
                                                        encodeCommandBuilder,
                                                        runRedisCommandClient,
                                                        sendClientReplySkipAndCommand,
                                                        sendCommandWithoutReply)
import           Database.Redis.Command.Internal       (ClientState (..),
                                                        RedisCommandClient (..))
import           Database.Redis.Internal.Multiplexer   (MultiplexerException (..))
import           Database.Redis.Internal.MultiplexPool (MultiplexPoolException (..))
import           Database.Redis.RedisError             (RedisClientError (..),
                                                        RedisLifecycleFailure (..),
                                                        RedisProtocolFailure (..),
                                                        classifyRedisFailure)
import           Database.Redis.Resp                   (RespData (..))
import           Database.Redis.Standalone
import           System.Timeout                        (timeout)
import           Test.Hspec

data MockClient (a :: ConnectionStatus) where
  MockConnected
    :: !(IORef Int)
    -> !(MVar ByteString)
    -> !(IORef ByteString)
    -> !(MVar ByteString)
    -> MockClient 'Connected

instance Client MockClient where
  connect = error "MockClient: connect not supported"
  close (MockConnected closeCount _ _ _) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send (MockConnected _ _ sent sentEvent) lbs = liftIO $ do
    let bytes = LBS.toStrict lbs
    atomicModifyIORef' sent $ \old -> (old <> bytes, ())
    void $ tryPutMVar sentEvent bytes
  receive (MockConnected _ replies _ _) = liftIO $ takeMVar replies

data SendPhase
  = BeforeFirstByte
  | PartialSkip
  | BetweenSkipAndTarget
  | PartialTarget
  | AfterFullTransfer
  | CompleteTransfer
  deriving (Eq, Show)

data PhaseClient (a :: ConnectionStatus) where
  PhaseConnected
    :: !SendPhase
    -> !(IORef Bool)
    -> !(IORef Int)
    -> !(IORef ByteString)
    -> !(MVar ByteString)
    -> !(Maybe (MVar (), MVar ()))
    -> !Bool
    -> PhaseClient 'Connected

instance Client PhaseClient where
  connect = error "PhaseClient: connect not supported"
  close (PhaseConnected _ closed closeCount _ _ closeGate closeFails) =
    liftIO $ do
      atomicModifyIORef' closeCount $ \count -> (count + 1, ())
      atomicModifyIORef' closed $ \_ -> (True, ())
      case closeGate of
        Nothing -> return ()
        Just (started, release) -> do
          void $ tryPutMVar started ()
          takeMVar release
      when closeFails $ throwIO $ userError "injected close failure"
  send (PhaseConnected phase closed _ sent _ _ _) bytes = liftIO $ do
    isClosed <- readIORef closed
    when isClosed $ throwIO $ userError "attempted to reuse a closed connection"
    let payload = LBS.toStrict bytes
        skip = commandBytes ["CLIENT", "REPLY", "SKIP"]
        target = BS.drop (BS.length skip) payload
        write chunk = atomicModifyIORef' sent $ \old -> (old <> chunk, ())
        failWrite = throwIO $ userError ("injected " <> show phase <> " send failure")
    case phase of
      BeforeFirstByte      -> failWrite
      PartialSkip          -> write (BS.take 1 skip) >> failWrite
      BetweenSkipAndTarget -> write skip >> failWrite
      PartialTarget        -> write (skip <> BS.take 1 target) >> failWrite
      AfterFullTransfer    -> write payload >> failWrite
      CompleteTransfer     -> write payload
  receive (PhaseConnected _ _ _ _ replies _ _) = liftIO $ takeMVar replies

-- | A connection whose socket fails on the first read.
data ResetClient (a :: ConnectionStatus) where
  ResetConnected :: !(IORef Int) -> ResetClient 'Connected

instance Client ResetClient where
  connect = error "ResetClient: connect not supported"
  close (ResetConnected closeCount) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send _ _ = return ()
  receive _ = liftIO $ throwIO $ userError "connection reset by peer"

-- | A connection the test resets on demand. Each value put in its reply
-- channel is either a reply ('Just') or a reset ('Nothing').
data FlakyClient (a :: ConnectionStatus) where
  FlakyConnected :: !FlakyConnection -> FlakyClient 'Connected

data FlakyConnection = FlakyConnection
  { flakyCloseCount :: !(IORef Int)
  , flakyReplies    :: !(MVar (Maybe ByteString))
  , flakySent       :: !(MVar ())
  , flakyFrames     :: !(Chan ByteString)
    -- ^ Every frame sent on this connection, in order.
  }

instance Client FlakyClient where
  connect = error "FlakyClient: connect not supported"
  close (FlakyConnected connection) =
    liftIO $ atomicModifyIORef' (flakyCloseCount connection) $ \count ->
      (count + 1, ())
  send (FlakyConnected connection) bytes = liftIO $ do
    writeChan (flakyFrames connection) (LBS.toStrict bytes)
    void $ tryPutMVar (flakySent connection) ()
  receive (FlakyConnected connection) = liftIO $ do
    reply <- takeMVar (flakyReplies connection)
    maybe (throwIO $ userError "connection reset by peer") return reply

-- | Counts connection attempts and hands every new connection to the test.
data FlakyServer = FlakyServer
  { flakyAttempts       :: !(IORef Int)
  , flakyNewConnections :: !(Chan FlakyConnection)
  }

-- | A server whose connector first runs the given action with the 1-based
-- attempt number; the action may block or throw to simulate an outage.
newFlakyServer :: (Int -> IO ()) -> IO (FlakyServer, NodeAddress -> IO (FlakyClient 'Connected))
newFlakyServer beforeAttempt = do
  attempts <- newIORef 0
  connections <- newChan
  let connector _ = do
        attempt <- atomicModifyIORef' attempts $ \n -> (n + 1, n + 1)
        beforeAttempt attempt
        connection <- FlakyConnection
          <$> newIORef 0 <*> newEmptyMVar <*> newEmptyMVar <*> newChan
        writeChan connections connection
        return $ FlakyConnected connection
  return (FlakyServer attempts connections, connector)

main :: IO ()
main = hspec $ do
  describe "The shared failure classifier" $ do
    it "gives each library exception one public classification" $ do
      classifyRedisFailure (toException deadMultiplexer)
        `shouldBe` deadMultiplexerError
      classifyRedisFailure (toException parseFailure)
        `shouldBe` parseFailureError
      classifyRedisFailure (toException MultiplexerConnectionClosed)
        `shouldBe` RedisProtocolError RedisConnectionClosed
      classifyRedisFailure (toException MultiplexPoolClosed)
        `shouldBe` RedisLifecycleError RedisClientClosed
      classifyRedisFailure (toException ConnectionPoolClosed)
        `shouldBe` RedisLifecycleError RedisClientClosed
      classifyRedisFailure (toException $ ClientReplyModeUnsupported OFF)
        `shouldBe` RedisLifecycleError
          (RedisUnsupportedOperation $ toException $ ClientReplyModeUnsupported OFF)

    it "keeps classified errors and wraps unknown failures as transport failures" $ do
      let unknown = toException $ userError "socket closed"
      classifyRedisFailure (toException $ RedisServerError "ERR boom")
        `shouldBe` RedisServerError "ERR boom"
      classifyRedisFailure unknown `shouldBe` RedisTransportError unknown

    it "still lets callers catch the concrete exception type" $ do
      fromException (toException deadMultiplexer)
        `shouldSatisfy` \caught -> case caught of
          Just (MultiplexerDead "boom") -> True
          _                             -> False
      fromException (toException ConnectionPoolClosed)
        `shouldBe` Just ConnectionPoolClosed
      displayException (toException deadMultiplexer)
        `shouldBe` displayException deadMultiplexer

  describe "isConnectionLost" $ do
    it "is True for a transport failure from a lost connection" $
      isConnectionLost deadMultiplexerError `shouldBe` True

    it "is False for a client the caller closed" $
      isConnectionLost (RedisLifecycleError RedisClientClosed) `shouldBe` False

    it "is False for other failures" $ do
      isConnectionLost (RedisTransportError $ toException $ userError "dns")
        `shouldBe` False
      isConnectionLost parseFailureError `shouldBe` False
      isConnectionLost (RedisServerError "ERR boom") `shouldBe` False

    it "tells a lost connection from a closed client" $ do
      client <- createStandaloneClient
        (const $ ResetConnected <$> newIORef 0)
        (NodeAddress "127.0.0.1" 6379)
      _ <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      lost <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      lost `shouldSatisfy` lostConnection
      closeStandaloneClient client
      closed <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      closed `shouldBe` Left (RedisLifecycleError RedisClientClosed)
      closed `shouldNotSatisfy` lostConnection

  describe "Failure classification across standalone runners" $ do
    it "runStandaloneClient reports a dead multiplexer as a transport failure" $ do
      (client, _, _, _) <- createCommandClient
      result <- runStandaloneClient client
        (liftIO $ throwIO deadMultiplexer :: StandaloneCommandClient ())
      result `shouldBe` Left deadMultiplexerError
      closeStandaloneClient client

    it "runStandaloneClient reports a parse failure as a protocol failure" $ do
      (client, _, _, _) <- createCommandClient
      result <- runStandaloneClient client
        (liftIO $ throwIO parseFailure :: StandaloneCommandClient ())
      result `shouldBe` Left parseFailureError
      closeStandaloneClient client

    it "runRedis reports a dead multiplexer as a transport failure" $ do
      (config, closeCount, _) <- mockConfig
      result <- runRedis config
        (liftIO $ throwIO deadMultiplexer :: StandaloneCommandClient ())
      result `shouldBe` Left deadMultiplexerError
      readIORef closeCount `shouldReturn` 1

    it "runRedis reports a parse failure as a protocol failure" $ do
      (config, closeCount, _) <- mockConfig
      result <- runRedis config
        (liftIO $ throwIO parseFailure :: StandaloneCommandClient ())
      result `shouldBe` Left parseFailureError
      readIORef closeCount `shouldReturn` 1

    it "the sequential runner reports a dead multiplexer as a transport failure" $ do
      connection <- mockConnection
      result <- runRedisCommandClient (ClientState connection BS.empty)
        (liftIO $ throwIO deadMultiplexer)
      (result :: Either RedisClientError ()) `shouldBe` Left deadMultiplexerError

    it "the sequential runner reports a parse failure as a protocol failure" $ do
      connection <- mockConnection
      result <- runRedisCommandClient (ClientState connection BS.empty)
        (liftIO $ throwIO parseFailure)
      (result :: Either RedisClientError ()) `shouldBe` Left parseFailureError

  describe "runRedis" $ do
    it "returns the reply and closes its transport once" $ do
      (config, closeCount, replies) <- mockConfig
      putMVar replies "+PONG\r\n"
      result <- runRedis config (ping :: StandaloneCommandClient ByteString)
      result `shouldBe` Right "PONG"
      readIORef closeCount `shouldReturn` 1

    it "returns a Redis error reply as a server error and still closes" $ do
      (config, closeCount, replies) <- mockConfig
      putMVar replies "-ERR boom\r\n"
      result <- runRedis config (ping :: StandaloneCommandClient ByteString)
      result `shouldBe` Left (RedisServerError "ERR boom")
      readIORef closeCount `shouldReturn` 1

    it "returns a connect failure as a setup failure" $ do
      let failure = userError "connection refused"
          config = StandaloneConfig
            { standaloneNodeAddress = NodeAddress "127.0.0.1" 6379
            , standaloneConnector = \_ -> throwIO failure :: IO (MockClient 'Connected)
            , standaloneConnectionTimeout = 5
            , standaloneReconnect = Nothing
            , standaloneAuthentication = Nothing
            }
      result <- runRedis config (ping :: StandaloneCommandClient ByteString)
      result `shouldBe`
        Left (RedisLifecycleError $ RedisSetupFailure $ toException failure)

  describe "Standalone transport failure" $ do
    it "is reported as a transport failure, not as a user close" $ do
      closeCount <- newIORef 0
      client <- createStandaloneClient
        (const $ return $ ResetConnected closeCount)
        (NodeAddress "127.0.0.1" 6379)
      first <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      first `shouldSatisfy` isTransportError
      later <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      later `shouldSatisfy` lostConnection

      closeStandaloneClient client
      closed <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      closed `shouldBe` Left (RedisLifecycleError RedisClientClosed)

  describe "Opt-in standalone reconnect" $ do
    it "is off by default" $ do
      standaloneReconnect defaultStandaloneConfig `shouldBe` Nothing

    it "has documented default backoff and attempt limits" $
      defaultStandaloneReconnect `shouldBe` StandaloneReconnect
        { reconnectBaseDelay = 100000
        , reconnectMaxDelay = 5000000
        , reconnectMaxAttempts = 10
        }

    it "doubles the delay between attempts up to the maximum" $ do
      reconnectBackoffDelays (StandaloneReconnect 100 1000 6)
        `shouldBe` [100, 200, 400, 800, 1000]
      reconnectBackoffDelays (StandaloneReconnect 100 1000 1) `shouldBe` []
      reconnectBackoffDelays (StandaloneReconnect 100 1000 0) `shouldBe` []

    it "leaves a client without the option dead after a transport failure" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      client <- createStandaloneClientFromConfig
        (flakyConfig connector Nothing)
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      later <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      later `shouldSatisfy` lostConnection
      readIORef (flakyAttempts server) `shouldReturn` 1
      closeStandaloneClient client
      readIORef (flakyCloseCount conn0) `shouldReturn` 1

    it "returns the transport error in flight, then serves later commands on a new connection" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      next <- pingInBackground client
      conn1 <- within $ readChan (flakyNewConnections server)
      within $ takeMVar (flakySent conn1)
      putMVar (flakyReplies conn1) (Just "+PONG\r\n")
      within (takeMVar next) `shouldReturn` Right "PONG"

      readIORef (flakyAttempts server) `shouldReturn` 2
      readIORef (flakyCloseCount conn0) `shouldReturn` 1
      closeStandaloneClient client
      readIORef (flakyCloseCount conn0) `shouldReturn` 1
      readIORef (flakyCloseCount conn1) `shouldReturn` 1

    it "reconnects once and closes the dead transport once when many callers fail together" $ do
      entered <- newEmptyMVar
      gate <- newEmptyMVar
      (server, connector) <- newFlakyServer $ \attempt ->
        when (attempt == 2) $ putMVar entered () >> readMVar gate
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      let callers = 8 :: Int
      results <- mapM (const $ pingInBackground client) [1 .. callers]
      within $ takeMVar entered
      -- Let the other callers find the dead connection and queue behind
      -- the reconnect in progress.
      threadDelay 50000
      putMVar gate ()
      conn1 <- within $ readChan (flakyNewConnections server)
      forM_ [1 .. callers] $ \_ -> putMVar (flakyReplies conn1) (Just "+PONG\r\n")
      forM_ results $ \result -> within (takeMVar result) `shouldReturn` Right "PONG"

      readIORef (flakyAttempts server) `shouldReturn` 2
      readIORef (flakyCloseCount conn0) `shouldReturn` 1
      closeStandaloneClient client
      readIORef (flakyCloseCount conn0) `shouldReturn` 1

    it "does not reconnect when a caller is cancelled" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      cancelled <- forkIO $ void $
        runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      within $ takeMVar (flakySent conn0)
      killThread cancelled

      next <- pingInBackground client
      putMVar (flakyReplies conn0) (Just "+CANCELLED\r\n")
      putMVar (flakyReplies conn0) (Just "+PONG\r\n")
      within (takeMVar next) `shouldReturn` Right "PONG"
      readIORef (flakyAttempts server) `shouldReturn` 1
      readIORef (flakyCloseCount conn0) `shouldReturn` 0
      closeStandaloneClient client

    it "releases the reconnect to the next caller when the reconnecting caller is cancelled" $ do
      entered <- newEmptyMVar
      gate <- newEmptyMVar :: IO (MVar ())
      (server, connector) <- newFlakyServer $ \attempt ->
        when (attempt == 2) $ putMVar entered () >> readMVar gate
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      reconnecting <- forkIO $ void $
        runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      within $ takeMVar entered
      killThread reconnecting

      next <- pingInBackground client
      conn1 <- within $ readChan (flakyNewConnections server)
      within $ takeMVar (flakySent conn1)
      putMVar (flakyReplies conn1) (Just "+PONG\r\n")
      within (takeMVar next) `shouldReturn` Right "PONG"
      readIORef (flakyAttempts server) `shouldReturn` 3
      closeStandaloneClient client

    it "keeps close terminal" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      closeStandaloneClient client
      closed <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      closed `shouldBe` Left (RedisLifecycleError RedisClientClosed)
      readIORef (flakyAttempts server) `shouldReturn` 1
      readIORef (flakyCloseCount conn0) `shouldReturn` 1

    it "retries a failed connection attempt after a backoff" $ do
      (server, connector) <- newFlakyServer $ \attempt ->
        when (attempt == 2) $ throwIO $ userError "connection refused"
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      next <- pingInBackground client
      conn1 <- within $ readChan (flakyNewConnections server)
      within $ takeMVar (flakySent conn1)
      putMVar (flakyReplies conn1) (Just "+PONG\r\n")
      within (takeMVar next) `shouldReturn` Right "PONG"
      readIORef (flakyAttempts server) `shouldReturn` 3
      closeStandaloneClient client

    it "stays dead once the attempts run out" $ do
      let refused = userError "connection refused"
      (server, connector) <- newFlakyServer $ \attempt ->
        when (attempt > 1) $ throwIO refused
      client <- createStandaloneClientFromConfig
        (flakyConfig connector (Just fastReconnect { reconnectMaxAttempts = 2 }))
      conn0 <- within $ readChan (flakyNewConnections server)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      exhausted <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      exhausted `shouldBe` Left (RedisTransportError $ toException refused)
      readIORef (flakyAttempts server) `shouldReturn` 3

      later <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      later `shouldSatisfy` lostConnection
      readIORef (flakyAttempts server) `shouldReturn` 3

      closeStandaloneClient client
      closed <- runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      closed `shouldBe` Left (RedisLifecycleError RedisClientClosed)
      readIORef (flakyCloseCount conn0) `shouldReturn` 1

  describe "Standalone client lifecycle" $ do
    it "owns its transport, closes once, and remains terminal" $ do
      connectionCount <- newIORef (0 :: Int)
      closeCount <- newIORef (0 :: Int)
      replies <- newEmptyMVar
      sent <- newIORef BS.empty
      sentEvent <- newEmptyMVar
      let connector _ = do
            atomicModifyIORef' connectionCount $ \count -> (count + 1, ())
            return $ MockConnected closeCount replies sent sentEvent

      client <- createStandaloneClient connector (NodeAddress "127.0.0.1" 6379)
      closeStandaloneClient client
      closeStandaloneClient client

      result <- runStandaloneClient client
        (ping :: StandaloneCommandClient ByteString)
      result `shouldBe` Left (RedisLifecycleError RedisClientClosed)
      readIORef connectionCount `shouldReturn` 1
      readIORef closeCount `shouldReturn` 1

  describe "Standalone configured credentials" $ do
    it "has no credentials by default" $
      standaloneAuthentication defaultStandaloneConfig `shouldBe` Nothing

    it "sends AUTH for a password before the first command" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      created <- createInBackground $
        (flakyConfig connector Nothing)
          { standaloneAuthentication = Just (Password "password-secret") }
      conn0 <- within $ readChan (flakyNewConnections server)
      expectAuthentication conn0
        (commandBytes ["AUTH", "password-secret"]) "+OK\r\n"
      client <- within (takeMVar created) >>= either throwIO return

      expectPing client conn0
      closeStandaloneClient client

    it "sends HELLO 2 AUTH for an ACL user before the first command" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      created <- createInBackground $
        (flakyConfig connector Nothing)
          { standaloneAuthentication = Just (ACL "acl-user" "acl-secret") }
      conn0 <- within $ readChan (flakyNewConnections server)
      expectAuthentication conn0
        (commandBytes ["HELLO", "2", "AUTH", "acl-user", "acl-secret"])
        "*2\r\n$5\r\nproto\r\n:2\r\n"
      client <- within (takeMVar created) >>= either throwIO return

      expectPing client conn0
      closeStandaloneClient client

    it "fails to connect with rejected credentials and closes the transport" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      created <- createInBackground $
        (flakyConfig connector Nothing)
          { standaloneAuthentication = Just (Password "wrong") }
      conn0 <- within $ readChan (flakyNewConnections server)
      within (readChan (flakyFrames conn0))
        `shouldReturn` commandBytes ["AUTH", "wrong"]
      putMVar (flakyReplies conn0) (Just wrongPassword)
      outcome <- within (takeMVar created)
      case outcome of
        Left failure ->
          fromException failure `shouldBe` Just (AuthenticationFailed flakyAddress)
        Right client -> do
          closeStandaloneClient client
          expectationFailure "connected with rejected credentials"
      readIORef (flakyCloseCount conn0) `shouldReturn` 1

    it "authenticates the new connection again after a reconnect" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      created <- createInBackground $
        (flakyConfig connector (Just fastReconnect))
          { standaloneAuthentication = Just (Password "password-secret") }
      conn0 <- within $ readChan (flakyNewConnections server)
      expectAuthentication conn0
        (commandBytes ["AUTH", "password-secret"]) "+OK\r\n"
      client <- within (takeMVar created) >>= either throwIO return
      void $ tryTakeMVar (flakySent conn0)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      next <- pingInBackground client
      conn1 <- within $ readChan (flakyNewConnections server)
      expectAuthentication conn1
        (commandBytes ["AUTH", "password-secret"]) "+OK\r\n"
      within (readChan (flakyFrames conn1)) `shouldReturn` commandBytes ["PING"]
      putMVar (flakyReplies conn1) (Just "+PONG\r\n")
      within (takeMVar next) `shouldReturn` Right "PONG"
      closeStandaloneClient client

    it "returns a rejected credential on reconnect as a connect-time authentication failure" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      created <- createInBackground $
        (flakyConfig connector (Just fastReconnect { reconnectMaxAttempts = 1 }))
          { standaloneAuthentication = Just (Password "password-secret") }
      conn0 <- within $ readChan (flakyNewConnections server)
      expectAuthentication conn0
        (commandBytes ["AUTH", "password-secret"]) "+OK\r\n"
      client <- within (takeMVar created) >>= either throwIO return
      void $ tryTakeMVar (flakySent conn0)
      failInFlight client conn0 >>= (`shouldSatisfy` isTransportError)

      next <- pingInBackground client
      conn1 <- within $ readChan (flakyNewConnections server)
      within (readChan (flakyFrames conn1))
        `shouldReturn` commandBytes ["AUTH", "password-secret"]
      putMVar (flakyReplies conn1) (Just wrongPassword)
      result <- within (takeMVar next)
      result `shouldBe`
        Left (classifyRedisFailure $ toException $ AuthenticationFailed flakyAddress)
      case result of
        Left (RedisTransportError cause) ->
          fromException cause `shouldBe` Just (AuthenticationFailed flakyAddress)
        _ -> expectationFailure $ "unexpected result: " <> show result
      readIORef (flakyCloseCount conn1) `shouldReturn` 1
      closeStandaloneClient client

    it "rejects runtime auth without sending anything" $ do
      (server, connector) <- newFlakyServer (const $ return ())
      client <- createStandaloneClientFromConfig (flakyConfig connector Nothing)
      conn0 <- within $ readChan (flakyNewConnections server)
      result <- within $ runStandaloneClient client (auth "user" "secret")
      case result of
        Left (RedisLifecycleError (RedisUnsupportedOperation cause)) ->
          fromException cause `shouldBe` Just RuntimeAuthenticationUnsupported
        _ -> expectationFailure $ "runtime auth was not rejected: " <> show result
      tryTakeMVar (flakySent conn0) `shouldReturn` Nothing
      closeStandaloneClient client

  describe "Standalone CLIENT REPLY protocol" $ do
    it "rejects OFF and SKIP before sending, leaving later commands reply-safe" $ do
      (client, replies, sent, sentEvent) <- createCommandClient
      forM_ [OFF, SKIP, SKIP] $ \mode -> do
        result <- runStandaloneClient client
          (clientReply mode :: StandaloneCommandClient (Maybe RespData))
        case result of
          Left (RedisLifecycleError (RedisUnsupportedOperation cause)) ->
            fromException cause `shouldBe` Just (ClientReplyModeUnsupported mode)
          _ -> expectationFailure "unsupported reply mode was not typed"
      tryTakeMVar sentEvent `shouldReturn` Nothing
      readIORef sent `shouldReturn` BS.empty

      pinged <- newEmptyMVar
      _ <- forkResult pinged $
        runStandaloneClient client ping
      awaitSent sentEvent `shouldReturn` Just (commandBytes ["PING"])
      putMVar replies "+PONG\r\n"
      takeMVar pinged >>= \pingResult -> case pingResult of
        Right (Right "PONG") -> return ()
        _                               -> expectationFailure "PING did not remain reply-safe after OFF rejection"
      closeStandaloneClient client

    it "sends ON and consumes only its restored reply" $ do
      (client, replies, _, sentEvent) <- createCommandClient
      restored <- newEmptyMVar
      _ <- forkResult restored $
        runStandaloneClient client
          (clientReply ON :: StandaloneCommandClient (Maybe RespData))
      awaitSent sentEvent `shouldReturn` Just (commandBytes ["CLIENT", "REPLY", "ON"])
      putMVar replies "+OK\r\n"
      takeMVar restored >>= \result -> case result of
        Right (Right (Just (RespSimpleString "OK"))) -> return ()
        _                                     -> expectationFailure "CLIENT REPLY ON did not consume its reply"
      closeStandaloneClient client

    it "keeps OFF and restoration usable on a dedicated sequential connection" $ do
      closeCount <- newIORef 0
      replies <- newEmptyMVar
      sent <- newIORef BS.empty
      sentEvent <- newEmptyMVar
      let connection = MockConnected closeCount replies sent sentEvent
      putMVar replies "+OK\r\n"

      restored <- runSequential connection $ do
        _ <- clientReply OFF
        sendCommandWithoutReply ["SET", "filler-key", "filler-value"]
        clientReply ON
      restored `shouldBe` Just (RespSimpleString "OK")
      readIORef sent `shouldReturn`
        commandBytes ["CLIENT", "REPLY", "OFF"]
          <> commandBytes ["SET", "filler-key", "filler-value"]
          <> commandBytes ["CLIENT", "REPLY", "ON"]
      putMVar replies "+PONG\r\n"
      pinged <- runSequential connection ping
      pinged `shouldBe` "PONG"
      readIORef sent `shouldReturn`
        commandBytes ["CLIENT", "REPLY", "OFF"]
          <> commandBytes ["SET", "filler-key", "filler-value"]
          <> commandBytes ["CLIENT", "REPLY", "ON"]
          <> commandBytes ["PING"]

    it "binds SKIP to its target and preserves the following response" $ do
      closeCount <- newIORef 0
      replies <- newEmptyMVar
      sent <- newIORef BS.empty
      sentEvent <- newEmptyMVar
      let connection = MockConnected closeCount replies sent sentEvent
      putMVar replies "+PONG\r\n"

      response <- runSequential connection $ do
        sendClientReplySkipAndCommand ["PING"]
        ping
      response `shouldBe` "PONG"
      readIORef sent `shouldReturn`
        commandBytes ["CLIENT", "REPLY", "SKIP"]
          <> commandBytes ["PING"]
          <> commandBytes ["PING"]

    it "keeps a following error response aligned after a skipped error target" $ do
      closeCount <- newIORef 0
      replies <- newEmptyMVar
      sent <- newIORef BS.empty
      sentEvent <- newEmptyMVar
      let connection = MockConnected closeCount replies sent sentEvent
      putMVar replies "-ERR following command failed\r\n"

      response <- try $ runSequential connection $ do
        sendClientReplySkipAndCommand ["NOT-A-REDIS-COMMAND"]
        ping
      response `shouldBe`
        (Left (RedisServerError "ERR following command failed")
          :: Either RedisClientError ByteString)
      readIORef sent `shouldReturn`
        commandBytes ["CLIENT", "REPLY", "SKIP"]
          <> commandBytes ["NOT-A-REDIS-COMMAND"]
          <> commandBytes ["PING"]

  describe "CLIENT REPLY SKIP uncertain transfer safety" $ do
    forM_
      [ (BeforeFirstByte, BS.empty)
      , (PartialSkip, BS.take 1 (commandBytes ["CLIENT", "REPLY", "SKIP"]))
      , (BetweenSkipAndTarget, commandBytes ["CLIENT", "REPLY", "SKIP"])
      , ( PartialTarget
        , commandBytes ["CLIENT", "REPLY", "SKIP"]
            <> BS.take 1 (commandBytes ["PING"])
        )
      , ( AfterFullTransfer
        , commandBytes ["CLIENT", "REPLY", "SKIP"] <> commandBytes ["PING"]
        )
      ] $ \(phase, expectedBytes) ->
        it ("closes once after " <> show phase) $ do
          (connection, sent, closeCount, _) <- createPhaseClient phase Nothing False
          result <- try $ runSequential connection $
            sendClientReplySkipAndCommand ["PING"]
          result `shouldSatisfy` isFailure
          readIORef sent `shouldReturn` expectedBytes
          readIORef closeCount `shouldReturn` 1

    it "fails closed on the old identity and aligns a reconnect response" $ do
      (failedConnection, sent, closeCount, _) <-
        createPhaseClient PartialTarget Nothing False
      firstResult <- try $ runSequential failedConnection $
        sendClientReplySkipAndCommand ["PING"]
      firstResult `shouldSatisfy` isFailure
      readIORef closeCount `shouldReturn` 1
      bytesBeforeReuse <- readIORef sent

      oldIdentity <- try $ runSequential failedConnection
        ping
      oldIdentity `shouldSatisfy` isFailure
      readIORef sent `shouldReturn` bytesBeforeReuse
      readIORef closeCount `shouldReturn` 1

      (replacement, replacementSent, replacementCloseCount, replacementReplies) <-
        createPhaseClient CompleteTransfer Nothing False
      putMVar replacementReplies "+PONG\r\n"
      runSequential replacement ping
        `shouldReturn` "PONG"
      readIORef replacementSent `shouldReturn` commandBytes ["PING"]
      readIORef replacementCloseCount `shouldReturn` 0

    it "retains the primary write failure when close also fails" $ do
      (connection, _, closeCount, _) <-
        createPhaseClient BeforeFirstByte Nothing True
      result <- try $ runSequential connection $
        sendClientReplySkipAndCommand ["PING"]
      case result of
        Left failure -> do
          let uncertain = fromException failure :: Maybe ClientReplyUncertainWrite
          case uncertain of
            Just details -> do
              displayException (clientReplyPrimaryError details)
                `shouldContain` "injected BeforeFirstByte send failure"
              displayException (clientReplyCloseError details)
                `shouldContain` "injected close failure"
            Nothing -> expectationFailure "write and close failure was not retained"
        Right () -> expectationFailure "uncertain write unexpectedly succeeded"
      readIORef closeCount `shouldReturn` 1

    it "closes exactly once when cancellation races a blocked teardown" $ do
      closeStarted <- newEmptyMVar
      releaseClose <- newEmptyMVar
      (connection, _, closeCount, _) <- createPhaseClient
        AfterFullTransfer (Just (closeStarted, releaseClose)) False
      completed <- newEmptyMVar
      worker <- forkFinally
        (runSequential connection $ sendClientReplySkipAndCommand ["PING"])
        (putMVar completed)
      timeout 1000000 (takeMVar closeStarted) `shouldReturn` Just ()
      cancellationReturned <- newEmptyMVar
      _ <- forkIO $ killThread worker >> putMVar cancellationReturned ()
      threadDelay 10000
      putMVar releaseClose ()
      result <- timeout 1000000 (takeMVar completed)
      result `shouldSatisfy` maybe False isFailure
      timeout 1000000 (takeMVar cancellationReturned) `shouldReturn` Just ()
      readIORef closeCount `shouldReturn` 1

createCommandClient
  :: IO (StandaloneClient, MVar ByteString, IORef ByteString, MVar ByteString)
createCommandClient = do
  closeCount <- newIORef 0
  replies <- newEmptyMVar
  sent <- newIORef BS.empty
  sentEvent <- newEmptyMVar
  client <- createStandaloneClient
    (const $ return $ MockConnected closeCount replies sent sentEvent)
    (NodeAddress "127.0.0.1" 6379)
  return (client, replies, sent, sentEvent)

-- | Answer the setup exchange on a new connection: the credential command,
-- then the two CLIENT SETINFO commands.
expectAuthentication :: FlakyConnection -> ByteString -> ByteString -> IO ()
expectAuthentication connection expectedCommand reply = do
  within (readChan (flakyFrames connection)) `shouldReturn` expectedCommand
  putMVar (flakyReplies connection) (Just reply)
  forM_ ["LIB-NAME", "LIB-VER"] $ \attribute -> do
    frame <- within $ readChan (flakyFrames connection)
    frame `shouldSatisfy` \sent ->
      "SETINFO" `BS.isInfixOf` sent && attribute `BS.isInfixOf` sent
    putMVar (flakyReplies connection) (Just "+OK\r\n")

-- | Run a PING on the client and answer it on the given connection.
expectPing :: StandaloneClient -> FlakyConnection -> IO ()
expectPing client connection = do
  next <- pingInBackground client
  within (readChan (flakyFrames connection)) `shouldReturn` commandBytes ["PING"]
  putMVar (flakyReplies connection) (Just "+PONG\r\n")
  within (takeMVar next) `shouldReturn` Right "PONG"

createInBackground
  :: (Client client)
  => StandaloneConfig client
  -> IO (MVar (Either SomeException StandaloneClient))
createInBackground config = do
  result <- newEmptyMVar
  _ <- forkIO $ try (createStandaloneClientFromConfig config) >>= putMVar result
  return result

wrongPassword :: ByteString
wrongPassword = "-WRONGPASS invalid username-password pair\r\n"

flakyAddress :: NodeAddress
flakyAddress = NodeAddress "127.0.0.1" 6379

commandBytes :: [ByteString] -> ByteString
commandBytes =
  LBS.toStrict . Builder.toLazyByteString . encodeCommandBuilder

forkResult
  :: MVar (Either SomeException a)
  -> IO a
  -> IO ()
forkResult result action = do
  _ <- forkIO $ try action >>= putMVar result
  return ()

awaitSent :: MVar ByteString -> IO (Maybe ByteString)
awaitSent = timeout 1000000 . takeMVar

runSequential
  :: (Client client)
  => client 'Connected
  -> RedisCommandClient client a
  -> IO a
runSequential client action =
  State.evalStateT (unRedisCommandClient action) (ClientState client BS.empty)

createPhaseClient
  :: SendPhase
  -> Maybe (MVar (), MVar ())
  -> Bool
  -> IO
       ( PhaseClient 'Connected
       , IORef ByteString
       , IORef Int
       , MVar ByteString
       )
createPhaseClient phase closeGate closeFails = do
  closed <- newIORef False
  closeCount <- newIORef 0
  sent <- newIORef BS.empty
  replies <- newEmptyMVar
  return
    ( PhaseConnected phase closed closeCount sent replies closeGate closeFails
    , sent
    , closeCount
    , replies
    )

deadMultiplexer :: MultiplexerException
deadMultiplexer = MultiplexerDead "boom"

deadMultiplexerError :: RedisClientError
deadMultiplexerError = RedisTransportError $ toException deadMultiplexer

-- | Whether a call failed because the client lost its connection.
lostConnection :: Either RedisClientError a -> Bool
lostConnection = either isConnectionLost (const False)

parseFailure :: MultiplexerException
parseFailure = MultiplexerParseError "bad frame"

parseFailureError :: RedisClientError
parseFailureError = RedisProtocolError $ RedisParseFailure "bad frame"

fastReconnect :: StandaloneReconnect
fastReconnect = StandaloneReconnect
  { reconnectBaseDelay = 1000
  , reconnectMaxDelay = 4000
  , reconnectMaxAttempts = 3
  }

flakyConfig
  :: (NodeAddress -> IO (FlakyClient 'Connected))
  -> Maybe StandaloneReconnect
  -> StandaloneConfig FlakyClient
flakyConfig connector policy = StandaloneConfig
  { standaloneNodeAddress = NodeAddress "127.0.0.1" 6379
  , standaloneConnector = connector
  , standaloneConnectionTimeout = 5
  , standaloneReconnect = policy
  , standaloneAuthentication = Nothing
  }

-- | Send a PING, then reset the connection under it, and return its result.
failInFlight
  :: StandaloneClient -> FlakyConnection -> IO (Either RedisClientError ByteString)
failInFlight client connection = do
  result <- pingInBackground client
  within $ takeMVar (flakySent connection)
  putMVar (flakyReplies connection) Nothing
  within $ takeMVar result

pingInBackground
  :: StandaloneClient -> IO (MVar (Either RedisClientError ByteString))
pingInBackground client = do
  result <- newEmptyMVar
  _ <- forkIO $
    runStandaloneClient client (ping :: StandaloneCommandClient ByteString)
      >>= putMVar result
  return result

within :: IO a -> IO a
within action = do
  result <- timeout 5000000 action
  maybe (throwIO $ userError "timed out waiting for the test fixture") return result

isTransportError :: Either RedisClientError a -> Bool
isTransportError (Left (RedisTransportError _)) = True
isTransportError _                              = False

mockConnection :: IO (MockClient 'Connected)
mockConnection =
  MockConnected <$> newIORef 0 <*> newEmptyMVar <*> newIORef BS.empty <*> newEmptyMVar

mockConfig :: IO (StandaloneConfig MockClient, IORef Int, MVar ByteString)
mockConfig = do
  closeCount <- newIORef 0
  replies <- newEmptyMVar
  sent <- newIORef BS.empty
  sentEvent <- newEmptyMVar
  let config = StandaloneConfig
        { standaloneNodeAddress = NodeAddress "127.0.0.1" 6379
        , standaloneConnector =
            const $ return $ MockConnected closeCount replies sent sentEvent
        , standaloneConnectionTimeout = 5
        , standaloneReconnect = Nothing
        , standaloneAuthentication = Nothing
        }
  return (config, closeCount, replies)

isFailure :: Either SomeException a -> Bool
isFailure (Left _)  = True
isFailure (Right _) = False
