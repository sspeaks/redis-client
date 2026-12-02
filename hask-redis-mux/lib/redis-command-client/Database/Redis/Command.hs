{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE OverloadedStrings #-}

-- | High-level Redis command interface built on top of 'Client'.
--
-- Provides the 'RedisCommands' typeclass with methods for standard Redis commands
-- (strings, hashes, lists, sets, sorted sets, geo), a 'RedisCommandClient' monad
-- that manages connection state and incremental RESP parsing, and typed error handling
-- via 'RedisError'.
--
-- @since 0.1.0.0
module Database.Redis.Command
  ( -- * Core types
    ClientState (..)
  , RedisCommandClient (..)
  , runRedisCommandClient
  , RedisCommands (..)
  , CommandDescriptor (..)
  , CommandRoute (..)
  , ClientReplyValues (..)
  , ClientReplyModeUnsupported (..)
  , ClientReplyUncertainWrite (..)
  , sendCommandWithoutReply
  , sendClientReplySkipAndCommand
  , authenticatePassword
  , authenticateACL
    -- * Errors
  , RedisClientError (..)
  , RedisProtocolFailure (..)
  , RedisClusterFailure (..)
  , RedisLifecycleFailure (..)
  , tryRedisClient
    -- * Geo types
  , GeoUnit (..)
  , GeoRadiusFlag (..)
  , GeoSearchFrom (..)
  , GeoSearchBy (..)
  , GeoSearchOption (..)
    -- * Helpers
  , wrapInRay
  , encodeCommand
  , encodeCommandBuilder
  , encodeSetBuilder
  , encodeGetBuilder
  , executeCommandDescriptor
  , executeCommandDescriptorAs
  , encodeBulkArg
  , showBS
  , geoUnitKeyword
  , geoRadiusFlagToList
  , geoSearchFromToList
  , geoSearchByToList
  , geoSearchOptionToList
    -- * Parsing
  , parseWith
  , parseManyWith
    -- * FromResp conversion
  , convertResp
  ) where

import           Control.Exception         (Exception (..), SomeAsyncException,
                                            SomeException, displayException,
                                            fromException, mask, throwIO,
                                            toException, try,
                                            uninterruptibleMask_)
import           Control.Monad.IO.Class    (MonadIO (..))
import           Control.Monad.State       as State (MonadState (get, put),
                                                     StateT, evalStateT)
import           Data.ByteString           (ByteString)
import qualified Data.ByteString.Builder   as Builder
import qualified Data.ByteString.Char8     as BS8
import qualified Data.ByteString.Lazy      as LBS
import           Data.Kind                 (Type)
import           Data.Typeable             (Typeable)
import           Database.Redis.Client     (Client (..), ConnectionStatus (..))
import           Database.Redis.FromResp   (FromResp (..))
import           Database.Redis.RedisError (RedisClientError (..),
                                            RedisClusterFailure (..),
                                            RedisFailure (..),
                                            RedisLifecycleFailure (..),
                                            RedisProtocolFailure (..),
                                            redisFailureFromException,
                                            redisFailureToException,
                                            tryRedisClient)
import           Database.Redis.Resp       (DecodeError (..), DecodeLimit (..),
                                            DecodeStep (..), Encodable (encode),
                                            RespData (..), decodeStep,
                                            renderDecodeError, respValueGrammar)
import           System.IO                 (hPutStrLn, stderr)


-- | Mutable state carried through a 'RedisCommandClient' session: the live connection
-- and an unparsed RESP byte buffer from previous receives.
data ClientState client = ClientState
  { getClient      :: client 'Connected,
    getParseBuffer :: BS8.ByteString
  }

-- | A monad for sequencing Redis commands over a single connection.
-- Wraps 'StateT' over 'ClientState' to manage the connection handle and
-- an incremental parse buffer, so callers never deal with raw bytes.
data RedisCommandClient client (a :: Type) where
  RedisCommandClient :: (Client client) => {unRedisCommandClient :: State.StateT (ClientState client) IO a} -> RedisCommandClient client a

-- | Run a sequential command program with typed synchronous failures.
runRedisCommandClient
  :: (Client client)
  => ClientState client
  -> RedisCommandClient client a
  -> IO (Either RedisClientError a)
runRedisCommandClient state (RedisCommandClient action) =
  tryRedisClient $ State.evalStateT action state

instance (Client client) => Functor (RedisCommandClient client) where
  fmap :: (a -> b) -> RedisCommandClient client a -> RedisCommandClient client b
  fmap f (RedisCommandClient s) = RedisCommandClient (fmap f s)

instance (Client client) => Applicative (RedisCommandClient client) where
  pure :: a -> RedisCommandClient client a
  pure = RedisCommandClient . pure
  (<*>) :: RedisCommandClient client (a -> b) -> RedisCommandClient client a -> RedisCommandClient client b
  RedisCommandClient f <*> RedisCommandClient s = RedisCommandClient (f <*> s)

instance (Client client) => Monad (RedisCommandClient client) where
  (>>=) :: RedisCommandClient client a -> (a -> RedisCommandClient client b) -> RedisCommandClient client b
  RedisCommandClient s >>= f = RedisCommandClient (s >>= \a -> let RedisCommandClient s' = f a in s')

instance (Client client) => MonadIO (RedisCommandClient client) where
  liftIO :: IO a -> RedisCommandClient client a
  liftIO = RedisCommandClient . liftIO

instance (Client client) => MonadState (ClientState client) (RedisCommandClient client) where
  get :: RedisCommandClient client (ClientState client)
  get = RedisCommandClient State.get
  put :: ClientState client -> RedisCommandClient client ()
  put = RedisCommandClient . State.put

instance (Client client) => MonadFail (RedisCommandClient client) where
  fail :: String -> RedisCommandClient client a
  fail = RedisCommandClient . liftIO . fail

-- | The standard set of Redis commands. Implemented for both single-node
-- ('RedisCommandClient') and cluster ('ClusterCommandClient') monads.
-- Keys and values use strict 'ByteString' to avoid O(n) String conversions.
--
-- Each command returns the type its reply naturally has: @set@ returns @()@,
-- @get@ returns @Maybe ByteString@, @incr@ returns 'Integer', and so on, so a
-- result can be discarded or passed on without a type annotation. Commands
-- whose reply is a stored value also have an @…As@ variant, such as 'getAs'
-- or 'hgetallAs', that decodes the reply to any 'FromResp' type instead. A
-- reply that does not match the requested type fails with
-- 'RedisConversionError'.
class (MonadIO m) => RedisCommands m where
  {-# MINIMAL interpretCommandDescriptor #-}
  -- | Send one shared 'CommandDescriptor' and return its raw reply. This is
  -- the only method a backend has to implement: every command below is
  -- derived from it by building its descriptor in the method default.
  interpretCommandDescriptor :: CommandDescriptor -> m RespData

  -- | Authenticate the current standalone physical connection. Cluster
  -- clients reject this operation; use construction-time cluster credentials.
  auth :: ByteString -> ByteString -> m ()
  auth username password =
    interpretCommandDescriptorAs $
      if BS8.null username || username == "default"
        then keylessCommand ["AUTH", password]
        else keylessCommand ["HELLO", "2", "AUTH", username, password]
  ping :: m ByteString
  ping =
    interpretCommandDescriptorAs (keylessCommand ["PING"])
  set :: ByteString -> ByteString -> m ()
  set key value =
    interpretCommandDescriptorAs (keyedCommand key ["SET", key, value])
  get :: ByteString -> m (Maybe ByteString)
  get = getAs
  -- | 'get' with its reply decoded to a 'FromResp' type of the caller's choice.
  getAs :: (FromResp a) => ByteString -> m a
  getAs key =
    interpretCommandDescriptorAs (keyedCommand key ["GET", key])
  mget :: [ByteString] -> m [Maybe ByteString]
  mget = mgetAs
  -- | 'mget' with its reply decoded to a 'FromResp' type of the caller's choice.
  mgetAs :: (FromResp a) => [ByteString] -> m a
  mgetAs keys =
    interpretCommandDescriptorAs (keysCommand keys ("MGET" : keys))
  setnx :: ByteString -> ByteString -> m Bool
  setnx key value =
    interpretCommandDescriptorAs (keyedCommand key ["SETNX", key, value])
  decr :: ByteString -> m Integer
  decr key =
    interpretCommandDescriptorAs (keyedCommand key ["DECR", key])
  psetex :: ByteString -> Int -> ByteString -> m ()
  psetex key milliseconds value =
    interpretCommandDescriptorAs (keyedCommand key ["PSETEX", key, showBS milliseconds, value])
  bulkSet :: [(ByteString, ByteString)] -> m ()
  bulkSet pairs =
    interpretCommandDescriptorAs $
      let frame = ["MSET"] <> concatMap (\(key, value) -> [key, value]) pairs
      in keysCommand (fst <$> pairs) frame
  flushAll :: m ()
  flushAll =
    interpretCommandDescriptorAs (keylessCommand ["FLUSHALL"])
  dbsize :: m Integer
  dbsize =
    interpretCommandDescriptorAs (keylessCommand ["DBSIZE"])
  del :: [ByteString] -> m Integer
  del keys =
    interpretCommandDescriptorAs (keysCommand keys ("DEL" : keys))
  exists :: [ByteString] -> m Integer
  exists keys =
    interpretCommandDescriptorAs (keysCommand keys ("EXISTS" : keys))
  incr :: ByteString -> m Integer
  incr key =
    interpretCommandDescriptorAs (keyedCommand key ["INCR", key])
  append :: ByteString -> ByteString -> m Integer
  append key value =
    interpretCommandDescriptorAs (metadataCommand ["APPEND", key, value])
  strlen :: ByteString -> m Integer
  strlen key =
    interpretCommandDescriptorAs (metadataCommand ["STRLEN", key])
  setex :: ByteString -> Int -> ByteString -> m ()
  setex key seconds value =
    interpretCommandDescriptorAs (metadataCommand ["SETEX", key, showBS seconds, value])
  incrby :: ByteString -> Int -> m Integer
  incrby key amount =
    interpretCommandDescriptorAs (metadataCommand ["INCRBY", key, showBS amount])
  decrby :: ByteString -> Int -> m Integer
  decrby key amount =
    interpretCommandDescriptorAs (metadataCommand ["DECRBY", key, showBS amount])
  incrbyfloat :: ByteString -> Double -> m Double
  incrbyfloat key amount =
    interpretCommandDescriptorAs (metadataCommand ["INCRBYFLOAT", key, showBS amount])
  getdel :: ByteString -> m (Maybe ByteString)
  getdel = getdelAs
  -- | 'getdel' with its reply decoded to a 'FromResp' type of the caller's choice.
  getdelAs :: (FromResp a) => ByteString -> m a
  getdelAs key =
    interpretCommandDescriptorAs (metadataCommand ["GETDEL", key])
  getex :: ByteString -> [ByteString] -> m (Maybe ByteString)
  getex = getexAs
  -- | 'getex' with its reply decoded to a 'FromResp' type of the caller's choice.
  getexAs :: (FromResp a) => ByteString -> [ByteString] -> m a
  getexAs key opts =
    interpretCommandDescriptorAs (metadataCommand (["GETEX", key] ++ opts))
  hset :: ByteString -> ByteString -> ByteString -> m Integer
  hset key field value =
    interpretCommandDescriptorAs (keyedCommand key ["HSET", key, field, value])
  hget :: ByteString -> ByteString -> m (Maybe ByteString)
  hget = hgetAs
  -- | 'hget' with its reply decoded to a 'FromResp' type of the caller's choice.
  hgetAs :: (FromResp a) => ByteString -> ByteString -> m a
  hgetAs key field =
    interpretCommandDescriptorAs (keyedCommand key ["HGET", key, field])
  hmget :: ByteString -> [ByteString] -> m [Maybe ByteString]
  hmget = hmgetAs
  -- | 'hmget' with its reply decoded to a 'FromResp' type of the caller's choice.
  hmgetAs :: (FromResp a) => ByteString -> [ByteString] -> m a
  hmgetAs key fields =
    interpretCommandDescriptorAs (keyedCommand key ("HMGET" : key : fields))
  hexists :: ByteString -> ByteString -> m Bool
  hexists key field =
    interpretCommandDescriptorAs (keyedCommand key ["HEXISTS", key, field])
  lpush :: ByteString -> [ByteString] -> m Integer
  lpush key values =
    interpretCommandDescriptorAs (keyedCommand key ("LPUSH" : key : values))
  lrange :: ByteString -> Int -> Int -> m [ByteString]
  lrange = lrangeAs
  -- | 'lrange' with its reply decoded to a 'FromResp' type of the caller's choice.
  lrangeAs :: (FromResp a) => ByteString -> Int -> Int -> m a
  lrangeAs key start stop =
    interpretCommandDescriptorAs (keyedCommand key ["LRANGE", key, showBS start, showBS stop])
  expire :: ByteString -> Int -> m Bool
  expire key seconds =
    interpretCommandDescriptorAs (keyedCommand key ["EXPIRE", key, showBS seconds])
  ttl :: ByteString -> m Integer
  ttl key =
    interpretCommandDescriptorAs (keyedCommand key ["TTL", key])
  persist :: ByteString -> m Bool
  persist key =
    interpretCommandDescriptorAs (metadataCommand ["PERSIST", key])
  keyType :: ByteString -> m ByteString
  keyType key =
    interpretCommandDescriptorAs (metadataCommand ["TYPE", key])
  rename :: ByteString -> ByteString -> m ()
  rename key newkey =
    interpretCommandDescriptorAs (keysCommand [key, newkey] ["RENAME", key, newkey])
  renamenx :: ByteString -> ByteString -> m Bool
  renamenx key newkey =
    interpretCommandDescriptorAs (keysCommand [key, newkey] ["RENAMENX", key, newkey])
  unlink :: [ByteString] -> m Integer
  unlink keys =
    interpretCommandDescriptorAs (requiredKeysCommand keys ("UNLINK" : keys))
  pfadd :: ByteString -> [ByteString] -> m Bool
  pfadd key elements =
    interpretCommandDescriptorAs (metadataCommand ("PFADD" : key : elements))
  pfcount :: [ByteString] -> m Integer
  pfcount keys =
    interpretCommandDescriptorAs (requiredKeysCommand keys ("PFCOUNT" : keys))
  pfmerge :: ByteString -> [ByteString] -> m ()
  pfmerge destkey sourcekeys =
    interpretCommandDescriptorAs (keysCommand (destkey : sourcekeys) ("PFMERGE" : destkey : sourcekeys))
  rpush :: ByteString -> [ByteString] -> m Integer
  rpush key values =
    interpretCommandDescriptorAs (keyedCommand key ("RPUSH" : key : values))
  lpop :: ByteString -> m (Maybe ByteString)
  lpop = lpopAs
  -- | 'lpop' with its reply decoded to a 'FromResp' type of the caller's choice.
  lpopAs :: (FromResp a) => ByteString -> m a
  lpopAs key =
    interpretCommandDescriptorAs (keyedCommand key ["LPOP", key])
  rpop :: ByteString -> m (Maybe ByteString)
  rpop = rpopAs
  -- | 'rpop' with its reply decoded to a 'FromResp' type of the caller's choice.
  rpopAs :: (FromResp a) => ByteString -> m a
  rpopAs key =
    interpretCommandDescriptorAs (keyedCommand key ["RPOP", key])
  sadd :: ByteString -> [ByteString] -> m Integer
  sadd key members =
    interpretCommandDescriptorAs (keyedCommand key ("SADD" : key : members))
  smembers :: ByteString -> m [ByteString]
  smembers = smembersAs
  -- | 'smembers' with its reply decoded to a 'FromResp' type of the caller's choice.
  smembersAs :: (FromResp a) => ByteString -> m a
  smembersAs key =
    interpretCommandDescriptorAs (keyedCommand key ["SMEMBERS", key])
  scard :: ByteString -> m Integer
  scard key =
    interpretCommandDescriptorAs (keyedCommand key ["SCARD", key])
  sismember :: ByteString -> ByteString -> m Bool
  sismember key member =
    interpretCommandDescriptorAs (keyedCommand key ["SISMEMBER", key, member])
  srem :: ByteString -> [ByteString] -> m Integer
  srem key members =
    interpretCommandDescriptorAs (metadataCommand ("SREM" : key : members))
  sdiff :: [ByteString] -> m [ByteString]
  sdiff = sdiffAs
  -- | 'sdiff' with its reply decoded to a 'FromResp' type of the caller's choice.
  sdiffAs :: (FromResp a) => [ByteString] -> m a
  sdiffAs keys =
    interpretCommandDescriptorAs (requiredKeysCommand keys ("SDIFF" : keys))
  sinter :: [ByteString] -> m [ByteString]
  sinter = sinterAs
  -- | 'sinter' with its reply decoded to a 'FromResp' type of the caller's choice.
  sinterAs :: (FromResp a) => [ByteString] -> m a
  sinterAs keys =
    interpretCommandDescriptorAs (requiredKeysCommand keys ("SINTER" : keys))
  sunion :: [ByteString] -> m [ByteString]
  sunion = sunionAs
  -- | 'sunion' with its reply decoded to a 'FromResp' type of the caller's choice.
  sunionAs :: (FromResp a) => [ByteString] -> m a
  sunionAs keys =
    interpretCommandDescriptorAs (requiredKeysCommand keys ("SUNION" : keys))
  spop :: ByteString -> m (Maybe ByteString)
  spop = spopAs
  -- | 'spop' with its reply decoded to a 'FromResp' type of the caller's choice.
  spopAs :: (FromResp a) => ByteString -> m a
  spopAs key =
    interpretCommandDescriptorAs (metadataCommand ["SPOP", key])
  srandmember :: ByteString -> m (Maybe ByteString)
  srandmember = srandmemberAs
  -- | 'srandmember' with its reply decoded to a 'FromResp' type of the caller's choice.
  srandmemberAs :: (FromResp a) => ByteString -> m a
  srandmemberAs key =
    interpretCommandDescriptorAs (metadataCommand ["SRANDMEMBER", key])
  hdel :: ByteString -> [ByteString] -> m Integer
  hdel key fields =
    interpretCommandDescriptorAs (keyedCommand key ("HDEL" : key : fields))
  hkeys :: ByteString -> m [ByteString]
  hkeys key =
    interpretCommandDescriptorAs (keyedCommand key ["HKEYS", key])
  hvals :: ByteString -> m [ByteString]
  hvals = hvalsAs
  -- | 'hvals' with its reply decoded to a 'FromResp' type of the caller's choice.
  hvalsAs :: (FromResp a) => ByteString -> m a
  hvalsAs key =
    interpretCommandDescriptorAs (keyedCommand key ["HVALS", key])
  hgetall :: ByteString -> m [(ByteString, ByteString)]
  hgetall = hgetallAs
  -- | 'hgetall' with its reply decoded to a 'FromResp' type of the caller's choice.
  hgetallAs :: (FromResp a) => ByteString -> m a
  hgetallAs key =
    interpretCommandDescriptorAs (metadataCommand ["HGETALL", key])
  hlen :: ByteString -> m Integer
  hlen key =
    interpretCommandDescriptorAs (metadataCommand ["HLEN", key])
  hsetnx :: ByteString -> ByteString -> ByteString -> m Bool
  hsetnx key field value =
    interpretCommandDescriptorAs (metadataCommand ["HSETNX", key, field, value])
  hincrby :: ByteString -> ByteString -> Int -> m Integer
  hincrby key field amount =
    interpretCommandDescriptorAs (metadataCommand ["HINCRBY", key, field, showBS amount])
  hincrbyfloat :: ByteString -> ByteString -> Double -> m Double
  hincrbyfloat key field amount =
    interpretCommandDescriptorAs (metadataCommand ["HINCRBYFLOAT", key, field, showBS amount])
  llen :: ByteString -> m Integer
  llen key =
    interpretCommandDescriptorAs (keyedCommand key ["LLEN", key])
  lindex :: ByteString -> Int -> m (Maybe ByteString)
  lindex = lindexAs
  -- | 'lindex' with its reply decoded to a 'FromResp' type of the caller's choice.
  lindexAs :: (FromResp a) => ByteString -> Int -> m a
  lindexAs key index =
    interpretCommandDescriptorAs (keyedCommand key ["LINDEX", key, showBS index])
  linsert :: ByteString -> ByteString -> ByteString -> ByteString -> m Integer
  linsert key pos pivot element =
    interpretCommandDescriptorAs (metadataCommand ["LINSERT", key, pos, pivot, element])
  lset :: ByteString -> Int -> ByteString -> m ()
  lset key index element =
    interpretCommandDescriptorAs (metadataCommand ["LSET", key, showBS index, element])
  ltrim :: ByteString -> Int -> Int -> m ()
  ltrim key start stop =
    interpretCommandDescriptorAs (metadataCommand ["LTRIM", key, showBS start, showBS stop])
  lrem :: ByteString -> Int -> ByteString -> m Integer
  lrem key count element =
    interpretCommandDescriptorAs (metadataCommand ["LREM", key, showBS count, element])
  clientSetInfo :: [ByteString] -> m ()
  clientSetInfo args =
    interpretCommandDescriptorAs (keylessCommand (["CLIENT", "SETINFO"] ++ args))
  -- | Change Redis reply behavior for the current physical connection.
  --
  -- @ON@ returns its server reply. @OFF@ is supported only by a dedicated
  -- sequential 'RedisCommandClient' connection. It sends @CLIENT REPLY OFF@
  -- without reading a reply, so it returns 'Nothing'. While replies are
  -- disabled, every intervening command /must/ use
  -- 'sendCommandWithoutReply' (or an equivalent documented raw no-read
  -- operation); ordinary reply-waiting commands are invalid and may block or
  -- desynchronize the connection. @ON@ uses the normal reply-reading path,
  -- consumes its own @OK@ reply, and restores normal replies for subsequent
  -- commands.
  --
  -- Shared multiplexed and cluster clients synchronously reject @OFF@ and
  -- @SKIP@ with 'ClientReplyModeUnsupported' /before/ connection acquisition,
  -- queueing, bytes sent, slot allocation, or reply-stream/state mutation.
  -- @SKIP@ is not composable through 'clientReply': use
  -- 'sendClientReplySkipAndCommand' on a dedicated sequential connection to
  -- atomically bind it to the command whose reply Redis suppresses.
  clientReply :: ClientReplyValues -> m (Maybe RespData)
  clientReply ON =
    Just <$> interpretCommandDescriptor clientReplyOnCommand
  clientReply mode = liftIO $ throwIO $ ClientReplyModeUnsupported mode
  zadd :: ByteString -> [(Int, ByteString)] -> m Integer
  zadd key members =
    interpretCommandDescriptorAs $
      let payload = concatMap (\(score, member) -> [showBS score, member]) members
      in keyedCommand key ("ZADD" : key : payload)
  zrange :: ByteString -> Int -> Int -> Bool -> m [ByteString]
  zrange = zrangeAs
  -- | 'zrange' with its reply decoded to a 'FromResp' type of the caller's choice.
  zrangeAs :: (FromResp a) => ByteString -> Int -> Int -> Bool -> m a
  zrangeAs key start stop withScores =
    interpretCommandDescriptorAs $
      let base = ["ZRANGE", key, showBS start, showBS stop]
      in keyedCommand key (if withScores then base ++ ["WITHSCORES"] else base)
  zrem :: ByteString -> [ByteString] -> m Integer
  zrem key members =
    interpretCommandDescriptorAs (metadataCommand ("ZREM" : key : members))
  zcard :: ByteString -> m Integer
  zcard key =
    interpretCommandDescriptorAs (metadataCommand ["ZCARD", key])
  zscore :: ByteString -> ByteString -> m (Maybe Double)
  zscore key member =
    interpretCommandDescriptorAs (metadataCommand ["ZSCORE", key, member])
  zrank :: ByteString -> ByteString -> m (Maybe Integer)
  zrank key member =
    interpretCommandDescriptorAs (metadataCommand ["ZRANK", key, member])
  zrevrank :: ByteString -> ByteString -> m (Maybe Integer)
  zrevrank key member =
    interpretCommandDescriptorAs (metadataCommand ["ZREVRANK", key, member])
  zcount :: ByteString -> ByteString -> ByteString -> m Integer
  zcount key minScore maxScore =
    interpretCommandDescriptorAs (metadataCommand ["ZCOUNT", key, minScore, maxScore])
  zincrby :: ByteString -> Double -> ByteString -> m Double
  zincrby key increment member =
    interpretCommandDescriptorAs (metadataCommand ["ZINCRBY", key, showBS increment, member])
  zrangestore :: ByteString -> ByteString -> ByteString -> ByteString -> [ByteString] -> m Integer
  zrangestore dest source minVal maxVal options =
    interpretCommandDescriptorAs (metadataCommand (["ZRANGESTORE", dest, source, minVal, maxVal] ++ options))
  geoadd :: ByteString -> [(Double, Double, ByteString)] -> m Integer
  geoadd key entries =
    interpretCommandDescriptorAs $
      let payload = concatMap (\(lon, lat, member) -> [showBS lon, showBS lat, member]) entries
      in keyedCommand key ("GEOADD" : key : payload)
  geodist :: ByteString -> ByteString -> ByteString -> Maybe GeoUnit -> m (Maybe Double)
  geodist key member1 member2 unit =
    interpretCommandDescriptorAs $
      let unitPart = maybe [] (\u -> [geoUnitKeyword u]) unit
      in keyedCommand key (["GEODIST", key, member1, member2] ++ unitPart)
  geohash :: ByteString -> [ByteString] -> m [Maybe ByteString]
  geohash key members =
    interpretCommandDescriptorAs (keyedCommand key ("GEOHASH" : key : members))
  geopos :: ByteString -> [ByteString] -> m [Maybe (Double, Double)]
  geopos key members =
    interpretCommandDescriptorAs (keyedCommand key ("GEOPOS" : key : members))
  georadius :: ByteString -> Double -> Double -> Double -> GeoUnit -> [GeoRadiusFlag] -> m RespData
  georadius key lon lat radius unit flags =
    interpretCommandDescriptorAs $
      let base = ["GEORADIUS", key, showBS lon, showBS lat, showBS radius, geoUnitKeyword unit]
      in metadataCommand (base ++ concatMap geoRadiusFlagToList flags)
  georadiusRo :: ByteString -> Double -> Double -> Double -> GeoUnit -> [GeoRadiusFlag] -> m RespData
  georadiusRo key lon lat radius unit flags =
    interpretCommandDescriptorAs $
      let base = ["GEORADIUS_RO", key, showBS lon, showBS lat, showBS radius, geoUnitKeyword unit]
      in metadataCommand (base ++ concatMap geoRadiusFlagToList flags)
  georadiusByMember :: ByteString -> ByteString -> Double -> GeoUnit -> [GeoRadiusFlag] -> m RespData
  georadiusByMember key member radius unit flags =
    interpretCommandDescriptorAs $
      let base = ["GEORADIUSBYMEMBER", key, member, showBS radius, geoUnitKeyword unit]
      in metadataCommand (base ++ concatMap geoRadiusFlagToList flags)
  georadiusByMemberRo :: ByteString -> ByteString -> Double -> GeoUnit -> [GeoRadiusFlag] -> m RespData
  georadiusByMemberRo key member radius unit flags =
    interpretCommandDescriptorAs $
      let base = ["GEORADIUSBYMEMBER_RO", key, member, showBS radius, geoUnitKeyword unit]
      in metadataCommand (base ++ concatMap geoRadiusFlagToList flags)
  geosearch :: ByteString -> GeoSearchFrom -> GeoSearchBy -> [GeoSearchOption] -> m RespData
  geosearch key fromSpec bySpec options =
    interpretCommandDescriptorAs $
      metadataCommand
        ( ["GEOSEARCH", key]
          ++ geoSearchFromToList fromSpec
          ++ geoSearchByToList bySpec
          ++ concatMap geoSearchOptionToList options
        )
  geosearchstore :: ByteString -> ByteString -> GeoSearchFrom -> GeoSearchBy -> [GeoSearchOption] -> Bool -> m Integer
  geosearchstore dest source fromSpec bySpec options storeDist =
    interpretCommandDescriptorAs $
      let base = ["GEOSEARCHSTORE", dest, source]
              ++ geoSearchFromToList fromSpec
              ++ geoSearchByToList bySpec
              ++ concatMap geoSearchOptionToList options
      in keysCommand
           [dest, source]
           (if storeDist then base ++ ["STOREDIST"] else base)
  clusterSlots :: m RespData
  clusterSlots =
    interpretCommandDescriptorAs (keylessCommand ["CLUSTER", "SLOTS"])

-- | Run a command descriptor through the backend and convert its reply.
interpretCommandDescriptorAs
  :: (RedisCommands m, FromResp a) => CommandDescriptor -> m a
interpretCommandDescriptorAs descriptor =
  interpretCommandDescriptor descriptor >>= convertResp

-- | Shared command-routing intent for Redis command backends.
data CommandRoute
  = CommandKeyless
  | CommandByKey ByteString
  | CommandByKeys [ByteString]
  | CommandByMetadata
  deriving (Eq, Show)

-- | Shared command description used by sequential, standalone, and cluster
-- backends. The frame is already encoded at the Redis command-argument level;
-- backends only decide how to transport it.
data CommandDescriptor = CommandDescriptor
  { commandDescriptorFrame :: [ByteString]
  , commandDescriptorRoute :: CommandRoute
  }
  deriving (Eq, Show)

keylessCommand :: [ByteString] -> CommandDescriptor
keylessCommand frame =
  CommandDescriptor frame CommandKeyless

keyedCommand :: ByteString -> [ByteString] -> CommandDescriptor
keyedCommand key frame =
  CommandDescriptor frame (CommandByKey key)

keysCommand :: [ByteString] -> [ByteString] -> CommandDescriptor
keysCommand keys frame
  | null keys = keylessCommand frame
  | otherwise = CommandDescriptor frame (CommandByKeys keys)

requiredKeysCommand :: [ByteString] -> [ByteString] -> CommandDescriptor
requiredKeysCommand keys frame
  | null keys = metadataCommand frame
  | otherwise = keysCommand keys frame

metadataCommand :: [ByteString] -> CommandDescriptor
metadataCommand frame =
  CommandDescriptor frame CommandByMetadata

-- | @CLIENT REPLY@ descriptors. They have no command method of their own:
-- 'clientReply' and 'sendClientReplySkipAndCommand' send them.
clientReplyOnCommand, clientReplyOffCommand, clientReplySkipCommand :: CommandDescriptor
clientReplyOnCommand = keylessCommand ["CLIENT", "REPLY", "ON"]
clientReplyOffCommand = keylessCommand ["CLIENT", "REPLY", "OFF"]
clientReplySkipCommand = keylessCommand ["CLIENT", "REPLY", "SKIP"]

-- | Authenticate with the legacy/default Redis user while retaining RESP2.
authenticatePassword
  :: (Client client, FromResp a)
  => ByteString
  -> RedisCommandClient client a
authenticatePassword password = executeCommandAs ["AUTH", password]

-- | Authenticate an ACL user while explicitly retaining RESP2.
authenticateACL
  :: (Client client, FromResp a)
  => ByteString
  -> ByteString
  -> RedisCommandClient client a
authenticateACL username password =
  executeCommandAs ["HELLO", "2", "AUTH", username, password]

-- | Helper to convert a showable value to ByteString for use in commands.
showBS :: (Show a) => a -> ByteString
showBS = BS8.pack . show

-- | Wrap a list of strict ByteStrings into a RESP array of bulk strings.
wrapInRay :: [ByteString] -> RespData
wrapInRay inp =
  let !res = RespArray . map RespBulkString $ inp
   in res

-- | Encode a Redis command (list of arguments) into a Builder for efficient batching.
-- Used by the multiplexer to defer materialization until the writer batches commands.
encodeCommandBuilder :: [ByteString] -> Builder.Builder
encodeCommandBuilder args =
  Builder.char8 '*' <> Builder.intDec (length args) <> Builder.byteString "\r\n" <>
  foldMap encodeBulkArg args

-- | Encode a single bulk string argument: $LEN\r\nDATA\r\n
{-# INLINE encodeBulkArg #-}
encodeBulkArg :: ByteString -> Builder.Builder
encodeBulkArg a = Builder.char8 '$' <> Builder.intDec (BS8.length a) <> Builder.byteString "\r\n"
               <> Builder.byteString a <> Builder.byteString "\r\n"

-- | Pre-computed RESP preamble for SET: *3\r\n$3\r\nSET\r\n
setPreamble :: Builder.Builder
setPreamble = Builder.byteString "*3\r\n$3\r\nSET\r\n"
{-# NOINLINE setPreamble #-}

-- | Pre-computed RESP preamble for GET: *2\r\n$3\r\nGET\r\n
getPreamble :: Builder.Builder
getPreamble = Builder.byteString "*2\r\n$3\r\nGET\r\n"
{-# NOINLINE getPreamble #-}

-- | Specialized SET encoder: avoids list construction, length, and foldMap.
{-# INLINE encodeSetBuilder #-}
encodeSetBuilder :: ByteString -> ByteString -> Builder.Builder
encodeSetBuilder key val = setPreamble <> encodeBulkArg key <> encodeBulkArg val

-- | Specialized GET encoder: avoids list construction, length, and foldMap.
{-# INLINE encodeGetBuilder #-}
encodeGetBuilder :: ByteString -> Builder.Builder
encodeGetBuilder key = getPreamble <> encodeBulkArg key

-- | Encode a Redis command (list of arguments) into its RESP wire format as a strict ByteString.
-- Used by the multiplexer to pre-encode commands before queuing.
encodeCommand :: [ByteString] -> ByteString
encodeCommand args = LBS.toStrict $ Builder.toLazyByteString $ encodeCommandBuilder args

-- | Send a command and parse the response.
executeCommand :: (Client client) => [ByteString] -> RedisCommandClient client RespData
executeCommand args = do
  ClientState !client _ <- State.get
  liftIO $ send client (Builder.toLazyByteString . encode $ wrapInRay args)
  parseWith (receive client)

-- | Execute a shared command descriptor on a dedicated sequential connection.
executeCommandDescriptor
  :: (Client client)
  => CommandDescriptor
  -> RedisCommandClient client RespData
executeCommandDescriptor =
  executeCommand . commandDescriptorFrame

-- | Execute a shared command descriptor and convert the response via 'FromResp'.
executeCommandDescriptorAs
  :: (Client client, FromResp a)
  => CommandDescriptor
  -> RedisCommandClient client a
executeCommandDescriptorAs descriptor =
  executeCommandDescriptor descriptor >>= convertResp

-- | Send a command without reading a response on a dedicated sequential
-- connection whose reply mode is already @OFF@. This is the required
-- fire-and-forget operation while replies are disabled; do not use ordinary
-- reply-waiting command functions until @CLIENT REPLY ON@ has consumed its
-- own @OK@ reply.
sendCommandWithoutReply :: (Client client) => [ByteString] -> RedisCommandClient client ()
sendCommandWithoutReply args = do
  ClientState !client _ <- State.get
  liftIO $ send client (Builder.toLazyByteString . encode $ wrapInRay args)

-- | Atomically transfer @CLIENT REPLY SKIP@ and its target command on a
-- dedicated sequential connection. Redis suppresses the target reply, so no
-- reply is read and the following command remains aligned.
--
-- If the transfer throws or is cancelled, this function closes the physical
-- connection before propagating an error. If close succeeds, the original
-- transfer error is rethrown unchanged. If transfer and close both fail
-- synchronously, 'ClientReplyUncertainWrite' retains both failures. An
-- asynchronous transfer failure takes precedence over any close failure;
-- otherwise an asynchronous close failure takes precedence over the
-- synchronous transfer failure. When exactly one failure is asynchronous, the
-- synchronous counterpart is reported to standard error. If both failures are
-- asynchronous, the transfer failure wins and the close failure is reported.
--
-- The target may have executed, so callers must reconnect and decide whether
-- retrying it is safe; the connection passed to this function must not be reused.
sendClientReplySkipAndCommand
  :: (Client client)
  => [ByteString]
  -> RedisCommandClient client ()
sendClientReplySkipAndCommand args = do
  ClientState !client _ <- State.get
  let builder =
        encode (wrapInRay (commandDescriptorFrame clientReplySkipCommand))
          <> encode (wrapInRay args)
  liftIO $ sendSkipAndCommand client (Builder.toLazyByteString builder)

-- | Transfer a reply-suppression pair while owning the connection on every
-- exceptional path. The write is interruptible; once it has started we cannot
-- distinguish no-byte from partial-byte delivery, so either outcome is
-- terminal for this physical connection. Cleanup is uninterruptible only for
-- the single close operation, preventing a second cancellation from leaving
-- the connection eligible for accidental reuse.
sendSkipAndCommand
  :: (Client client)
  => client 'Connected
  -> LBS.ByteString
  -> IO ()
sendSkipAndCommand client bytes = mask $ \restore -> do
  transfer <- try $ restore $ send client bytes
  case transfer of
    Right () -> return ()
    Left (primary :: SomeException) -> do
      closeResult <- uninterruptibleMask_ $ try $ close client
      case closeResult of
        Right () -> throwIO primary
        Left (closeFailure :: SomeException) ->
          resolveUncertainWrite primary closeFailure

resolveUncertainWrite :: SomeException -> SomeException -> IO a
resolveUncertainWrite primary closeFailure =
  case fromException primary of
    Just (async :: SomeAsyncException) -> do
      reportClientReplyCloseFailure primary closeFailure
      throwIO async
    Nothing ->
      case fromException closeFailure of
        Just (async :: SomeAsyncException) -> do
          reportClientReplyCloseFailure primary closeFailure
          throwIO async
        Nothing ->
          throwIO $ ClientReplyUncertainWrite primary closeFailure

reportClientReplyCloseFailure :: SomeException -> SomeException -> IO ()
reportClientReplyCloseFailure primary closeFailure = do
  _ <- (try (hPutStrLn stderr $
    "CLIENT REPLY SKIP transfer failed before connection close: "
      ++ displayException primary
      ++ "\nConnection close also failed: "
      ++ displayException closeFailure) :: IO (Either SomeException ()))
  return ()

-- | Convert a raw 'RespData' value using 'FromResp', throwing internally so
-- the public runner can return the unified typed error.
convertResp :: (FromResp a, MonadIO m) => RespData -> m a
convertResp rd = case fromResp rd of
  Right a  -> return a
  Left err -> liftIO $ throwIO err

-- | Execute a command and convert the result via 'FromResp'.
executeCommandAs :: (Client client, FromResp a) => [ByteString] -> RedisCommandClient client a
executeCommandAs args = executeCommand args >>= convertResp

-- | Distance unit for Redis GEO commands.
data GeoUnit
  = Meters
  | Kilometers
  | Miles
  | Feet
  deriving (Eq, Show)

-- | Convert a 'GeoUnit' to its Redis protocol keyword.
geoUnitKeyword :: GeoUnit -> ByteString
geoUnitKeyword unit =
  case unit of
    Meters     -> "M"
    Kilometers -> "KM"
    Miles      -> "MI"
    Feet       -> "FT"

-- | Optional flags for GEORADIUS and GEORADIUSBYMEMBER commands.
data GeoRadiusFlag
  = GeoWithCoord
  | GeoWithDist
  | GeoWithHash
  | GeoRadiusCount Int Bool -- Bool indicates whether ANY is appended
  | GeoRadiusAsc
  | GeoRadiusDesc
  | GeoRadiusStore ByteString
  | GeoRadiusStoreDist ByteString
  deriving (Eq, Show)

-- | Convert a 'GeoRadiusFlag' to its Redis protocol argument list.
geoRadiusFlagToList :: GeoRadiusFlag -> [ByteString]
geoRadiusFlagToList flag =
  case flag of
    GeoWithCoord            -> ["WITHCOORD"]
    GeoWithDist             -> ["WITHDIST"]
    GeoWithHash             -> ["WITHHASH"]
    GeoRadiusCount n useAny -> ["COUNT", showBS n] <> ["ANY" | useAny]
    GeoRadiusAsc            -> ["ASC"]
    GeoRadiusDesc           -> ["DESC"]
    GeoRadiusStore key      -> ["STORE", key]
    GeoRadiusStoreDist key  -> ["STOREDIST", key]

-- | Origin for a GEOSEARCH query: either a longitude\/latitude pair or an existing member.
data GeoSearchFrom
  = GeoFromLonLat Double Double
  | GeoFromMember ByteString
  deriving (Eq, Show)

-- | Convert a 'GeoSearchFrom' to its Redis protocol argument list.
geoSearchFromToList :: GeoSearchFrom -> [ByteString]
geoSearchFromToList fromSpec =
  case fromSpec of
    GeoFromLonLat lon lat -> ["FROMLONLAT", showBS lon, showBS lat]
    GeoFromMember member  -> ["FROMMEMBER", member]

-- | Shape for a GEOSEARCH query: circular radius or rectangular box.
data GeoSearchBy
  = GeoByRadius Double GeoUnit
  | GeoByBox Double Double GeoUnit
  deriving (Eq, Show)

-- | Convert a 'GeoSearchBy' to its Redis protocol argument list.
geoSearchByToList :: GeoSearchBy -> [ByteString]
geoSearchByToList bySpec =
  case bySpec of
    GeoByRadius radius unit -> ["BYRADIUS", showBS radius, geoUnitKeyword unit]
    GeoByBox width height unit -> ["BYBOX", showBS width, showBS height, geoUnitKeyword unit]

-- | Optional modifiers for GEOSEARCH: include coordinates, distances, hashes,
-- limit count, or sort order.
data GeoSearchOption
  = GeoSearchWithCoord
  | GeoSearchWithDist
  | GeoSearchWithHash
  | GeoSearchCount Int Bool -- Bool indicates ANY
  | GeoSearchAsc
  | GeoSearchDesc
  deriving (Eq, Show)

-- | Convert a 'GeoSearchOption' to its Redis protocol argument list.
geoSearchOptionToList :: GeoSearchOption -> [ByteString]
geoSearchOptionToList opt =
  case opt of
    GeoSearchWithCoord      -> ["WITHCOORD"]
    GeoSearchWithDist       -> ["WITHDIST"]
    GeoSearchWithHash       -> ["WITHHASH"]
    GeoSearchCount n useAny -> ["COUNT", showBS n] <> ["ANY" | useAny]
    GeoSearchAsc            -> ["ASC"]
    GeoSearchDesc           -> ["DESC"]

-- | Values for the CLIENT REPLY command.
data ClientReplyValues = OFF | ON | SKIP
  deriving (Eq, Show)

-- | A reply mode that cannot be represented safely by the requested API.
--
-- Multiplexed and cluster clients reject @OFF@ and @SKIP@ because both alter
-- the reply stream of a shared connection. Sequential clients reject @SKIP@
-- from 'clientReply'; use 'sendClientReplySkipAndCommand' to bind it to its
-- target command atomically.
data ClientReplyModeUnsupported
  = ClientReplyModeUnsupported ClientReplyValues
  deriving (Eq, Show, Typeable)

instance Exception ClientReplyModeUnsupported where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure ClientReplyModeUnsupported where
  redisFailure unsupported =
    RedisLifecycleError $ RedisUnsupportedOperation $ toException unsupported

-- | Both an atomic @CLIENT REPLY SKIP@ transfer and its required connection
-- close failed synchronously. The primary transfer error and cleanup error are
-- retained so callers can diagnose the uncertain command outcome without
-- losing either.
--
-- This exception never wraps an asynchronous exception. An asynchronous
-- transfer failure wins over the close failure; otherwise an asynchronous
-- close failure wins over the synchronous transfer failure. When exactly one
-- failure is asynchronous, the synchronous counterpart is reported to
-- standard error. If both failures are asynchronous, the transfer failure wins
-- and the close failure is reported.
data ClientReplyUncertainWrite = ClientReplyUncertainWrite
  { clientReplyPrimaryError :: SomeException
  , clientReplyCloseError   :: SomeException
  }
  deriving Typeable

instance Show ClientReplyUncertainWrite where
  show failure =
    "CLIENT REPLY SKIP transfer failed: "
      ++ displayException (clientReplyPrimaryError failure)
      ++ "\nConnection close also failed: "
      ++ displayException (clientReplyCloseError failure)

instance Exception ClientReplyUncertainWrite where
  toException = redisFailureToException
  fromException = redisFailureFromException

instance RedisFailure ClientReplyUncertainWrite where
  redisFailure uncertain =
    RedisLifecycleError $
      RedisUncertainWrite
        (clientReplyPrimaryError uncertain)
        (clientReplyCloseError uncertain)

instance (Client client) => RedisCommands (RedisCommandClient client) where
  interpretCommandDescriptor = executeCommandDescriptor
  clientReply val = do
    case val of
      ON ->
        Just <$> executeCommandDescriptor clientReplyOnCommand
      OFF -> do
        sendCommandWithoutReply
          (commandDescriptorFrame clientReplyOffCommand)
        return Nothing
      SKIP -> liftIO $ throwIO (ClientReplyModeUnsupported SKIP)

-- | Receive exactly one RESP value, fetching more bytes from the connection as needed.
-- Throws 'ParseError' on malformed data and 'ConnectionClosed' if the remote end hangs up.
parseWith :: (Client client, MonadIO m, MonadState (ClientState client) m) => m BS8.ByteString -> m RespData
parseWith recv = do
  result <- parseManyWith 1 recv
  case result of
    [x] -> return x
    _ -> liftIO $ throwIO $ RedisProtocolError $
      RedisParseFailure "parseWith: expected exactly one result"

-- | Receive exactly @cnt@ RESP values from the connection, performing incremental
-- parsing against the internal buffer and fetching more bytes as needed.
parseManyWith :: (Client client, MonadIO m, MonadState (ClientState client) m) => Int -> m BS8.ByteString -> m [RespData]
parseManyWith cnt recv = do
  (ClientState !client !input) <- State.get
  (values, remainder) <- decodeMany cnt [] input
  State.put (ClientState client remainder)
  return values
  where
    decodeMany n acc input
      | n <= 0 = return (reverse acc, input)
      | otherwise = drive (decodeStep respValueGrammar NoDecodeLimit input)
      where
        drive (DecodeDone !value remainder) = decodeMany (n - 1) (value : acc) remainder
        drive (DecodeMore continue) = recv >>= drive . continue
        drive (DecodeFailed DecodeEndOfInput) =
          liftIO $ throwIO $ RedisProtocolError RedisConnectionClosed
        drive (DecodeFailed err) =
          liftIO $ throwIO $ RedisProtocolError $ RedisParseFailure (renderDecodeError err)
