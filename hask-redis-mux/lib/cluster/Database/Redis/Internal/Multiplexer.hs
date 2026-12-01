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
-- Each submitted command gets a 'ResponseMailbox': the place the reader thread
-- delivers that command's response. The multiplexer owns a pool of reusable
-- mailboxes sized by 'multiplexerMailboxRetention'; callers never create or
-- pass one. (A response mailbox is unrelated to a cluster hash slot.)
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
  , ResponseMailbox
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
  , sameResponseMailbox
  , destroyMultiplexer
  , isMultiplexerAlive
  ) where

import           Control.Concurrent            (ThreadId, forkIO,
                                                forkIOWithUnmask, killThread,
                                                myThreadId, yield)
import           Control.Concurrent.MVar       (MVar, modifyMVar, newEmptyMVar,
                                                newMVar, putMVar, readMVar,
                                                takeMVar, tryPutMVar, withMVar)
import           Control.Exception             (Exception (..), SomeException,
                                                catch, finally, mask, mask_,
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

instance Exception MultiplexerException where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure MultiplexerException where
  redisFailure failure =
    case failure of
      MultiplexerDead _ -> RedisTransportError $ toException failure
      MultiplexerParseError message ->
        RedisProtocolError $ RedisParseFailure message
      MultiplexerConnectionClosed -> RedisProtocolError RedisConnectionClosed

data MultiplexerConfig = MultiplexerConfig
  { multiplexerAdmissionLimit   :: !Int
    -- ^ Most commands outstanding at once, queued plus in flight.
  , multiplexerWriterBatchLimit :: !Int
    -- ^ Most commands the writer sends in one batch.
  , multiplexerMailboxRetention :: !Int
    -- ^ Most idle response mailboxes the multiplexer keeps for reuse.
  }

data MultiplexerStats = MultiplexerStats
  { muxStatsAdmissionLimit     :: !Int
  , muxStatsWriterBatchLimit   :: !Int
  , muxStatsMailboxRetention   :: !Int
  , muxStatsRetainedMailboxes  :: !Int
    -- ^ Idle response mailboxes currently kept for reuse.
  , muxStatsOutstanding        :: !Int
  , muxStatsPeakOutstanding    :: !Int
  , statsCurrentQueuedCommands :: !Int
  , statsQueueHighWater        :: !Int
  , statsCurrentInFlight       :: !Int
  , statsInFlightHighWater     :: !Int
  }
  deriving (Eq, Show)

-- | Production defaults (ADR-0001): bound outstanding commands to 4,096, each
-- writer drain to 512 commands, and idle response mailboxes to 256.
defaultMultiplexerConfig :: MultiplexerConfig
defaultMultiplexerConfig = MultiplexerConfig
  { multiplexerAdmissionLimit = 4096
  , multiplexerWriterBatchLimit = 512
  , multiplexerMailboxRetention = 256
  }

-- | Response mailbox: where the reader delivers one command's response.
-- The reader writes the result to the IORef, then signals the MVar.
-- The caller waits on the MVar, then reads the IORef.
-- This avoids the heavier MVar write+wakeup pattern for the result itself.
-- A mailbox records the pool stripe it returns to, so releasing it needs no
-- pool argument.
data ResponseMailbox = ResponseMailbox
  { mailboxResult    :: !(IORef (Maybe (Either SomeException RespData)))
  , mailboxSignal    :: !(MVar ())
  , mailboxStripe    :: !(IORef [ResponseMailbox])
  , mailboxStripeCap :: !Int
  }

instance Eq ResponseMailbox where
  left == right = mailboxSignal left == mailboxSignal right

-- | Test and diagnostics identity for a pooled response mailbox.
sameResponseMailbox :: ResponseMailbox -> ResponseMailbox -> Bool
sameResponseMailbox = (==)

-- | Striped pool of pre-allocated response mailboxes, owned by one
-- multiplexer. Uses multiple IORef-based stacks indexed by capability (core)
-- to reduce CAS contention between threads on different cores.
data MailboxPool = MailboxPool
  { mpStripes    :: !(V.Vector (IORef [ResponseMailbox]))
  , mpStripeCaps :: !(V.Vector Int)
  , mpNumStripes :: !Int
  }

-- | Create a striped pool retaining at most @n@ mailboxes across all stripes.
newMailboxPool :: Int -> IO MailboxPool
newMailboxPool n = do
  let numStripes = 16
      retentionCap = max 1 n
      (perStripe, extraMailboxes) = retentionCap `divMod` numStripes
      stripeCaps = V.generate numStripes $ \index ->
        perStripe + if index < extraMailboxes then 1 else 0
  stripes <- V.mapM (const $ newIORef []) stripeCaps
  V.forM_ (V.zip stripes stripeCaps) $ \(stripe, stripeCap) -> do
    mailboxes <- mapM (const $ newMailbox stripe stripeCap) [1..stripeCap]
    writeIORef stripe mailboxes
  return $ MailboxPool stripes stripeCaps numStripes

newMailbox :: IORef [ResponseMailbox] -> Int -> IO ResponseMailbox
newMailbox stripe stripeCap = do
  r <- newIORef Nothing
  s <- newEmptyMVar
  return $ ResponseMailbox r s stripe stripeCap
{-# INLINE newMailbox #-}

-- | Acquire a mailbox from the current capability's stripe, or allocate a
-- fresh one homed on that stripe if it is empty. Resets the result to Nothing.
acquireMailbox :: MailboxPool -> IO ResponseMailbox
acquireMailbox pool = do
  tid <- myThreadId
  (cap, _) <- GHC.threadCapability tid
  let !index = cap `mod` mpNumStripes pool
      stripe = mpStripes pool V.! index
  mMailbox <- atomicModifyIORef' stripe $ \case
    []     -> ([], Nothing)
    (x:xs) -> (xs, Just x)
  case mMailbox of
    Just mailbox -> do
      writeIORef (mailboxResult mailbox) Nothing
      return mailbox
    Nothing -> newMailbox stripe (mpStripeCaps pool V.! index)
{-# INLINE acquireMailbox #-}

-- | Return a mailbox to its home stripe for reuse, unless the stripe is full.
releaseMailbox :: ResponseMailbox -> IO ()
releaseMailbox mailbox =
  atomicModifyIORef' (mailboxStripe mailbox) $ \mailboxes ->
    if length mailboxes < mailboxStripeCap mailbox
      then (mailbox : mailboxes, ())
      else (mailboxes, ())
{-# INLINE releaseMailbox #-}

-- | Number of idle mailboxes currently retained for reuse.
retainedMailboxCount :: MailboxPool -> IO Int
retainedMailboxCount pool =
  sum <$> mapM (fmap length . readIORef) (V.toList $ mpStripes pool)

-- | A command waiting to be sent, paired with a response mailbox.
data PendingCommand = PendingCommand
  { pcBuilder :: !Builder.Builder
  , pcMailbox :: !ResponseMailbox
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

-- | SPSC queue for pending response mailboxes.
-- Writer is sole producer, reader is sole consumer.
-- Uses IORef + MVar signaling instead of STM TQueue.
data PendingQueue = PendingQueue
  { pqState     :: !(IORef PendingQueueState)
  , pqHighWater :: !(IORef Int)
  , pqSignal    :: !(MVar ())  -- signaled when new items are available
  }

data PendingQueueState = PendingQueueState
  { pqsQueued      :: !(Seq ResponseMailbox)
  , pqsQueuedCount :: !Int
  , pqsActive      :: !(Seq ResponseMailbox)
  , pqsActiveCount :: !Int
  }

newPendingQueue :: IO PendingQueue
newPendingQueue = do
  state <- newIORef $ PendingQueueState Seq.empty 0 Seq.empty 0
  highWater <- newIORef 0
  signal <- newEmptyMVar
  return $ PendingQueue state highWater signal

-- | Enqueue a Seq of response mailboxes directly (avoids Seq.fromList conversion).
pendingEnqueueSeq :: PendingQueue -> Seq ResponseMailbox -> IO ()
pendingEnqueueSeq pq newMailboxes = do
  let queuedCount = Seq.length newMailboxes
  current <- atomicModifyIORef' (pqState pq) $ \state ->
    let updatedQueued = pqsQueuedCount state + queuedCount
        currentTotal = updatedQueued + pqsActiveCount state
    in ( state
           { pqsQueued = pqsQueued state <> newMailboxes
           , pqsQueuedCount = updatedQueued
           }
       , currentTotal
       )
  updateHighWater (pqHighWater pq) current
  void $ tryPutMVar (pqSignal pq) ()
{-# INLINE pendingEnqueueSeq #-}

-- | Dequeue one response mailbox (reader thread only — single consumer).
-- Blocks if empty.
pendingDequeue :: PendingQueue -> IO ResponseMailbox
pendingDequeue pq = do
  mMailbox <- atomicModifyIORef' (pqState pq) $ \state ->
    case Seq.viewl (pqsQueued state) of
      Seq.EmptyL -> (state, Nothing)
      mailbox Seq.:< rest ->
        ( state
            { pqsQueued = rest
            , pqsQueuedCount = pqsQueuedCount state - 1
            , pqsActive = pqsActive state Seq.|> mailbox
            , pqsActiveCount = pqsActiveCount state + 1
            }
        , Just mailbox
        )
  case mMailbox of
    Just mailbox -> return mailbox
    Nothing -> do
      takeMVar (pqSignal pq)
      pendingDequeue pq
{-# INLINE pendingDequeue #-}

-- | Non-blocking dequeue of up to N response mailboxes.
-- Returns empty Seq if none available.
pendingDequeueUpTo :: PendingQueue -> Int -> IO (Seq ResponseMailbox)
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

-- | Remove the oldest reader-owned mailbox after it has been completed.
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

-- | Drain all queued and reader-owned mailboxes (for error propagation).
pendingDrainAll :: PendingQueue -> IO [ResponseMailbox]
pendingDrainAll pq = do
  mailboxes <- atomicModifyIORef' (pqState pq) $ \state ->
    let allMailboxes = pqsActive state <> pqsQueued state
    in (PendingQueueState Seq.empty 0 Seq.empty 0, allMailboxes)
  return $ foldr (:) [] mailboxes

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

-- | Drain queued and writer-owned commands without blocking (for cleanup).
commandDrainAll :: CommandQueue -> IO [PendingCommand]
commandDrainAll cq =
  atomicModifyIORef' (cqState cq) $ \state ->
    let allCommands = cqsActive state <> reverse (cqsQueued state)
    in ( state
           { cqsQueued = []
           , cqsQueuedCount = 0
           , cqsActive = []
           , cqsActiveCount = 0
           }
       , allCommands
       )

-- | A multiplexer wrapping a single Redis connection.
data Multiplexer = Multiplexer
  { muxConfig       :: !MultiplexerConfig
  , muxMailboxes    :: !MailboxPool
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
      mailboxes    <- newMailboxPool (multiplexerMailboxRetention config)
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
        config mailboxes admission cmdQueue pendingQueue writerId readerId writerDone readerDone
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
  retained <- retainedMailboxCount (muxMailboxes mux)
  return $
    MultiplexerStats
      { muxStatsAdmissionLimit = multiplexerAdmissionLimit (muxConfig mux)
      , muxStatsWriterBatchLimit = multiplexerWriterBatchLimit (muxConfig mux)
      , muxStatsMailboxRetention = multiplexerMailboxRetention (muxConfig mux)
      , muxStatsRetainedMailboxes = retained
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

-- | Admit, acquire mailboxes for, and atomically enqueue a non-empty list of
-- commands. Every submit path goes through here. Must run masked; @restore@
-- unmasks only the wait for admission. On failure all admission and
-- mailboxes are given back before the exception propagates. Returns the
-- mailboxes in submission order.
enqueueCommands
  :: (forall a. IO a -> IO a)
  -> Multiplexer
  -> Int
  -> [Builder.Builder]
  -> IO [ResponseMailbox]
enqueueCommands restore mux commandCount builders = do
  admitted <- restore $ admissionAcquire (muxAdmission mux) commandCount
  unless admitted $ throwIO multiplexerDestroyed
  (pending, mailboxes) <- pairWithMailboxes (muxMailboxes mux) builders
    `onException` releaseAdmission mux commandCount
  let giveBack = do
        mapM_ releaseMailbox mailboxes
        releaseAdmission mux commandCount
  accepted <- commandEnqueue (muxCommandQueue mux) commandCount pending
    `onException` giveBack
  unless accepted $ do
    giveBack
    throwIO multiplexerDestroyed
  return mailboxes
{-# INLINE enqueueCommands #-}

-- | Give each command a mailbox, returning those already acquired if one
-- acquisition fails. The single-command case skips the list bookkeeping.
pairWithMailboxes
  :: MailboxPool
  -> [Builder.Builder]
  -> IO ([PendingCommand], [ResponseMailbox])
pairWithMailboxes pool [builder] = do
  mailbox <- acquireMailbox pool
  return ([PendingCommand builder mailbox], [mailbox])
pairWithMailboxes pool builders = go [] builders
  where
    go acquired [] =
      let pending = reverse acquired
      in return (pending, map pcMailbox pending)
    go acquired (builder : rest) = do
      mailbox <- acquireMailbox pool
        `onException` mapM_ (releaseMailbox . pcMailbox) acquired
      go (PendingCommand builder mailbox : acquired) rest
{-# INLINE pairWithMailboxes #-}

-- | Submit a pre-encoded RESP command and block until its response arrives.
submitCommand :: Multiplexer -> Builder.Builder -> IO RespData
submitCommand mux cmdBuilder = mask $ \restore -> do
  mailboxes <- enqueueCommands restore mux 1 [cmdBuilder]
  case mailboxes of
    [mailbox] -> restore $ awaitResponse mailbox
    _         -> throwIO $ MultiplexerDead "Expected one response mailbox"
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
  mailboxes <- enqueueCommands restore mux (length builders) builders
  awaitAll restore mailboxes
  where
    awaitAll _ [] = return []
    awaitAll restore (mailbox : rest) = do
      resp <- restore (awaitResponse mailbox)
        `onException` mapM_ releaseAfterSignal rest
      (resp :) <$> awaitAll restore rest

-- | Submit a command without waiting: enqueue it and return its mailbox.
-- The caller must later call 'awaitResponse' on the mailbox.
submitCommandAsync :: Multiplexer -> Builder.Builder -> IO ResponseMailbox
submitCommandAsync mux cmdBuilder = mask $ \restore -> do
  mailboxes <- enqueueCommands restore mux 1 [cmdBuilder]
  case mailboxes of
    [mailbox] -> return mailbox
    _         -> throwIO $ MultiplexerDead "Expected one response mailbox"
{-# INLINE submitCommandAsync #-}

-- | Wait for a submitted command's response and return the mailbox to its
-- multiplexer's pool. If the wait is interrupted, a reaper thread returns the
-- mailbox only after its response or failure arrives, so it is never reused
-- early.
awaitResponse :: ResponseMailbox -> IO RespData
awaitResponse mailbox = mask $ \restore -> do
  restore (takeMVar (mailboxSignal mailbox))
    `onException` releaseAfterSignal mailbox
  mResult <- readIORef (mailboxResult mailbox)
  releaseMailbox mailbox
  case mResult of
    Just (Right resp) -> return resp
    Just (Left e)     -> throwIO e
    Nothing           -> throwIO $ MultiplexerDead "Response mailbox empty after signal"

releaseAfterSignal :: ResponseMailbox -> IO ()
releaseAfterSignal mailbox = do
  _ <- forkIO $ mask_ $ do
    takeMVar (mailboxSignal mailbox)
    releaseMailbox mailbox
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

      -- Queue drains and mailbox completion are bounded, non-blocking operations.
      -- Keeping this tail uninterruptible prevents ownership from being lost
      -- between removing a mailbox from lifecycle tracking and signaling it.
      uninterruptibleMask_ $ do
        commands <- commandDrainAll (muxCommandQueue mux)
        pending <- pendingDrainAll (muxPendingQueue mux)
        forM_ commands $ \pc -> failMailbox (muxAdmission mux) (pcMailbox pc) multiplexerDestroyed
        forM_ pending $ \mailbox -> failMailbox (muxAdmission mux) mailbox multiplexerDestroyed
        writeIORef (muxLifecycle mux) MultiplexerDestroyed

      either throwIO return transportResult

-- | Check if the multiplexer's threads are still running.
isMultiplexerAlive :: Multiplexer -> IO Bool
isMultiplexerAlive = readIORef . muxAlive

-- Writer thread: drains command queue, pushes response mailboxes onto pending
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
              -- Single-pass: extract mailboxes (as Seq) and build the combined Builder
              let (!mailboxes, !builder) = foldl'
                    (\(!sAcc, !bAcc) pc -> (sAcc Seq.|> pcMailbox pc, bAcc <> pcBuilder pc))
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
                      pendingEnqueueSeq pendingQueue mailboxes
                      commandBatchTransferred cmdQueue
                    return stillAlive
                  when transferred go
                Left (e :: SomeException) ->
                  failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e

-- Reader thread: pops response mailboxes from the pending queue and fills
-- them with decoded RESP responses. When the buffer contains additional
-- data after decoding, batch-dequeues more mailboxes and decodes in a tight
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
          mailbox <- pendingDequeue pendingQueue
          feed mailbox Seq.empty (decode buffer)

    -- Tight inner loop: buffer has data, grab available mailboxes and decode
    -- without blocking on empty queue. Falls back to outer loop when
    -- no more mailboxes are available or buffer is exhausted.
    drainBuffer !buffer = do
      isAlive <- readIORef alive
      if not isAlive
        then return ()
        else do
          extraMailboxes <- pendingDequeueUpTo pendingQueue 128
          case Seq.viewl extraMailboxes of
            Seq.EmptyL -> go buffer  -- no mailboxes ready, back to outer loop
            firstMailbox Seq.:< restMailboxes ->
              feed firstMailbox restMailboxes (decode buffer)

    -- Fill one mailbox, reading more bytes until its frame is complete, then
    -- move on to the remaining dequeued mailboxes.
    feed !mailbox !remaining (DecodeDone !resp !remainder) = do
      completePendingMailbox admission pendingQueue mailbox (Right resp)
      case Seq.viewl remaining of
        Seq.EmptyL ->
          if BS.null remainder
            then go remainder
            else drainBuffer remainder
        nextMailbox Seq.:< restMailboxes ->
          feed nextMailbox restMailboxes (decode remainder)
    feed !mailbox !remaining (DecodeMore continue) = do
      moreResult <- try recv
      case moreResult of
        Left (e :: SomeException) ->
          failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e
        Right moreData -> feed mailbox remaining (continue moreData)
    feed !_mailbox !_remaining (DecodeFailed DecodeEndOfInput) = do
      let !e = toException MultiplexerConnectionClosed
      failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e
    feed !_mailbox !_remaining (DecodeFailed err) = do
      let !e = toException $ MultiplexerParseError (renderDecodeError err)
      failMultiplexerQueues transferLock admission cmdQueue pendingQueue alive e

-- | Remove a reader-owned mailbox from lifecycle tracking and complete it without
-- allowing teardown to interrupt the handoff between those two operations.
completePendingMailbox
  :: AdmissionControl
  -> PendingQueue
  -> ResponseMailbox
  -> Either SomeException RespData
  -> IO ()
completePendingMailbox admission pendingQueue mailbox result = mask_ $ do
  pendingCompleteOne pendingQueue
  completed <- storeMailboxResult mailbox result
  when completed $ do
    admissionRelease admission 1
    signalMailboxCompletion mailbox
{-# INLINE completePendingMailbox #-}

-- | Close admission and fail every mailbox still owned by either worker queue.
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
    commands <- commandDrainAll cmdQueue
    pending <- pendingDrainAll pendingQueue
    forM_ commands $ \pc -> failMailbox admission (pcMailbox pc) failure
    forM_ pending $ \mailbox -> failMailbox admission mailbox failure

-- | Store a response mailbox result at most once.
storeMailboxResult :: ResponseMailbox -> Either SomeException RespData -> IO Bool
storeMailboxResult mailbox result = do
  completed <- atomicModifyIORef' (mailboxResult mailbox) $ \current ->
    case current of
      Nothing -> (Just result, True)
      Just _  -> (current, False)
  return completed
{-# INLINE storeMailboxResult #-}

-- | Signal a response mailbox once its bookkeeping is fully committed.
signalMailboxCompletion :: ResponseMailbox -> IO ()
signalMailboxCompletion mailbox = void $ tryPutMVar (mailboxSignal mailbox) ()
{-# INLINE signalMailboxCompletion #-}

-- | Fail a response mailbox with an exception.
failMailbox :: AdmissionControl -> ResponseMailbox -> SomeException -> IO ()
failMailbox admission mailbox e = do
  completed <- storeMailboxResult mailbox (Left e)
  when completed $ do
    admissionRelease admission 1
    signalMailboxCompletion mailbox
{-# INLINE failMailbox #-}
