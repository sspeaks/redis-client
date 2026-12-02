{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE OverloadedStrings #-}

module LibraryE2E.StandaloneTests (spec) where

import           Control.Exception         (throwIO)
import           Database.Redis.Cluster    (NodeAddress (..))
import           Database.Redis.Command    (RedisCommands (..))
import           Database.Redis.Connector  (clusterPlaintextConnector)
import           Database.Redis.Standalone (StandaloneClient,
                                            StandaloneCommandClient,
                                            closeStandaloneClient,
                                            createStandaloneClient,
                                            runStandaloneClient)

import           Test.Hspec

-- | Standalone Redis node address (standalone container in docker-cluster)
standaloneNode :: NodeAddress
standaloneNode = NodeAddress "redis-standalone.local" 6390

-- | Create a standalone multiplexed client for testing
createTestStandaloneClient :: IO StandaloneClient
createTestStandaloneClient =
  createStandaloneClient clusterPlaintextConnector standaloneNode

-- | Run a command, throwing its failure
run :: StandaloneClient -> StandaloneCommandClient a -> IO a
run client command =
  runStandaloneClient client command >>= either throwIO pure

spec :: Spec
spec = describe "Standalone Multiplexed Client" $ do

  describe "Basic operations" $ do
    it "SET and GET round-trip" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "standalone-key1" "value1"
      result <- run client $ get "standalone-key1"
      result `shouldBe` Just "value1"
      _ <- run client $ del ["standalone-key1"]
      closeStandaloneClient client

    it "GET returns Null for missing key" $ do
      client <- createTestStandaloneClient
      result <- run client $ get "nonexistent-standalone-key"
      result `shouldBe` Nothing
      closeStandaloneClient client

    it "DEL removes keys and returns count" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "del-key1" "v1"
      _ <- run client $ set "del-key2" "v2"
      result <- run client $ del ["del-key1", "del-key2"]
      result `shouldBe` 2
      -- Verify keys are gone
      r1 <- run client $ get "del-key1"
      r1 `shouldBe` Nothing
      closeStandaloneClient client

    it "MGET returns multiple values" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "mget-k1" "v1"
      _ <- run client $ set "mget-k2" "v2"
      result <- run client $ mget ["mget-k1", "mget-k2", "mget-missing"]
      result `shouldBe` [Just "v1", Just "v2", Nothing]
      _ <- run client $ del ["mget-k1", "mget-k2"]
      closeStandaloneClient client

    it "SET returns OK" $ do
      client <- createTestStandaloneClient
      result <- run client $ set "set-ok-key" "val"
      result `shouldBe` ()
      _ <- run client $ del ["set-ok-key"]
      closeStandaloneClient client

  describe "Hash commands" $ do
    it "HSET, HGET, and HDEL" $ do
      client <- createTestStandaloneClient
      -- HSET returns number of fields added
      r1 <- run client $ hset "myhash" "field1" "value1"
      r1 `shouldBe` 1
      -- HGET returns the value
      r2 <- run client $ hget "myhash" "field1"
      r2 `shouldBe` Just "value1"
      -- HDEL returns number of fields removed
      r3 <- run client $ hdel "myhash" ["field1"]
      r3 `shouldBe` 1
      -- HGET after delete returns Null
      r4 <- run client $ hget "myhash" "field1"
      r4 `shouldBe` Nothing
      _ <- run client $ del ["myhash"]
      closeStandaloneClient client

    it "HMGET returns multiple hash fields" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hmget-hash" "f1" "v1"
      _ <- run client $ hset "hmget-hash" "f2" "v2"
      result <- run client $ hmget "hmget-hash" ["f1", "f2", "f3"]
      result `shouldBe` [Just "v1", Just "v2", Nothing]
      _ <- run client $ del ["hmget-hash"]
      closeStandaloneClient client

    it "HEXISTS checks field existence" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hexists-hash" "field" "val"
      r1 <- run client $ hexists "hexists-hash" "field"
      r1 `shouldBe` True
      r2 <- run client $ hexists "hexists-hash" "nofield"
      r2 `shouldBe` False
      _ <- run client $ del ["hexists-hash"]
      closeStandaloneClient client

  describe "List commands" $ do
    it "LPUSH, RPUSH, and LRANGE" $ do
      client <- createTestStandaloneClient
      -- LPUSH returns list length
      r1 <- run client $ lpush "mylist" ["c", "b", "a"]
      r1 `shouldBe` 3
      -- RPUSH appends to tail
      r2 <- run client $ rpush "mylist" ["d", "e"]
      r2 `shouldBe` 5
      -- LRANGE returns elements in order
      r3 <- run client $ lrange "mylist" 0 (-1)
      r3 `shouldBe` ["a", "b", "c", "d", "e"]
      _ <- run client $ del ["mylist"]
      closeStandaloneClient client

    it "LLEN returns list length" $ do
      client <- createTestStandaloneClient
      _ <- run client $ lpush "llen-list" ["a", "b", "c"]
      result <- run client $ llen "llen-list"
      result `shouldBe` 3
      _ <- run client $ del ["llen-list"]
      closeStandaloneClient client

    it "LPOP and RPOP" $ do
      client <- createTestStandaloneClient
      _ <- run client $ rpush "pop-list" ["a", "b", "c"]
      r1 <- run client $ lpop "pop-list"
      r1 `shouldBe` Just "a"
      r2 <- run client $ rpop "pop-list"
      r2 `shouldBe` Just "c"
      _ <- run client $ del ["pop-list"]
      closeStandaloneClient client

  describe "Set commands" $ do
    it "SADD and SMEMBERS" $ do
      client <- createTestStandaloneClient
      -- SADD returns number of new members added
      r1 <- run client $ sadd "myset" ["a", "b", "c"]
      r1 `shouldBe` 3
      -- SADD duplicate returns 0
      r2 <- run client $ sadd "myset" ["a"]
      r2 `shouldBe` 0
      -- SMEMBERS returns all members (order may vary)
      members <- run client $ smembers "myset"
      length members `shouldBe` 3
      members `shouldSatisfy` (elem "a")
      members `shouldSatisfy` (elem "b")
      members `shouldSatisfy` (elem "c")
      _ <- run client $ del ["myset"]
      closeStandaloneClient client

    it "SCARD returns set cardinality" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "scard-set" ["x", "y", "z"]
      result <- run client $ scard "scard-set"
      result `shouldBe` 3
      _ <- run client $ del ["scard-set"]
      closeStandaloneClient client

    it "SISMEMBER checks membership" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "sismember-set" ["a", "b"]
      r1 <- run client $ sismember "sismember-set" "a"
      r1 `shouldBe` True
      r2 <- run client $ sismember "sismember-set" "z"
      r2 `shouldBe` False
      _ <- run client $ del ["sismember-set"]
      closeStandaloneClient client

  describe "Sorted set commands" $ do
    it "ZADD and ZRANGE" $ do
      client <- createTestStandaloneClient
      -- ZADD returns number of elements added
      r1 <- run client $ zadd "myzset"
        [(1, "alice"), (2, "bob"), (3, "charlie")]
      r1 `shouldBe` 3
      -- ZRANGE returns elements sorted by score
      r2 <- run client $ zrange "myzset" 0 (-1) False
      r2 `shouldBe` ["alice", "bob", "charlie"]
      _ <- run client $ del ["myzset"]
      closeStandaloneClient client

    it "ZRANGE WITHSCORES returns scores interleaved" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zrange-ws"
        [(10, "x"), (20, "y")]
      result <- run client $ zrange "zrange-ws" 0 (-1) True
      result `shouldBe` ["x", "10", "y", "20"]
      _ <- run client $ del ["zrange-ws"]
      closeStandaloneClient client

  describe "Miscellaneous commands" $ do
    it "PING returns PONG" $ do
      client <- createTestStandaloneClient
      result <- run client ping
      result `shouldBe` "PONG"
      closeStandaloneClient client

    it "EXISTS checks key existence" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "exists-key" "val"
      r1 <- run client $ exists ["exists-key"]
      r1 `shouldBe` 1
      r2 <- run client $ exists ["no-such-key"]
      r2 `shouldBe` 0
      _ <- run client $ del ["exists-key"]
      closeStandaloneClient client

    it "INCR and DECR" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "counter" "10"
      r1 <- run client $ incr "counter"
      r1 `shouldBe` 11
      r2 <- run client $ decr "counter"
      r2 `shouldBe` 10
      _ <- run client $ del ["counter"]
      closeStandaloneClient client

    it "DBSIZE returns key count" $ do
      client <- createTestStandaloneClient
      _ <- run client flushAll
      _ <- run client $ set "db-k1" "v1"
      _ <- run client $ set "db-k2" "v2"
      result <- run client dbsize
      result `shouldBe` 2
      _ <- run client flushAll
      closeStandaloneClient client

  describe "New string commands" $ do
    it "APPEND appends to string and returns new length" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "append-key" "hello"
      r1 <- run client $ append "append-key" " world"
      r1 `shouldBe` 11
      r2 <- run client $ get "append-key"
      r2 `shouldBe` Just "hello world"
      _ <- run client $ del ["append-key"]
      closeStandaloneClient client

    it "STRLEN returns string length" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "strlen-key" "hello"
      result <- run client $ strlen "strlen-key"
      result `shouldBe` 5
      _ <- run client $ del ["strlen-key"]
      closeStandaloneClient client

    it "SETEX sets with expiry" $ do
      client <- createTestStandaloneClient
      r1 <- run client $ setex "setex-key" 100 "value"
      r1 `shouldBe` ()
      r2 <- run client $ get "setex-key"
      r2 `shouldBe` Just "value"
      r3 <- run client $ ttl "setex-key"
      -- TTL should be positive (close to 100)
      r3 `shouldSatisfy` (> 0)
      _ <- run client $ del ["setex-key"]
      closeStandaloneClient client

    it "INCRBY and DECRBY adjust by arbitrary amount" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "incrby-key" "10"
      r1 <- run client $ incrby "incrby-key" 5
      r1 `shouldBe` 15
      r2 <- run client $ decrby "incrby-key" 3
      r2 `shouldBe` 12
      _ <- run client $ del ["incrby-key"]
      closeStandaloneClient client

    it "INCRBYFLOAT increments by float" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "floatkey" "10.5"
      r1 <- run client $ incrbyfloat "floatkey" 0.1
      r1 `shouldBe` 10.6
      _ <- run client $ del ["floatkey"]
      closeStandaloneClient client

    it "GETDEL gets and deletes" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "getdel-key" "myval"
      r1 <- run client $ getdel "getdel-key"
      r1 `shouldBe` Just "myval"
      r2 <- run client $ get "getdel-key"
      r2 `shouldBe` Nothing
      closeStandaloneClient client

    it "GETEX gets value and sets expiry" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "getex-key" "val"
      r1 <- run client $ getex "getex-key" ["EX", "100"]
      r1 `shouldBe` Just "val"
      t <- run client $ ttl "getex-key"
      t `shouldSatisfy` (> 0)
      _ <- run client $ del ["getex-key"]
      closeStandaloneClient client

  describe "New hash commands" $ do
    it "HGETALL returns all fields and values" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hgetall-hash" "f1" "v1"
      _ <- run client $ hset "hgetall-hash" "f2" "v2"
      items <- run client $ hgetall "hgetall-hash"
      length items `shouldBe` 2
      items `shouldSatisfy` (elem ("f1", "v1"))
      items `shouldSatisfy` (elem ("f2", "v2"))
      _ <- run client $ del ["hgetall-hash"]
      closeStandaloneClient client

    it "HLEN returns number of fields" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hlen-hash" "f1" "v1"
      _ <- run client $ hset "hlen-hash" "f2" "v2"
      result <- run client $ hlen "hlen-hash"
      result `shouldBe` 2
      _ <- run client $ del ["hlen-hash"]
      closeStandaloneClient client

    it "HSETNX sets only when field does not exist" $ do
      client <- createTestStandaloneClient
      r1 <- run client $ hsetnx "hsetnx-hash" "field" "original"
      r1 `shouldBe` True
      r2 <- run client $ hsetnx "hsetnx-hash" "field" "new"
      r2 `shouldBe` False
      r3 <- run client $ hget "hsetnx-hash" "field"
      r3 `shouldBe` Just "original"
      _ <- run client $ del ["hsetnx-hash"]
      closeStandaloneClient client

    it "HINCRBY increments hash field integer" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hincrby-hash" "count" "10"
      result <- run client $ hincrby "hincrby-hash" "count" 5
      result `shouldBe` 15
      _ <- run client $ del ["hincrby-hash"]
      closeStandaloneClient client

    it "HINCRBYFLOAT increments hash field float" $ do
      client <- createTestStandaloneClient
      _ <- run client $ hset "hincrbyfloat-hash" "price" "10.5"
      result <- run client $ hincrbyfloat "hincrbyfloat-hash" "price" 1.5
      result `shouldBe` 12
      _ <- run client $ del ["hincrbyfloat-hash"]
      closeStandaloneClient client

  -- | Tests for LINSERT, LSET, LTRIM, LREM list commands added in
  -- the missing-redis-commands feature branch. Validates that each
  -- command behaves correctly against a real Redis instance.
  describe "New list commands" $ do
    it "LINSERT inserts before and after pivot" $ do
      client <- createTestStandaloneClient
      _ <- run client $ rpush "linsert-list" ["a", "c"]
      r1 <- run client $ linsert "linsert-list" "BEFORE" "c" "b"
      r1 `shouldBe` 3
      r2 <- run client $ lrange "linsert-list" 0 (-1)
      r2 `shouldBe` ["a", "b", "c"]
      _ <- run client $ del ["linsert-list"]
      closeStandaloneClient client

    it "LSET updates element at index" $ do
      client <- createTestStandaloneClient
      _ <- run client $ rpush "lset-list" ["a", "b", "c"]
      r1 <- run client $ lset "lset-list" 1 "B"
      r1 `shouldBe` ()
      r2 <- run client $ lrange "lset-list" 0 (-1)
      r2 `shouldBe` ["a", "B", "c"]
      _ <- run client $ del ["lset-list"]
      closeStandaloneClient client

    it "LTRIM trims list to range" $ do
      client <- createTestStandaloneClient
      _ <- run client $ rpush "ltrim-list" ["a", "b", "c", "d", "e"]
      r1 <- run client $ ltrim "ltrim-list" 1 3
      r1 `shouldBe` ()
      r2 <- run client $ lrange "ltrim-list" 0 (-1)
      r2 `shouldBe` ["b", "c", "d"]
      _ <- run client $ del ["ltrim-list"]
      closeStandaloneClient client

    it "LREM removes elements" $ do
      client <- createTestStandaloneClient
      _ <- run client $ rpush "lrem-list" ["a", "b", "a", "c", "a"]
      r1 <- run client $ lrem "lrem-list" 2 "a"
      r1 `shouldBe` 2
      r2 <- run client $ lrange "lrem-list" 0 (-1)
      r2 `shouldBe` ["b", "c", "a"]
      _ <- run client $ del ["lrem-list"]
      closeStandaloneClient client

  -- | Tests for new set commands: SREM, SDIFF, SINTER, SUNION, SPOP, SRANDMEMBER
  describe "New set commands" $ do
    it "SREM removes members and returns count" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "srem-set" ["a", "b", "c"]
      r1 <- run client $ srem "srem-set" ["a", "b", "nonexistent"]
      r1 `shouldBe` 2
      r2 <- run client $ smembers "srem-set"
      r2 `shouldBe` ["c"]
      _ <- run client $ del ["srem-set"]
      closeStandaloneClient client

    it "SDIFF returns set difference" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "sdiff-s1" ["a", "b", "c"]
      _ <- run client $ sadd "sdiff-s2" ["b", "c", "d"]
      result <- run client $ sdiff ["sdiff-s1", "sdiff-s2"]
      result `shouldBe` ["a"]
      _ <- run client $ del ["sdiff-s1", "sdiff-s2"]
      closeStandaloneClient client

    it "SINTER returns set intersection" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "sinter-s1" ["a", "b", "c"]
      _ <- run client $ sadd "sinter-s2" ["b", "c", "d"]
      items <- run client $ sinter ["sinter-s1", "sinter-s2"]
      length items `shouldBe` 2
      items `shouldSatisfy` (elem "b")
      items `shouldSatisfy` (elem "c")
      _ <- run client $ del ["sinter-s1", "sinter-s2"]
      closeStandaloneClient client

    it "SUNION returns set union" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "sunion-s1" ["a", "b"]
      _ <- run client $ sadd "sunion-s2" ["b", "c"]
      items <- run client $ sunion ["sunion-s1", "sunion-s2"]
      length items `shouldBe` 3
      items `shouldSatisfy` (elem "a")
      items `shouldSatisfy` (elem "b")
      items `shouldSatisfy` (elem "c")
      _ <- run client $ del ["sunion-s1", "sunion-s2"]
      closeStandaloneClient client

    it "SPOP removes and returns a random member" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "spop-set" ["only"]
      result <- run client $ spop "spop-set"
      result `shouldBe` Just "only"
      r2 <- run client $ scard "spop-set"
      r2 `shouldBe` 0
      _ <- run client $ del ["spop-set"]
      closeStandaloneClient client

    it "SRANDMEMBER returns a random member without removing" $ do
      client <- createTestStandaloneClient
      _ <- run client $ sadd "srand-set" ["a", "b", "c"]
      result <- run client $ srandmember "srand-set"
      result `shouldSatisfy` (`elem` [Just "a", Just "b", Just "c"])
      r2 <- run client $ scard "srand-set"
      r2 `shouldBe` 3  -- not removed
      _ <- run client $ del ["srand-set"]
      closeStandaloneClient client

  -- | Tests for new sorted set commands.
  describe "New sorted set commands" $ do
    it "ZREM removes members and returns count" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zrem-zset" [(1, "a"), (2, "b"), (3, "c")]
      r1 <- run client $ zrem "zrem-zset" ["a", "c", "nonexistent"]
      r1 `shouldBe` 2
      r2 <- run client $ zrange "zrem-zset" 0 (-1) False
      r2 `shouldBe` ["b"]
      _ <- run client $ del ["zrem-zset"]
      closeStandaloneClient client

    it "ZCARD returns cardinality" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zcard-zset" [(1, "a"), (2, "b"), (3, "c")]
      result <- run client $ zcard "zcard-zset"
      result `shouldBe` 3
      _ <- run client $ del ["zcard-zset"]
      closeStandaloneClient client

    it "ZSCORE returns member score" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zscore-zset" [(42, "member")]
      result <- run client $ zscore "zscore-zset" "member"
      result `shouldBe` Just 42
      _ <- run client $ del ["zscore-zset"]
      closeStandaloneClient client

    it "ZRANK and ZREVRANK return rank" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zrank-zset" [(1, "a"), (2, "b"), (3, "c")]
      r1 <- run client $ zrank "zrank-zset" "b"
      r1 `shouldBe` Just 1
      r2 <- run client $ zrevrank "zrank-zset" "b"
      r2 `shouldBe` Just 1
      _ <- run client $ del ["zrank-zset"]
      closeStandaloneClient client

    it "ZCOUNT counts members in score range" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zcount-zset" [(1, "a"), (2, "b"), (3, "c"), (4, "d")]
      result <- run client $ zcount "zcount-zset" "2" "3"
      result `shouldBe` 2
      _ <- run client $ del ["zcount-zset"]
      closeStandaloneClient client

    it "ZINCRBY increments member score" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zincrby-zset" [(10, "member")]
      result <- run client $ zincrby "zincrby-zset" 5.0 "member"
      result `shouldBe` 15
      _ <- run client $ del ["zincrby-zset"]
      closeStandaloneClient client

    it "ZRANGESTORE stores the selected ordered score range" $ do
      client <- createTestStandaloneClient
      _ <- run client $ zadd "zrangestore-source" [(1, "a"), (2, "b"), (3, "c")]
      result <- run client $
        zrangestore "zrangestore-destination" "zrangestore-source" "(1" "+inf" ["BYSCORE"]
      result `shouldBe` 2
      stored <- run client $ zrange "zrangestore-destination" 0 (-1) False
      stored `shouldBe` ["b", "c"]
      _ <- run client $ del ["zrangestore-source", "zrangestore-destination"]
      closeStandaloneClient client

  -- | Tests for new key commands: PERSIST, TYPE, RENAME, RENAMENX, UNLINK
  describe "New key commands" $ do
    it "PERSIST removes expiry" $ do
      client <- createTestStandaloneClient
      _ <- run client $ setex "persist-key" 100 "val"
      r1 <- run client $ persist "persist-key"
      r1 `shouldBe` True
      r2 <- run client $ ttl "persist-key"
      r2 `shouldBe` (-1)  -- no expiry
      _ <- run client $ del ["persist-key"]
      closeStandaloneClient client

    it "TYPE returns key type" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "type-str" "val"
      r1 <- run client $ keyType "type-str"
      r1 `shouldBe` "string"
      _ <- run client $ lpush "type-list" ["a"]
      r2 <- run client $ keyType "type-list"
      r2 `shouldBe` "list"
      _ <- run client $ del ["type-str", "type-list"]
      closeStandaloneClient client

    it "RENAME renames a key" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "rename-src" "val"
      r1 <- run client $ rename "rename-src" "rename-dst"
      r1 `shouldBe` ()
      r2 <- run client $ get "rename-dst"
      r2 `shouldBe` Just "val"
      r3 <- run client $ get "rename-src"
      r3 `shouldBe` Nothing
      _ <- run client $ del ["rename-dst"]
      closeStandaloneClient client

    it "RENAMENX renames only if dest does not exist" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "rnx-src" "val"
      _ <- run client $ set "rnx-dst" "existing"
      r1 <- run client $ renamenx "rnx-src" "rnx-dst"
      r1 `shouldBe` False  -- dest exists, no rename
      _ <- run client $ del ["rnx-dst"]
      r2 <- run client $ renamenx "rnx-src" "rnx-dst"
      r2 `shouldBe` True
      _ <- run client $ del ["rnx-dst"]
      closeStandaloneClient client

    it "UNLINK asynchronously deletes keys" $ do
      client <- createTestStandaloneClient
      _ <- run client $ set "unlink-k1" "v1"
      _ <- run client $ set "unlink-k2" "v2"
      r1 <- run client $ unlink ["unlink-k1", "unlink-k2"]
      r1 `shouldBe` 2
      r2 <- run client $ get "unlink-k1"
      r2 `shouldBe` Nothing
      closeStandaloneClient client

  -- | Tests for HyperLogLog commands: PFADD, PFCOUNT, PFMERGE
  describe "HyperLogLog commands" $ do
    it "PFADD adds elements" $ do
      client <- createTestStandaloneClient
      r1 <- run client $ pfadd "hll-key" ["a", "b", "c"]
      r1 `shouldBe` True
      r2 <- run client $ pfadd "hll-key" ["a", "b"]  -- duplicates
      r2 `shouldBe` False
      _ <- run client $ del ["hll-key"]
      closeStandaloneClient client

    it "PFCOUNT returns approximate cardinality" $ do
      client <- createTestStandaloneClient
      _ <- run client $ pfadd "pfcount-key" ["a", "b", "c"]
      result <- run client $ pfcount ["pfcount-key"]
      result `shouldBe` 3
      _ <- run client $ del ["pfcount-key"]
      closeStandaloneClient client

    it "PFMERGE merges HyperLogLogs" $ do
      client <- createTestStandaloneClient
      _ <- run client $ pfadd "hll1" ["a", "b"]
      _ <- run client $ pfadd "hll2" ["b", "c"]
      r1 <- run client $ pfmerge "hll-merged" ["hll1", "hll2"]
      r1 `shouldBe` ()
      r2 <- run client $ pfcount ["hll-merged"]
      r2 `shouldBe` 3
      _ <- run client $ del ["hll1", "hll2", "hll-merged"]
      closeStandaloneClient client
