{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           ClusterTunnel           (PinnedProxyLogEntry (..),
                                          PinnedProxyLogMode (..),
                                          PinnedRequest (..),
                                          PinnedResponseResult (..),
                                          PinnedResponseState,
                                          SmartProxyFrameResult (..),
                                          emitPinnedProxyTrafficLog,
                                          initialPinnedRequestScanner,
                                          initialPinnedResponseState,
                                          parsePinnedResponses,
                                          parseSmartProxyFrames,
                                          pinnedResponseIdle,
                                          pinnedResponseStateWithLimit,
                                          scanPinnedRequests, smartProxyDecoder,
                                          smartProxyFrameLimit)
import           Control.Monad           (forM_)
import qualified Data.ByteString         as BS
import qualified Data.ByteString.Builder as Builder
import qualified Data.ByteString.Char8   as BS8
import qualified Data.ByteString.Lazy    as LBS
import           Data.IORef              (modifyIORef', newIORef, readIORef)
import           Data.List               (isInfixOf)
import           Database.Redis.Cluster  (NodeAddress (..))
import           Database.Redis.Resp
import           Test.Hspec

main :: IO ()
main = hspec $ do
  -- Byte-split framing of every RESP type is covered by the shared decoder
  -- suite in hask-redis-mux (RespSpec); these cover the proxy's own policy.
  describe "smart proxy TCP framing" $ do
    it "drains pipelined commands in wire order and retains a partial suffix" $ do
      let first = commandFrame ["PING"]
          second = commandFrame ["ECHO", "second"]
          third = encodeFrame (commandFrame ["GET", "later"])
      case parseSmartProxyFrames smartProxyDecoder (encodeFrame first <> encodeFrame second <> BS.take 6 third) of
        SmartProxyFrames commands decoder -> do
          commands `shouldBe` [first, second]
          case parseSmartProxyFrames decoder (BS.drop 6 third) of
            SmartProxyFrames rest _ -> rest `shouldBe` [commandFrame ["GET", "later"]]
            SmartProxyFrameError _ err -> expectationFailure err
        SmartProxyFrameError _ err -> expectationFailure err

    it "does not reinterpret bytes after malformed framing as another command" $ do
      let first = commandFrame ["PING"]
          malformedThenValid = "?bad\r\n" <> encodeFrame (commandFrame ["PING"])
      case parseSmartProxyFrames smartProxyDecoder (encodeFrame first <> malformedThenValid) of
        SmartProxyFrameError commands _ ->
          commands `shouldBe` [first]
        SmartProxyFrames {} ->
          expectationFailure "malformed input was accepted"

    it "retains incomplete input and enforces the explicit frame limit" $ do
      let incomplete = "$1048576\r\n" <> BS.replicate smartProxyFrameLimit 42
      case parseSmartProxyFrames smartProxyDecoder "$5\r\nabc" of
        SmartProxyFrames [] _ -> pure ()
        _                     -> expectationFailure "incomplete frame was not retained"
      case parseSmartProxyFrames smartProxyDecoder incomplete of
        SmartProxyFrameError [] err -> err `shouldSatisfy` isInfixOf "1048576 byte limit"
        _                           -> expectationFailure "oversized partial frame was accepted"

  describe "pinned request-aware rewriting" $ do
    it "does not modify GET values that look like hosts, addresses, or CLUSTER NODES text" $ do
      let values =
            [ "$4\r\nv1.2\r\n"
            , "$9\r\n10.0.0.12\r\n"
            , "$20\r\nredis1.example.local\r\n"
            , "$25\r\nnode-a 10.0.0.1:6379@1637\r\n"
            , "*2\r\n$8\r\n10.0.0.1\r\n$6\r\nk v:co\r\n"
            ]
      forM_ values $ \reply ->
        pinned [PinnedOtherRequest] [reply]
          `shouldBe` (Forwarded reply True, 1)

    it "does not modify unanswered replies such as Pub/Sub messages" $ do
      let message = "*3\r\n$7\r\nmessage\r\n$2\r\nch\r\n$8\r\n10.0.0.1\r\n"
      pinned [] [message]
        `shouldBe` (Forwarded message True, 0)
      pinned [PinnedStopTracking] [message]
        `shouldBe` (Forwarded message True, 1)

    it "forwards non-topology RESP3 maps and sets byte-for-byte" $ do
      let respMap = "%2\r\n+z\r\n:1\r\n+a\r\n:2\r\n"
          respSet = "~2\r\n+z\r\n+a\r\n"
      pinned [PinnedOtherRequest, PinnedOtherRequest] [respMap <> respSet]
        `shouldBe` (Forwarded (respMap <> respSet) True, 2)

    it "rewrites CLUSTER SLOTS node endpoints only" $ do
      let reply = encodeFrame $ RespArray
            [ RespArray
                [ RespInteger 0
                , RespInteger 5460
                , RespArray [RespBulkString "10.0.0.1", RespInteger 6379, RespBulkString "id-1"]
                , RespArray [RespBulkString "redis2.example", RespInteger 6380, RespBulkString "10.0.0.9"]
                , RespArray [RespBulkString "?", RespInteger 6381, RespBulkString "id-3"]
                ]
            ]
          expected = encodeFrame $ RespArray
            [ RespArray
                [ RespInteger 0
                , RespInteger 5460
                , RespArray [RespBulkString "127.0.0.1", RespInteger 6379, RespBulkString "id-1"]
                , RespArray [RespBulkString "127.0.0.1", RespInteger 6380, RespBulkString "10.0.0.9"]
                , RespArray [RespBulkString "?", RespInteger 6381, RespBulkString "id-3"]
                ]
            ]
      pinned [PinnedClusterSlots] [reply]
        `shouldBe` (Forwarded expected True, 1)

    it "rewrites CLUSTER NODES text" $ do
      let text = "abc 10.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5460\n"
          rewritten = "abc 127.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5460\n"
      pinned [PinnedClusterNodes] [encodeFrame $ RespBulkString text]
        `shouldBe` (Forwarded (encodeFrame $ RespBulkString rewritten) True, 1)

    it "rewrites CLUSTER SHARDS endpoint fields only" $ do
      let shard endpoint ip hostname = RespArray
            [ RespBulkString "slots"
            , RespArray [RespInteger 0, RespInteger 5460]
            , RespBulkString "nodes"
            , RespArray
                [ RespArray
                    [ RespBulkString "id", RespBulkString "10.0.0.7"
                    , RespBulkString "port", RespInteger 6379
                    , RespBulkString "ip", RespBulkString ip
                    , RespBulkString "endpoint", RespBulkString endpoint
                    , RespBulkString "hostname", RespBulkString hostname
                    ]
                ]
            ]
      pinned
        [PinnedClusterShards]
        [encodeFrame $ RespArray [shard "10.0.0.1" "10.0.0.1" "redis1.example"]]
        `shouldBe`
          ( Forwarded
              (encodeFrame $ RespArray [shard "127.0.0.1" "127.0.0.1" "127.0.0.1"])
              True
          , 1
          )

    it "matches pipelined replies with their requests in order" $ do
      let value = "$8\r\n10.0.0.1\r\n"
          nodes = encodeFrame $ RespBulkString "abc 10.0.0.1:6379@16379 master\n"
          rewrittenNodes = encodeFrame $ RespBulkString "abc 127.0.0.1:6379@16379 master\n"
      pinned
        [PinnedOtherRequest, PinnedClusterNodes, PinnedOtherRequest]
        [value <> nodes <> value]
        `shouldBe` (Forwarded (value <> rewrittenNodes <> value) True, 3)

    it "matches replies split across chunks with their requests" $ do
      let value = "$8\r\n10.0.0.1\r\n"
          nodes = encodeFrame $ RespBulkString "abc 10.0.0.1:6379@16379 master\n"
          rewrittenNodes = encodeFrame $ RespBulkString "abc 127.0.0.1:6379@16379 master\n"
          wire = value <> nodes <> value
      forM_ [1 .. BS.length wire - 1] $ \splitAt' ->
        pinned
          [PinnedOtherRequest, PinnedClusterNodes, PinnedOtherRequest]
          [BS.take splitAt' wire, BS.drop splitAt' wire]
          `shouldBe` (Forwarded (value <> rewrittenNodes <> value) True, 3)

    it "rewrites MOVED and ASK for any request" $ do
      pinned [PinnedOtherRequest] ["-MOVED 3999 redis.example:6381\r\n"]
        `shouldBe` (Forwarded "-MOVED 3999 127.0.0.1:6381\r\n" True, 1)
      pinned [] ["-ASK 10 10.0.0.2:6382\r\n"]
        `shouldBe` (Forwarded "-ASK 10 127.0.0.1:6382\r\n" True, 0)

    it "forwards other error replies byte-for-byte" $ do
      let wrongType = "-WRONGTYPE Operation against a key holding the wrong kind of value\r\n"
      pinned [PinnedOtherRequest] [wrongType]
        `shouldBe` (Forwarded wrongType True, 1)

  describe "pinned request scanning" $ do
    it "classifies topology requests case-insensitively and other requests as other" $ do
      let wire = encodeFrame (commandFrame ["cluster", "slots"])
            <> encodeFrame (commandFrame ["CLUSTER", "Nodes"])
            <> encodeFrame (commandFrame ["CLUSTER", "SHARDS"])
            <> encodeFrame (commandFrame ["GET", "CLUSTER"])
            <> encodeFrame (commandFrame ["CLUSTER", "INFO"])
      fst (scanPinnedRequests initialPinnedRequestScanner wire)
        `shouldBe`
          [ PinnedClusterSlots
          , PinnedClusterNodes
          , PinnedClusterShards
          , PinnedOtherRequest
          , PinnedOtherRequest
          ]

    it "classifies requests split at every byte boundary exactly once" $ do
      let wire = encodeFrame (commandFrame ["SET", "key", BS.replicate 300 120])
            <> encodeFrame (commandFrame ["CLUSTER", "SLOTS"])
      forM_ [1 .. BS.length wire - 1] $ \splitAt -> do
        let (first, scanner) = scanPinnedRequests initialPinnedRequestScanner (BS.take splitAt wire)
        case scanner of
          Nothing -> expectationFailure $ "tracking stopped at split " <> show splitAt
          Just continued ->
            (first <> fst (scanPinnedRequests continued (BS.drop splitAt wire)))
              `shouldBe` [PinnedOtherRequest, PinnedClusterSlots]

    it "stops tracking for Pub/Sub, MONITOR, CLIENT REPLY, and inline commands" $ do
      forM_
        [ encodeFrame (commandFrame ["SUBSCRIBE", "channel"])
        , encodeFrame (commandFrame ["monitor"])
        , encodeFrame (commandFrame ["CLIENT", "REPLY", "OFF"])
        , "PING\r\n"
        ] $ \wire -> do
          let (requests, scanner) =
                scanPinnedRequests initialPinnedRequestScanner
                  (encodeFrame (commandFrame ["PING"]) <> wire <> encodeFrame (commandFrame ["CLUSTER", "SLOTS"]))
          requests `shouldBe` [PinnedOtherRequest, PinnedStopTracking]
          maybe True (const False) scanner `shouldBe` True

  describe "pinned response TCP framing" $ do
    it "retains fragmented topology frames and rewrites only after completion" $ do
      let response = "-MOVED 3999 redis.example:6381\r\n"
          (firstChunk, secondChunk) = BS.splitAt 12 response
      framing [firstChunk]
        `shouldBe` Forwarded BS.empty False
      framing [firstChunk, secondChunk]
        `shouldBe` Forwarded "-MOVED 3999 127.0.0.1:6381\r\n" True

    it "drains coalesced replies in order and preserves untouched binary bytes" $ do
      let binary = "$5\r\n\NUL\255\r\n*\r\n"
          responses = "-ASK 10 redis.example:6382\r\n" <> binary <> "+OK\r\n"
      framing [responses]
        `shouldBe` Forwarded
          ("-ASK 10 127.0.0.1:6382\r\n" <> binary <> "+OK\r\n")
          True

    it "passes unsupported RESP3 push bytes through without blocking" $ do
      let push = ">2\r\n+message\r\n+payload\r\n"
      framing [push]
        `shouldBe` Forwarded push True

    it "passes an array holding a RESP3 value through without blocking" $ do
      let array = "*2\r\n:1\r\n#t\r\n"
          moved = "-MOVED 3999 redis.example:6381\r\n"
      pinned [PinnedClusterSlots, PinnedOtherRequest] [array <> moved]
        `shouldBe` (Forwarded (array <> "-MOVED 3999 127.0.0.1:6381\r\n") True, 2)

    it "preserves fragmented RESP3 pushes while rewriting later coalesced topology frames" $ do
      let push = ">2\r\n+message\r\n+payload\r\n"
          moved = "-MOVED 3999 redis.example:6381\r\n"
          (firstChunk, secondChunk) = BS.splitAt 11 (push <> moved)
      framing [firstChunk]
        `shouldBe` Forwarded BS.empty False
      framing [firstChunk, secondChunk]
        `shouldBe` Forwarded
          (push <> "-MOVED 3999 127.0.0.1:6381\r\n")
          True

    it "preserves a streamed blob payload exactly before rewriting a later response" $ do
      let payload = "x\n-MOVED 3999 redis.example:6381\r\n\NUL\255\n-ASK 10 redis.example:6382\r\n"
          stream = streamedBlob [payload]
          moved = "-MOVED 3999 redis.example:6381\r\n"
          expected = stream <> "-MOVED 3999 127.0.0.1:6381\r\n"
      framing [stream <> moved]
        `shouldBe` Forwarded expected True
      assertPinnedResponseAcrossSplits (stream <> moved) expected

    it "frames nested streamed aggregates and multiple chunks before later rewrites" $ do
      let blob = streamedBlob ["first\n", "-ASK 10 redis.example:6382\r\n"]
          nested = "*?\r\n" <> blob <> ">?\r\n+message\r\n" <> streamedBlob ["payload"] <> ".\r\n.\r\n"
          ask = "-ASK 10 redis.example:6382\r\n"
          expected = nested <> "-ASK 10 127.0.0.1:6382\r\n"
      framing [nested <> ask]
        `shouldBe` Forwarded expected True
      assertPinnedResponseAcrossSplits (nested <> ask) expected

    it "resumes framing after an opaque malformed record without swallowing later rewrites" $ do
      let malformed = "?bad\r\n"
          ask = "-ASK 10 redis.example:6382\r\n"
          expected = malformed <> "-ASK 10 127.0.0.1:6382\r\n"
      framing [malformed <> ask]
        `shouldBe` Forwarded expected True
      assertPinnedResponseAcrossSplits (malformed <> ask) expected

    it "fails closed for a malformed streamed value rather than resynchronizing in its payload" $ do
      let malformed = "$?\r\n;not-a-length\r\n-MOVED 3999 redis.example:6381\r\n"
      framing [malformed]
        `shouldBe` Malformed BS.empty

    it "fails closed for a malformed bulk string rather than resynchronizing in its payload" $ do
      let malformed = "+OK\r\n$3\r\nabcd\r\n-MOVED 3999 redis.example:6381\r\n"
      framing [malformed]
        `shouldBe` Malformed "+OK\r\n"

    it "allows framing overhead for an exact bulk payload limit and rejects the next payload byte" $ do
      let limit = 5
          accepted = "$5\r\nabcde\r\n"
          rejected = "$6\r\nabcdef\r\n"
      forM_ [1 .. BS.length accepted - 1] $ \splitAt' ->
        framingWithLimit limit [BS.take splitAt' accepted, BS.drop splitAt' accepted]
          `shouldBe` Forwarded accepted True
      framingWithLimit limit [rejected]
        `shouldBe` LimitExceeded BS.empty
      framingWithLimit limit ["+OK\r\n" <> rejected]
        `shouldBe` LimitExceeded "+OK\r\n"

  describe "pinned proxy traffic logging" $ do
    it "suppresses per-request payload logging by default" $ do
      observed <- captureTrafficLogs PinnedProxyLifecycleOnly "client->redis" pingFrame
      observed `shouldBe` []

    it "emits preview-only traffic logs without forcing a flush in verbose mode" $ do
      observed <- captureTrafficLogs PinnedProxyVerboseTraffic "redis->client" movedFrame
      case observed of
        [PinnedProxyLogEntry message shouldFlush] -> do
          shouldFlush `shouldBe` False
          message `shouldSatisfy` isInfixOf "redis->client"
          message `shouldSatisfy` isInfixOf "preview="
          message `shouldSatisfy` isInfixOf "MOVED 3999 redis.example:6381"
        _ -> expectationFailure $ "unexpected traffic log output: " <> show observed

commandFrame :: [BS.ByteString] -> RespData
commandFrame = RespArray . fmap RespBulkString

encodeFrame :: RespData -> BS.ByteString
encodeFrame = LBS.toStrict . Builder.toLazyByteString . encode

loggingNodeAddress :: NodeAddress
loggingNodeAddress = NodeAddress "redis.example" 6381

pingFrame :: BS.ByteString
pingFrame = encodeFrame $ commandFrame ["PING"]

movedFrame :: BS.ByteString
movedFrame = "-MOVED 3999 redis.example:6381\r\n"

captureTrafficLogs :: PinnedProxyLogMode -> String -> BS.ByteString -> IO [PinnedProxyLogEntry]
captureTrafficLogs mode direction payload = do
  observed <- newIORef []
  emitPinnedProxyTrafficLog
    mode
    (\entry -> modifyIORef' observed (<> [entry]))
    loggingNodeAddress
    direction
    payload
  readIORef observed

streamedBlob :: [BS.ByteString] -> BS.ByteString
streamedBlob chunks =
  "$?\r\n" <> foldMap chunk chunks <> ";0\r\n"
  where
    chunk bytes = ";" <> BS8.pack (show $ BS.length bytes) <> "\r\n" <> bytes <> "\r\n"

assertPinnedResponseAcrossSplits :: BS.ByteString -> BS.ByteString -> Expectation
assertPinnedResponseAcrossSplits wire expected =
  forM_ [1 .. BS.length wire - 1] $ \splitAt' ->
    (splitAt', framing [BS.take splitAt' wire, BS.drop splitAt' wire])
      `shouldBe` (splitAt', Forwarded expected True)

-- | What the pinned proxy did with a sequence of chunks: the bytes it
-- forwarded and whether it holds no partial frame, or how it stopped.
data PinnedOutcome
  = Forwarded BS.ByteString Bool
  | LimitExceeded BS.ByteString
  | Malformed BS.ByteString
  deriving (Eq, Show)

-- | Feed chunks in order, with the given requests awaiting replies; returns
-- the outcome and how many requests were answered.
pinnedWith :: PinnedResponseState -> [PinnedRequest] -> [BS.ByteString] -> (PinnedOutcome, Int)
pinnedWith = go BS.empty 0
  where
    go output answered state requests [] =
      (Forwarded output (pinnedResponseIdle state), answered)
    go output answered state requests (chunk : rest) =
      case parsePinnedResponses requests state chunk of
        (PinnedResponses forwarded next, count) ->
          go (output <> forwarded) (answered + count) next (drop count requests) rest
        (PinnedResponseLimitExceeded forwarded, count) ->
          (LimitExceeded (output <> forwarded), answered + count)
        (PinnedResponseMalformed forwarded, count) ->
          (Malformed (output <> forwarded), answered + count)

pinned :: [PinnedRequest] -> [BS.ByteString] -> (PinnedOutcome, Int)
pinned = pinnedWith initialPinnedResponseState

-- | Framing with no tracked requests: only MOVED/ASK are rewritten.
framing :: [BS.ByteString] -> PinnedOutcome
framing = fst . pinned []

framingWithLimit :: Int -> [BS.ByteString] -> PinnedOutcome
framingWithLimit limit = fst . pinnedWith (pinnedResponseStateWithLimit limit) []
