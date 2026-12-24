{-# LANGUAGE OverloadedStrings #-}

module Main where

import           AppConfig                       (RunState (..),
                                                  runCommandsAgainstPlaintextHost)
import           Control.Concurrent              (threadDelay)
import           Control.Exception               (IOException, evaluate,
                                                  finally, try)
import           Control.Monad                   (forM_, void)
import qualified Control.Monad.State             as State
import           Data.Attoparsec.ByteString      (parseOnly)
import qualified Data.ByteString                 as BS
import qualified Data.ByteString.Builder         as Builder
import qualified Data.ByteString.Char8           as BS8
import           Data.List                       (isInfixOf)
import           Database.Redis.Client           (Client (..), PlainTextClient)
import           Database.Redis.Command          (ClientReplyValues (..),
                                                  GeoRadiusFlag (..),
                                                  GeoSearchBy (..),
                                                  GeoSearchFrom (..),
                                                  GeoSearchOption (..),
                                                  GeoUnit (..),
                                                  RedisClientError (..),
                                                  RedisCommandClient,
                                                  RedisCommands (..),
                                                  sendClientReplySkipAndCommand,
                                                  sendCommandWithoutReply)
import           Database.Redis.Command.Internal (ClientState (..),
                                                  parseManyWith)
import           Database.Redis.Resp             (Encodable (encode),
                                                  RespData (..), parseRespData)
import           E2EHelpers                      (cleanupProcess, drainHandle,
                                                  getRedisClientPath,
                                                  waitForSubstring)
import           System.Environment              (getEnvironment)
import           System.Exit                     (ExitCode (..))
import           System.IO                       (BufferMode (LineBuffering),
                                                  hClose, hFlush, hGetContents,
                                                  hPutStrLn, hSetBuffering)
import           System.Process                  (CreateProcess (..),
                                                  StdStream (CreatePipe), proc,
                                                  readCreateProcessWithExitCode,
                                                  waitForProcess,
                                                  withCreateProcess)
import           System.Timeout                  (timeout)
import           Test.Hspec                      (beforeAll_, before_, describe,
                                                  expectationFailure, hspec, it,
                                                  shouldBe, shouldNotBe,
                                                  shouldReturn, shouldSatisfy)

runRedisAction :: RedisCommandClient PlainTextClient a -> IO a
runRedisAction = runCommandsAgainstPlaintextHost (RunState
  { host = "redis.local"
  , port = Nothing
  , username = "default"
  , password = ""
  , useTLS = False
  , allowInsecurePlaintextAuth = False
  , pinnedProxyVerboseTraffic = False
  , allowHighScaleFill = False
  , dataGBs = 0
  , flush = False
  , forceFlush = False
  , serial = False
  , numConnections = Nothing
  , useCluster = False
  , tunnelMode = "smart"
  , keySize = 512
  , valueSize = 512
  , pipelineBatchSize = 8192
  , numProcesses = Nothing
  , processIndex = Nothing
  , benchOperation = "set"
  , benchDuration = 30
  , muxCount = 1
  })

-- | Flush the database before each test
runFlushAll :: IO ()
runFlushAll = runRedisAction flushAll

main :: IO ()
main = do
  redisClient <- getRedisClientPath
  baseEnv <- getEnvironment
  let tlsExtras = [("SSL_CERT_FILE", "/certs/redis-ca.crt"), ("REDIS_CLIENT_TLS_INSECURE", "1")]
      mergeEnv extra =
        let combined = tlsExtras ++ extra
            filteredBase = filter (\(k, _) -> k `notElem` map fst combined) baseEnv
         in combined ++ filteredBase
      runRedisClient args input =
        readCreateProcessWithExitCode ((proc redisClient args) {env = Just (mergeEnv [])}) input
      runRedisClientWithEnv extra args input =
        readCreateProcessWithExitCode ((proc redisClient args) {env = Just (mergeEnv extra)}) input
      chunkKilosForTest :: Integer
      chunkKilosForTest = 4
  hspec $ do
    before_ (void $ runFlushAll) $ do
      describe "Can run basic operations: " $ do
        it "keeps direct sequential CLIENT REPLY OFF and ON response-safe" $ do
          (disabled, restored, response) <- runRedisAction $ do
            disabledResult <- clientReply OFF
            sendCommandWithoutReply ["SET", "client-reply-off", "value"]
            restoredResult <- clientReply ON
            nextResponse <- ping
            return (disabledResult, restoredResult, nextResponse)
          disabled `shouldBe` Nothing
          restored `shouldBe` Just (RespSimpleString "OK")
          response `shouldBe` "PONG"

        it "keeps the next response aligned after a skipped successful target" $ do
          runRedisAction
            (do
              sendClientReplySkipAndCommand ["PING"]
              ping)
            `shouldReturn` "PONG"

        it "keeps the next response aligned after a skipped error target" $ do
          runRedisAction
            (do
              sendClientReplySkipAndCommand ["NOT-A-REDIS-COMMAND"]
              ping)
            `shouldReturn` "PONG"

        it "get and set are encoded and respond properly" $ do
          runRedisAction (set "hello" "world") `shouldReturn` ()
          runRedisAction (get "hello") `shouldReturn` Just "world"
        it "ping is encoded properly and returns pong" $ do
          runRedisAction ping `shouldReturn` "PONG"
        it "bulkSet is encoded properly and subsequent gets work properly" $ do
          runRedisAction (bulkSet [("a", "b"), ("c", "d"), ("e", "f")]) `shouldReturn` ()
          runRedisAction (get "a") `shouldReturn` Just "b"
          runRedisAction (get "c") `shouldReturn` Just "d"
          runRedisAction (get "e") `shouldReturn` Just "f"
        it "mget is encoded properly and returns multiple values" $ do
          runRedisAction (set "mget:key1" "value1") `shouldReturn` ()
          runRedisAction (set "mget:key2" "value2") `shouldReturn` ()
          runRedisAction (mget ["mget:key1", "mget:key2", "mget:missing"]) `shouldReturn` [Just "value1", Just "value2", Nothing]
        it "del is encoded properly and deletes the key" $ do
          runRedisAction (set "testKey" "testValue") `shouldReturn` ()
          runRedisAction (del ["testKey"]) `shouldReturn` 1
          runRedisAction (get "testKey") `shouldReturn` Nothing
        it "exists is encoded properly and checks if the key exists" $ do
          runRedisAction (set "testKey" "testValue") `shouldReturn` ()
          runRedisAction (exists ["testKey"]) `shouldReturn` 1
          runRedisAction (del ["testKey"]) `shouldReturn` 1
          runRedisAction (exists ["testKey"]) `shouldReturn` 0
        it "dbsize reflects the number of keys" $ do
          runRedisAction dbsize `shouldReturn` 0
          runRedisAction (set "dbsize:key" "value") `shouldReturn` ()
          runRedisAction dbsize `shouldReturn` 1
        it "incr is encoded properly and increments the key" $ do
          runRedisAction (set "counter" "0") `shouldReturn` ()
          runRedisAction (incr "counter") `shouldReturn` 1
          runRedisAction (get "counter") `shouldReturn` Just "1"
        it "decr is encoded properly and decrements the key" $ do
          runRedisAction (set "counter:down" "5") `shouldReturn` ()
          runRedisAction (decr "counter:down") `shouldReturn` 4
          runRedisAction (get "counter:down") `shouldReturn` Just "4"
        it "psetex sets value with expiry" $ do
          runRedisAction (psetex "psetex:key" 600 "value") `shouldReturn` ()
          runRedisAction (get "psetex:key") `shouldReturn` Just "value"
        it "setnx is encoded properly and only sets when a key is missing" $ do
          runRedisAction (setnx "nx:key" "first") `shouldReturn` True
          runRedisAction (setnx "nx:key" "second") `shouldReturn` False
          runRedisAction (get "nx:key") `shouldReturn` Just "first"
        it "clientSetInfo updates client metadata" $ do
          runRedisAction (clientSetInfo ["LIB-NAME", "redis-client-e2e"]) `shouldReturn` ()
          runRedisAction (clientSetInfo ["LIB-VER", "0.1-test"]) `shouldReturn` ()
        it "hset and hget are encoded properly and work correctly" $ do
          runRedisAction (hset "myhash" "field1" "value1") `shouldReturn` 1
          runRedisAction (hget "myhash" "field1") `shouldReturn` Just "value1"
        it "hmget returns multiple hash fields" $ do
          runRedisAction (hset "hash:multi" "field1" "value1") `shouldReturn` 1
          runRedisAction (hset "hash:multi" "field2" "value2") `shouldReturn` 1
          runRedisAction (hmget "hash:multi" ["field1", "field2", "missing"]) `shouldReturn` [Just "value1", Just "value2", Nothing]
        it "hexists indicates whether a hash field exists" $ do
          runRedisAction (hset "hash:exists" "field" "value") `shouldReturn` 1
          runRedisAction (hexists "hash:exists" "field") `shouldReturn` True
          runRedisAction (hexists "hash:exists" "missing") `shouldReturn` False
        it "lpush and lrange are encoded properly and work correctly" $ do
          runRedisAction (lpush "mylist" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (lrange "mylist" 0 2) `shouldReturn` ["three", "two", "one"]
        it "expire and ttl are encoded properly and work correctly" $ do
          runRedisAction (set "mykey" "myvalue") `shouldReturn` ()
          runRedisAction (expire "mykey" 10) `shouldReturn` True
          runRedisAction (ttl "mykey") `shouldReturn` 10
        it "rpush and lpop are encoded properly and work correctly" $ do
          runRedisAction (rpush "mylist2" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (lpop "mylist2") `shouldReturn` Just "one"
        it "rpop is encoded properly and works correctly" $ do
          runRedisAction (rpush "mylist3" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (rpop "mylist3") `shouldReturn` Just "three"
        it "sadd and smembers are encoded properly and work correctly" $ do
          runRedisAction (sadd "myset" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (smembers "myset") `shouldReturn` ["one", "two", "three"]
        it "scard returns the set cardinality" $ do
          runRedisAction (sadd "size:set" ["a", "b", "c"]) `shouldReturn` 3
          runRedisAction (scard "size:set") `shouldReturn` 3
        it "sismember detects membership" $ do
          runRedisAction (sadd "member:set" ["alpha"]) `shouldReturn` 1
          runRedisAction (sismember "member:set" "alpha") `shouldReturn` True
          runRedisAction (sismember "member:set" "beta") `shouldReturn` False
        it "hdel is encoded properly and works correctly" $ do
          runRedisAction (hset "myhash" "field1" "value1") `shouldReturn` 1
          runRedisAction (hdel "myhash" ["field1"]) `shouldReturn` 1
          runRedisAction (hget "myhash" "field1") `shouldReturn` Nothing
        it "hkeys is encoded properly and works correctly" $ do
          runRedisAction (hset "myhash" "field1" "value1") `shouldReturn` 1
          runRedisAction (hset "myhash" "field2" "value2") `shouldReturn` 1
          runRedisAction (hkeys "myhash") `shouldReturn` ["field1", "field2"]
        it "hvals is encoded properly and works correctly" $ do
          runRedisAction (hset "myhash" "field1" "value1") `shouldReturn` 1
          runRedisAction (hset "myhash" "field2" "value2") `shouldReturn` 1
          runRedisAction (hvals "myhash") `shouldReturn` ["value1", "value2"]
        it "llen is encoded properly and works correctly" $ do
          runRedisAction (lpush "mylist" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (llen "mylist") `shouldReturn` 3
        it "lindex is encoded properly and works correctly" $ do
          runRedisAction (lpush "mylist" ["one", "two", "three"]) `shouldReturn` 3
          runRedisAction (lindex "mylist" 1) `shouldReturn` Just "two"
        it "zadd and zrange are encoded properly and work correctly" $ do
          runRedisAction (zadd "myzset" [(1, "one"), (2, "two"), (3, "three")]) `shouldReturn` 3
          runRedisAction (zrange "myzset" 0 1 False) `shouldReturn` ["one", "two"]
          runRedisAction (zrange "myzset" 0 (-1) True)
            `shouldReturn` ["one", "1", "two", "2", "three", "3"]

        it "zrangestore stores the selected score range" $ do
          runRedisAction (zadd "zrangestore:source" [(1, "one"), (2, "two"), (3, "three")])
            `shouldReturn` 3
          runRedisAction
            (zrangestore "zrangestore:destination" "zrangestore:source" "(1" "+inf" ["BYSCORE"])
            `shouldReturn` 2
          runRedisAction (zrange "zrangestore:destination" 0 (-1) False)
            `shouldReturn` ["two", "three"]

        it "geoadd and geodist work correctly" $ do
          runRedisAction (geoadd "geo:italy" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          runRedisAction (geodist "geo:italy" "Palermo" "Catania" (Just Kilometers)) `shouldReturn` Just 166.2742

        it "geohash returns geohash strings for members" $ do
          runRedisAction (geoadd "geo:hash" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          runRedisAction (geohash "geo:hash" ["Palermo", "Catania"]) `shouldReturn` [Just "sqc8b49rny0", Just "sqdtr74hyu0"]

        it "fill with pipeline batch size flag works correctly" $ do
          -- Just test that the flag doesn't crash the program and data is written.
          redisClientPath <- getRedisClientPath
          (code, _, _) <- readCreateProcessWithExitCode
            (proc redisClientPath ["fill", "--host", "redis.local", "--data", "1", "--pipeline", "1024", "--force-flush"])
            ""
          code `shouldBe` ExitSuccess
          -- Simple check that some data was written.
          -- We know data=1 is 1GB, so many keys.
          d <- runRedisAction dbsize
          d `shouldSatisfy` (> 1000)

        it "geopos returns longitudes and latitudes" $ do
          runRedisAction (geoadd "geo:pos" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          response <- runRedisAction (geopos "geo:pos" ["Palermo", "Catania"])
          case response of
            [Just (lon1, lat1), Just (lon2, lat2)] -> do
              lon1 `shouldSatisfy` (\x -> abs (x - 13.3614) < 0.001)
              lat1 `shouldSatisfy` (\x -> abs (x - 38.1156) < 0.001)
              lon2 `shouldSatisfy` (\x -> abs (x - 15.0873) < 0.001)
              lat2 `shouldSatisfy` (\x -> abs (x - 37.5027) < 0.001)
            _ -> expectationFailure $ "Unexpected GEOPOS response: " <> show response

        it "georadius returns members ordered with distances" $ do
          runRedisAction (geoadd "geo:radius" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          radiusResult <- runRedisAction (georadius "geo:radius" 15 37 200 Kilometers [GeoWithDist, GeoRadiusAsc])
          case radiusResult of
            RespArray [RespArray [RespBulkString "Catania", RespBulkString dist1], RespArray [RespBulkString "Palermo", RespBulkString dist2]] -> do
              dist1 `shouldSatisfy` (not . BS.null)
              dist2 `shouldSatisfy` (not . BS.null)
            _ -> expectationFailure $ "Unexpected GEORADIUS response: " <> show radiusResult

        it "georadiusRo reads data with distance flags" $ do
          runRedisAction (geoadd "geo:radius-ro" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          roResult <- runRedisAction (georadiusRo "geo:radius-ro" 15 37 200 Kilometers [GeoWithDist, GeoRadiusAsc])
          case roResult of
            RespArray [RespArray [RespBulkString "Catania", RespBulkString dist1], RespArray [RespBulkString "Palermo", RespBulkString dist2]] -> do
              dist1 `shouldSatisfy` (not . BS.null)
              dist2 `shouldSatisfy` (not . BS.null)
            _ -> expectationFailure $ "Unexpected GEORADIUS_RO response: " <> show roResult

        it "georadiusByMember returns nearby members" $ do
          runRedisAction (geoadd "geo:member" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          byMember <- runRedisAction (georadiusByMember "geo:member" "Palermo" 200 Kilometers [GeoWithDist, GeoRadiusAsc])
          case byMember of
            RespArray [RespArray [RespBulkString "Palermo"], RespArray [RespBulkString "Catania", RespBulkString dist]] -> do
              dist `shouldSatisfy` (not . BS.null)
            RespArray [RespArray [RespBulkString "Palermo", RespBulkString distSelf], RespArray [RespBulkString "Catania", RespBulkString distOther]] -> do
              distSelf `shouldSatisfy` (not . BS.null)
              distOther `shouldSatisfy` (not . BS.null)
            _ -> expectationFailure $ "Unexpected GEORADIUSBYMEMBER response: " <> show byMember

        it "georadiusByMemberRo reads without mutating state" $ do
          runRedisAction (geoadd "geo:member-ro" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          byMemberRo <- runRedisAction (georadiusByMemberRo "geo:member-ro" "Palermo" 200 Kilometers [GeoWithDist, GeoRadiusAsc])
          case byMemberRo of
            RespArray [RespArray [RespBulkString "Palermo"], RespArray [RespBulkString "Catania", RespBulkString dist]] -> do
              dist `shouldSatisfy` (not . BS.null)
            RespArray [RespArray [RespBulkString "Palermo", RespBulkString distSelf], RespArray [RespBulkString "Catania", RespBulkString distOther]] -> do
              distSelf `shouldSatisfy` (not . BS.null)
              distOther `shouldSatisfy` (not . BS.null)
            _ -> expectationFailure $ "Unexpected GEORADIUSBYMEMBER_RO response: " <> show byMemberRo

        it "geosearch and geosearchstore integrate with sorted sets" $ do
          runRedisAction (geoadd "geo:search" [(13.361389, 38.115556, "Palermo"), (15.087269, 37.502669, "Catania")]) `shouldReturn` 2
          runRedisAction (geosearch "geo:search" (GeoFromLonLat 15 37) (GeoByRadius 200 Kilometers) [GeoSearchAsc])
            `shouldReturn` RespArray [RespBulkString "Catania", RespBulkString "Palermo"]
          runRedisAction (geosearchstore "geo:dest" "geo:search" (GeoFromLonLat 15 37) (GeoByRadius 200 Kilometers) [GeoSearchAsc] True)
            `shouldReturn` 2
          storeResult <- runRedisAction (zrange "geo:dest" 0 (-1) True)
          case storeResult of
            [member1, _, member2, _] -> do
              member1 `shouldBe` "Catania"
              member2 `shouldBe` "Palermo"
            _ -> expectationFailure $ "Unexpected GEOSEARCHSTORE ZRANGE response: " <> show storeResult

        it "returns error when using wrong command for key type" $ do
          runRedisAction (set "string:key" "value") `shouldReturn` ()
          result <- try (runRedisAction (lpush "string:key" ["item"]))
            :: IO (Either RedisClientError Integer)
          case result of
            Left (RedisServerError err) ->
              BS8.isInfixOf "WRONGTYPE" err `shouldBe` True
            _ -> expectationFailure $ "Expected WRONGTYPE error, got: " <> show result

        it "returns error for GET on non-existent key" $ do
          runRedisAction (get "nonexistent:key") `shouldReturn` Nothing

        it "TTL decrements over time" $ do
          runRedisAction (set "ttl:key" "value") `shouldReturn` ()
          runRedisAction (expire "ttl:key" 100) `shouldReturn` True
          t1 <- runRedisAction (ttl "ttl:key")
          threadDelay 1100000 -- 1.1 seconds
          t2 <- runRedisAction (ttl "ttl:key")
          t1 `shouldSatisfy` (> t2)

      describe "Pipelining works: " $ do
        it "can pipeline 100 commands and retrieve their values" $ do
          runRedisAction
            ( do
                ClientState client _ <- State.get
                send client $ mconcat ([Builder.toLazyByteString . encode . RespArray $ map RespBulkString ["SET", "KEY" <> BS8.pack (show n), "VALUE" <> BS8.pack (show n)] | n <- [1 .. 100 :: Int]])
                parseManyWith 100 (receive client)
            )
            `shouldReturn` replicate 100 (RespSimpleString "OK")
          runRedisAction
            ( do
                ClientState client _ <- State.get
                send client $ mconcat ([Builder.toLazyByteString . encode . RespArray $ map RespBulkString ["GET", "KEY" <> BS8.pack (show n)] | n <- [1 .. 100 :: Int]])
                parseManyWith 100 (receive client)
            )
            `shouldReturn` [RespBulkString ("VALUE" <> BS8.pack (show n)) | n <- [1 .. 100 :: Int]]
    describe "redis-client modes" $ beforeAll_ (void $ runFlushAll) $ do
      it "fill --data 1 writes expected number of keys" $ do
        (code, stdoutOut, _) <- runRedisClientWithEnv [("REDIS_CLIENT_FILL_CHUNK_KB", show chunkKilosForTest)] ["fill", "--host", "redis.local", "--data", "1"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        runRedisAction dbsize `shouldReturn` 1048576

      it "fill propagates a worker connection failure as a non-zero CLI exit" $ do
        (code, _, _) <-
          runRedisClient
            ["fill", "--host", "127.0.0.1", "--port", "1", "--data", "1", "--connections", "2"]
            ""
        code `shouldNotBe` ExitSuccess

      it "fill refuses a non-interactive --flush without --force-flush and does not flush" $ do
        threadDelay 200000
        runRedisAction dbsize `shouldReturn` 1048576
        (missingCode, _, missingErr) <- runRedisClient ["fill", "--host", "redis.local", "--flush"] ""
        missingCode `shouldNotBe` ExitSuccess
        missingErr `shouldSatisfy` ("--force-flush" `isInfixOf`)
        runRedisAction dbsize `shouldReturn` 1048576

      it "fill --force-flush clears the database without a prompt" $ do
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--force-flush"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Flush complete" `isInfixOf`)
        runRedisAction dbsize `shouldReturn` 0

      it "fill with --key-size 128 creates keys of correct size" $ do
        void $ runFlushAll
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "128"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        -- Verify some keys exist
        n <- runRedisAction dbsize
        n `shouldSatisfy` (> 0)
        -- Verify a random key has the expected size (128 bytes) by retrieving it
        keyResp <- runRedisAction (do
            ClientState client _ <- State.get
            send client $ Builder.toLazyByteString $ encode $ RespArray [RespBulkString "RANDOMKEY"]
            receive client >>= \bs -> do
              ClientState _ buffer <- State.get
              case parseOnly parseRespData (buffer <> bs) of
                Right resp -> do
                  State.put (ClientState client BS.empty)
                  return resp
                Left err -> error $ "Parse error: " ++ err)
        case keyResp of
          RespBulkString key -> BS.length key `shouldBe` (128 :: Int)
          _ -> expectationFailure "Expected bulk string response from RANDOMKEY"

      it "fill with --key-size 64 creates smaller keys" $ do
        void $ runFlushAll
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "64"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)

      it "fill with --key-size 2048 creates larger keys" $ do
        void $ runFlushAll
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "2048"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)

      it "fill rejects invalid --key-size values" $ do
        (code1, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "0"] ""
        code1 `shouldNotBe` ExitSuccess
        (code2, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "100000"] ""
        code2 `shouldNotBe` ExitSuccess

      it "fill with --key-size 128 fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "128"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=128, bytesPerCommand = 128 + 512 = 640 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 640) = 1,677,722 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (1677722 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --key-size 64 fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "64"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=64, bytesPerCommand = 64 + 512 = 576 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 576) = 1,864,128 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (1864128 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --key-size 256 fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "256"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=256, bytesPerCommand = 256 + 512 = 768 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 768) = 1,398,102 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (1398102 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --key-size 512 fills accurate memory (1GB, backward compatible)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "512"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=512, bytesPerCommand = 512 + 512 = 1024 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: 1,073,741,824 / 1024 = 1,048,576 keys (exact)
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (1048576 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --value-size 128 creates values of correct size" $ do
        void $ runFlushAll
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "512", "--value-size", "128"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        -- Verify some keys exist
        n <- runRedisAction dbsize
        n `shouldSatisfy` (> 0)
        -- Verify a random value has the expected size (128 bytes) by retrieving it
        keyResp <- runRedisAction (do
            ClientState client _ <- State.get
            send client $ Builder.toLazyByteString $ encode $ RespArray [RespBulkString "RANDOMKEY"]
            receive client >>= \bs -> do
              ClientState _ buffer <- State.get
              case parseOnly parseRespData (buffer <> bs) of
                Right resp -> do
                  State.put (ClientState client BS.empty)
                  return resp
                Left err -> error $ "Parse error: " ++ err)
        case keyResp of
          RespBulkString key -> do
            -- Now GET the value for this key
            valueResp <- runRedisAction (do
                ClientState client _ <- State.get
                send client $ Builder.toLazyByteString $ encode $ RespArray [RespBulkString "GET", RespBulkString key]
                receive client >>= \bs -> do
                  ClientState _ buffer <- State.get
                  case parseOnly parseRespData (buffer <> bs) of
                    Right resp -> do
                      State.put (ClientState client BS.empty)
                      return resp
                    Left err -> error $ "Parse error: " ++ err)
            case valueResp of
              RespBulkString value -> BS.length value `shouldBe` (128 :: Int)
              _ -> expectationFailure "Expected bulk string response from GET"
          _ -> expectationFailure "Expected bulk string response from RANDOMKEY"

      it "fill with --value-size 2048 creates larger values" $ do
        void $ runFlushAll
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "512", "--value-size", "2048"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        -- Verify some keys exist
        n <- runRedisAction dbsize
        n `shouldSatisfy` (> 0)
        -- Verify a random value has the expected size (2048 bytes) by retrieving it
        keyResp <- runRedisAction (do
            ClientState client _ <- State.get
            send client $ Builder.toLazyByteString $ encode $ RespArray [RespBulkString "RANDOMKEY"]
            receive client >>= \bs -> do
              ClientState _ buffer <- State.get
              case parseOnly parseRespData (buffer <> bs) of
                Right resp -> do
                  State.put (ClientState client BS.empty)
                  return resp
                Left err -> error $ "Parse error: " ++ err)
        case keyResp of
          RespBulkString key -> do
            -- Now GET the value for this key
            valueResp <- runRedisAction (do
                ClientState client _ <- State.get
                send client $ Builder.toLazyByteString $ encode $ RespArray [RespBulkString "GET", RespBulkString key]
                receive client >>= \bs -> do
                  ClientState _ buffer <- State.get
                  case parseOnly parseRespData (buffer <> bs) of
                    Right resp -> do
                      State.put (ClientState client BS.empty)
                      return resp
                    Left err -> error $ "Parse error: " ++ err)
            case valueResp of
              RespBulkString value -> BS.length value `shouldBe` (2048 :: Int)
              _ -> expectationFailure "Expected bulk string response from GET"
          _ -> expectationFailure "Expected bulk string response from RANDOMKEY"

      it "fill rejects invalid --value-size values" $ do
        (code1, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--value-size", "0"] ""
        code1 `shouldNotBe` ExitSuccess
        (code2, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--value-size", "600000"] ""
        code2 `shouldNotBe` ExitSuccess

      it "fill with --value-size 1024 fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "512", "--value-size", "1024"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=512, valueSize=1024, bytesPerCommand = 512 + 1024 = 1536 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 1536) = 698,880 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (698880 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --value-size 8192 fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "512", "--value-size", "8192"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=512, valueSize=8192, bytesPerCommand = 512 + 8192 = 8704 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 8704) = 123,362 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (123362 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with custom --key-size and --value-size fills accurate memory (1GB)" $ do
        void $ runFlushAll
        (code, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--key-size", "256", "--value-size", "1024"] ""
        code `shouldBe` ExitSuccess
        -- With keySize=256, valueSize=1024, bytesPerCommand = 256 + 1024 = 1280 bytes
        -- 1GB = 1024 MB = 1,073,741,824 bytes
        -- Expected keys: ceiling(1,073,741,824 / 1280) = 838,861 keys
        n <- runRedisAction dbsize
        -- Allow ±0.1% tolerance due to remainder chunks
        let expected = (838861 :: Int)
        let lowerBound = round (fromIntegral expected * 0.999 :: Double)
        let upperBound = round (fromIntegral expected * 1.001 :: Double)
        n `shouldSatisfy` (\k -> k >= lowerBound && k <= upperBound)

      it "fill with --pipeline 10 works correctly" $ do
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--pipeline", "10", "--force-flush"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        n <- runRedisAction dbsize
        n `shouldSatisfy` (> 1000)

      it "fill with --pipeline 20000 works correctly" $ do
        (code, stdoutOut, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--pipeline", "20000", "--force-flush"] ""
        code `shouldBe` ExitSuccess
        stdoutOut `shouldSatisfy` ("Filling 1GB" `isInfixOf`)
        n <- runRedisAction dbsize
        n `shouldSatisfy` (> 1000)

      it "fill rejects invalid --pipeline" $ do
        (code1, _, _) <- runRedisClient ["fill", "--host", "redis.local", "--data", "1", "--pipeline", "0"] ""
        code1 `shouldNotBe` ExitSuccess

      -- "redis" is the Compose service name, which has no dot.
      forM_ ["redis.local", "redis"] $ \cliHost -> it ("cli mode responds to commands on host " <> cliHost) $ do
        let cp =
              (proc redisClient ["cli", "--host", cliHost]) {std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe}
        withCreateProcess cp $ \mhin mhout mherr ph -> do
          case (mhin, mhout, mherr) of
            (Just hin, Just hout, Just herr) -> do
              hSetBuffering hin LineBuffering
              hPutStrLn hin "PING"
              hPutStrLn hin "exit"
              hFlush hin
              hClose hin
              stdoutOut <- hGetContents hout
              stderrOut <- hGetContents herr
              exitCode <- waitForProcess ph
              void $ evaluate (length stdoutOut)
              void $ evaluate (length stderrOut)
              exitCode `shouldBe` ExitSuccess
              stdoutOut `shouldSatisfy` ("PONG" `isInfixOf`)
            _ -> expectationFailure "Expected CreatePipe to produce Just handles"

      it "tunnel proxies plaintext traffic to TLS redis" $ do
        let cp =
              (proc redisClient ["tunn", "--host", "redis.local", "--tls"])
                { std_out = CreatePipe,
                  std_err = CreatePipe,
                  env = Just (mergeEnv [])
                }
            viaTunnel :: RedisCommandClient PlainTextClient a -> IO a
            viaTunnel = runCommandsAgainstPlaintextHost (RunState
                { host = "localhost"
                , port = Just 6379
                , username = "default"
                , password = ""
                , useTLS = False
                , allowInsecurePlaintextAuth = False
                , pinnedProxyVerboseTraffic = False
                , allowHighScaleFill = False
                , dataGBs = 0
                , flush = False
                , forceFlush = False
                , serial = False
                , numConnections = Nothing
                , useCluster = False
                , tunnelMode = "smart"
                , keySize = 512
                , valueSize = 512
                , pipelineBatchSize = 8192
                , numProcesses = Nothing
                , processIndex = Nothing
                , benchOperation = "set"
                , benchDuration = 30
                , muxCount = 1
                })
        withCreateProcess cp $ \_ mOut mErr ph ->
          case (mOut, mErr) of
            (Just hout, Just herr) -> do
              hSetBuffering hout LineBuffering
              hSetBuffering herr LineBuffering
              let cleanup = cleanupProcess ph
              finally
                (do
                    ready <- timeout (5 * 1000000) (try (waitForSubstring hout "Listening on localhost:6379") :: IO (Either IOException ()))
                    case ready of
                      Nothing -> do
                        cleanup
                        stdoutRest <- drainHandle hout
                        stderrRest <- drainHandle herr
                        expectationFailure (unlines ["Tunnel did not report listening within timeout.", "stdout:", stdoutRest, "stderr:", stderrRest])
                      Just (Left err) -> do
                        cleanup
                        stdoutRest <- drainHandle hout
                        stderrRest <- drainHandle herr
                        expectationFailure (unlines ["Tunnel stdout closed unexpectedly: " <> show err, "stdout:", stdoutRest, "stderr:", stderrRest])
                      Just (Right ()) -> do
                        (pongResp, echoResp, largeResp) <-
                          viaTunnel $ do
                            pong <- ping
                            set "tunnel:key" "via-tls"
                            val <- get "tunnel:key"
                            let largeValue = BS.replicate 8192 42
                            set "tunnel:large" largeValue
                            large <- get "tunnel:large"
                            pure (pong, val, large)
                        pongResp `shouldBe` "PONG"
                        echoResp `shouldBe` Just "via-tls"
                        largeResp `shouldBe` Just (BS.replicate 8192 42)
                        runRedisAction (get "tunnel:key") `shouldReturn` Just "via-tls"
                        _ <- runFlushAll
                        postAccept <- timeout (2 * 1000000) (try (waitForSubstring hout "Accepted connection") :: IO (Either IOException ()))
                        case postAccept of
                          Nothing -> expectationFailure "Tunnel never logged an accepted connection"
                          Just (Left err) -> expectationFailure ("Reading tunnel output failed: " <> show err)
                          Just (Right ()) -> pure ()
                )
                cleanup
            _ -> do
              cleanupProcess ph
              expectationFailure "Tunnel process did not expose stdout/stderr handles"
