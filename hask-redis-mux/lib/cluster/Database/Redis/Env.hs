{-# LANGUAGE TypeFamilies #-}

-- | Redis commands for an application's own monad stack.
--
-- The commands here run in any monad that can read an environment holding a
-- client: @ReaderT Env IO@, @ReaderT Env (StateT AppState IO)@, @RIO Env@ and
-- so on. Give your environment a 'HasRedis' instance that says where its
-- client lives. Whether that client is a 'Database.Redis.Standalone.StandaloneClient'
-- or a 'Database.Redis.Cluster.Client.ClusterClient' is decided by that one
-- instance; the code that calls the commands is the same for both.
--
-- Each client is also its own environment, so these commands work inside
-- 'Database.Redis.Standalone.runStandaloneClient' and
-- 'Database.Redis.Cluster.Client.runClusterCommandClient' blocks too.
--
-- __Errors.__ A failed command throws 'RedisClientError' in the caller's
-- monad. 'tryRedis' is the typed boundary: it returns the failure as a
-- 'Left' and catches nothing else. Asynchronous exceptions, such as
-- cancellation, are never turned into a 'Left'. The runners
-- ('Database.Redis.Standalone.runStandaloneClient',
-- 'Database.Redis.Cluster.Client.runClusterCommandClient',
-- 'Database.Redis.Standalone.runRedis') still return
-- @Either RedisClientError a@ (ADR-0002, ADR-0008).
--
-- Import this module qualified: its command names match Redis commands and
-- the methods of 'Database.Redis.Command.RedisCommands'. There is no @auth@:
-- clients authenticate when they are created.
--
-- @
-- {-# LANGUAGE OverloadedStrings #-}
-- {-# LANGUAGE TypeFamilies #-}
--
-- import Control.Monad.Reader (ReaderT, runReaderT)
-- import Control.Monad.State (StateT, evalStateT, modify)
-- import Database.Redis (StandaloneClient, defaultStandaloneConfig,
--                        withStandaloneClient)
-- import Database.Redis.Env (HasRedis (..), tryRedis)
-- import qualified Database.Redis.Env as Redis
--
-- data Env = Env { envRedis :: StandaloneClient }
--
-- instance HasRedis Env where
--   type RedisClientOf Env = StandaloneClient
--   redisClient = envRedis
--
-- type App = ReaderT Env (StateT [String] IO)
--
-- countVisit :: App ()
-- countVisit = do
--   visits <- tryRedis (Redis.incr \"visits\")
--   case visits of
--     Left err -> modify (show err :)
--     Right n -> modify (show n :)
--
-- main :: IO ()
-- main = withStandaloneClient defaultStandaloneConfig $ \\client ->
--   evalStateT (runReaderT countVisit (Env client)) []
-- @
--
-- @since 0.3.0.0
module Database.Redis.Env
  ( -- * Environment
    RedisBackend (..)
  , HasRedis (..)
    -- * Typed errors
  , tryRedis
    -- * Commands
  , runCommandDescriptor
  , ping
  , set
  , get
  , getAs
  , mget
  , mgetAs
  , setnx
  , decr
  , psetex
  , bulkSet
  , flushAll
  , dbsize
  , del
  , exists
  , incr
  , append
  , strlen
  , setex
  , incrby
  , decrby
  , incrbyfloat
  , getdel
  , getdelAs
  , getex
  , getexAs
  , hset
  , hget
  , hgetAs
  , hmget
  , hmgetAs
  , hexists
  , lpush
  , lrange
  , lrangeAs
  , expire
  , ttl
  , persist
  , keyType
  , rename
  , renamenx
  , unlink
  , pfadd
  , pfcount
  , pfmerge
  , rpush
  , lpop
  , lpopAs
  , rpop
  , rpopAs
  , sadd
  , smembers
  , smembersAs
  , scard
  , sismember
  , srem
  , sdiff
  , sdiffAs
  , sinter
  , sinterAs
  , sunion
  , sunionAs
  , spop
  , spopAs
  , srandmember
  , srandmemberAs
  , hdel
  , hkeys
  , hvals
  , hvalsAs
  , hgetall
  , hgetallAs
  , hlen
  , hsetnx
  , hincrby
  , hincrbyfloat
  , llen
  , lindex
  , lindexAs
  , linsert
  , lset
  , ltrim
  , lrem
  , clientSetInfo
  , clientReply
  , zadd
  , zrange
  , zrangeAs
  , zrem
  , zcard
  , zscore
  , zrank
  , zrevrank
  , zcount
  , zincrby
  , zrangestore
  , geoadd
  , geodist
  , geohash
  , geopos
  , georadius
  , georadiusRo
  , georadiusByMember
  , georadiusByMemberRo
  , geosearch
  , geosearchstore
  , clusterSlots
  ) where

import           Control.Exception         (throwIO)
import           Control.Monad.Catch       (MonadCatch, try)
import           Control.Monad.IO.Class    (MonadIO (..))
import           Control.Monad.Reader      (MonadReader, ReaderT (..), asks)
import           Data.ByteString           (ByteString)
import           Database.Redis.Command    (ClientReplyValues,
                                            CommandDescriptor, GeoRadiusFlag,
                                            GeoSearchBy, GeoSearchFrom,
                                            GeoSearchOption, GeoUnit,
                                            RedisCommands)
import qualified Database.Redis.Command    as Command
import           Database.Redis.FromResp   (FromResp)
import           Database.Redis.RedisError (RedisClientError, tryRedisClient)
import           Database.Redis.Resp       (RespData)

-- | A client that commands can reach. This is the single way the commands in
-- this module, and the 'RedisCommands' instances of
-- 'Database.Redis.Standalone.StandaloneCommandClient' and
-- 'Database.Redis.Cluster.Client.ClusterCommandClient', send a command.
class RedisBackend c where
  -- | Send one command and return its raw reply. A failure is thrown as
  -- 'RedisClientError'; asynchronous exceptions propagate unchanged.
  runDescriptor :: c -> CommandDescriptor -> IO RespData

-- | Where the client lives in an application environment.
--
-- Switching an application between standalone and cluster changes only the
-- 'RedisClientOf' line of this instance.
class (RedisBackend (RedisClientOf env)) => HasRedis env where
  -- | The client type the environment holds.
  type RedisClientOf env
  -- | Read the client from the environment.
  redisClient :: env -> RedisClientOf env

-- | Run an action and return a failed Redis command as 'Left'.
--
-- Only 'RedisClientError' is caught. Other exceptions propagate, and
-- asynchronous exceptions, such as cancellation, are always rethrown: they
-- are never a 'RedisClientError'. In a @StateT@ stack, state changes made
-- inside the failed action are discarded, as with any exception.
tryRedis :: (MonadCatch m) => m a -> m (Either RedisClientError a)
tryRedis = try

-- | Commands against one backend, as a 'RedisCommands' instance so every
-- command keeps its single definition in "Database.Redis.Command".
newtype Backend c a = Backend (ReaderT c IO a)

instance Functor (Backend c) where
  fmap f (Backend action) = Backend (fmap f action)

instance Applicative (Backend c) where
  pure = Backend . pure
  Backend f <*> Backend action = Backend (f <*> action)

instance Monad (Backend c) where
  Backend action >>= f = Backend $ action >>= \a -> let Backend next = f a in next

instance MonadIO (Backend c) where
  liftIO = Backend . liftIO

instance (RedisBackend c) => RedisCommands (Backend c) where
  interpretCommandDescriptor descriptor =
    Backend $ ReaderT $ \client -> runDescriptor client descriptor

-- | Run a command against the environment's client. Any synchronous failure,
-- including a reply that does not convert to the requested type, is thrown
-- as the 'RedisClientError' the runners would return.
liftRedis
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => Backend (RedisClientOf env) a
  -> m a
liftRedis (Backend action) = do
  client <- asks redisClient
  liftIO $ tryRedisClient (runReaderT action client) >>= either throwIO pure
{-# INLINE liftRedis #-}

-- | Send a 'CommandDescriptor' to the environment's client and return its
-- raw reply.
runCommandDescriptor
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => CommandDescriptor
  -> m RespData
runCommandDescriptor descriptor =
  liftRedis (Command.interpretCommandDescriptor descriptor)

-- | 'Command.ping' on the environment's client.
ping
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => m ByteString
ping = liftRedis (Command.ping)

-- | 'Command.set' on the environment's client.
set
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m ()
set a1 a2 = liftRedis (Command.set a1 a2)

-- | 'Command.get' on the environment's client.
get
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
get a1 = liftRedis (Command.get a1)

-- | 'Command.getAs' on the environment's client: 'get' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
getAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
getAs a1 = liftRedis (Command.getAs a1)

-- | 'Command.mget' on the environment's client.
mget
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m [Maybe ByteString]
mget a1 = liftRedis (Command.mget a1)

-- | 'Command.mgetAs' on the environment's client: 'mget' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
mgetAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
mgetAs a1 = liftRedis (Command.mgetAs a1)

-- | 'Command.setnx' on the environment's client.
setnx
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m Bool
setnx a1 a2 = liftRedis (Command.setnx a1 a2)

-- | 'Command.decr' on the environment's client.
decr
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
decr a1 = liftRedis (Command.decr a1)

-- | 'Command.psetex' on the environment's client.
psetex
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> ByteString
  -> m ()
psetex a1 a2 a3 = liftRedis (Command.psetex a1 a2 a3)

-- | 'Command.bulkSet' on the environment's client.
bulkSet
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [(ByteString, ByteString)]
  -> m ()
bulkSet a1 = liftRedis (Command.bulkSet a1)

-- | 'Command.flushAll' on the environment's client.
flushAll
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => m ()
flushAll = liftRedis (Command.flushAll)

-- | 'Command.dbsize' on the environment's client.
dbsize
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => m Integer
dbsize = liftRedis (Command.dbsize)

-- | 'Command.del' on the environment's client.
del
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m Integer
del a1 = liftRedis (Command.del a1)

-- | 'Command.exists' on the environment's client.
exists
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m Integer
exists a1 = liftRedis (Command.exists a1)

-- | 'Command.incr' on the environment's client.
incr
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
incr a1 = liftRedis (Command.incr a1)

-- | 'Command.append' on the environment's client.
append
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m Integer
append a1 a2 = liftRedis (Command.append a1 a2)

-- | 'Command.strlen' on the environment's client.
strlen
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
strlen a1 = liftRedis (Command.strlen a1)

-- | 'Command.setex' on the environment's client.
setex
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> ByteString
  -> m ()
setex a1 a2 a3 = liftRedis (Command.setex a1 a2 a3)

-- | 'Command.incrby' on the environment's client.
incrby
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> m Integer
incrby a1 a2 = liftRedis (Command.incrby a1 a2)

-- | 'Command.decrby' on the environment's client.
decrby
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> m Integer
decrby a1 a2 = liftRedis (Command.decrby a1 a2)

-- | 'Command.incrbyfloat' on the environment's client.
incrbyfloat
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Double
  -> m Double
incrbyfloat a1 a2 = liftRedis (Command.incrbyfloat a1 a2)

-- | 'Command.getdel' on the environment's client.
getdel
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
getdel a1 = liftRedis (Command.getdel a1)

-- | 'Command.getdelAs' on the environment's client: 'getdel' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
getdelAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
getdelAs a1 = liftRedis (Command.getdelAs a1)

-- | 'Command.getex' on the environment's client.
getex
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m (Maybe ByteString)
getex a1 a2 = liftRedis (Command.getex a1 a2)

-- | 'Command.getexAs' on the environment's client: 'getex' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
getexAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
getexAs a1 a2 = liftRedis (Command.getexAs a1 a2)

-- | 'Command.hset' on the environment's client.
hset
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> m Integer
hset a1 a2 a3 = liftRedis (Command.hset a1 a2 a3)

-- | 'Command.hget' on the environment's client.
hget
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m (Maybe ByteString)
hget a1 a2 = liftRedis (Command.hget a1 a2)

-- | 'Command.hgetAs' on the environment's client: 'hget' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
hgetAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
hgetAs a1 a2 = liftRedis (Command.hgetAs a1 a2)

-- | 'Command.hmget' on the environment's client.
hmget
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m [Maybe ByteString]
hmget a1 a2 = liftRedis (Command.hmget a1 a2)

-- | 'Command.hmgetAs' on the environment's client: 'hmget' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
hmgetAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
hmgetAs a1 a2 = liftRedis (Command.hmgetAs a1 a2)

-- | 'Command.hexists' on the environment's client.
hexists
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m Bool
hexists a1 a2 = liftRedis (Command.hexists a1 a2)

-- | 'Command.lpush' on the environment's client.
lpush
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
lpush a1 a2 = liftRedis (Command.lpush a1 a2)

-- | 'Command.lrange' on the environment's client.
lrange
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> Int
  -> m [ByteString]
lrange a1 a2 a3 = liftRedis (Command.lrange a1 a2 a3)

-- | 'Command.lrangeAs' on the environment's client: 'lrange' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
lrangeAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> Int
  -> m a
lrangeAs a1 a2 a3 = liftRedis (Command.lrangeAs a1 a2 a3)

-- | 'Command.expire' on the environment's client.
expire
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> m Bool
expire a1 a2 = liftRedis (Command.expire a1 a2)

-- | 'Command.ttl' on the environment's client.
ttl
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
ttl a1 = liftRedis (Command.ttl a1)

-- | 'Command.persist' on the environment's client.
persist
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Bool
persist a1 = liftRedis (Command.persist a1)

-- | 'Command.keyType' on the environment's client.
keyType
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m ByteString
keyType a1 = liftRedis (Command.keyType a1)

-- | 'Command.rename' on the environment's client.
rename
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m ()
rename a1 a2 = liftRedis (Command.rename a1 a2)

-- | 'Command.renamenx' on the environment's client.
renamenx
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m Bool
renamenx a1 a2 = liftRedis (Command.renamenx a1 a2)

-- | 'Command.unlink' on the environment's client.
unlink
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m Integer
unlink a1 = liftRedis (Command.unlink a1)

-- | 'Command.pfadd' on the environment's client.
pfadd
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Bool
pfadd a1 a2 = liftRedis (Command.pfadd a1 a2)

-- | 'Command.pfcount' on the environment's client.
pfcount
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m Integer
pfcount a1 = liftRedis (Command.pfcount a1)

-- | 'Command.pfmerge' on the environment's client.
pfmerge
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m ()
pfmerge a1 a2 = liftRedis (Command.pfmerge a1 a2)

-- | 'Command.rpush' on the environment's client.
rpush
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
rpush a1 a2 = liftRedis (Command.rpush a1 a2)

-- | 'Command.lpop' on the environment's client.
lpop
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
lpop a1 = liftRedis (Command.lpop a1)

-- | 'Command.lpopAs' on the environment's client: 'lpop' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
lpopAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
lpopAs a1 = liftRedis (Command.lpopAs a1)

-- | 'Command.rpop' on the environment's client.
rpop
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
rpop a1 = liftRedis (Command.rpop a1)

-- | 'Command.rpopAs' on the environment's client: 'rpop' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
rpopAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
rpopAs a1 = liftRedis (Command.rpopAs a1)

-- | 'Command.sadd' on the environment's client.
sadd
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
sadd a1 a2 = liftRedis (Command.sadd a1 a2)

-- | 'Command.smembers' on the environment's client.
smembers
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m [ByteString]
smembers a1 = liftRedis (Command.smembers a1)

-- | 'Command.smembersAs' on the environment's client: 'smembers' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
smembersAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
smembersAs a1 = liftRedis (Command.smembersAs a1)

-- | 'Command.scard' on the environment's client.
scard
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
scard a1 = liftRedis (Command.scard a1)

-- | 'Command.sismember' on the environment's client.
sismember
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m Bool
sismember a1 a2 = liftRedis (Command.sismember a1 a2)

-- | 'Command.srem' on the environment's client.
srem
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
srem a1 a2 = liftRedis (Command.srem a1 a2)

-- | 'Command.sdiff' on the environment's client.
sdiff
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m [ByteString]
sdiff a1 = liftRedis (Command.sdiff a1)

-- | 'Command.sdiffAs' on the environment's client: 'sdiff' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
sdiffAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sdiffAs a1 = liftRedis (Command.sdiffAs a1)

-- | 'Command.sinter' on the environment's client.
sinter
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m [ByteString]
sinter a1 = liftRedis (Command.sinter a1)

-- | 'Command.sinterAs' on the environment's client: 'sinter' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
sinterAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sinterAs a1 = liftRedis (Command.sinterAs a1)

-- | 'Command.sunion' on the environment's client.
sunion
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m [ByteString]
sunion a1 = liftRedis (Command.sunion a1)

-- | 'Command.sunionAs' on the environment's client: 'sunion' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
sunionAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sunionAs a1 = liftRedis (Command.sunionAs a1)

-- | 'Command.spop' on the environment's client.
spop
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
spop a1 = liftRedis (Command.spop a1)

-- | 'Command.spopAs' on the environment's client: 'spop' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
spopAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
spopAs a1 = liftRedis (Command.spopAs a1)

-- | 'Command.srandmember' on the environment's client.
srandmember
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m (Maybe ByteString)
srandmember a1 = liftRedis (Command.srandmember a1)

-- | 'Command.srandmemberAs' on the environment's client: 'srandmember' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
srandmemberAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
srandmemberAs a1 = liftRedis (Command.srandmemberAs a1)

-- | 'Command.hdel' on the environment's client.
hdel
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
hdel a1 a2 = liftRedis (Command.hdel a1 a2)

-- | 'Command.hkeys' on the environment's client.
hkeys
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m [ByteString]
hkeys a1 = liftRedis (Command.hkeys a1)

-- | 'Command.hvals' on the environment's client.
hvals
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m [ByteString]
hvals a1 = liftRedis (Command.hvals a1)

-- | 'Command.hvalsAs' on the environment's client: 'hvals' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
hvalsAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hvalsAs a1 = liftRedis (Command.hvalsAs a1)

-- | 'Command.hgetall' on the environment's client.
hgetall
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m [(ByteString, ByteString)]
hgetall a1 = liftRedis (Command.hgetall a1)

-- | 'Command.hgetallAs' on the environment's client: 'hgetall' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
hgetallAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hgetallAs a1 = liftRedis (Command.hgetallAs a1)

-- | 'Command.hlen' on the environment's client.
hlen
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
hlen a1 = liftRedis (Command.hlen a1)

-- | 'Command.hsetnx' on the environment's client.
hsetnx
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> m Bool
hsetnx a1 a2 a3 = liftRedis (Command.hsetnx a1 a2 a3)

-- | 'Command.hincrby' on the environment's client.
hincrby
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> Int
  -> m Integer
hincrby a1 a2 a3 = liftRedis (Command.hincrby a1 a2 a3)

-- | 'Command.hincrbyfloat' on the environment's client.
hincrbyfloat
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> Double
  -> m Double
hincrbyfloat a1 a2 a3 = liftRedis (Command.hincrbyfloat a1 a2 a3)

-- | 'Command.llen' on the environment's client.
llen
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
llen a1 = liftRedis (Command.llen a1)

-- | 'Command.lindex' on the environment's client.
lindex
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> m (Maybe ByteString)
lindex a1 a2 = liftRedis (Command.lindex a1 a2)

-- | 'Command.lindexAs' on the environment's client: 'lindex' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
lindexAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> m a
lindexAs a1 a2 = liftRedis (Command.lindexAs a1 a2)

-- | 'Command.linsert' on the environment's client.
linsert
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> ByteString
  -> m Integer
linsert a1 a2 a3 a4 = liftRedis (Command.linsert a1 a2 a3 a4)

-- | 'Command.lset' on the environment's client.
lset
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> ByteString
  -> m ()
lset a1 a2 a3 = liftRedis (Command.lset a1 a2 a3)

-- | 'Command.ltrim' on the environment's client.
ltrim
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> Int
  -> m ()
ltrim a1 a2 a3 = liftRedis (Command.ltrim a1 a2 a3)

-- | 'Command.lrem' on the environment's client.
lrem
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> ByteString
  -> m Integer
lrem a1 a2 a3 = liftRedis (Command.lrem a1 a2 a3)

-- | 'Command.clientSetInfo' on the environment's client.
clientSetInfo
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => [ByteString]
  -> m ()
clientSetInfo a1 = liftRedis (Command.clientSetInfo a1)

-- | 'Command.clientReply' on the environment's client.
clientReply
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ClientReplyValues
  -> m (Maybe RespData)
clientReply a1 = liftRedis (Command.clientReply a1)

-- | 'Command.zadd' on the environment's client.
zadd
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [(Int, ByteString)]
  -> m Integer
zadd a1 a2 = liftRedis (Command.zadd a1 a2)

-- | 'Command.zrange' on the environment's client.
zrange
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Int
  -> Int
  -> Bool
  -> m [ByteString]
zrange a1 a2 a3 a4 = liftRedis (Command.zrange a1 a2 a3 a4)

-- | 'Command.zrangeAs' on the environment's client: 'zrange' with its
-- reply decoded to a 'FromResp' type of the caller's choice.
zrangeAs
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> Int
  -> Bool
  -> m a
zrangeAs a1 a2 a3 a4 = liftRedis (Command.zrangeAs a1 a2 a3 a4)

-- | 'Command.zrem' on the environment's client.
zrem
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m Integer
zrem a1 a2 = liftRedis (Command.zrem a1 a2)

-- | 'Command.zcard' on the environment's client.
zcard
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
zcard a1 = liftRedis (Command.zcard a1)

-- | 'Command.zscore' on the environment's client.
zscore
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m (Maybe Double)
zscore a1 a2 = liftRedis (Command.zscore a1 a2)

-- | 'Command.zrank' on the environment's client.
zrank
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m (Maybe Integer)
zrank a1 a2 = liftRedis (Command.zrank a1 a2)

-- | 'Command.zrevrank' on the environment's client.
zrevrank
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> m (Maybe Integer)
zrevrank a1 a2 = liftRedis (Command.zrevrank a1 a2)

-- | 'Command.zcount' on the environment's client.
zcount
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> m Integer
zcount a1 a2 a3 = liftRedis (Command.zcount a1 a2 a3)

-- | 'Command.zincrby' on the environment's client.
zincrby
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Double
  -> ByteString
  -> m Double
zincrby a1 a2 a3 = liftRedis (Command.zincrby a1 a2 a3)

-- | 'Command.zrangestore' on the environment's client.
zrangestore
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> ByteString
  -> [ByteString]
  -> m Integer
zrangestore a1 a2 a3 a4 a5 = liftRedis (Command.zrangestore a1 a2 a3 a4 a5)

-- | 'Command.geoadd' on the environment's client.
geoadd
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [(Double, Double, ByteString)]
  -> m Integer
geoadd a1 a2 = liftRedis (Command.geoadd a1 a2)

-- | 'Command.geodist' on the environment's client.
geodist
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> ByteString
  -> Maybe GeoUnit
  -> m (Maybe Double)
geodist a1 a2 a3 a4 = liftRedis (Command.geodist a1 a2 a3 a4)

-- | 'Command.geohash' on the environment's client.
geohash
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m [Maybe ByteString]
geohash a1 a2 = liftRedis (Command.geohash a1 a2)

-- | 'Command.geopos' on the environment's client.
geopos
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> [ByteString]
  -> m [Maybe (Double, Double)]
geopos a1 a2 = liftRedis (Command.geopos a1 a2)

-- | 'Command.georadius' on the environment's client.
georadius
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Double
  -> Double
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m RespData
georadius a1 a2 a3 a4 a5 a6 = liftRedis (Command.georadius a1 a2 a3 a4 a5 a6)

-- | 'Command.georadiusRo' on the environment's client.
georadiusRo
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> Double
  -> Double
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m RespData
georadiusRo a1 a2 a3 a4 a5 a6 = liftRedis (Command.georadiusRo a1 a2 a3 a4 a5 a6)

-- | 'Command.georadiusByMember' on the environment's client.
georadiusByMember
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m RespData
georadiusByMember a1 a2 a3 a4 a5 = liftRedis (Command.georadiusByMember a1 a2 a3 a4 a5)

-- | 'Command.georadiusByMemberRo' on the environment's client.
georadiusByMemberRo
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m RespData
georadiusByMemberRo a1 a2 a3 a4 a5 = liftRedis (Command.georadiusByMemberRo a1 a2 a3 a4 a5)

-- | 'Command.geosearch' on the environment's client.
geosearch
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> GeoSearchFrom
  -> GeoSearchBy
  -> [GeoSearchOption]
  -> m RespData
geosearch a1 a2 a3 a4 = liftRedis (Command.geosearch a1 a2 a3 a4)

-- | 'Command.geosearchstore' on the environment's client.
geosearchstore
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> ByteString
  -> GeoSearchFrom
  -> GeoSearchBy
  -> [GeoSearchOption]
  -> Bool
  -> m Integer
geosearchstore a1 a2 a3 a4 a5 a6 = liftRedis (Command.geosearchstore a1 a2 a3 a4 a5 a6)

-- | 'Command.clusterSlots' on the environment's client.
clusterSlots
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => m RespData
clusterSlots = liftRedis (Command.clusterSlots)

