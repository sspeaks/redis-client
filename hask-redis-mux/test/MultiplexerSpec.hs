{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           Control.Concurrent                  (forkFinally, forkIO,
                                                      forkOn, killThread,
                                                      threadDelay)
import           Control.Concurrent.Async            (async, cancel, waitCatch)
import           Control.Concurrent.MVar             (MVar, newEmptyMVar,
                                                      putMVar, takeMVar,
                                                      tryPutMVar)
import           Control.Exception                   (AsyncException (ThreadKilled),
                                                      SomeAsyncException,
                                                      SomeException,
                                                      fromException, throwIO,
                                                      toException, try,
                                                      uninterruptibleMask_)
import           Control.Monad                       (replicateM, replicateM_,
                                                      void)
import           Control.Monad.IO.Class              (liftIO)
import           Data.ByteString                     (ByteString)
import qualified Data.ByteString                     as BS
import qualified Data.ByteString.Builder             as Builder
import qualified Data.ByteString.Lazy                as LBS
import           Data.IORef                          (IORef, atomicModifyIORef',
                                                      newIORef, readIORef)
import           Database.Redis.Client               (Client (..),
                                                      ConnectionStatus (..))
import           Database.Redis.Cluster              (NodeAddress (..))
import           Database.Redis.Internal.Multiplexer
import           Database.Redis.RedisError           (RedisClientError (..),
                                                      RedisProtocolFailure (..),
                                                      classifyRedisFailure)
import           Database.Redis.Resp                 (Encodable (..),
                                                      RespData (..))
import           System.Timeout                      (timeout)
import           Test.Hspec

-- ---------------------------------------------------------------------------
-- Mock client for testing without a real Redis connection
-- ---------------------------------------------------------------------------

-- | A mock client that uses IORef-based queues for send/receive.
-- Sent data is accumulated in sendBuf; recv reads from recvBuf.
data MockClient (a :: ConnectionStatus) where
  MockConnected :: !(IORef ByteString)  -- sendBuf (accumulates sent data)
                -> !(IORef [ByteString]) -- recvQueue (list of chunks to return)
                -> MockClient 'Connected

instance Client MockClient where
  connect = error "MockClient: connect not supported"
  close _ = return ()
  send (MockConnected sendBuf _) lbs = liftIO $ do
    let !bs = LBS.toStrict lbs
    atomicModifyIORef' sendBuf $ \old -> (old <> bs, ())
  receive (MockConnected _ recvQueue) = liftIO $ recvLoop recvQueue

-- | Polling recv loop — retries until data is available.
recvLoop :: IORef [ByteString] -> IO ByteString
recvLoop recvQueue = do
  mChunk <- atomicModifyIORef' recvQueue $ \xs ->
    case xs of
      []     -> ([], Nothing)
      (y:ys) -> (ys, Just y)
  case mChunk of
    Just chunk -> return chunk
    Nothing -> do
      threadDelay 1000
      recvLoop recvQueue

-- | Create a mock client and return (client, addRecvData).
-- addRecvData pushes response bytes that the reader thread will consume.
createMockClient :: IO (MockClient 'Connected, ByteString -> IO ())
createMockClient = do
  sendBuf <- newIORef BS.empty
  recvQueue <- newIORef []
  let client = MockConnected sendBuf recvQueue
      addRecv bs = atomicModifyIORef' recvQueue $ \xs -> (xs ++ [bs], ())
  return (client, addRecv)

data RecordingClient (a :: ConnectionStatus) where
  RecordingConnected
    :: !(IORef [ByteString])
    -> !(IORef [ByteString])
    -> RecordingClient 'Connected

instance Client RecordingClient where
  connect = error "RecordingClient: connect not supported"
  close _ = return ()
  send (RecordingConnected sendLog _) lbs =
    liftIO $
      atomicModifyIORef' sendLog $ \batches ->
        (batches ++ [LBS.toStrict lbs], ())
  receive (RecordingConnected _ recvQueue) =
    liftIO $ recvLoop recvQueue

createRecordingClient
  :: IO (RecordingClient 'Connected, ByteString -> IO (), IO [ByteString])
createRecordingClient = do
  sendLog <- newIORef []
  recvQueue <- newIORef []
  let client = RecordingConnected sendLog recvQueue
      addRecv bs = atomicModifyIORef' recvQueue $ \xs -> (xs ++ [bs], ())
  return (client, addRecv, readIORef sendLog)

-- | Transport that confirms the writer reached 'send' and then withholds all
-- responses. This lets lifecycle tests deterministically destroy a mux after
-- its first slot has moved from the command queue to the pending queue.
data BlockingClient (a :: ConnectionStatus) where
  BlockingConnected :: !(MVar ()) -> !(MVar ByteString) -> BlockingClient 'Connected

instance Client BlockingClient where
  connect = error "BlockingClient: connect not supported"
  close _ = return ()
  send (BlockingConnected sent _) _ =
    liftIO $ void $ tryPutMVar sent ()
  receive (BlockingConnected _ replies) =
    liftIO $ takeMVar replies

createBlockingClient :: IO (BlockingClient 'Connected, IO (), ByteString -> IO ())
createBlockingClient = do
  sent <- newEmptyMVar
  replies <- newEmptyMVar
  let awaitSend = do
        observed <- timeout 1000000 (takeMVar sent)
        observed `shouldBe` Just ()
      reply = putMVar replies
  return (BlockingConnected sent replies, awaitSend, reply)

-- | Transport whose every 'send' and 'recv' waits for the test to decide its
-- outcome. 'send' signals that the writer entered it before waiting, so a
-- test knows exactly which commands are in the writer's batch.
data GatedClient (a :: ConnectionStatus) where
  GatedConnected
    :: !(MVar ())
    -> !(MVar (Either SomeException ()))
    -> !(MVar (Either SomeException ByteString))
    -> GatedClient 'Connected

instance Client GatedClient where
  connect = error "GatedClient: connect not supported"
  close _ = return ()
  send (GatedConnected entered gate _) _ = liftIO $ do
    putMVar entered ()
    takeMVar gate >>= either throwIO return
  receive (GatedConnected _ _ replies) =
    liftIO $ takeMVar replies >>= either throwIO return

data Gates = Gates
  { awaitWriterInSend :: IO ()
  , finishSend        :: Either SomeException () -> IO ()
  , finishRecv        :: Either SomeException ByteString -> IO ()
  }

createGatedMultiplexer :: IO (Multiplexer, Gates)
createGatedMultiplexer = do
  entered <- newEmptyMVar
  gate <- newEmptyMVar
  replies <- newEmptyMVar
  let client = GatedConnected entered gate replies
      awaitEntered = do
        observed <- timeout 1000000 (takeMVar entered)
        observed `shouldBe` Just ()
  mux <- createMultiplexer client (receive client)
  return (mux, Gates awaitEntered (putMVar gate) (putMVar replies))

-- | Transport with a reader-owned first slot, a pending second slot whose send
-- is uninterruptibly gated, and a blocked writer that leaves later submissions
-- queued. It exposes deterministic lifecycle barriers for teardown tests.
data TeardownClient (a :: ConnectionStatus) where
  TeardownConnected
    :: !(IORef Int)
    -> !(MVar ())
    -> !(MVar ())
    -> !(MVar ())
    -> !(MVar ())
    -> !(MVar ByteString)
    -> !(MVar ())
    -> !(MVar ())
    -> TeardownClient 'Connected

instance Client TeardownClient where
  connect = error "TeardownClient: connect not supported"
  close (TeardownConnected _ _ _ _ _ _ closeStarted releaseClose) =
    liftIO $ do
      void $ tryPutMVar closeStarted ()
      takeMVar releaseClose
  send (TeardownConnected sendCount firstSent secondSendGated releaseSecond _ _ _ _) _ =
    liftIO $ do
      sendNumber <- atomicModifyIORef' sendCount $ \count ->
        let next = count + 1
        in (next, next)
      case sendNumber of
        1 -> void $ tryPutMVar firstSent ()
        2 -> uninterruptibleMask_ $ do
          void $ tryPutMVar secondSendGated ()
          takeMVar releaseSecond
        _ -> return ()
  receive (TeardownConnected _ _ _ _ receiveStarted replies _ _) =
    liftIO $ do
      void $ tryPutMVar receiveStarted ()
      takeMVar replies

createTeardownClient
  :: IO
       ( TeardownClient 'Connected
       , IO ()
       , IO ()
       , IO ()
       , IO ()
       , IO ()
       , IO ()
       )
createTeardownClient = do
  sendCount <- newIORef 0
  firstSent <- newEmptyMVar
  secondSendGated <- newEmptyMVar
  releaseSecond <- newEmptyMVar
  receiveStarted <- newEmptyMVar
  replies <- newEmptyMVar
  closeStarted <- newEmptyMVar
  releaseClose <- newEmptyMVar
  let await barrier = do
        observed <- timeout 1000000 (takeMVar barrier)
        observed `shouldBe` Just ()
  return
    ( TeardownConnected
        sendCount firstSent secondSendGated releaseSecond receiveStarted replies
        closeStarted releaseClose
    , await firstSent
    , await secondSendGated
    , await receiveStarted
    , putMVar releaseSecond ()
    , await closeStarted
    , putMVar releaseClose ()
    )

data AcquisitionClient (a :: ConnectionStatus) where
  AcquisitionConnected
    :: !(IORef Int)
    -> !(IORef Int)
    -> !(MVar ByteString)
    -> AcquisitionClient 'Connected

instance Client AcquisitionClient where
  connect = error "AcquisitionClient: connect not supported"
  close (AcquisitionConnected closeCount _ _) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send (AcquisitionConnected _ workerStarts _) _ =
    liftIO $ atomicModifyIORef' workerStarts $ \count -> (count + 1, ())
  receive (AcquisitionConnected _ workerStarts replies) = liftIO $ do
    atomicModifyIORef' workerStarts $ \count -> (count + 1, ())
    takeMVar replies

data ClosingClient (a :: ConnectionStatus) where
  ClosingConnected
    :: !(IORef Int)
    -> !(MVar ())
    -> !(MVar ())
    -> !(MVar ByteString)
    -> ClosingClient 'Connected

instance Client ClosingClient where
  connect = error "ClosingClient: connect not supported"
  close (ClosingConnected closeCount closeStarted releaseClose _) = liftIO $ do
    atomicModifyIORef' closeCount $ \count -> (count + 1, ())
    void $ tryPutMVar closeStarted ()
    takeMVar releaseClose
  send _ _ = return ()
  receive (ClosingConnected _ _ _ replies) = liftIO $ takeMVar replies

-- | Encode a RespData to strict ByteString (for feeding to mock recv).
encodeResp :: RespData -> ByteString
encodeResp = LBS.toStrict . Builder.toLazyByteString . encode

-- | Encode a RESP command as a Builder (for submitting to multiplexer).
encodeCmd :: [ByteString] -> Builder.Builder
encodeCmd args =
  Builder.byteString ("*" <> bshow (length args) <> "\r\n")
  <> foldMap (\a -> Builder.byteString ("$" <> bshow (BS.length a) <> "\r\n" <> a <> "\r\n")) args
  where bshow x = LBS.toStrict (Builder.toLazyByteString (Builder.intDec x))

-- ---------------------------------------------------------------------------
-- Tests
-- ---------------------------------------------------------------------------

main :: IO ()
main = hspec spec

spec :: Spec
spec = do
  channelPoolSpec
  responseChannelSpec
  admissionBackpressureSpec
  commandQueueBatchingSpec
  multiplexerLifecycleSpec
  deliverySpec
  isMultiplexerAliveSpec

-- | A multiplexer configuration that differs from the defaults only in its
-- admission and writer batch limits.
limitsConfig :: Int -> Int -> MultiplexerConfig
limitsConfig admission batch = defaultMultiplexerConfig
  { multiplexerAdmissionLimit = admission
  , multiplexerWriterBatchLimit = batch
  }

-- | Create a multiplexer whose response-channel pool retains at most @n@.
createWithRetention
  :: (Client client)
  => Int
  -> client 'Connected
  -> IO Multiplexer
createWithRetention retention client =
  createMultiplexerWithConfig
    defaultMultiplexerConfig { multiplexerChannelRetention = retention }
    client
    (receive client)

retainedChannels :: Multiplexer -> IO Int
retainedChannels mux = muxStatsRetainedChannels <$> readMultiplexerStats mux

admissionBackpressureSpec :: Spec
admissionBackpressureSpec = describe "Admission backpressure" $ do
  it "blocks new submissions at the configured outstanding limit until completion" $ do
    (client, addRecv) <- createMockClient
    let config = limitsConfig 2 8
    mux <- createMultiplexerWithConfig config client (receive client)
    first <- submitCommandAsync mux (encodeCmd ["PING"])
    second <- submitCommandAsync mux (encodeCmd ["PING"])
    blockedResult <- newEmptyMVar
    _ <- forkIO $
      (try (submitCommandAsync mux (encodeCmd ["PING"]))
        :: IO (Either SomeException ResponseChannel))
        >>= putMVar blockedResult

    blockedWhileFull <- fmap (maybe True (const False)) $
      timeout 50000 (takeMVar blockedResult)
    blockedWhileFull `shouldBe` True
    statsWhileBlocked <- readMultiplexerStats mux
    muxStatsAdmissionLimit statsWhileBlocked `shouldBe` 2
    muxStatsPeakOutstanding statsWhileBlocked `shouldBe` 2
    muxStatsOutstanding statsWhileBlocked `shouldBe` 2

    addRecv (encodeResp (RespSimpleString "OK"))
    awaitResponse first `shouldReturn` RespSimpleString "OK"

    resumed <- timeout 1000000 (takeMVar blockedResult)
    fmap (either (const False) (const True)) resumed `shouldBe` Just True
    case resumed of
      Just (Right third) -> do
        addRecv (encodeResp (RespSimpleString "OK") <> encodeResp (RespSimpleString "OK"))
        awaitResponse second `shouldReturn` RespSimpleString "OK"
        awaitResponse third `shouldReturn` RespSimpleString "OK"
      _ -> expectationFailure "expected blocked submitter to resume after completion"

    statsAfter <- readMultiplexerStats mux
    muxStatsOutstanding statsAfter `shouldBe` 0
    destroyMultiplexer mux

  it "admits a command batch as one request against the outstanding limit" $ do
    (client, addRecv) <- createMockClient
    let config = limitsConfig 2 8
    mux <- createMultiplexerWithConfig config client (receive client)
    first <- submitCommandAsync mux (encodeCmd ["PING"])
    batchResult <- newEmptyMVar
    _ <- forkIO $
      (try (submitCommandBatch mux [encodeCmd ["ASKING"], encodeCmd ["GET", "key"]])
        :: IO (Either SomeException [RespData]))
        >>= putMVar batchResult

    -- One slot of admission is free, but the batch needs two.
    blockedWhileFull <- fmap (maybe True (const False)) $
      timeout 50000 (takeMVar batchResult)
    blockedWhileFull `shouldBe` True

    addRecv (encodeResp (RespSimpleString "OK"))
    awaitResponse first `shouldReturn` RespSimpleString "OK"
    addRecv (encodeResp (RespSimpleString "OK") <> encodeResp (RespBulkString "value"))
    completed <- timeout 1000000 (takeMVar batchResult)
    fmap (either (const Nothing) Just) completed
      `shouldBe` Just (Just [RespSimpleString "OK", RespBulkString "value"])
    statsAfter <- readMultiplexerStats mux
    muxStatsOutstanding statsAfter `shouldBe` 0
    muxStatsPeakOutstanding statsAfter `shouldBe` 2
    destroyMultiplexer mux

  it "wakes blocked submitters when destroy closes admission" $ do
    (client, _) <- createMockClient
    let config = limitsConfig 1 8
    mux <- createMultiplexerWithConfig config client (receive client)
    first <- submitCommandAsync mux (encodeCmd ["PING"])
    blockedResult <- newEmptyMVar
    _ <- forkIO $
      (try (submitCommandAsync mux (encodeCmd ["PING"]))
        :: IO (Either SomeException ResponseChannel))
        >>= putMVar blockedResult

    blockedWhileFull <- fmap (maybe True (const False)) $
      timeout 50000 (takeMVar blockedResult)
    blockedWhileFull `shouldBe` True
    destroyMultiplexer mux

    resumed <- timeout 1000000 (takeMVar blockedResult)
    fmap isResponseChannelDead resumed `shouldBe` Just True
    firstResult <- try (awaitResponse first) :: IO (Either SomeException RespData)
    firstResult `shouldSatisfy` isMultiplexerDead
    statsAfter <- readMultiplexerStats mux
    muxStatsOutstanding statsAfter `shouldBe` 0

  it "releases admission after a cancelled waiter's response completes" $ do
    (client, addRecv) <- createMockClient
    let config = limitsConfig 1 8
    mux <- createMultiplexerWithConfig config client (receive client)
    first <- submitCommandAsync mux (encodeCmd ["PING"])
    waiter <- async (awaitResponse first)
    threadDelay 10000
    cancel waiter
    _ <- waitCatch waiter

    blockedResult <- newEmptyMVar
    _ <- forkIO $
      (try (submitCommandAsync mux (encodeCmd ["PING"]))
        :: IO (Either SomeException ResponseChannel))
        >>= putMVar blockedResult
    blockedWhileCancelled <- fmap (maybe True (const False)) $
      timeout 50000 (takeMVar blockedResult)
    blockedWhileCancelled `shouldBe` True

    addRecv (encodeResp (RespSimpleString "OK"))
    resumed <- timeout 1000000 (takeMVar blockedResult)
    case resumed of
      Just (Right second) -> do
        addRecv (encodeResp (RespSimpleString "OK"))
        awaitResponse second `shouldReturn` RespSimpleString "OK"
      _ -> expectationFailure "expected completion to release admission after cancellation"

    statsAfter <- readMultiplexerStats mux
    muxStatsOutstanding statsAfter `shouldBe` 0
    destroyMultiplexer mux

  it "releases admission on parser failure" $ do
    (client, addRecv) <- createMockClient
    let config = limitsConfig 1 8
    mux <- createMultiplexerWithConfig config client (receive client)
    first <- submitCommandAsync mux (encodeCmd ["PING"])
    blockedResult <- newEmptyMVar
    _ <- forkIO $
      (try (submitCommandAsync mux (encodeCmd ["PING"]))
        :: IO (Either SomeException ResponseChannel))
        >>= putMVar blockedResult

    blockedWhileFailing <- fmap (maybe True (const False)) $
      timeout 50000 (takeMVar blockedResult)
    blockedWhileFailing `shouldBe` True
    addRecv "+OK\rX"

    firstResult <- timeout 1000000
      (try (awaitResponse first) :: IO (Either SomeException RespData))
    firstResult `shouldSatisfy` isTimedMultiplexerParseFailure
    resumed <- timeout 1000000 (takeMVar blockedResult)
    fmap isResponseChannelDead resumed `shouldBe` Just True
    statsAfter <- readMultiplexerStats mux
    muxStatsOutstanding statsAfter `shouldBe` 0
    destroyMultiplexer mux

channelPoolSpec :: Spec
channelPoolSpec = describe "Response channel pool" $ do
  it "is owned by the multiplexer and sized from the default config" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    stats <- readMultiplexerStats mux
    multiplexerChannelRetention defaultMultiplexerConfig `shouldBe` 256
    muxStatsChannelRetention stats `shouldBe` 256
    muxStatsRetainedChannels stats `shouldBe` 256
    addRecv (encodeResp (RespSimpleString "OK"))
    submitCommand mux (encodeCmd ["PING"]) `shouldReturn` RespSimpleString "OK"
    retainedChannels mux `shouldReturn` 256
    destroyMultiplexer mux

  it "channels are reusable (return-and-reuse)" $ do
    (client, addRecv) <- createMockClient
    mux <- createWithRetention 4 client
    -- Submit multiple commands sequentially; channels are reused from the pool.
    let n = 20
    mapM_ (\i -> do
      addRecv (encodeResp (RespInteger i))
      resp <- submitCommand mux (encodeCmd ["GET", "key"])
      resp `shouldBe` RespInteger i
      ) [1..n]
    retainedChannels mux `shouldReturn` 4
    destroyMultiplexer mux

  it "retains only the originating stripe's configured share after a burst" $
    runOnCapabilityZero $ do
      (client, addRecv) <- createMockClient
      mux <- createWithRetention 128 client
      channels <- replicateM 64 $ submitCommandAsync mux (encodeCmd ["PING"])
      addRecv $ mconcat $ replicate 64 (encodeResp (RespSimpleString "OK"))
      mapM_ awaitResponse channels
      stats <- readMultiplexerStats mux
      muxStatsChannelRetention stats `shouldBe` 128
      muxStatsRetainedChannels stats `shouldBe` 128
      destroyMultiplexer mux

  it "works with small and large configured retention" $
    mapM_ (\retention -> do
      (client, addRecv) <- createMockClient
      mux <- createWithRetention retention client
      addRecv (encodeResp (RespSimpleString "OK"))
      submitCommand mux (encodeCmd ["PING"]) `shouldReturn` RespSimpleString "OK"
      muxStatsChannelRetention <$> readMultiplexerStats mux `shouldReturn` retention
      destroyMultiplexer mux
      ) [1, 16, 1024]

responseChannelSpec :: Spec
responseChannelSpec = describe "ResponseChannel" $ do
  it "write-then-read returns correct value" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    -- Submit a command; the reader thread writes the response to the channel
    addRecv (encodeResp (RespBulkString "hello"))
    resp <- submitCommand mux (encodeCmd ["GET", "key"])
    resp `shouldBe` RespBulkString "hello"
    destroyMultiplexer mux

  it "awaitResponse blocks until filled (async submit)" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    -- Submit async; the channel is not filled yet
    channel <- submitCommandAsync mux (encodeCmd ["GET", "key"])
    -- Feed response after a short delay
    _ <- forkIO $ do
      threadDelay 50000  -- 50ms delay
      addRecv (encodeResp (RespBulkString "delayed"))
    resp <- awaitResponse channel
    resp `shouldBe` RespBulkString "delayed"
    destroyMultiplexer mux

  it "reclaims a cancelled async wait only after its submitted response completes" $
    runOnCapabilityZero $ do
      -- Retention 1 places the only retained channel on stripe zero, where
      -- every acquisition in this test happens.
      (client, addRecv) <- createMockClient
      mux <- createWithRetention 1 client
      first <- submitCommandAsync mux (encodeCmd ["GET", "first"])

      waiter <- async (awaitResponse first)
      threadDelay 10000
      cancel waiter
      cancelled <- waitCatch waiter
      cancelled `shouldSatisfy` isFailure

      -- The reaper installed by awaitResponse owns the first channel until its
      -- response arrives, so a new submission cannot reuse it early.
      second <- submitCommandAsync mux (encodeCmd ["GET", "second"])
      sameResponseChannel first second `shouldBe` False
      retainedChannels mux `shouldReturn` 0

      addRecv (encodeResp (RespSimpleString "first"))
      awaitRetainedChannels mux 1
      addRecv (encodeResp (RespSimpleString "second"))
      awaitResponse second `shouldReturn` RespSimpleString "second"

      third <- submitCommandAsync mux (encodeCmd ["GET", "third"])
      sameResponseChannel first third `shouldBe` True
      -- The reused channel carries no stale completion.
      premature <- timeout 50000 (awaitResponse third)
      premature `shouldBe` Nothing
      addRecv (encodeResp (RespSimpleString "third"))
      awaitRetainedChannels mux 1
      destroyMultiplexer mux

  it "returns a cancelled waiter's channel once after teardown" $
    runOnCapabilityZero $ do
      (client, awaitSend, _) <- createBlockingClient
      mux <- createWithRetention 16 client
      channel <- submitCommandAsync mux (encodeCmd ["GET", "blocked"])
      awaitSend
      retainedChannels mux `shouldReturn` 15
      waiter <- async (awaitResponse channel)
      threadDelay 10000
      cancel waiter
      _ <- waitCatch waiter
      destroyMultiplexer mux
      awaitRetainedChannels mux 16

  it "reclaims both batch channels when the first wait fails" $
    runOnCapabilityZero $ do
      -- Retention 32 gives stripe zero two channels, so both batch
      -- channels come from and return to the same stripe.
      (client, awaitSend, _) <- createBlockingClient
      mux <- createWithRetention 32 client
      batch <- async $
        submitCommandBatch mux [encodeCmd ["ASKING"], encodeCmd ["GET", "blocked"]]
      awaitSend
      retainedChannels mux `shouldReturn` 30
      destroyMultiplexer mux
      failed <- waitCatch batch
      failed `shouldSatisfy` isMultiplexerDead
      -- The second channel is owned by the batch cleanup after the first
      -- response failure. It must return once that failure is delivered.
      awaitRetainedChannels mux 32

  it "answers an empty batch without admitting anything" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    submitCommandBatch mux [] `shouldReturn` []
    muxStatsPeakOutstanding <$> readMultiplexerStats mux `shouldReturn` 0
    destroyMultiplexer mux

commandQueueBatchingSpec :: Spec
commandQueueBatchingSpec = describe "Command queue batching" $ do
  it "tracks queue and in-flight high-water marks during stalled batches" $ do
    (client, awaitSend, _) <- createBlockingClient
    mux <- createMultiplexer client (receive client)

    _ <- replicateM 3 $ submitCommandAsync mux (encodeCmd ["PING"])
    awaitSend
    threadDelay 20000

    stats <- readMultiplexerStats mux
    statsQueueHighWater stats `shouldSatisfy` (>= 3)
    statsInFlightHighWater stats `shouldSatisfy` (>= 1)

    destroyMultiplexer mux

  it "multiple enqueued commands are drained together" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)

    -- Submit 5 commands concurrently, then feed 5 responses
    let n = 5
    results <- newIORef ([] :: [RespData])
    barriers <- mapM (\_ -> newEmptyMVar) [1..n]

    -- Submit commands from separate threads
    mapM_ (\(i, barrier) -> forkIO $ do
      resp <- submitCommand mux (encodeCmd ["GET", LBS.toStrict $ Builder.toLazyByteString $ Builder.intDec i])
      atomicModifyIORef' results $ \rs -> (rs ++ [resp], ())
      putMVar barrier ()
      ) (zip [1..n] barriers)

    -- Give commands time to be enqueued
    threadDelay 10000

    -- Feed all responses at once (they should be batched)
    let allResponses = mconcat $ map (\i -> encodeResp (RespInteger (fromIntegral (i :: Int)))) [1..n]
    addRecv allResponses

    -- Wait for all to complete
    mapM_ takeMVar barriers

    -- Verify all responses received
    rs <- readIORef results
    length rs `shouldBe` n
    destroyMultiplexer mux

  it "keeps a command batch adjacent and in order on the wire" $ do
    (client, addRecv, readSentBatches) <- createRecordingClient
    mux <- createMultiplexer client (receive client)
    addRecv (encodeResp (RespSimpleString "OK") <> encodeResp (RespBulkString "v"))
    responses <- submitCommandBatch mux [encodeCmd ["ASKING"], encodeCmd ["GET", "k"]]
    responses `shouldBe` [RespSimpleString "OK", RespBulkString "v"]
    sent <- BS.concat <$> readSentBatches
    sent `shouldBe` encodeCmdBytes ["ASKING"] <> encodeCmdBytes ["GET", "k"]
    destroyMultiplexer mux

  it "consumes concatenated response frames from the parser remainder" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    firstChannel <- submitCommandAsync mux (encodeCmd ["PING"])
    secondChannel <- submitCommandAsync mux (encodeCmd ["GET", "key"])

    addRecv $ encodeResp (RespSimpleString "PONG") <> encodeResp (RespInteger 1)

    first <- timeout 1000000 (awaitResponse firstChannel)
    second <- timeout 1000000 (awaitResponse secondChannel)
    first `shouldBe` Just (RespSimpleString "PONG")
    second `shouldBe` Just (RespInteger 1)
    destroyMultiplexer mux

  it "fails promptly when a response has a malformed CRLF delimiter" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    channel <- submitCommandAsync mux (encodeCmd ["PING"])

    addRecv "+OK\rX"

    result <- timeout 1000000
      (try (awaitResponse channel) :: IO (Either SomeException RespData))
    result `shouldSatisfy` isTimedMultiplexerParseFailure
    destroyMultiplexer mux

  it "respects the configured writer batch limit" $ do
    (client, addRecv, readSentBatches) <- createRecordingClient
    let config = limitsConfig 16 2
    mux <- createMultiplexerWithConfig config client (receive client)
    channels <- replicateM 5 $ submitCommandAsync mux (encodeCmd ["PING"])

    addRecv $ mconcat $ replicate 5 (encodeResp (RespSimpleString "OK"))
    mapM_ awaitResponse channels

    sentBatches <- readSentBatches
    let batchSizes = map batchCommandCount sentBatches
    batchSizes `shouldSatisfy`
      (\sizes -> all (<= multiplexerWriterBatchLimit config) sizes)
    sum batchSizes `shouldBe` length channels
    stats <- readMultiplexerStats mux
    muxStatsWriterBatchLimit stats `shouldBe` 2
    destroyMultiplexer mux

multiplexerLifecycleSpec :: Spec
multiplexerLifecycleSpec = describe "Multiplexer lifecycle" $ do
  it "create and submit returns correct response" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    addRecv (encodeResp (RespSimpleString "PONG"))
    resp <- submitCommand mux (encodeCmd ["PING"])
    resp `shouldBe` RespSimpleString "PONG"
    destroyMultiplexer mux

  it "destroy then submit throws MultiplexerDead" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    -- Small delay for destroy to take effect
    threadDelay 10000
    result <- try $ submitCommand mux (encodeCmd ["PING"])
    case result of
      Left (e :: SomeException) -> show e `shouldContain` "MultiplexerDead"
      Right _ -> expectationFailure "Expected MultiplexerDead exception"

  mapM_ (\transportName ->
    it ("closes a returned " <> transportName <> " transport cancelled before finalizer installation") $ do
      closeCount <- newIORef 0
      workerStarts <- newIORef 0
      replies <- newEmptyMVar
      handoffStarted <- newEmptyMVar
      releaseHandoff <- newEmptyMVar
      let client = AcquisitionConnected closeCount workerStarts replies
          connector _ = return client
          handoffHook _ = putMVar handoffStarted () >> takeMVar releaseHandoff

      finished <- newEmptyMVar
      owner <- forkFinally
        (createMultiplexerFromConnectorWithHandoffHook
          connector (NodeAddress "127.0.0.1" 6379) handoffHook)
        (putMVar finished)
      timeout 1000000 (takeMVar handoffStarted) `shouldReturn` Just ()
      killThread owner
      outcome <- timeout 1000000 (takeMVar finished)
      case outcome of
        Just (Left _) -> return ()
        _             -> expectationFailure "handoff cancellation did not terminate creation"
      readIORef closeCount `shouldReturn` 1
      readIORef workerStarts `shouldReturn` 0
    ) ["plaintext", "TLS"]

  it "closes the owned transport exactly once when the destroy owner is cancelled" $ do
    closeCount <- newIORef 0
    closeStarted <- newEmptyMVar
    releaseClose <- newEmptyMVar
    replies <- newEmptyMVar
    let client = ClosingConnected closeCount closeStarted releaseClose replies
    mux <- createMultiplexer client (receive client)

    ownerDone <- newEmptyMVar
    owner <- forkFinally (destroyMultiplexer mux) (putMVar ownerDone)
    started <- timeout 1000000 (takeMVar closeStarted)
    started `shouldBe` Just ()
    killThread owner
    cancelled <- timeout 1000000 (takeMVar ownerDone)
    cancelled `shouldSatisfy` \case
      Just (Left _) -> True
      _             -> False

    putMVar releaseClose ()
    resumed <- timeout 1000000 (destroyMultiplexer mux)
    resumed `shouldBe` Just ()
    replicateM_ 3 (destroyMultiplexer mux)
    readIORef closeCount `shouldReturn` 1

  it "submit-after-destroy with a batch also throws MultiplexerDead" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    threadDelay 10000
    result <- try $ submitCommandBatch mux [encodeCmd ["ASKING"], encodeCmd ["GET", "key"]]
    case result of
      Left (e :: SomeException) -> show e `shouldContain` "MultiplexerDead"
      Right _ -> expectationFailure "Expected MultiplexerDead exception"

  it "destroy wakes a sent but unanswered submitter" $ do
    (client, awaitSend, _) <- createBlockingClient
    mux <- createMultiplexer client (receive client)
    resultVar <- newEmptyMVar

    _ <- forkIO $ do
      result <- try $ submitCommand mux (encodeCmd ["GET", "blocked"])
      putMVar resultVar result

    awaitSend
    destroyMultiplexer mux
    result <- timeout 1000000 (takeMVar resultVar)
    result `shouldSatisfy` isTimedMultiplexerDead

  it "a later destroy resumes cancelled teardown across active, pending, and queued channels" $
    runOnCapabilityZero $ do
      -- All acquisition and release workers are pinned to stripe zero. With
      -- retention 128 the stripe starts with exactly eight channels, so the
      -- eight held channels empty it until teardown returns them.
      ( client
        , awaitFirstSend
        , awaitSecondSendGate
        , awaitReceive
        , releaseSecondSend
        , awaitCloseStart
        , releaseClose
        ) <-
        createTeardownClient
      mux <- createWithRetention 128 client
      firstChannel <- submitCommandAsync mux (encodeCmd ["GET", "reader-owned"])
      firstResult <- awaitResponseInThread firstChannel
      awaitFirstSend
      awaitReceive

      secondChannel <- submitCommandAsync mux (encodeCmd ["GET", "pending"])
      secondResult <- awaitResponseInThread secondChannel
      -- This barrier is emitted inside the writer's uninterruptible send gate,
      -- immediately before its deliberately blocked operation.
      awaitSecondSendGate

      queuedChannels <- mapM
        (\idx -> submitCommandAsync mux
          (encodeCmd ["GET", LBS.toStrict $ Builder.toLazyByteString $ Builder.intDec idx]))
        [1 :: Int .. 6]
      let destroyedChannels = firstChannel : secondChannel : queuedChannels
      allDistinctResponseChannels destroyedChannels `shouldBe` True
      retainedChannels mux `shouldReturn` 120
      queuedResults <- mapM awaitResponseInThread queuedChannels
      ownerFinished <- newEmptyMVar
      owner <- forkFinally (destroyMultiplexer mux) (putMVar ownerFinished)
      -- This is a separate barrier: it proves the owner entered destroy's
      -- teardown sequence after the writer was already inside its send gate.
      awaitCloseStart

      killThread owner
      cancelledOwner <- timeout 1000000 (takeMVar ownerFinished)
      cancelledOwner `shouldSatisfy` isTimedThreadKilled

      releaseClose
      releaseSecondSend
      resumedDestroy <- timeout 1000000 (destroyMultiplexer mux)
      resumedDestroy `shouldBe` Just ()

      results <- timeout 1000000 $
        mapM takeMVar (firstResult : secondResult : queuedResults)
      results `shouldSatisfy` \case
        Just completed -> all isMultiplexerDead completed
        Nothing        -> False
      -- Each of the eight failed channels went back to stripe zero.
      awaitRetainedChannels mux 128

  it "concurrent destroy calls are idempotent and wake the waiter once" $ do
    (client, awaitSend, _) <- createBlockingClient
    mux <- createWithRetention 16 client
    resultVar <- newEmptyMVar

    _ <- forkIO $ do
      result <- try $ submitCommand mux (encodeCmd ["GET", "blocked"])
      putMVar resultVar result

    awaitSend
    destroyDone <- replicateM 8 newEmptyMVar
    mapM_ (\done -> do
      _ <- forkIO $ destroyMultiplexer mux >> putMVar done ()
      return ()
      ) destroyDone

    destroysCompleted <- timeout 1000000 $ mapM_ takeMVar destroyDone
    destroysCompleted `shouldBe` Just ()
    result <- timeout 1000000 (takeMVar resultVar)
    result `shouldSatisfy` isTimedMultiplexerDead

    replicateM_ 3 (destroyMultiplexer mux)
    awaitRetainedChannels mux 16

  it "worker failure racing destroy completes every waiter across 50 repetitions" $
    replicateM_ 50 $ do
      (client, awaitSend, reply) <- createBlockingClient
      mux <- createWithRetention 16 client
      resultVars <- replicateM 4 newEmptyMVar

      mapM_ (\resultVar -> do
        _ <- forkIO $ do
          result <- try $ submitCommand mux (encodeCmd ["GET", "race"])
          putMVar resultVar result
        return ()
        ) resultVars

      awaitSend
      _ <- forkIO $ reply "not-resp"
      destroyMultiplexer mux

      results <- timeout 1000000 $ mapM takeMVar resultVars
      results `shouldSatisfy` \case
        Just completed -> all isMultiplexerFailure completed
        Nothing        -> False

  it "handles multiple sequential commands correctly" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    -- Send multiple commands and verify ordering
    addRecv (encodeResp (RespSimpleString "OK"))
    r1 <- submitCommand mux (encodeCmd ["SET", "k1", "v1"])
    r1 `shouldBe` RespSimpleString "OK"

    addRecv (encodeResp (RespBulkString "v1"))
    r2 <- submitCommand mux (encodeCmd ["GET", "k1"])
    r2 `shouldBe` RespBulkString "v1"

    addRecv (encodeResp (RespInteger 1))
    r3 <- submitCommand mux (encodeCmd ["DEL", "k1"])
    r3 `shouldBe` RespInteger 1

    addRecv (encodeResp RespNullBulkString)
    r4 <- submitCommand mux (encodeCmd ["GET", "k1"])
    r4 `shouldBe` RespNullBulkString

    destroyMultiplexer mux

  it "handles RespArray responses" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    let arrResp = RespArray [RespBulkString "v1", RespBulkString "v2", RespNullBulkString]
    addRecv (encodeResp arrResp)
    resp <- submitCommand mux (encodeCmd ["MGET", "k1", "k2", "k3"])
    resp `shouldBe` arrResp
    destroyMultiplexer mux

  it "handles RespError responses without crashing" $ do
    (client, addRecv) <- createMockClient
    mux <- createMultiplexer client (receive client)
    addRecv (encodeResp (RespError "ERR wrong number of arguments"))
    resp <- submitCommand mux (encodeCmd ["GET"])
    resp `shouldBe` RespError "ERR wrong number of arguments"
    destroyMultiplexer mux

-- | ADR-0012: every failure the multiplexer gives a submitter says whether the
-- command was never sent or its outcome is unknown, and classifies exactly as
-- the bare cause did before.
deliverySpec :: Spec
deliverySpec = describe "Command delivery" $ do
  it "reports a submission refused after destroy as NotSent" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    result <- try $ submitCommand mux (encodeCmd ["GET", "late"])
    failure <- expectFailure result
    expectDelivery NotSent destroyedCause failure

  it "reports a batch refused after destroy as NotSent" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    result <- try $ submitCommandBatch mux
      [encodeCmd ["ASKING"], encodeCmd ["GET", "late"]]
    failure <- expectFailure result
    expectDelivery NotSent destroyedCause failure

  it "reports a submission refused after a transport failure as NotSent" $ do
    (mux, gates) <- createGatedMultiplexer
    first <- submitCommandAsync mux (encodeCmd ["GET", "first"])
    awaitWriterInSend gates
    finishSend gates (Left sendFailure)
    _ <- awaitFailure first
    result <- try $ submitCommand mux (encodeCmd ["GET", "late"])
    failure <- expectFailure result
    expectDelivery NotSent destroyedCause failure
    destroyMultiplexer mux

  it "splits a failed send into the batch it wrote and the commands still queued" $ do
    (mux, gates) <- createGatedMultiplexer
    inBatch <- submitCommandAsync mux (encodeCmd ["INCR", "counter"])
    awaitWriterInSend gates
    queued <- submitCommandAsync mux (encodeCmd ["GET", "queued"])
    finishSend gates (Left sendFailure)
    awaitFailure inBatch >>= expectDelivery OutcomeUnknown sendFailure
    awaitFailure queued >>= expectDelivery NotSent sendFailure
    destroyMultiplexer mux

  it "reports written commands as OutcomeUnknown when recv fails" $ do
    (mux, gates) <- createGatedMultiplexer
    (written, inBatch, queued) <- writtenActiveAndQueued mux gates
    finishRecv gates (Left recvFailure)
    awaitFailure written >>= expectDelivery OutcomeUnknown recvFailure
    awaitFailure inBatch >>= expectDelivery OutcomeUnknown recvFailure
    awaitFailure queued >>= expectDelivery NotSent recvFailure
    destroyMultiplexer mux

  it "reports written commands as OutcomeUnknown when the peer closes" $ do
    (mux, gates) <- createGatedMultiplexer
    (written, inBatch, queued) <- writtenActiveAndQueued mux gates
    finishRecv gates (Right BS.empty)
    let closed = toException MultiplexerConnectionClosed
    awaitFailure written >>= expectDelivery OutcomeUnknown closed
    awaitFailure inBatch >>= expectDelivery OutcomeUnknown closed
    awaitFailure queued >>= expectDelivery NotSent closed
    destroyMultiplexer mux

  it "reports written commands as OutcomeUnknown on a parse failure" $ do
    (mux, gates) <- createGatedMultiplexer
    written <- submitCommandAsync mux (encodeCmd ["GET", "written"])
    awaitWriterInSend gates
    finishSend gates (Right ())
    finishRecv gates (Right "+OK\rX")
    failure <- awaitFailure written
    commandDelivery failure `shouldBe` Just OutcomeUnknown
    case classifyRedisFailure failure of
      RedisProtocolError (RedisParseFailure _) -> return ()
      other -> expectationFailure $ "unexpected classification: " ++ show other
    destroyMultiplexer mux

  it "reports pending commands as OutcomeUnknown and queued ones as NotSent on destroy" $ do
    (mux, gates) <- createGatedMultiplexer
    (written, inBatch, queued) <- writtenActiveAndQueued mux gates
    destroyMultiplexer mux
    awaitFailure written >>= expectDelivery OutcomeUnknown destroyedCause
    awaitFailure inBatch >>= expectDelivery OutcomeUnknown destroyedCause
    awaitFailure queued >>= expectDelivery NotSent destroyedCause

  it "leaves an asynchronous cause unwrapped so it still reads as cancellation" $ do
    (mux, gates) <- createGatedMultiplexer
    inBatch <- submitCommandAsync mux (encodeCmd ["GET", "cancelled"])
    awaitWriterInSend gates
    queued <- submitCommandAsync mux (encodeCmd ["GET", "queued"])
    finishSend gates (Left $ toException ThreadKilled)
    let isCancellation failure =
          maybe False (const True)
            (fromException failure :: Maybe SomeAsyncException)
    awaitFailure inBatch >>= (`shouldSatisfy` isCancellation)
    awaitFailure queued >>= (`shouldSatisfy` isCancellation)
    destroyMultiplexer mux

  it "keeps a dead multiplexer recognisable as MultiplexerDead" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    result <- try $ submitCommand mux (encodeCmd ["GET", "late"])
    failure <- expectFailure result
    case classifyRedisFailure failure of
      RedisTransportError cause ->
        case fromException cause of
          Just (MultiplexerDead _) -> return ()
          _ -> expectationFailure "transport cause is not MultiplexerDead"
      other -> expectationFailure $ "unexpected classification: " ++ show other

  it "has no delivery for failures the multiplexer did not produce" $ do
    commandDelivery sendFailure `shouldBe` Nothing
    commandDelivery destroyedCause `shouldBe` Nothing
    case classifyRedisFailure sendFailure of
      RedisTransportError cause -> commandDelivery cause `shouldBe` Nothing
      other -> expectationFailure $ "unexpected classification: " ++ show other
  where
    sendFailure = toException $ userError "send failed"
    recvFailure = toException $ userError "recv failed"
    destroyedCause = toException $ MultiplexerDead "Multiplexer destroyed"

-- | One command written and awaiting its reply, one in the batch the writer
-- is still sending, and one queued behind that batch.
writtenActiveAndQueued
  :: Multiplexer
  -> Gates
  -> IO (ResponseChannel, ResponseChannel, ResponseChannel)
writtenActiveAndQueued mux gates = do
  written <- submitCommandAsync mux (encodeCmd ["INCR", "written"])
  awaitWriterInSend gates
  finishSend gates (Right ())
  inBatch <- submitCommandAsync mux (encodeCmd ["INCR", "in-batch"])
  awaitWriterInSend gates
  queued <- submitCommandAsync mux (encodeCmd ["INCR", "queued"])
  return (written, inBatch, queued)

awaitFailure :: ResponseChannel -> IO SomeException
awaitFailure channel = do
  outcome <- timeout 1000000 (try $ awaitResponse channel)
  case outcome of
    Nothing     -> expectationFailure "command did not fail" >> error "unreachable"
    Just result -> expectFailure result

expectFailure :: Either SomeException a -> IO SomeException
expectFailure (Left failure) = return failure
expectFailure (Right _) =
  expectationFailure "expected a failure" >> error "unreachable"

-- | The failure carries the expected delivery, classifies exactly as its bare
-- cause, and keeps the delivery inside a classified transport error.
expectDelivery :: Delivery -> SomeException -> SomeException -> Expectation
expectDelivery expected cause failure = do
  commandDelivery failure `shouldBe` Just expected
  classifyRedisFailure failure `shouldBe` classifyRedisFailure cause
  show failure `shouldBe` show cause
  case classifyRedisFailure failure of
    RedisTransportError classified ->
      commandDelivery classified `shouldBe` Just expected
    _ -> return ()

isMultiplexerAliveSpec :: Spec
isMultiplexerAliveSpec = describe "isMultiplexerAlive" $ do
  it "returns True for a live multiplexer" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    alive <- isMultiplexerAlive mux
    alive `shouldBe` True
    destroyMultiplexer mux

  it "returns False after destroy" $ do
    (client, _) <- createMockClient
    mux <- createMultiplexer client (receive client)
    destroyMultiplexer mux
    threadDelay 10000
    alive <- isMultiplexerAlive mux
    alive `shouldBe` False

awaitResponseInThread
  :: ResponseChannel
  -> IO (MVar (Either SomeException RespData))
awaitResponseInThread channel = do
  resultVar <- newEmptyMVar
  _ <- forkOn 0 $ do
    result <- try $ awaitResponse channel
    putMVar resultVar result
  return resultVar

runOnCapabilityZero :: IO () -> IO ()
runOnCapabilityZero action = do
  resultVar <- newEmptyMVar
  _ <- forkOn 0 $ do
    result <- try action
    putMVar resultVar result
  outcome <- timeout 3000000 (takeMVar resultVar)
  case outcome of
    Nothing         -> expectationFailure "pinned channel reuse test timed out"
    Just (Left err) -> throwIO (err :: SomeException)
    Just (Right ()) -> return ()

awaitRetainedChannels :: Multiplexer -> Int -> IO ()
awaitRetainedChannels mux expected = do
  settled <- timeout 1000000 wait
  settled `shouldBe` Just ()
  where
    wait = do
      retained <- retainedChannels mux
      if retained == expected
        then return ()
        else threadDelay 1000 >> wait

isTimedMultiplexerDead
  :: Maybe (Either SomeException RespData)
  -> Bool
isTimedMultiplexerDead (Just result) = isMultiplexerDead result
isTimedMultiplexerDead Nothing       = False

isTimedThreadKilled :: Maybe (Either SomeException ()) -> Bool
isTimedThreadKilled (Just (Left e)) =
  case fromException e of
    Just ThreadKilled -> True
    _                 -> False
isTimedThreadKilled _ = False

isFailure :: Either SomeException a -> Bool
isFailure (Left _)  = True
isFailure (Right _) = False

isResponseChannelDead :: Either SomeException ResponseChannel -> Bool
isResponseChannelDead (Left e) =
  case fromException e of
    Just (MultiplexerDead _) -> True
    _                        -> False
isResponseChannelDead (Right _) = False

isMultiplexerDead :: Either SomeException a -> Bool
isMultiplexerDead (Left e) =
  case fromException e of
    Just (MultiplexerDead _) -> True
    _                        -> False
isMultiplexerDead (Right _) = False

isMultiplexerFailure :: Either SomeException RespData -> Bool
isMultiplexerFailure (Left e) =
  case fromException e of
    Just (MultiplexerDead _)         -> True
    Just (MultiplexerParseError _)   -> True
    Just MultiplexerConnectionClosed -> True
    Nothing                          -> False
isMultiplexerFailure (Right _) = False

allDistinctResponseChannels :: [ResponseChannel] -> Bool
allDistinctResponseChannels channels =
  and
    [ not (sameResponseChannel left right)
    | (index, left) <- zip [0 :: Int ..] channels
    , right <- drop (index + 1) channels
    ]

isTimedMultiplexerParseFailure
  :: Maybe (Either SomeException RespData)
  -> Bool
isTimedMultiplexerParseFailure (Just (Left e)) =
  case fromException e of
    Just (MultiplexerParseError _) -> True
    _                              -> False
isTimedMultiplexerParseFailure _ = False

encodeCmdBytes :: [ByteString] -> ByteString
encodeCmdBytes = LBS.toStrict . Builder.toLazyByteString . encodeCmd

batchCommandCount :: ByteString -> Int
batchCommandCount = BS.count 42
