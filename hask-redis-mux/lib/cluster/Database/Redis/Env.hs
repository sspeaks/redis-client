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
--     Right (n :: Integer) -> modify (show n :)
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
  , mget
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
  , getex
  , hset
  , hget
  , hmget
  , hexists
  , lpush
  , lrange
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
  , rpop
  , sadd
  , smembers
  , scard
  , sismember
  , srem
  , sdiff
  , sinter
  , sunion
  , spop
  , srandmember
  , hdel
  , hkeys
  , hvals
  , hgetall
  , hlen
  , hsetnx
  , hincrby
  , hincrbyfloat
  , llen
  , lindex
  , linsert
  , lset
  , ltrim
  , lrem
  , clientSetInfo
  , clientReply
  , zadd
  , zrange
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
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => m a
ping = liftRedis (Command.ping)

-- | 'Command.set' on the environment's client.
set
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
set a1 a2 = liftRedis (Command.set a1 a2)

-- | 'Command.get' on the environment's client.
get
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
get a1 = liftRedis (Command.get a1)

-- | 'Command.mget' on the environment's client.
mget
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
mget a1 = liftRedis (Command.mget a1)

-- | 'Command.setnx' on the environment's client.
setnx
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
setnx a1 a2 = liftRedis (Command.setnx a1 a2)

-- | 'Command.decr' on the environment's client.
decr
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
decr a1 = liftRedis (Command.decr a1)

-- | 'Command.psetex' on the environment's client.
psetex
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> ByteString
  -> m a
psetex a1 a2 a3 = liftRedis (Command.psetex a1 a2 a3)

-- | 'Command.bulkSet' on the environment's client.
bulkSet
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [(ByteString, ByteString)]
  -> m a
bulkSet a1 = liftRedis (Command.bulkSet a1)

-- | 'Command.flushAll' on the environment's client.
flushAll
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => m a
flushAll = liftRedis (Command.flushAll)

-- | 'Command.dbsize' on the environment's client.
dbsize
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => m a
dbsize = liftRedis (Command.dbsize)

-- | 'Command.del' on the environment's client.
del
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
del a1 = liftRedis (Command.del a1)

-- | 'Command.exists' on the environment's client.
exists
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
exists a1 = liftRedis (Command.exists a1)

-- | 'Command.incr' on the environment's client.
incr
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
incr a1 = liftRedis (Command.incr a1)

-- | 'Command.append' on the environment's client.
append
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
append a1 a2 = liftRedis (Command.append a1 a2)

-- | 'Command.strlen' on the environment's client.
strlen
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
strlen a1 = liftRedis (Command.strlen a1)

-- | 'Command.setex' on the environment's client.
setex
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> ByteString
  -> m a
setex a1 a2 a3 = liftRedis (Command.setex a1 a2 a3)

-- | 'Command.incrby' on the environment's client.
incrby
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> m a
incrby a1 a2 = liftRedis (Command.incrby a1 a2)

-- | 'Command.decrby' on the environment's client.
decrby
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> m a
decrby a1 a2 = liftRedis (Command.decrby a1 a2)

-- | 'Command.incrbyfloat' on the environment's client.
incrbyfloat
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Double
  -> m a
incrbyfloat a1 a2 = liftRedis (Command.incrbyfloat a1 a2)

-- | 'Command.getdel' on the environment's client.
getdel
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
getdel a1 = liftRedis (Command.getdel a1)

-- | 'Command.getex' on the environment's client.
getex
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
getex a1 a2 = liftRedis (Command.getex a1 a2)

-- | 'Command.hset' on the environment's client.
hset
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> m a
hset a1 a2 a3 = liftRedis (Command.hset a1 a2 a3)

-- | 'Command.hget' on the environment's client.
hget
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
hget a1 a2 = liftRedis (Command.hget a1 a2)

-- | 'Command.hmget' on the environment's client.
hmget
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
hmget a1 a2 = liftRedis (Command.hmget a1 a2)

-- | 'Command.hexists' on the environment's client.
hexists
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
hexists a1 a2 = liftRedis (Command.hexists a1 a2)

-- | 'Command.lpush' on the environment's client.
lpush
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
lpush a1 a2 = liftRedis (Command.lpush a1 a2)

-- | 'Command.lrange' on the environment's client.
lrange
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> Int
  -> m a
lrange a1 a2 a3 = liftRedis (Command.lrange a1 a2 a3)

-- | 'Command.expire' on the environment's client.
expire
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> m a
expire a1 a2 = liftRedis (Command.expire a1 a2)

-- | 'Command.ttl' on the environment's client.
ttl
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
ttl a1 = liftRedis (Command.ttl a1)

-- | 'Command.persist' on the environment's client.
persist
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
persist a1 = liftRedis (Command.persist a1)

