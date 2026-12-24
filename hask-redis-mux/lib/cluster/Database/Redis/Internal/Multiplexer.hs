{-# LANGUAGE DataKinds  #-}
{-# LANGUAGE GADTs      #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE RankNTypes #-}

-- | Multiplexed command pipelining over a single Redis connection.
--
-- A 'Multiplexer' wraps a connected client with a writer thread (batches and
-- sends commands) and a reader thread (parses responses and dispatches them
-- to callers). Multiple threads submit commands concurrently via
-- 'submitCommand'; the FIFO ordering guarantee of Redis pipelining ensures
-- correct response demultiplexing without message IDs.
--
-- Each submitted command gets a 'ResponseChannel': the place the reader thread
-- delivers that command's response. The multiplexer owns a pool of reusable
-- channels sized by 'multiplexerChannelRetention'; callers never create or
-- pass one. (A response channel is unrelated to a cluster hash slot.)
--
-- @
-- mux <- createMultiplexer conn recv
-- resp <- submitCommand mux (encode [\"GET\", \"key\"])
-- destroyMultiplexer mux
-- @
--
-- @since 0.1.0.0
module Database.Redis.Internal.Multiplexer
  ( Multiplexer
  , MultiplexerConfig (..)
  , MultiplexerStats (..)
  , MultiplexerException (..)
  , Delivery (..)
  , commandDelivery
  , withDelivery
  , ResponseChannel
  , defaultMultiplexerConfig
  , createMultiplexer
  , createMultiplexerWithConfig
  , createMultiplexerFromConnector
  , createMultiplexerFromConnectorWithHandoffHook
  , readMultiplexerStats
  , submitCommand
  , submitCommandBatch
  , submitCommandAsync
  , awaitResponse
  , sameResponseChannel
  , destroyMultiplexer
  , isMultiplexerAlive
  ) where

import           Control.Concurrent            (ThreadId, forkIO,
                                                forkIOWithUnmask, killThread,
                                                myThreadId, yield)
import           Control.Concurrent.MVar       (MVar, modifyMVar, newEmptyMVar,
                                                newMVar, putMVar, readMVar,
                                                takeMVar, tryPutMVar, withMVar)
import           Control.Exception             (Exception (..),
                                                SomeAsyncException,
                                                SomeException (..), catch,
                                                finally, mask, mask_,
                                                onException, throwIO,
                                                toException, try,
                                                uninterruptibleMask_)
import           Control.Monad                 (forM_, unless, void, when)
import           Data.ByteString               (ByteString)
import qualified Data.ByteString               as BS
import qualified Data.ByteString.Builder       as Builder
import qualified Data.ByteString.Builder.Extra as Builder (toLazyByteStringWith,
                                                           untrimmedStrategy)
import qualified Data.ByteString.Lazy          as LBS
import           Data.IORef                    (IORef, atomicModifyIORef',
                                                atomicWriteIORef, newIORef,
                                                readIORef, writeIORef)
import           Data.List                     (foldl')
import           Data.Sequence                 (Seq)
import qualified Data.Sequence                 as Seq
import           Data.Typeable                 (Typeable)
import qualified Data.Vector                   as V
import           Database.Redis.Client         (Client (..),
                                                ConnectionStatus (..))
import           Database.Redis.Cluster        (NodeAddress)
import           Database.Redis.Connector      (Connector)
import           Database.Redis.RedisError     (RedisClientError (..),
                                                RedisFailure (..),
                                                RedisProtocolFailure (..),
                                                classifyRedisFailure,
                                                redisFailureFromException,
                                                redisFailureToException)
import           Database.Redis.Resp           (DecodeError (..),
                                                DecodeLimit (..),
                                                DecodeStep (..), RespData,
                                                decodeStep, renderDecodeError,
                                                respValueGrammar)
import qualified GHC.Conc                      as GHC (threadCapability)

-- | Exception thrown when submitting to a dead multiplexer.
data MultiplexerException
  = MultiplexerDead String
  | MultiplexerParseError String
  | MultiplexerConnectionClosed
  deriving (Show, Typeable)

-- | Catching 'MultiplexerException' also catches one that a submitter
-- receives wrapped with its 'Delivery', so existing handlers keep working.
instance Exception MultiplexerException where
  toException = redisFailureToException
  fromException exception =
    case redisFailureFromException exception of
      Just failure -> Just failure
      Nothing -> do
        CommandFailure _ cause <- redisFailureFromException exception
        fromException cause

instance RedisFailure MultiplexerException where
  redisFailure failure =
    case failure of
      MultiplexerDead _ -> RedisTransportError $ toException failure
      MultiplexerParseError message ->
        RedisProtocolError $ RedisParseFailure message
      MultiplexerConnectionClosed -> RedisProtocolError RedisConnectionClosed

-- | Whether a command the multiplexer failed could have reached Redis
-- (ADR-0012).
data Delivery
  = NotSent
    -- ^ Refused at admission, or still queued when the writer stopped. No
    -- byte of it was written, so it is safe to resubmit.
  | OutcomeUnknown
    -- ^ The writer had taken it into a batch. Some or all of its bytes may
    -- have been written, so Redis may have run it. Never resubmit it.
  deriving (Eq, Show)

-- | The failure every submitter receives from the multiplexer: the original
-- cause with the command's 'Delivery'. It shows, displays and classifies
-- exactly as its cause does; read the delivery with 'commandDelivery'.
data CommandFailure = CommandFailure !Delivery !SomeException

instance Show CommandFailure where
  showsPrec precedence (CommandFailure _ cause) = showsPrec precedence cause

instance Exception CommandFailure where
  toException = redisFailureToException
  fromException = redisFailureFromException
  -- Unwrapped, so that GHC 9.10 does not append the throw's backtrace.
  displayException (CommandFailure _ (SomeException cause)) =
    displayException cause

-- | Classifies as the cause does. A transport failure keeps the delivery
-- around its cause, so 'commandDelivery' still answers on the classified
-- error's cause.
instance RedisFailure CommandFailure where
  redisFailure (CommandFailure delivery cause) =
    case classifyRedisFailure cause of
      RedisTransportError inner ->
        RedisTransportError $ toException $ CommandFailure delivery inner
      classified -> classified

-- | The 'Delivery' of a failure the multiplexer gave a submitter, also when
-- it is the cause inside a classified 'RedisTransportError'. 'Nothing' for any
-- other exception. A 'RedisProtocolError' carries no cause, so its delivery
-- is only available on the exception the submitter caught.
commandDelivery :: SomeException -> Maybe Delivery
commandDelivery exception
  | Just (CommandFailure delivery _) <- fromException exception = Just delivery
  | Just (RedisTransportError cause) <- fromException exception =
      commandDelivery cause
  | otherwise = Nothing

-- | Attach a command's delivery to the cause it fails with. An asynchronous
-- cause stays as it is, so every caller still treats it as cancellation
-- (ADR-0002); it has no delivery.
withDelivery :: Delivery -> SomeException -> SomeException
withDelivery delivery cause
  | Just (_ :: SomeAsyncException) <- fromException cause = cause
  | otherwise = toException $ CommandFailure delivery cause

data MultiplexerConfig = MultiplexerConfig
  { multiplexerAdmissionLimit   :: !Int
    -- ^ Most commands outstanding at once, queued plus in flight.
  , multiplexerWriterBatchLimit :: !Int
    -- ^ Most commands the writer sends in one batch.
  , multiplexerChannelRetention :: !Int
    -- ^ Most idle response channels the multiplexer keeps for reuse.
  }

data MultiplexerStats = MultiplexerStats
  { muxStatsAdmissionLimit     :: !Int
  , muxStatsWriterBatchLimit   :: !Int
  , muxStatsChannelRetention   :: !Int
  , muxStatsRetainedChannels   :: !Int
    -- ^ Idle response channels currently kept for reuse.
  , muxStatsOutstanding        :: !Int
  , muxStatsPeakOutstanding    :: !Int
  , statsCurrentQueuedCommands :: !Int
  , statsQueueHighWater        :: !Int
  , statsCurrentInFlight       :: !Int
  , statsInFlightHighWater     :: !Int
  }
  deriving (Eq, Show)

-- | Production defaults (ADR-0001): bound outstanding commands to 4,096, each
-- writer drain to 512 commands, and idle response channels to 256.
defaultMultiplexerConfig :: MultiplexerConfig
defaultMultiplexerConfig = MultiplexerConfig
  { multiplexerAdmissionLimit = 4096
  , multiplexerWriterBatchLimit = 512
  , multiplexerChannelRetention = 256
  }

-- | Response channel: where the reader delivers one command's response.
-- The reader writes the result to the IORef, then signals the MVar.
-- The caller waits on the MVar, then reads the IORef.
-- This avoids the heavier MVar write+wakeup pattern for the result itself.
-- A channel records the pool stripe it returns to, so releasing it needs no
-- pool argument.
data ResponseChannel = ResponseChannel
  { channelResult    :: !(IORef (Maybe (Either SomeException RespData)))
  , channelSignal    :: !(MVar ())
  , channelStripe    :: !(IORef [ResponseChannel])
  , channelStripeCap :: !Int
  }

instance Eq ResponseChannel where
  left == right = channelSignal left == channelSignal right

-- | Test and diagnostics identity for a pooled response channel.
sameResponseChannel :: ResponseChannel -> ResponseChannel -> Bool
sameResponseChannel = (==)

-- | Striped pool of pre-allocated response channels, owned by one
-- multiplexer. Uses multiple IORef-based stacks indexed by capability (core)
-- to reduce CAS contention between threads on different cores.
data ChannelPool = ChannelPool
  { mpStripes    :: !(V.Vector (IORef [ResponseChannel]))
  , mpStripeCaps :: !(V.Vector Int)
  , mpNumStripes :: !Int
  }

-- | Create a striped pool retaining at most @n@ channels across all stripes.
newChannelPool :: Int -> IO ChannelPool
newChannelPool n = do
  let numStripes = 16
      retentionCap = max 1 n
      (perStripe, extraChannels) = retentionCap `divMod` numStripes
      stripeCaps = V.generate numStripes $ \index ->
        perStripe + if index < extraChannels then 1 else 0
  stripes <- V.mapM (const $ newIORef []) stripeCaps
  V.forM_ (V.zip stripes stripeCaps) $ \(stripe, stripeCap) -> do
    channels <- mapM (const $ newChannel stripe stripeCap) [1..stripeCap]
    writeIORef stripe channels
  return $ ChannelPool stripes stripeCaps numStripes

newChannel :: IORef [ResponseChannel] -> Int -> IO ResponseChannel
newChannel stripe stripeCap = do
  r <- newIORef Nothing
  s <- newEmptyMVar
  return $ ResponseChannel r s stripe stripeCap
{-# INLINE newChannel #-}

-- | Acquire a channel from the current capability's stripe, or allocate a
-- fresh one homed on that stripe if it is empty. Resets the result to Nothing.
acquireChannel :: ChannelPool -> IO ResponseChannel
acquireChannel pool = do
  tid <- myThreadId
  (cap, _) <- GHC.threadCapability tid
  let !index = cap `mod` mpNumStripes pool
      stripe = mpStripes pool V.! index
  mChannel <- atomicModifyIORef' stripe $ \case
    []     -> ([], Nothing)
    (x:xs) -> (xs, Just x)
  case mChannel of
    Just channel -> do
      writeIORef (channelResult channel) Nothing
      return channel
    Nothing -> newChannel stripe (mpStripeCaps pool V.! index)
{-# INLINE acquireChannel #-}

-- | Return a channel to its home stripe for reuse, unless the stripe is full.
releaseChannel :: ResponseChannel -> IO ()
releaseChannel channel =
  atomicModifyIORef' (channelStripe channel) $ \channels ->
    if length channels < channelStripeCap channel
      then (channel : channels, ())
      else (channels, ())
{-# INLINE releaseChannel #-}

-- | Number of idle channels currently retained for reuse.
retainedChannelCount :: ChannelPool -> IO Int
retainedChannelCount pool =
  sum <$> mapM (fmap length . readIORef) (V.toList $ mpStripes pool)

-- | A command waiting to be sent, paired with a response channel.
data PendingCommand = PendingCommand
  { pcBuilder :: !Builder.Builder
  , pcChannel :: !ResponseChannel
  }

data AdmissionControl = AdmissionControl
  { acCapacity :: !Int
  , acState    :: !(MVar AdmissionState)
  }

data AdmissionState = AdmissionState
  { acOpen            :: !Bool
  , acAvailable       :: !Int
  , acOutstanding     :: !Int
  , acPeakOutstanding :: !Int
  , acWaiters         :: !(Seq AdmissionWaiter)
  }

newAdmissionControl :: Int -> IO AdmissionControl
newAdmissionControl capacity = do
  let boundedCapacity = max 1 capacity
  state <- newMVar $ AdmissionState True boundedCapacity 0 0 Seq.empty
  return $ AdmissionControl boundedCapacity state

data AdmissionWaiter = AdmissionWaiter
  { awRequested :: !Int
  , awSignal    :: !(MVar AdmissionWakeup)
  }

data AdmissionWakeup
  = AdmissionGranted
  | AdmissionClosed

admissionAcquire :: AdmissionControl -> Int -> IO Bool
admissionAcquire control requested
  | requested <= 0 = error "Multiplexer admission requests must be positive"
  | requested > acCapacity control =
      error "Multiplexer admission request exceeds configured capacity"
  | otherwise = mask $ \restore -> do
      signal <- newEmptyMVar
      let waiter = AdmissionWaiter requested signal
      result <- modifyMVar (acState control) $ \state ->
        if not (acOpen state)
          then return (state, Nothing)
          else
            if Seq.null (acWaiters state) && acAvailable state >= requested
              then do
                let granted = grantAdmission requested state
                return (granted, Just True)
              else
                return (state { acWaiters = acWaiters state Seq.|> waiter }, Just False)
      case result of
        Nothing -> return False
        Just True -> return True
        Just False -> do
          wakeup <- restore (takeMVar signal)
            `onException` cancelAdmissionWaiter control waiter
          case wakeup of
            AdmissionGranted -> return True
            AdmissionClosed  -> return False

admissionRelease :: AdmissionControl -> Int -> IO ()
admissionRelease control released
  | released <= 0 = error "Multiplexer admission releases must be positive"
  | otherwise =
      modifyMVar (acState control) $ \state -> do
        let available = acAvailable state + released
            outstanding = acOutstanding state - released
        if available > acCapacity control || outstanding < 0
          then error "Multiplexer admission accounting underflow/overflow"
          else do
            let (updated, wakeups) =
                  grantWaitingWaiters
                    state
                      { acAvailable = available
                      , acOutstanding = outstanding
                      }
            mapM_ (`putMVar` AdmissionGranted) wakeups
            return (updated, ())

admissionClose :: AdmissionControl -> IO Bool
admissionClose control =
  modifyMVar (acState control) $ \state ->
    if acOpen state
      then do
        mapM_ (`putMVar` AdmissionClosed) (fmap awSignal $ foldr (:) [] (acWaiters state))
        return (state { acOpen = False, acWaiters = Seq.empty }, True)
      else return (state, False)

readAdmissionStats :: AdmissionControl -> IO (Int, Int)
readAdmissionStats control = do
  state <- readMVar (acState control)
  return (acOutstanding state, acPeakOutstanding state)

grantAdmission :: Int -> AdmissionState -> AdmissionState
grantAdmission requested state =
  let outstanding = acOutstanding state + requested
  in state
       { acAvailable = acAvailable state - requested
       , acOutstanding = outstanding
       , acPeakOutstanding = max (acPeakOutstanding state) outstanding
       }

grantWaitingWaiters :: AdmissionState -> (AdmissionState, [MVar AdmissionWakeup])
grantWaitingWaiters = go []
  where
    go wakeups state =
      case Seq.viewl (acWaiters state) of
        waiter Seq.:< rest
          | acAvailable state >= awRequested waiter ->
              let granted =
                    grantAdmission (awRequested waiter) state
                      { acWaiters = rest
                      }
              in go (awSignal waiter : wakeups) granted
        _ -> (state, reverse wakeups)

cancelAdmissionWaiter :: AdmissionControl -> AdmissionWaiter -> IO ()
cancelAdmissionWaiter control waiter = do
  removed <- modifyMVar (acState control) $ \state ->
    let (waiters, wasQueued) = removeAdmissionWaiter waiter (acWaiters state)
    in if wasQueued
         then return (state { acWaiters = waiters }, True)
         else return (state, False)
  if removed
    then return ()
    else do
      wakeup <- takeMVar (awSignal waiter)
      case wakeup of
        AdmissionGranted -> admissionRelease control (awRequested waiter)
        AdmissionClosed  -> return ()

removeAdmissionWaiter :: AdmissionWaiter -> Seq AdmissionWaiter -> (Seq AdmissionWaiter, Bool)
removeAdmissionWaiter waiter = go Seq.empty
  where
    go acc remaining =
      case Seq.viewl remaining of
        Seq.EmptyL -> (acc, False)
        current Seq.:< rest
          | sameAdmissionWaiter waiter current -> (acc <> rest, True)
          | otherwise -> go (acc Seq.|> current) rest

sameAdmissionWaiter :: AdmissionWaiter -> AdmissionWaiter -> Bool
sameAdmissionWaiter left right = awSignal left == awSignal right

-- | SPSC queue for pending response channels.
-- Writer is sole producer, reader is sole consumer.
-- Uses IORef + MVar signaling instead of STM TQueue.
data PendingQueue = PendingQueue
  { pqState     :: !(IORef PendingQueueState)
  , pqHighWater :: !(IORef Int)
  , pqSignal    :: !(MVar ())  -- signaled when new items are available
  }

data PendingQueueState = PendingQueueState
  { pqsQueued      :: !(Seq ResponseChannel)
  , pqsQueuedCount :: !Int
  , pqsActive      :: !(Seq ResponseChannel)
  , pqsActiveCount :: !Int
  }

newPendingQueue :: IO PendingQueue
newPendingQueue = do
  state <- newIORef $ PendingQueueState Seq.empty 0 Seq.empty 0
  highWater <- newIORef 0
  signal <- newEmptyMVar
  return $ PendingQueue state highWater signal

-- | Enqueue a Seq of response channels directly (avoids Seq.fromList conversion).
pendingEnqueueSeq :: PendingQueue -> Seq ResponseChannel -> IO ()
pendingEnqueueSeq pq newChannels = do
  let queuedCount = Seq.length newChannels
  current <- atomicModifyIORef' (pqState pq) $ \state ->
    let updatedQueued = pqsQueuedCount state + queuedCount
        currentTotal = updatedQueued + pqsActiveCount state
    in ( state
           { pqsQueued = pqsQueued state <> newChannels
           , pqsQueuedCount = updatedQueued
           }
       , currentTotal
       )
  updateHighWater (pqHighWater pq) current
  void $ tryPutMVar (pqSignal pq) ()
{-# INLINE pendingEnqueueSeq #-}

-- | Dequeue one response channel (reader thread only — single consumer).
-- Blocks if empty.
pendingDequeue :: PendingQueue -> IO ResponseChannel
pendingDequeue pq = do
  mChannel <- atomicModifyIORef' (pqState pq) $ \state ->
    case Seq.viewl (pqsQueued state) of
      Seq.EmptyL -> (state, Nothing)
      channel Seq.:< rest ->
        ( state
            { pqsQueued = rest
            , pqsQueuedCount = pqsQueuedCount state - 1
            , pqsActive = pqsActive state Seq.|> channel
            , pqsActiveCount = pqsActiveCount state + 1
            }
        , Just channel
        )
  case mChannel of
    Just channel -> return channel
    Nothing -> do
      takeMVar (pqSignal pq)
      pendingDequeue pq
{-# INLINE pendingDequeue #-}

-- | Non-blocking dequeue of up to N response channels.
-- Returns empty Seq if none available.
pendingDequeueUpTo :: PendingQueue -> Int -> IO (Seq ResponseChannel)
pendingDequeueUpTo pq n = do
  atomicModifyIORef' (pqState pq) $ \state ->
    let (taken, rest) = Seq.splitAt n (pqsQueued state)
        takenCount = Seq.length taken
    in ( state
           { pqsQueued = rest
           , pqsQueuedCount = pqsQueuedCount state - takenCount
           , pqsActive = pqsActive state <> taken
           , pqsActiveCount = pqsActiveCount state + takenCount
           }
       , taken
       )
{-# INLINE pendingDequeueUpTo #-}

-- | Remove the oldest reader-owned channel after it has been completed.
pendingCompleteOne :: PendingQueue -> IO ()
pendingCompleteOne pq =
  atomicModifyIORef' (pqState pq) $ \state ->
    case Seq.viewl (pqsActive state) of
      Seq.EmptyL    -> (state, ())
      _ Seq.:< rest ->
        ( state
            { pqsActive = rest
            , pqsActiveCount = pqsActiveCount state - 1
            }
        , ()
        )
{-# INLINE pendingCompleteOne #-}

-- | Drain all queued and reader-owned channels (for error propagation).
pendingDrainAll :: PendingQueue -> IO [ResponseChannel]
pendingDrainAll pq = do
  channels <- atomicModifyIORef' (pqState pq) $ \state ->
    let allChannels = pqsActive state <> pqsQueued state
    in (PendingQueueState Seq.empty 0 Seq.empty 0, allChannels)
  return $ foldr (:) [] channels

updateHighWater :: IORef Int -> Int -> IO ()
updateHighWater highWater current =
  atomicModifyIORef' highWater $ \previous ->
    (max previous current, ())
{-# INLINE updateHighWater #-}

-- | Lock-free MPSC (multi-producer, single-consumer) command queue.
-- Producers use atomicModifyIORef' to cons onto the list (single CAS).
-- The consumer reverses once per drain. MVar signals new item availability.
data CommandQueue = CommandQueue
  { cqState     :: !(IORef CommandQueueState)
  , cqHighWater :: !(IORef Int)
  , cqSignal    :: !(MVar ())                 -- wake writer when items available
  }

data CommandQueueState = CommandQueueState
  { cqsOpen        :: !Bool
  , cqsQueued      :: ![PendingCommand] -- reverse order (newest first)
  , cqsQueuedCount :: !Int
  , cqsActive      :: ![PendingCommand] -- writer-owned batch, submission order
  , cqsActiveCount :: !Int
  }

newCommandQueue :: IO CommandQueue
newCommandQueue = do
  state  <- newIORef $ CommandQueueState True [] 0 [] 0
  highWater <- newIORef 0
  signal <- newEmptyMVar
  return $ CommandQueue state highWater signal

-- | Enqueue @count@ commands, given in submission order, in a single CAS so
-- no other command can be interleaved between them (caller thread —
-- multi-producer safe). Returns 'False' once teardown has closed admission.
commandEnqueue :: CommandQueue -> Int -> [PendingCommand] -> IO Bool
commandEnqueue cq count pcs = do
  accepted <- atomicModifyIORef' (cqState cq) $ \state ->
    if cqsOpen state
      then
        let queuedCount = cqsQueuedCount state + count
        in ( state
               { cqsQueued = prependReversed pcs (cqsQueued state)
               , cqsQueuedCount = queuedCount
               }
           , Just (queuedCount + cqsActiveCount state)
           )
      else (state, Nothing)
  case accepted of
    Just queuedTotal -> do
      updateHighWater (cqHighWater cq) queuedTotal
      void $ tryPutMVar (cqSignal cq) ()
      return True
    Nothing -> return False
{-# INLINE commandEnqueue #-}

-- | Push commands, given oldest first, onto the newest-first queue.
prependReversed :: [PendingCommand] -> [PendingCommand] -> [PendingCommand]
prependReversed [pc] queued = pc : queued
prependReversed pcs queued  = foldl' (flip (:)) queued pcs
{-# INLINE prependReversed #-}

-- | Drain up to the configured writer batch size (writer thread only).
-- Blocks if empty. Stale wakeups are retried while admission remains open;
-- an empty result is reserved for a closed queue. Returns commands in
-- submission order.
commandDrainUpTo :: CommandQueue -> Int -> IO [PendingCommand]
commandDrainUpTo cq limit = do
  takeMVar (cqSignal cq)
  (shouldWake, result) <- atomicModifyIORef' (cqState cq) $ \state ->
    case reverse (cqsQueued state) of
      []
        | cqsOpen state -> (state, (False, Nothing))
        | otherwise     -> (state, (False, Just []))
      batch ->
        let (drained, remaining) = splitAt (max 1 limit) batch
            drainedCount = length drained
            remainingCount = cqsQueuedCount state - drainedCount
            remainingRev = reverse remaining
            hasRemaining = not (null remaining)
        in ( state
               { cqsQueued = remainingRev
               , cqsQueuedCount = remainingCount
               , cqsActive = drained
               , cqsActiveCount = drainedCount
               }
           , (hasRemaining, Just drained)
           )
  when shouldWake $ void $ tryPutMVar (cqSignal cq) ()
  case result of
    Nothing    -> commandDrainUpTo cq limit
    Just batch -> return batch

-- | Opportunistically extend the writer-owned batch without blocking.
commandTopUpActiveBatch :: CommandQueue -> Int -> IO [PendingCommand]
commandTopUpActiveBatch cq limit
  | limit <= 0 = return []
  | otherwise =
      atomicModifyIORef' (cqState cq) $ \state ->
        case reverse (cqsQueued state) of
          [] -> (state, [])
          queued ->
            let (drained, remaining) = splitAt limit queued
                drainedCount = length drained
                remainingRev = reverse remaining
            in
              ( state
                  { cqsQueuedCount = cqsQueuedCount state - drainedCount
                  , cqsQueued = remainingRev
                  , cqsActive = cqsActive state <> drained
                  , cqsActiveCount = cqsActiveCount state + drainedCount
                  }
              , drained
              )
{-# INLINE commandTopUpActiveBatch #-}

-- | Finish the masked handoff of the writer-owned batch to the pending queue.
commandBatchTransferred :: CommandQueue -> IO ()
commandBatchTransferred cq =
  atomicModifyIORef' (cqState cq) $ \state ->
    (state { cqsActive = [], cqsActiveCount = 0 }, ())
{-# INLINE commandBatchTransferred #-}

-- | Atomically stop accepting submissions. Returns whether this call closed it.
commandClose :: CommandQueue -> IO Bool
commandClose cq = do
  closed <- atomicModifyIORef' (cqState cq) $ \state ->
    if cqsOpen state
      then (state { cqsOpen = False }, True)
      else (state, False)
  void $ tryPutMVar (cqSignal cq) ()
  return closed

-- | Drain the writer-owned batch and the queued commands without blocking
-- (for cleanup), each in submission order. They stay apart because the
-- writer may have sent some of its batch, but none of the queue.
commandDrainAll :: CommandQueue -> IO ([PendingCommand], [PendingCommand])
commandDrainAll cq =
  atomicModifyIORef' (cqState cq) $ \state ->
    let drained = (cqsActive state, reverse (cqsQueued state))
    in ( state
           { cqsQueued = []
           , cqsQueuedCount = 0
           , cqsActive = []
           , cqsActiveCount = 0
           }
       , drained
       )

-- | A multiplexer wrapping a single Redis connection.
data Multiplexer = Multiplexer
  { muxConfig       :: !MultiplexerConfig
  , muxChannels     :: !ChannelPool
  , muxAdmission    :: !AdmissionControl
  , muxCommandQueue :: !CommandQueue
  , muxPendingQueue :: !PendingQueue
  , muxWriterThread :: !ThreadId
  , muxReaderThread :: !ThreadId
  , muxWriterDone   :: !(MVar ())
  , muxReaderDone   :: !(MVar ())
  , muxAlive        :: !(IORef Bool)
  , muxLifecycle    :: !(IORef MultiplexerLifecycle)
  , muxDestroyLock  :: !(MVar ())
  , muxTransport    :: !TransportFinalizer
  }

data MultiplexerLifecycle
  = MultiplexerOpen
  | MultiplexerDestroying
  | MultiplexerDestroyed
  deriving (Eq)

-- | An exactly-once transport finalizer. Closing runs in its own thread so an
-- interrupted destroy caller cannot cancel the close action or invoke it twice.
data TransportFinalizer = TransportFinalizer
  { transportCloseAction :: !(IO ())
  , transportCloseState  :: !(MVar (Maybe (MVar (Either SomeException ()))))
  }

newTransportFinalizer :: IO () -> IO TransportFinalizer
newTransportFinalizer action =
  TransportFinalizer action <$> newMVar Nothing

startTransportClose :: TransportFinalizer -> IO (MVar (Either SomeException ()))
startTransportClose finalizer =
  modifyMVar (transportCloseState finalizer) $ \case
    Just done -> return (Just done, done)
    Nothing -> do
      done <- newEmptyMVar
      _ <- forkIOWithUnmask $ \unmask ->
        try (unmask $ transportCloseAction finalizer) >>= putMVar done
      return (Just done, done)

closeTransport :: TransportFinalizer -> IO ()
closeTransport finalizer = do
  done <- startTransportClose finalizer
  readMVar done >>= either throwIO return

-- | Create a multiplexer over an already-connected client.
--
-- Ownership of the connected transport transfers to the multiplexer. It is
-- closed exactly once by 'destroyMultiplexer', including partial construction
-- failure.
createMultiplexer
  :: (Client client)
  => client 'Connected
  -> IO ByteString       -- ^ Action to receive bytes from the connection
  -> IO Multiplexer
createMultiplexer = createMultiplexerWithConfig defaultMultiplexerConfig

createMultiplexerWithConfig
  :: (Client client)
  => MultiplexerConfig
  -> client 'Connected
  -> IO ByteString
  -> IO Multiplexer
createMultiplexerWithConfig config conn recv = mask_ $ do
  transport <- newTransportFinalizer (close conn)
    `onException` (close conn `catch` \(_ :: SomeException) -> return ())
  build transport
    `onException` (closeTransport transport `catch` \(_ :: SomeException) -> return ())
  where
    build transport = do
      channels    <- newChannelPool (multiplexerChannelRetention config)
      admission    <- newAdmissionControl (multiplexerAdmissionLimit config)
      cmdQueue     <- newCommandQueue
      pendingQueue <- newPendingQueue
      transferLock <- newMVar ()
      alive        <- newIORef True
      lifecycle    <- newIORef MultiplexerOpen
      destroyLock  <- newMVar ()
      readerDone   <- newEmptyMVar
      writerDone   <- newEmptyMVar

      readerId <- forkIOWithUnmask $ \unmask ->
        unmask (readerLoop transferLock admission cmdQueue pendingQueue recv alive)
          `finally` putMVar readerDone ()
      writerId <- (forkIOWithUnmask $ \unmask ->
        unmask
          (writerLoop
            transferLock
            (multiplexerWriterBatchLimit config)
            cmdQueue
            pendingQueue
            conn
            admission
            alive)
          `finally` putMVar writerDone ())
        `onException` do
          killThread readerId
          readMVar readerDone

      return $ Multiplexer
        config channels admission cmdQueue pendingQueue writerId readerId writerDone readerDone
        alive lifecycle destroyLock transport

-- | Acquire a connected transport and transfer it to a multiplexer without an
-- asynchronous-exception gap between connector return and finalizer ownership.
createMultiplexerFromConnector
  :: (Client client)
  => Connector client
  -> NodeAddress
  -> IO Multiplexer
createMultiplexerFromConnector connector addr =
  createMultiplexerFromConnectorWithHandoffHook
    connector addr (const $ return ())

-- | Variant with a masked handoff hook for deterministic lifecycle tests.
-- The hook runs after the connector returns but before finalizer installation.
createMultiplexerFromConnectorWithHandoffHook
  :: (Client client)
  => Connector client
  -> NodeAddress
  -> (client 'Connected -> IO ())
  -> IO Multiplexer
createMultiplexerFromConnectorWithHandoffHook connector addr handoffHook =
  mask $ \restore -> do
    conn <- restore $ connector addr
    handoffHook conn
      `onException` (close conn `catch` \(_ :: SomeException) -> return ())
    createMultiplexer conn (receive conn)

readMultiplexerStats :: Multiplexer -> IO MultiplexerStats
readMultiplexerStats mux = do
  (outstanding, peakOutstanding) <- readAdmissionStats (muxAdmission mux)
  commandState <- readIORef (cqState $ muxCommandQueue mux)
  pendingState <- readIORef (pqState $ muxPendingQueue mux)
  queueHighWater <- readIORef (cqHighWater $ muxCommandQueue mux)
  inFlightHighWater <- readIORef (pqHighWater $ muxPendingQueue mux)
  retained <- retainedChannelCount (muxChannels mux)
  return $
    MultiplexerStats
      { muxStatsAdmissionLimit = multiplexerAdmissionLimit (muxConfig mux)
      , muxStatsWriterBatchLimit = multiplexerWriterBatchLimit (muxConfig mux)
      , muxStatsChannelRetention = multiplexerChannelRetention (muxConfig mux)
      , muxStatsRetainedChannels = retained
      , muxStatsOutstanding =
          outstanding
      , muxStatsPeakOutstanding =
          peakOutstanding
      , statsCurrentQueuedCommands =
          cqsQueuedCount commandState + cqsActiveCount commandState
      , statsQueueHighWater =
          queueHighWater
      , statsCurrentInFlight =
          pqsQueuedCount pendingState + pqsActiveCount pendingState
      , statsInFlightHighWater =
          inFlightHighWater
      }

multiplexerDestroyed :: SomeException
multiplexerDestroyed = toException $ MultiplexerDead "Multiplexer destroyed"

releaseAdmission :: Multiplexer -> Int -> IO ()
releaseAdmission mux = admissionRelease (muxAdmission mux)

-- | Admit, acquire channels for, and atomically enqueue a non-empty list of
-- commands. Every submit path goes through here. Must run masked; @restore@
-- unmasks only the wait for admission. On failure all admission and
-- channels are given back before the exception propagates. Returns the
-- channels in submission order.
enqueueCommands
  :: (forall a. IO a -> IO a)
  -> Multiplexer
  -> Int
  -> [Builder.Builder]
  -> IO [ResponseChannel]
enqueueCommands restore mux commandCount builders = do
  admitted <- restore $ admissionAcquire (muxAdmission mux) commandCount
  unless admitted $ throwIO $ withDelivery NotSent multiplexerDestroyed
  (pending, channels) <- pairWithChannels (muxChannels mux) builders
    `onException` releaseAdmission mux commandCount
  let giveBack = do
        mapM_ releaseChannel channels
        releaseAdmission mux commandCount
  accepted <- commandEnqueue (muxCommandQueue mux) commandCount pending
    `onException` giveBack
  unless accepted $ do
    giveBack
    throwIO $ withDelivery NotSent multiplexerDestroyed
  return channels
{-# INLINE enqueueCommands #-}

-- | Give each command a channel, returning those already acquired if one
-- acquisition fails. The single-command case skips the list bookkeeping.
pairWithChannels
  :: ChannelPool
  -> [Builder.Builder]
  -> IO ([PendingCommand], [ResponseChannel])
pairWithChannels pool [builder] = do
  channel <- acquireChannel pool
  return ([PendingCommand builder channel], [channel])
pairWithChannels pool builders = go [] builders
  where
    go acquired [] =
      let pending = reverse acquired
      in return (pending, map pcChannel pending)
    go acquired (builder : rest) = do
      channel <- acquireChannel pool
        `onException` mapM_ (releaseChannel . pcChannel) acquired
      go (PendingCommand builder channel : acquired) rest
{-# INLINE pairWithChannels #-}

-- | Submit a pre-encoded RESP command and block until its response arrives.
submitCommand :: Multiplexer -> Builder.Builder -> IO RespData
submitCommand mux cmdBuilder = mask $ \restore -> do
  channels <- enqueueCommands restore mux 1 [cmdBuilder]
  case channels of
    [channel] -> restore $ awaitResponse channel
    _         -> throwIO $ MultiplexerDead "Expected one response channel"
{-# INLINE submitCommand #-}

-- | Submit several commands as one batch and block until every response
-- arrives. The batch is admitted as a single request and enqueued atomically,
-- so its commands go out adjacent and in order on one connection; cluster
-- redirects use this to send @ASKING@ immediately before its command.
-- Responses come back in submission order. An empty batch returns @[]@
-- without touching the multiplexer; a batch longer than the admission limit
-- is a programming error.
submitCommandBatch :: Multiplexer -> [Builder.Builder] -> IO [RespData]
submitCommandBatch _ [] = return []
submitCommandBatch mux builders = mask $ \restore -> do
  channels <- enqueueCommands restore mux (length builders) builders
  awaitAll restore channels
  where
    awaitAll _ [] = return []
    awaitAll restore (channel : rest) = do
      resp <- restore (awaitResponse channel)
        `onException` mapM_ releaseAfterSignal rest
      (resp :) <$> awaitAll restore rest

-- | Submit a command without waiting: enqueue it and return its channel.
-- The caller must later call 'awaitResponse' on the channel.
submitCommandAsync :: Multiplexer -> Builder.Builder -> IO ResponseChannel
submitCommandAsync mux cmdBuilder = mask $ \restore -> do
  channels <- enqueueCommands restore mux 1 [cmdBuilder]
  case channels of
    [channel] -> return channel
    _         -> throwIO $ MultiplexerDead "Expected one response channel"
{-# INLINE submitCommandAsync #-}

-- | Wait for a submitted command's response and return the channel to its
-- multiplexer's pool. If the wait is interrupted, a reaper thread returns the
-- channel only after its response or failure arrives, so it is never reused
-- early.
awaitResponse :: ResponseChannel -> IO RespData
awaitResponse channel = mask $ \restore -> do
  restore (takeMVar (channelSignal channel))
    `onException` releaseAfterSignal channel
  mResult <- readIORef (channelResult channel)
  releaseChannel channel
  case mResult of
    Just (Right resp) -> return resp
    Just (Left e)     -> throwIO e
    Nothing           -> throwIO $ MultiplexerDead "Response channel empty after signal"

releaseAfterSignal :: ResponseChannel -> IO ()
releaseAfterSignal channel = do
  _ <- forkIO $ mask_ $ do
    takeMVar (channelSignal channel)
    releaseChannel channel
  return ()

-- | Tear down the multiplexer: kill both threads and fail all pending commands.
destroyMultiplexer :: Multiplexer -> IO ()
destroyMultiplexer mux =
  withMVar (muxDestroyLock mux) $ \() -> mask_ $ do
    lifecycle <- readIORef (muxLifecycle mux)
    when (lifecycle /= MultiplexerDestroyed) $ do
      when (lifecycle == MultiplexerOpen) $ do
        writeIORef (muxLifecycle mux) MultiplexerDestroying
        void $ commandClose (muxCommandQueue mux)
        void $ admissionClose (muxAdmission mux)
        atomicWriteIORef (muxAlive mux) False

      transportDone <- startTransportClose (muxTransport mux)

      -- These operations may block and remain interruptible. If this owner is
      -- cancelled, the Destroying state lets the next caller resume teardown.
      killThread (muxWriterThread mux)
      killThread (muxReaderThread mux)
      readMVar (muxWriterDone mux)
      readMVar (muxReaderDone mux)
      transportResult <- readMVar transportDone

      -- Queue drains and channel completion are bounded, non-blocking operations.
      -- Keeping this tail uninterruptible prevents ownership from being lost
      -- between removing a channel from lifecycle tracking and signaling it.
      uninterruptibleMask_ $ do
        failQueuedCommands
          (muxAdmission mux) (muxCommandQueue mux) (muxPendingQueue mux)
          multiplexerDestroyed
        writeIORef (muxLifecycle mux) MultiplexerDestroyed

      either throwIO return transportResult

-- | Check if the multiplexer's threads are still running.
isMultiplexerAlive :: Multiplexer -> IO Bool
isMultiplexerAlive = readIORef . muxAlive

-- Writer thread: drains command queue, pushes response channels onto pending
-- queue (in IO, not STM), and sends batched bytes over the wire.
writerLoop
  :: (Client client)
  => MVar ()
  -> Int
  -> CommandQueue
  -> PendingQueue
  -> client 'Connected
  -> AdmissionControl
  -> IORef Bool
  -> IO ()
writerLoop transferLock batchLimit cmdQueue pendingQueue conn admission alive = go
  where
    go = do
      isAlive <- readIORef alive
      if not isAlive
        then return ()
        else do
          batch0 <- commandDrainUpTo cmdQueue batchLimit
          if null batch0
            then return ()
            else do
              batch <-
                if length batch0 < max 1 batchLimit
                  then do
                    yield
                    extra <- commandTopUpActiveBatch cmdQueue (max 1 batchLimit - length batch0)
                    return (batch0 <> extra)
                  else return batch0
              -- Single-pass: extract channels (as Seq) and build the combined Builder
              let (!channels, !builder) = foldl'
                    (\(!sAcc, !bAcc) pc -> (sAcc Seq.|> pcChannel pc, bAcc <> pcBuilder pc))
                    (Seq.empty, mempty)
                    batch

              -- Materialize with large buffer strategy and send via vectored I/O.
              -- untrimmedStrategy avoids trimming/copying the final chunk.
              -- 32KB initial / 64KB growth reduces chunk count vs default 4KB.
              -- sendChunks uses writev(2) for zero-copy vectored I/O on plain sockets.
              let !lbs = Builder.toLazyByteStringWith
                           (Builder.untrimmedStrategy 32768 65536) LBS.empty builder
                  !chunks = LBS.toChunks lbs
              result <- try $ sendChunks conn chunks
              case result of
                Right () -> do
                  transferred <- withMVar transferLock $ \() -> mask_ $ do
                    stillAlive <- readIORef alive
                    when stillAlive $ do
                      pendingEnqueueSeq pendingQueue channels
                      commandBatchTransferred cmdQueue
                    return stillAlive
                  when transferred go
                Left (e :: SomeException) ->
                  failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e

-- Reader thread: pops response channels from the pending queue and fills
-- them with decoded RESP responses. When the buffer contains additional
-- data after decoding, batch-dequeues more channels and decodes in a tight
-- inner loop to reduce per-response dequeue overhead.
readerLoop
  :: MVar ()
  -> AdmissionControl
  -> CommandQueue
  -> PendingQueue
  -> IO ByteString
  -> IORef Bool
  -> IO ()
readerLoop transferLock admission cmdQueue pendingQueue recv alive = go BS.empty
  where
    decode = decodeStep respValueGrammar NoDecodeLimit

    go !buffer = do
      isAlive <- readIORef alive
      if not isAlive
        then return ()
        else do
          channel <- pendingDequeue pendingQueue
          feed channel Seq.empty (decode buffer)

    -- Tight inner loop: buffer has data, grab available channels and decode
    -- without blocking on empty queue. Falls back to outer loop when
    -- no more channels are available or buffer is exhausted.
    drainBuffer !buffer = do
      isAlive <- readIORef alive
      if not isAlive
        then return ()
        else do
          extraChannels <- pendingDequeueUpTo pendingQueue 128
          case Seq.viewl extraChannels of
            Seq.EmptyL -> go buffer  -- no channels ready, back to outer loop
            firstChannel Seq.:< restChannels ->
              feed firstChannel restChannels (decode buffer)

    -- Fill one channel, reading more bytes until its frame is complete, then
    -- move on to the remaining dequeued channels.
    feed !channel !remaining (DecodeDone !resp !remainder) = do
      completePendingChannel admission pendingQueue channel (Right resp)
      case Seq.viewl remaining of
        Seq.EmptyL ->
          if BS.null remainder
            then go remainder
            else drainBuffer remainder
        nextChannel Seq.:< restChannels ->
          feed nextChannel restChannels (decode remainder)
    feed !channel !remaining (DecodeMore continue) = do
      moreResult <- try recv
      case moreResult of
        Left (e :: SomeException) ->
          failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e
        Right moreData -> feed channel remaining (continue moreData)
    feed !_channel !_remaining (DecodeFailed DecodeEndOfInput) = do
      let !e = toException MultiplexerConnectionClosed
      failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e
    feed !_channel !_remaining (DecodeFailed err) = do
      let !e = toException $ MultiplexerParseError (renderDecodeError err)
      failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e

-- | Remove a reader-owned channel from lifecycle tracking and complete it without
-- allowing teardown to interrupt the handoff between those two operations.
completePendingChannel
  :: AdmissionControl
  -> PendingQueue
  -> ResponseChannel
  -> Either SomeException RespData
  -> IO ()
completePendingChannel admission pendingQueue channel result = mask_ $ do
  pendingCompleteOne pendingQueue
  completed <- storeChannelResult channel result
  when completed $ do
    admissionRelease admission 1
    signalChannelCompletion channel
{-# INLINE completePendingChannel #-}

-- | Close admission and fail every channel still owned by either worker queue.
failMultiplexerQueues
  :: MVar ()
  -> AdmissionControl
  -> CommandQueue
  -> PendingQueue
  -> IORef Bool
  -> SomeException
  -> IO ()
failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e =
  withMVar transferLock $ \() -> mask_ $ do
    wasAlive <- readIORef alive
    let failure = if wasAlive then e else multiplexerDestroyed
    atomicWriteIORef alive False
    void $ commandClose cmdQueue
    void $ admissionClose admission
    failQueuedCommands admission cmdQueue pendingQueue failure

-- | Drain both worker queues and fail every channel with @cause@ and its
-- delivery: the writer's current batch and everything already written have
-- an unknown outcome, while commands still queued were never sent.
failQueuedCommands
  :: AdmissionControl
  -> CommandQueue
  -> PendingQueue
  -> SomeException
  -> IO ()
failQueuedCommands admission cmdQueue pendingQueue cause = do
  (active, queued) <- commandDrainAll cmdQueue
  pending <- pendingDrainAll pendingQueue
  let unknown = withDelivery OutcomeUnknown cause
      notSent = withDelivery NotSent cause
  forM_ active $ \pc -> failChannel admission (pcChannel pc) unknown
  forM_ queued $ \pc -> failChannel admission (pcChannel pc) notSent
  forM_ pending $ \channel -> failChannel admission channel unknown

-- | Store a response channel result at most once.
storeChannelResult :: ResponseChannel -> Either SomeException RespData -> IO Bool
storeChannelResult channel result = do
  completed <- atomicModifyIORef' (channelResult channel) $ \current ->
    case current of
      Nothing -> (Just result, True)
      Just _  -> (current, False)
  return completed
{-# INLINE storeChannelResult #-}

-- | Signal a response channel once its bookkeeping is fully committed.
signalChannelCompletion :: ResponseChannel -> IO ()
signalChannelCompletion channel = void $ tryPutMVar (channelSignal channel) ()
{-# INLINE signalChannelCompletion #-}

-- | Fail a response channel with an exception.
failChannel :: AdmissionControl -> ResponseChannel -> SomeException -> IO ()
failChannel admission channel e = do
  completed <- storeChannelResult channel (Left e)
  when completed $ do
    admissionRelease admission 1
    signalChannelCompletion channel
{-# INLINE failChannel #-}
