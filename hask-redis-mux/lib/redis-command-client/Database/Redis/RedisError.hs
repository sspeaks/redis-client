{-# LANGUAGE DeriveDataTypeable        #-}
{-# LANGUAGE ExistentialQuantification #-}

-- | Unified public errors returned by Redis command runners.
--
-- Synchronous exceptions caught at a public runner boundary are retained as
-- 'SomeException' causes. Asynchronous exceptions are never converted to
-- 'Left'; 'tryRedisClient' rethrows them so cancellation remains effective.
--
-- Every runner classifies failures with the one function
-- 'classifyRedisFailure'. Library exceptions that have a public meaning
-- (a dead multiplexer, a closed pool, an uncertain write, ...) declare it
-- once with a 'RedisFailure' instance, so the same exception becomes the same
-- 'RedisClientError' whichever runner observed it.
module Database.Redis.RedisError
  ( RedisClientError (..)
  , RedisProtocolFailure (..)
  , RedisClusterFailure (..)
  , RedisLifecycleFailure (..)
  , tryRedisClient
  , classifyRedisFailure
    -- * Classified library exceptions
  , RedisFailure (..)
  , SomeRedisFailure (..)
  , redisFailureToException
  , redisFailureFromException
  ) where

import           Control.Exception   (Exception (..), SomeAsyncException,
                                      SomeException (..), throwIO, try)
import           Data.ByteString     (ByteString)
import           Data.Typeable       (Typeable, cast)
import           Data.Word           (Word16)
import           Database.Redis.Resp (RespData)

-- | One root error type for all public command runners.
data RedisClientError
  = RedisServerError !ByteString
  | RedisConversionError !RespData
  | RedisProtocolError !RedisProtocolFailure
  | RedisTransportError !SomeException
  | RedisClusterError !RedisClusterFailure
  | RedisLifecycleError !RedisLifecycleFailure
  deriving Typeable

-- | RESP framing and connection-stream failures.
data RedisProtocolFailure
  = RedisParseFailure !String
  | RedisConnectionClosed
  | RedisCommandValidationFailure !String
  deriving (Eq, Show, Typeable)

-- | Cluster routing, redirect, retry, and topology failures.
data RedisClusterFailure
  = RedisMoved !Word16 !String !Int
  | RedisAsk !Word16 !String !Int
  | RedisClusterDown !ByteString
  | RedisTryAgain !ByteString
  | RedisCrossSlot !ByteString
  | RedisRetryExhausted !Int !RedisClientError
  | RedisTopologyFailure !String
  deriving (Eq, Show, Typeable)

-- | Client construction, shutdown, and unsupported lifecycle operations.
data RedisLifecycleFailure
  = RedisClientClosed
  | RedisSetupFailure !SomeException
  | RedisCleanupFailure !SomeException
  | RedisActionCleanupFailure !RedisClientError !SomeException
  | RedisUnsupportedOperation !SomeException
  | RedisUncertainWrite !SomeException !SomeException
  deriving Typeable

instance Show RedisClientError where
  show (RedisServerError message) = "Redis server error: " ++ show message
  show (RedisConversionError response) =
    "Unexpected Redis response: " ++ show response
  show (RedisProtocolError failure) = show failure
  show (RedisTransportError cause) =
    "Redis transport failure: " ++ displayException cause
  show (RedisClusterError failure) = show failure
  show (RedisLifecycleError failure) = show failure

instance Show RedisLifecycleFailure where
  show RedisClientClosed = "Redis client is closed"
  show (RedisSetupFailure cause) =
    "Redis client setup failed: " ++ displayException cause
  show (RedisCleanupFailure cause) =
    "Redis client cleanup failed: " ++ displayException cause
  show (RedisActionCleanupFailure primary cleanup) =
    show primary ++ "; Redis client cleanup also failed: "
      ++ displayException cleanup
  show (RedisUnsupportedOperation cause) =
    "Unsupported Redis client operation: " ++ displayException cause
  show (RedisUncertainWrite primary cleanup) =
    "Redis write outcome is uncertain: " ++ displayException primary
      ++ "; cleanup also failed: " ++ displayException cleanup

instance Eq RedisClientError where
  RedisServerError left == RedisServerError right = left == right
  RedisConversionError left == RedisConversionError right = left == right
  RedisProtocolError left == RedisProtocolError right = left == right
  RedisTransportError left == RedisTransportError right =
    sameException left right
  RedisClusterError left == RedisClusterError right = left == right
  RedisLifecycleError left == RedisLifecycleError right = left == right
  _ == _ = False

instance Eq RedisLifecycleFailure where
  RedisClientClosed == RedisClientClosed = True
  RedisSetupFailure left == RedisSetupFailure right = sameException left right
  RedisCleanupFailure left == RedisCleanupFailure right =
    sameException left right
  RedisActionCleanupFailure leftPrimary leftCleanup
    == RedisActionCleanupFailure rightPrimary rightCleanup =
      leftPrimary == rightPrimary && sameException leftCleanup rightCleanup
  RedisUnsupportedOperation left == RedisUnsupportedOperation right =
    sameException left right
  RedisUncertainWrite leftPrimary leftCleanup
    == RedisUncertainWrite rightPrimary rightCleanup =
      sameException leftPrimary rightPrimary
        && sameException leftCleanup rightCleanup
  _ == _ = False

-- | Compares the text of the wrapped exceptions, not of the 'SomeException's:
-- on GHC 9.10 'displayException' on a 'SomeException' appends the backtrace of
-- the throw, which would make equal failures compare as different.
sameException :: SomeException -> SomeException -> Bool
sameException (SomeException left) (SomeException right) =
  displayException left == displayException right

instance Exception RedisClientError

-- | Convert a synchronous exception to the public root error with
-- 'classifyRedisFailure'. Cancellation is rethrown.
tryRedisClient :: IO a -> IO (Either RedisClientError a)
tryRedisClient action = do
  result <- try action
  case result of
    Right value -> pure $ Right value
    Left (exception :: SomeException) ->
      case fromException exception of
        Just async -> throwIO (async :: SomeAsyncException)
        Nothing    -> pure $ Left $ classifyRedisFailure exception

-- | The single synchronous failure classifier shared by every public runner.
--
-- An already-classified 'RedisClientError' is kept, a library exception with a
-- 'RedisFailure' instance uses that classification, and anything else is a
-- 'RedisTransportError' that retains its cause. Callers must rethrow
-- asynchronous exceptions before classifying; 'tryRedisClient' does.
classifyRedisFailure :: SomeException -> RedisClientError
classifyRedisFailure exception
  | Just redisError <- fromException exception = redisError
  | Just (SomeRedisFailure failure) <- fromException exception =
      redisFailure failure
  | otherwise = RedisTransportError exception

-- | A library exception with a fixed public classification.
--
-- Instances also define their 'Exception' methods with
-- 'redisFailureToException' and 'redisFailureFromException', which places
-- them under 'SomeRedisFailure' in the exception hierarchy. Catching the
-- concrete exception type keeps working.
class (Exception failure) => RedisFailure failure where
  redisFailure :: failure -> RedisClientError

-- | The parent of every classified library exception.
data SomeRedisFailure = forall failure. (RedisFailure failure) =>
  SomeRedisFailure failure

instance Show SomeRedisFailure where
  showsPrec precedence (SomeRedisFailure failure) = showsPrec precedence failure

instance Exception SomeRedisFailure where
  displayException (SomeRedisFailure failure) = displayException failure

-- | 'toException' for a 'RedisFailure' instance.
redisFailureToException :: (RedisFailure failure) => failure -> SomeException
redisFailureToException = toException . SomeRedisFailure

-- | 'fromException' for a 'RedisFailure' instance.
redisFailureFromException
  :: (RedisFailure failure) => SomeException -> Maybe failure
redisFailureFromException exception = do
  SomeRedisFailure failure <- fromException exception
  cast failure