-- | 'Command.keyType' on the environment's client.
keyType
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
keyType a1 = liftRedis (Command.keyType a1)

-- | 'Command.rename' on the environment's client.
rename
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
rename a1 a2 = liftRedis (Command.rename a1 a2)

-- | 'Command.renamenx' on the environment's client.
renamenx
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
renamenx a1 a2 = liftRedis (Command.renamenx a1 a2)

-- | 'Command.unlink' on the environment's client.
unlink
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
unlink a1 = liftRedis (Command.unlink a1)

-- | 'Command.pfadd' on the environment's client.
pfadd
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
pfadd a1 a2 = liftRedis (Command.pfadd a1 a2)

-- | 'Command.pfcount' on the environment's client.
pfcount
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
pfcount a1 = liftRedis (Command.pfcount a1)

-- | 'Command.pfmerge' on the environment's client.
pfmerge
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
pfmerge a1 a2 = liftRedis (Command.pfmerge a1 a2)

-- | 'Command.rpush' on the environment's client.
rpush
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
rpush a1 a2 = liftRedis (Command.rpush a1 a2)

-- | 'Command.lpop' on the environment's client.
lpop
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
lpop a1 = liftRedis (Command.lpop a1)

-- | 'Command.rpop' on the environment's client.
rpop
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
rpop a1 = liftRedis (Command.rpop a1)

-- | 'Command.sadd' on the environment's client.
sadd
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
sadd a1 a2 = liftRedis (Command.sadd a1 a2)

-- | 'Command.smembers' on the environment's client.
smembers
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
smembers a1 = liftRedis (Command.smembers a1)

-- | 'Command.scard' on the environment's client.
scard
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
scard a1 = liftRedis (Command.scard a1)

-- | 'Command.sismember' on the environment's client.
sismember
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
sismember a1 a2 = liftRedis (Command.sismember a1 a2)

-- | 'Command.srem' on the environment's client.
srem
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
srem a1 a2 = liftRedis (Command.srem a1 a2)

-- | 'Command.sdiff' on the environment's client.
sdiff
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sdiff a1 = liftRedis (Command.sdiff a1)

-- | 'Command.sinter' on the environment's client.
sinter
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sinter a1 = liftRedis (Command.sinter a1)

-- | 'Command.sunion' on the environment's client.
sunion
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
sunion a1 = liftRedis (Command.sunion a1)

-- | 'Command.spop' on the environment's client.
spop
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
spop a1 = liftRedis (Command.spop a1)

-- | 'Command.srandmember' on the environment's client.
srandmember
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
srandmember a1 = liftRedis (Command.srandmember a1)

-- | 'Command.hdel' on the environment's client.
hdel
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
hdel a1 a2 = liftRedis (Command.hdel a1 a2)

-- | 'Command.hkeys' on the environment's client.
hkeys
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hkeys a1 = liftRedis (Command.hkeys a1)

-- | 'Command.hvals' on the environment's client.
hvals
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hvals a1 = liftRedis (Command.hvals a1)

-- | 'Command.hgetall' on the environment's client.
hgetall
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hgetall a1 = liftRedis (Command.hgetall a1)

-- | 'Command.hlen' on the environment's client.
hlen
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
hlen a1 = liftRedis (Command.hlen a1)

-- | 'Command.hsetnx' on the environment's client.
hsetnx
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> m a
hsetnx a1 a2 a3 = liftRedis (Command.hsetnx a1 a2 a3)

-- | 'Command.hincrby' on the environment's client.
hincrby
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> Int
  -> m a
hincrby a1 a2 a3 = liftRedis (Command.hincrby a1 a2 a3)

-- | 'Command.hincrbyfloat' on the environment's client.
hincrbyfloat
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> Double
  -> m a
hincrbyfloat a1 a2 a3 = liftRedis (Command.hincrbyfloat a1 a2 a3)

-- | 'Command.llen' on the environment's client.
llen
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
llen a1 = liftRedis (Command.llen a1)

-- | 'Command.lindex' on the environment's client.
lindex
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> m a
lindex a1 a2 = liftRedis (Command.lindex a1 a2)

-- | 'Command.linsert' on the environment's client.
linsert
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> ByteString
  -> m a
linsert a1 a2 a3 a4 = liftRedis (Command.linsert a1 a2 a3 a4)

-- | 'Command.lset' on the environment's client.
lset
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> ByteString
  -> m a
lset a1 a2 a3 = liftRedis (Command.lset a1 a2 a3)

-- | 'Command.ltrim' on the environment's client.
ltrim
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> Int
  -> m a
ltrim a1 a2 a3 = liftRedis (Command.ltrim a1 a2 a3)

-- | 'Command.lrem' on the environment's client.
lrem
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> ByteString
  -> m a
lrem a1 a2 a3 = liftRedis (Command.lrem a1 a2 a3)

