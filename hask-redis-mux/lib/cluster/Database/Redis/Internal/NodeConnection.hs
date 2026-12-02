-- | A long-lived connection to one Redis node that outlives any single
-- 'Multiplexer' (see @GLOSSARY.md@, "Node connection").
--
-- When the current multiplexer dies, a node connection with a
-- 'ReconnectPolicy' opens a new one in its place. This is the only place
-- either client replaces a multiplexer, so the rule of ADR-0012 holds here
-- for every caller: a command whose outcome is unknown is never resubmitted.
--
-- * Before a submit, a dead multiplexer is replaced. Concurrent callers wait
--   for one reconnect, and the dead multiplexer is destroyed exactly once.
-- * A command that fails with 'NotSent' is resubmitted once, on a
--   replacement multiplexer.
-- * A command that fails with 'OutcomeUnknown', or with anything else, is
--   rethrown unchanged.
-- * Asynchronous exceptions are always rethrown, and cancellation never
--   triggers a reconnect (ADR-0002).
-- * 'close' is terminal and wins over a racing reconnect.
--
-- @since 0.3.0.0
module Database.Redis.Internal.NodeConnection
  ( NodeConnection
  , ReconnectPolicy (..)
  , AfterExhaustion (..)
  , newNodeConnection
  , submit
  , submitAsync
  , close
  , isClosed
  , backoffDelays
  , stats
  ) where

import           Control.Concurrent.MVar             (MVar, modifyMVar, newMVar)
import           Control.Exception                   (SomeAsyncException,
                                                      SomeException, catch,
                                                      fromException, mask,
                                                      throwIO, try)
import qualified Data.ByteString.Builder             as Builder
import           Data.IORef                          (IORef, atomicModifyIORef',
                                                      atomicWriteIORef,
                                                      newIORef, readIORef)
import           Database.Redis.Internal.Multiplexer (Delivery (..),
                                                      Multiplexer,
                                                      MultiplexerStats,
                                                      ResponseChannel,
                                                      commandDelivery,
                                                      destroyMultiplexer,
                                                      isMultiplexerAlive,
                                                      readMultiplexerStats,
                                                      submitCommand,
                                                      submitCommandAsync,
                                                      submitCommandBatch)
import           Database.Redis.Resp                 (RespData)

-- | How a node connection replaces a dead multiplexer.
data ReconnectPolicy = ReconnectPolicy
  { reconnectPolicyBaseDelay   :: !Int
    -- ^ Microseconds before the second attempt; doubles after each failure.
  , reconnectPolicyMaxDelay    :: !Int
    -- ^ Upper bound, in microseconds, on the delay between attempts.
  , reconnectPolicyMaxAttempts :: !Int
    -- ^ Connection attempts per round.
  , afterExhaustion            :: !AfterExhaustion
  }
  deriving (Eq, Show)

-- | What a node connection does once a round of attempts has failed.
data AfterExhaustion
  = StayDead
    -- ^ Keep the dead multiplexer until closed (ADR-0009).
  | TryAgainOnNextSubmit
    -- ^ The next submit starts a fresh round.
  deriving (Eq, Show)

-- | A connection to one node. See the module header.
data NodeConnection = NodeConnection
  { ncCurrent     :: !(IORef Multiplexer)
  , ncClosed      :: !(IORef Bool)
  , ncReconnector :: !(Maybe Reconnector)
  }

data Reconnector = Reconnector
  { reconnectorPolicy :: !ReconnectPolicy
  , reconnectorDelay  :: !(Int -> IO ())
  , reconnectorOpen   :: !(IO Multiplexer)
  , reconnectorState  :: !(MVar ReconnectState)
    -- ^ Held while reconnecting, so concurrent callers reconnect once.
  }

data ReconnectState
  = ReconnectAvailable
  | ReconnectExhausted
    -- ^ A 'StayDead' round ran out; the connection stays dead until closed.

-- | Wrap the first multiplexer. With 'Nothing' the connection never replaces
-- it (ADR-0007). The delay action receives each backoff in microseconds.
newNodeConnection
  :: Maybe ReconnectPolicy
  -> (Int -> IO ())
  -> IO Multiplexer
  -> Multiplexer
  -> IO NodeConnection
newNodeConnection policy delay open mux = do
  current <- newIORef mux
  closed <- newIORef False
  reconnector <- traverse
    (\p -> Reconnector p delay open <$> newMVar ReconnectAvailable)
    policy
  return $ NodeConnection current closed reconnector

-- | The delays, in microseconds, before the second and each later attempt:
-- capped doubling, one fewer than the attempts.
--
-- >>> backoffDelays (ReconnectPolicy 100 1000 6 StayDead)
-- [100,200,400,800,1000]
backoffDelays :: ReconnectPolicy -> [Int]
backoffDelays policy =
  take (reconnectPolicyMaxAttempts policy - 1) $ iterate double (bound base)
  where
    maxDelay = max 0 (reconnectPolicyMaxDelay policy)
    base = max 0 (reconnectPolicyBaseDelay policy)
    bound = min maxDelay
    double delay
      | delay > maxDelay `div` 2 = maxDelay
      | otherwise = delay * 2