-- | 'Command.clientSetInfo' on the environment's client.
clientSetInfo
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => [ByteString]
  -> m a
clientSetInfo a1 = liftRedis (Command.clientSetInfo a1)

-- | 'Command.clientReply' on the environment's client.
clientReply
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ClientReplyValues
  -> m (Maybe RespData)
clientReply a1 = liftRedis (Command.clientReply a1)

-- | 'Command.zadd' on the environment's client.
zadd
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [(Int, ByteString)]
  -> m a
zadd a1 a2 = liftRedis (Command.zadd a1 a2)

-- | 'Command.zrange' on the environment's client.
zrange
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Int
  -> Int
  -> Bool
  -> m a
zrange a1 a2 a3 a4 = liftRedis (Command.zrange a1 a2 a3 a4)

-- | 'Command.zrem' on the environment's client.
zrem
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
zrem a1 a2 = liftRedis (Command.zrem a1 a2)

-- | 'Command.zcard' on the environment's client.
zcard
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> m a
zcard a1 = liftRedis (Command.zcard a1)

-- | 'Command.zscore' on the environment's client.
zscore
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
zscore a1 a2 = liftRedis (Command.zscore a1 a2)

-- | 'Command.zrank' on the environment's client.
zrank
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
zrank a1 a2 = liftRedis (Command.zrank a1 a2)

-- | 'Command.zrevrank' on the environment's client.
zrevrank
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> m a
zrevrank a1 a2 = liftRedis (Command.zrevrank a1 a2)

-- | 'Command.zcount' on the environment's client.
zcount
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> m a
zcount a1 a2 a3 = liftRedis (Command.zcount a1 a2 a3)

-- | 'Command.zincrby' on the environment's client.
zincrby
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Double
  -> ByteString
  -> m a
zincrby a1 a2 a3 = liftRedis (Command.zincrby a1 a2 a3)

-- | 'Command.zrangestore' on the environment's client.
zrangestore
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> ByteString
  -> [ByteString]
  -> m a
zrangestore a1 a2 a3 a4 a5 = liftRedis (Command.zrangestore a1 a2 a3 a4 a5)

-- | 'Command.geoadd' on the environment's client.
geoadd
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [(Double, Double, ByteString)]
  -> m a
geoadd a1 a2 = liftRedis (Command.geoadd a1 a2)

-- | 'Command.geodist' on the environment's client.
geodist
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> ByteString
  -> Maybe GeoUnit
  -> m a
geodist a1 a2 a3 a4 = liftRedis (Command.geodist a1 a2 a3 a4)

-- | 'Command.geohash' on the environment's client.
geohash
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
geohash a1 a2 = liftRedis (Command.geohash a1 a2)

-- | 'Command.geopos' on the environment's client.
geopos
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> [ByteString]
  -> m a
geopos a1 a2 = liftRedis (Command.geopos a1 a2)

-- | 'Command.georadius' on the environment's client.
georadius
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Double
  -> Double
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m a
georadius a1 a2 a3 a4 a5 a6 = liftRedis (Command.georadius a1 a2 a3 a4 a5 a6)

-- | 'Command.georadiusRo' on the environment's client.
georadiusRo
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> Double
  -> Double
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m a
georadiusRo a1 a2 a3 a4 a5 a6 = liftRedis (Command.georadiusRo a1 a2 a3 a4 a5 a6)

-- | 'Command.georadiusByMember' on the environment's client.
georadiusByMember
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m a
georadiusByMember a1 a2 a3 a4 a5 = liftRedis (Command.georadiusByMember a1 a2 a3 a4 a5)

-- | 'Command.georadiusByMemberRo' on the environment's client.
georadiusByMemberRo
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> Double
  -> GeoUnit
  -> [GeoRadiusFlag]
  -> m a
georadiusByMemberRo a1 a2 a3 a4 a5 = liftRedis (Command.georadiusByMemberRo a1 a2 a3 a4 a5)

-- | 'Command.geosearch' on the environment's client.
geosearch
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> GeoSearchFrom
  -> GeoSearchBy
  -> [GeoSearchOption]
  -> m a
geosearch a1 a2 a3 a4 = liftRedis (Command.geosearch a1 a2 a3 a4)

-- | 'Command.geosearchstore' on the environment's client.
geosearchstore
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => ByteString
  -> ByteString
  -> GeoSearchFrom
  -> GeoSearchBy
  -> [GeoSearchOption]
  -> Bool
  -> m a
geosearchstore a1 a2 a3 a4 a5 a6 = liftRedis (Command.geosearchstore a1 a2 a3 a4 a5 a6)

-- | 'Command.clusterSlots' on the environment's client.
clusterSlots
  :: (MonadReader env m, HasRedis env, MonadIO m, FromResp a)
  => m a
clusterSlots = liftRedis (Command.clusterSlots)