-- | Submit commands as one batch and wait for every response.
--
-- A failure is that of the first command that failed. Commands are written
-- in order, so when it is 'NotSent' every later command in the batch was not
-- sent either, and the whole batch is resubmitted once. Earlier commands in
-- the batch may then run twice, so a batch may lead only with commands that
-- are safe to repeat, such as @ASKING@.
submit :: NodeConnection -> [Builder.Builder] -> IO [RespData]
submit _ []           = return []
submit conn [builder] = (: []) <$> submitWith conn (`submitCommand` builder)
submit conn builders  = submitWith conn (`submitCommandBatch` builders)
{-# INLINE submit #-}

submitWith :: NodeConnection -> (Multiplexer -> IO a) -> IO a
submitWith conn run = do
  mux <- usableMultiplexer conn
  run mux `catch` \failure -> case fromException failure of
    Just async -> throwIO (async :: SomeAsyncException)
    Nothing
      | commandDelivery failure == Just NotSent ->
          resubmit failure
      | otherwise -> throwIO failure
  where
    resubmit failure =
      case ncReconnector conn of
        Nothing -> throwIO failure
        Just reconnector -> do
          replacement <- reconnect conn reconnector
          case replacement of
            Just mux -> run mux
            Nothing  -> throwIO failure
{-# INLINE submitWith #-}

-- | Enqueue one command without waiting, after replacing a dead multiplexer.
-- Its failure is never resubmitted: the caller owns the response channel.
submitAsync :: NodeConnection -> Builder.Builder -> IO ResponseChannel
submitAsync conn builder = do
  mux <- usableMultiplexer conn
  submitCommandAsync mux builder

-- | The multiplexer to submit on: the current one, replaced first when it is
-- dead and the connection may reconnect.
usableMultiplexer :: NodeConnection -> IO Multiplexer
usableMultiplexer conn = do
  mux <- readIORef (ncCurrent conn)
  case ncReconnector conn of
    Nothing -> return mux
    Just reconnector -> do
      alive <- isMultiplexerAlive mux
      if alive
        then return mux
        else maybe mux id <$> reconnect conn reconnector
{-# INLINE usableMultiplexer #-}

-- | Replace the dead multiplexer, once for all callers waiting on the lock.
-- Returns the live multiplexer to submit on, or 'Nothing' when the connection is closed or has given up. Throws the
-- last connection failure when this caller used up a round of attempts.
reconnect :: NodeConnection -> Reconnector -> IO (Maybe Multiplexer)
reconnect conn reconnector = do
  outcome <- modifyMVar (reconnectorState reconnector) $ \state -> do
    current <- readIORef (ncCurrent conn)
    alive <- isMultiplexerAlive current
    closed <- readIORef (ncClosed conn)
    case state of
      _ | closed -> return (state, Right Nothing)
        | alive  -> return (state, Right (Just current))
      ReconnectExhausted -> return (state, Right Nothing)
      ReconnectAvailable -> do
        -- Destroying is idempotent, so a racing close is harmless.
        destroyQuietly current
        attempt Nothing attempts
  either throwIO return outcome
  where
    policy = reconnectorPolicy reconnector
    -- The first attempt is immediate; each later one waits its backoff.
    attempts = take (reconnectPolicyMaxAttempts policy)
      (Nothing : map Just (backoffDelays policy))
    exhausted = case afterExhaustion policy of
      StayDead             -> ReconnectExhausted
      TryAgainOnNextSubmit -> ReconnectAvailable
    attempt lastFailure [] =
      return (exhausted, maybe (Right Nothing) Left lastFailure)
    attempt _ (delay : rest) = do
      mapM_ (reconnectorDelay reconnector) delay
      closed <- readIORef (ncClosed conn)
      if closed
        then return (ReconnectAvailable, Right Nothing)
        else mask $ \restore -> do
          opened <- try $ restore $ reconnectorOpen reconnector
          case opened of
            Left (failure :: SomeException)
              | Just async <- fromException failure ->
                  throwIO (async :: SomeAsyncException)
              | otherwise -> restore $ attempt (Just failure) rest
            Right mux -> do
              atomicWriteIORef (ncCurrent conn) mux
              -- A close that read the old multiplexer has missed this one.
              closedSince <- readIORef (ncClosed conn)
              if closedSince
                then do
                  destroyQuietly mux
                  return (ReconnectAvailable, Right Nothing)
                else return (ReconnectAvailable, Right (Just mux))

-- | Close the connection and destroy its multiplexer. Terminal and
-- idempotent: later submits fail as on a destroyed multiplexer and never
-- reconnect.
close :: NodeConnection -> IO ()
close conn = do
  -- Set the flag before reading the multiplexer: a reconnect installs its
  -- multiplexer before checking the flag, so one of the two destroys it.
  atomicModifyIORef' (ncClosed conn) $ const (True, ())
  readIORef (ncCurrent conn) >>= destroyMultiplexer

-- | Whether 'close' has run.
isClosed :: NodeConnection -> IO Bool
isClosed = readIORef . ncClosed

-- | Statistics of the current multiplexer.
stats :: NodeConnection -> IO MultiplexerStats
stats conn = readIORef (ncCurrent conn) >>= readMultiplexerStats

destroyQuietly :: Multiplexer -> IO ()
destroyQuietly mux =
  destroyMultiplexer mux `catch` \failure ->
    case fromException failure of
      Just async -> throwIO (async :: SomeAsyncException)
      Nothing    -> return ()
