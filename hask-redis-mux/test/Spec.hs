{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import           Control.Monad                    (forM_)
import qualified Data.Attoparsec.ByteString       as StrictParse
import           Data.Attoparsec.ByteString.Char8 (parseOnly)
import qualified Data.ByteString.Builder          as Builder
import qualified Data.ByteString.Char8            as BS8
import qualified Data.ByteString.Lazy             as LBS
import           Data.Either                      (isLeft)
import qualified Data.Map                         as M
import qualified Data.Set                         as S
import           Database.Redis.Command.Internal  (wrapInRay)
import           Database.Redis.Resp
import           Test.Hspec

main :: IO ()
main = hspec $ do
  describe "RESP Encoding" $ do
    it "encodes simple strings correctly" $ do
      Builder.toLazyByteString (encode (RespSimpleString "OK")) `shouldBe` "+OK\r\n"
      Builder.toLazyByteString (encode (RespSimpleString "Hello")) `shouldBe` "+Hello\r\n"

    it "encodes errors correctly" $ do
      Builder.toLazyByteString (encode (RespError "Error message")) `shouldBe` "-Error message\r\n"
      Builder.toLazyByteString (encode (RespError "Another error")) `shouldBe` "-Another error\r\n"

    it "encodes integers correctly" $ do
      Builder.toLazyByteString (encode (RespInteger 123)) `shouldBe` ":123\r\n"
      Builder.toLazyByteString (encode (RespInteger 0)) `shouldBe` ":0\r\n"

    it "encodes bulk strings correctly" $ do
      Builder.toLazyByteString (encode (RespBulkString "foobar")) `shouldBe` "$6\r\nfoobar\r\n"
      Builder.toLazyByteString (encode (RespBulkString "")) `shouldBe` "$0\r\n\r\n"

    it "encodes arrays correctly" $ do
      Builder.toLazyByteString (encode (RespArray [RespSimpleString "foo", RespInteger 42])) `shouldBe` "*2\r\n+foo\r\n:42\r\n"
      Builder.toLazyByteString (encode (RespArray [])) `shouldBe` "*0\r\n"

    it "encodes maps correctly" $ do
      let mapData = M.fromList [(RespSimpleString "first", RespInteger 1), (RespSimpleString "second", RespBulkString "bulkString")]
      Builder.toLazyByteString (encode (RespMap mapData)) `shouldBe` "%2\r\n+first\r\n:1\r\n+second\r\n$10\r\nbulkString\r\n"
      Builder.toLazyByteString (encode (RespMap M.empty)) `shouldBe` "%0\r\n"

    it "encodes sets correctly" $ do
      let setData = S.fromList [RespSimpleString "Hello", RespInteger 5, RespBulkString "im very long"]
      Builder.toLazyByteString (encode (RespSet setData)) `shouldBe` "~3\r\n+Hello\r\n:5\r\n$12\r\nim very long\r\n"
      Builder.toLazyByteString (encode (RespSet S.empty)) `shouldBe` "~0\r\n"

    it "encodes lists of length greater than 10 correctly" $ do
      let longList = RespArray (replicate 11 (RespSimpleString "item"))
      Builder.toLazyByteString (encode longList) `shouldBe` "*11\r\n" <> mconcat (replicate 11 "+item\r\n")

    it "encodes negative integers correctly" $ do
      Builder.toLazyByteString (encode (RespInteger (-1))) `shouldBe` ":-1\r\n"
      Builder.toLazyByteString (encode (RespInteger (-999))) `shouldBe` ":-999\r\n"

    it "encodes null bulk strings correctly" $ do
      Builder.toLazyByteString (encode RespNullBulkString) `shouldBe` "$-1\r\n"

    it "encodes nested arrays correctly" $ do
      let nested = RespArray [RespArray [RespInteger 1, RespInteger 2], RespArray [RespInteger 3]]
      Builder.toLazyByteString (encode nested) `shouldBe` "*2\r\n*2\r\n:1\r\n:2\r\n*1\r\n:3\r\n"

    it "encodes large bulk strings correctly" $ do
      let bigStr = BS8.pack (replicate 1000 'A')
      Builder.toLazyByteString (encode (RespBulkString bigStr)) `shouldBe`
        "$1000\r\n" <> LBS.fromStrict bigStr <> "\r\n"

  describe "Redis Command Encoding" $ do
    it "encodes MGET commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["MGET", "key1", "key2"]))
        `shouldBe` "*3\r\n$4\r\nMGET\r\n$4\r\nkey1\r\n$4\r\nkey2\r\n"

    it "encodes ZADD commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["ZADD", "myzset", "1", "one", "2", "two"]))
        `shouldBe` "*6\r\n$4\r\nZADD\r\n$6\r\nmyzset\r\n$1\r\n1\r\n$3\r\none\r\n$1\r\n2\r\n$3\r\ntwo\r\n"

    it "encodes ZRANGE WITHSCORES commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["ZRANGE", "myzset", "0", "-1", "WITHSCORES"]))
        `shouldBe` "*5\r\n$6\r\nZRANGE\r\n$6\r\nmyzset\r\n$1\r\n0\r\n$2\r\n-1\r\n$10\r\nWITHSCORES\r\n"

    it "encodes DECR commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["DECR", "counter"]))
        `shouldBe` "*2\r\n$4\r\nDECR\r\n$7\r\ncounter\r\n"

    it "encodes PSETEX commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["PSETEX", "temp", "500", "value"]))
        `shouldBe` "*4\r\n$6\r\nPSETEX\r\n$4\r\ntemp\r\n$3\r\n500\r\n$5\r\nvalue\r\n"

    it "encodes HMGET commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["HMGET", "myhash", "field1", "field2"]))
        `shouldBe` "*4\r\n$5\r\nHMGET\r\n$6\r\nmyhash\r\n$6\r\nfield1\r\n$6\r\nfield2\r\n"

    it "encodes HEXISTS commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["HEXISTS", "myhash", "field1"]))
        `shouldBe` "*3\r\n$7\r\nHEXISTS\r\n$6\r\nmyhash\r\n$6\r\nfield1\r\n"

    it "encodes SCARD commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["SCARD", "myset"]))
        `shouldBe` "*2\r\n$5\r\nSCARD\r\n$5\r\nmyset\r\n"

    it "encodes SISMEMBER commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["SISMEMBER", "myset", "one"]))
        `shouldBe` "*3\r\n$9\r\nSISMEMBER\r\n$5\r\nmyset\r\n$3\r\none\r\n"

    it "encodes GEOADD commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEOADD", "locations", "13.361389", "38.115556", "Palermo"]))
        `shouldBe` "*5\r\n$6\r\nGEOADD\r\n$9\r\nlocations\r\n$9\r\n13.361389\r\n$9\r\n38.115556\r\n$7\r\nPalermo\r\n"

    it "encodes GEOHASH commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEOHASH", "locations", "Palermo", "Catania"]))
        `shouldBe` "*4\r\n$7\r\nGEOHASH\r\n$9\r\nlocations\r\n$7\r\nPalermo\r\n$7\r\nCatania\r\n"

    it "encodes GEOSEARCH commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEOSEARCH", "locations", "FROMLONLAT", "13", "38", "BYRADIUS", "50", "KM", "ASC"]))
        `shouldBe` "*9\r\n$9\r\nGEOSEARCH\r\n$9\r\nlocations\r\n$10\r\nFROMLONLAT\r\n$2\r\n13\r\n$2\r\n38\r\n$8\r\nBYRADIUS\r\n$2\r\n50\r\n$2\r\nKM\r\n$3\r\nASC\r\n"

    it "encodes GEODIST commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEODIST", "geo", "Palermo", "Catania", "KM"]))
        `shouldBe` "*5\r\n$7\r\nGEODIST\r\n$3\r\ngeo\r\n$7\r\nPalermo\r\n$7\r\nCatania\r\n$2\r\nKM\r\n"

    it "encodes GEOPOS commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEOPOS", "geo", "Palermo", "Catania"]))
        `shouldBe` "*4\r\n$6\r\nGEOPOS\r\n$3\r\ngeo\r\n$7\r\nPalermo\r\n$7\r\nCatania\r\n"

    it "encodes GEORADIUS commands with flags correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEORADIUS", "geo", "15.0", "37.0", "200.0", "KM", "WITHDIST", "ASC"]))
        `shouldBe` "*8\r\n$9\r\nGEORADIUS\r\n$3\r\ngeo\r\n$4\r\n15.0\r\n$4\r\n37.0\r\n$5\r\n200.0\r\n$2\r\nKM\r\n$8\r\nWITHDIST\r\n$3\r\nASC\r\n"

    it "encodes GEORADIUS_RO commands with flags correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEORADIUS_RO", "geo", "15.0", "37.0", "200.0", "KM", "WITHCOORD"]))
        `shouldBe` "*7\r\n$12\r\nGEORADIUS_RO\r\n$3\r\ngeo\r\n$4\r\n15.0\r\n$4\r\n37.0\r\n$5\r\n200.0\r\n$2\r\nKM\r\n$9\r\nWITHCOORD\r\n"

    it "encodes GEORADIUSBYMEMBER commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEORADIUSBYMEMBER", "geo", "Palermo", "200.0", "KM", "WITHDIST", "DESC"]))
        `shouldBe` "*7\r\n$17\r\nGEORADIUSBYMEMBER\r\n$3\r\ngeo\r\n$7\r\nPalermo\r\n$5\r\n200.0\r\n$2\r\nKM\r\n$8\r\nWITHDIST\r\n$4\r\nDESC\r\n"

    it "encodes GEORADIUSBYMEMBER_RO commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEORADIUSBYMEMBER_RO", "geo", "Palermo", "200.0", "KM", "COUNT", "5", "ANY"]))
        `shouldBe` "*8\r\n$20\r\nGEORADIUSBYMEMBER_RO\r\n$3\r\ngeo\r\n$7\r\nPalermo\r\n$5\r\n200.0\r\n$2\r\nKM\r\n$5\r\nCOUNT\r\n$1\r\n5\r\n$3\r\nANY\r\n"

    it "encodes GEOSEARCHSTORE commands with STOREDIST correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["GEOSEARCHSTORE", "dest", "src", "FROMMEMBER", "Palermo", "BYBOX", "100.0", "200.0", "KM", "DESC", "STOREDIST"]))
        `shouldBe` "*11\r\n$14\r\nGEOSEARCHSTORE\r\n$4\r\ndest\r\n$3\r\nsrc\r\n$10\r\nFROMMEMBER\r\n$7\r\nPalermo\r\n$5\r\nBYBOX\r\n$5\r\n100.0\r\n$5\r\n200.0\r\n$2\r\nKM\r\n$4\r\nDESC\r\n$9\r\nSTOREDIST\r\n"

    it "encodes CLIENT SETINFO commands correctly" $ do
      Builder.toLazyByteString (encode (wrapInRay ["CLIENT", "SETINFO", "LIB-NAME", "redis-client"]))
        `shouldBe` "*4\r\n$6\r\nCLIENT\r\n$7\r\nSETINFO\r\n$8\r\nLIB-NAME\r\n$12\r\nredis-client\r\n"

  describe "RESP Parsing" $ do
    it "parses simple strings correctly" $ do
      parseOnly parseRespData "+OK\r\n" `shouldBe` Right (RespSimpleString "OK")
      parseOnly parseRespData "+Hello\r\n" `shouldBe` Right (RespSimpleString "Hello")

    it "parses errors correctly" $ do
      parseOnly parseRespData "-Error message\r\n" `shouldBe` Right (RespError "Error message")
      parseOnly parseRespData "-Another error\r\n" `shouldBe` Right (RespError "Another error")

    it "parses integers correctly" $ do
      parseOnly parseRespData ":123\r\n" `shouldBe` Right (RespInteger 123)
      parseOnly parseRespData ":0\r\n" `shouldBe` Right (RespInteger 0)

    it "parses bulk strings correctly" $ do
      parseOnly parseRespData "$6\r\nfoobar\r\n" `shouldBe` Right (RespBulkString "foobar")
      parseOnly parseRespData "$0\r\n\r\n" `shouldBe` Right (RespBulkString "")

    it "parses null bulk strings correctly" $ do
      parseOnly parseRespData "$-1\r\n" `shouldBe` Right RespNullBulkString

    it "parses arrays correctly" $ do
      parseOnly parseRespData "*2\r\n+foo\r\n:42\r\n" `shouldBe` Right (RespArray [RespSimpleString "foo", RespInteger 42])
      parseOnly parseRespData "*0\r\n" `shouldBe` Right (RespArray [])

    it "parses maps correctly" $ do
      let mapData = M.fromList [(RespSimpleString "first", RespInteger 1), (RespSimpleString "second", RespBulkString "bulkString")]
      parseOnly parseRespData "%2\r\n+first\r\n:1\r\n+second\r\n$10\r\nbulkString\r\n" `shouldBe` Right (RespMap mapData)
      parseOnly parseRespData "%0\r\n" `shouldBe` Right (RespMap M.empty)

    it "roundtrips empty maps" $ do
      let respMap = RespMap M.empty
          encoded = Builder.toLazyByteString (encode respMap)
      encoded `shouldBe` "%0\r\n"
      parseOnly parseRespData (LBS.toStrict encoded) `shouldBe` Right respMap

    it "roundtrips non-empty maps" $ do
      let respMap = RespMap (M.fromList [(RespSimpleString "key", RespInteger 1)])
          encoded = Builder.toLazyByteString (encode respMap)
      encoded `shouldBe` "%1\r\n+key\r\n:1\r\n"
      parseOnly parseRespData (LBS.toStrict encoded) `shouldBe` Right respMap

    it "roundtrips nested maps" $ do
      let innerMap = RespMap (M.fromList [(RespSimpleString "inner", RespArray [RespInteger 1, RespInteger 2])])
          respMap = RespMap (M.fromList [(RespSimpleString "outer", innerMap)])
          encoded = Builder.toLazyByteString (encode respMap)
      encoded `shouldBe` "%1\r\n+outer\r\n%1\r\n+inner\r\n*2\r\n:1\r\n:2\r\n"
      parseOnly parseRespData (LBS.toStrict encoded) `shouldBe` Right respMap

    it "parses sets correctly" $ do
      let setData = S.fromList [RespSimpleString "Hello", RespInteger 5, RespBulkString "im very long"]
      parseOnly parseRespData "~3\r\n+Hello\r\n:5\r\n$12\r\nim very long\r\n" `shouldBe` Right (RespSet setData)
      parseOnly parseRespData "~0\r\n" `shouldBe` Right (RespSet S.empty)

    it "parses lists of length greater than 10 correctly" $ do
      let longListEncoded = "*11\r\n" <> mconcat (replicate 11 "+item\r\n")
      parseOnly parseRespData (LBS.toStrict longListEncoded) `shouldBe` Right (RespArray (replicate 11 (RespSimpleString "item")))

    it "parses negative integers correctly" $ do
      parseOnly parseRespData ":-1\r\n" `shouldBe` Right (RespInteger (-1))
      parseOnly parseRespData ":-999\r\n" `shouldBe` Right (RespInteger (-999))

    it "parses null bulk strings and roundtrips correctly" $ do
      let encoded = Builder.toLazyByteString (encode RespNullBulkString)
      parseOnly parseRespData (LBS.toStrict encoded) `shouldBe` Right RespNullBulkString

    it "parses nested arrays correctly" $ do
      let nested = RespArray [RespArray [RespInteger 1, RespInteger 2], RespArray [RespInteger 3]]
          encoded = Builder.toLazyByteString (encode nested)
      parseOnly parseRespData (LBS.toStrict encoded) `shouldBe` Right nested

    it "parses empty collections correctly" $ do
      parseOnly parseRespData "*0\r\n" `shouldBe` Right (RespArray [])
      parseOnly parseRespData "%0\r\n" `shouldBe` Right (RespMap M.empty)
      parseOnly parseRespData "~0\r\n" `shouldBe` Right (RespSet S.empty)

    it "fails on incomplete RESP data" $ do
      parseOnly parseRespData "+OK" `shouldSatisfy` isLeft
      parseOnly parseRespData "$6\r\nfoo" `shouldSatisfy` isLeft

  describe "Strict RESP framing" $ do
    it "rejects malformed simple string and error terminators" $ do
      mapM_
        (\input -> parseStrict input `shouldSatisfy` isLeft)
        [ "+OK\n",
          "+OK\rX",
          "+OK\r",
          "-ERR\n",
          "-ERR\rX",
          "-ERR\r"
        ]

    it "rejects malformed integer and bulk string terminators" $ do
      mapM_
        (\input -> parseStrict input `shouldSatisfy` isLeft)
        [ ":1\n",
          ":1\rX",
          ":1\r",
          "$3\nfoo\r\n",
          "$3\rXfoo\r\n",
          "$3\r\nfoo\n",
          "$3\r\nfoo\rX",
          "$3\r\nfoo\r",
          "$-1\n",
          "$-1\rX",
          "$-1\r"
        ]

    it "rejects malformed aggregate length terminators" $ do
      mapM_
        (\input -> parseStrict input `shouldSatisfy` isLeft)
        [ "*0\n",
          "*0\rX",
          "*0\r",
          "~0\n",
          "~0\rX",
          "~0\r",
          "%0\n",
          "%0\rX",
          "%0\r",
          "*1\r\n+OK\n"
        ]

    it "accepts exactly one complete value" $ do
      parseStrict "+OK\r\n" `shouldBe` Right (RespSimpleString "OK")
      parseStrict "+OK\r\ntrailing" `shouldSatisfy` isLeft
      parseStrict "+OK\r\n:1\r\n" `shouldSatisfy` isLeft

    it "preserves valid remainders for incremental parsing" $ do
      case StrictParse.parse parseRespData "+OK\r\n:1\r\n" of
        StrictParse.Done remainder first -> do
          first `shouldBe` RespSimpleString "OK"
          case StrictParse.parse parseRespData remainder of
            StrictParse.Done finalRemainder second -> do
              finalRemainder `shouldBe` ""
              second `shouldBe` RespInteger 1
            _ -> expectationFailure "second concatenated frame did not parse"
        _ -> expectationFailure "first concatenated frame did not parse"

    it "fails immediately when an invalid delimiter byte is available" $ do
      assertImmediateFailure "+OK\n"
      assertImmediateFailure "?unknown type"
      assertImmediateFailure "#t\r\n"
      assertImmediateFailure ":1\rX"
      assertImmediateFailure "$3\r\nfoo\rX"

    it "resumes a truncated CRLF when the missing byte arrives" $ do
      case StrictParse.parse parseRespData "+OK\r" of
        StrictParse.Partial continue ->
          case continue "\n" of
            StrictParse.Done remainder value -> do
              remainder `shouldBe` ""
              value `shouldBe` RespSimpleString "OK"
            _ -> expectationFailure "valid CRLF continuation did not complete"
        _ -> expectationFailure "truncated CRLF was not treated as partial input"

  describe "Incremental decoding" $ do
    it "decodes every RespData frame type split at every byte" $
      assertEverySplit respValueGrammar NoDecodeLimit valueWire (map snd valueSamples)

    it "decodes every RespData frame type fed one byte at a time" $
      feedChunks respValueGrammar NoDecodeLimit (map BS8.singleton (BS8.unpack valueWire))
        `shouldBe` (map snd valueSamples, Right ())

    it "frames every RESP3 type split at every byte with its exact bytes" $
      assertEverySplit respFrameGrammar NoDecodeLimit frameWire frameSamples

    it "rejects RESP3 values outside RespData in the value grammar without waiting" $
      forM_ resp3OnlySamples $ \wire ->
        case decodeStep respValueGrammar NoDecodeLimit wire of
          DecodeFailed (DecodeMalformed _) -> pure ()
          DecodeFailed err -> expectationFailure (show wire <> " failed with " <> show err)
          DecodeDone value _ -> expectationFailure (show wire <> " decoded as " <> show value)
          DecodeMore _ -> expectationFailure (show wire <> " waited for more input")

    it "reports an unknown type byte with the bytes from it on, after earlier frames" $ do
      let wire = "+OK\r\n?bad\r\n+later\r\n"
      feedChunks respValueGrammar NoDecodeLimit [wire]
        `shouldBe` ([RespSimpleString "OK"], Left (DecodeUnknownType "?bad\r\n+later\r\n"))
      forM_ [1 .. BS8.length wire - 1] $ \splitAt' -> do
        let (frames, result) = feedChunks respFrameGrammar NoDecodeLimit [BS8.take splitAt' wire, BS8.drop splitAt' wire]
        map respFrameBytes frames `shouldBe` ["+OK\r\n"]
        result `shouldSatisfy` either isUnknownType (const False)

    it "reports an unknown type byte inside an aggregate as malformed" $
      snd (feedChunks respFrameGrammar NoDecodeLimit ["*2\r\n:1\r\n?x\r\n"])
        `shouldSatisfy` either isMalformed (const False)

    it "accepts a frame of exactly the limit and rejects one byte more at every split" $
      forM_ (map fst valueSamples <> resp3OnlySamples) $ \wire -> do
        let size = BS8.length wire
        forM_ [0 .. size] $ \splitAt' -> do
          let chunks = [BS8.take splitAt' wire, BS8.drop splitAt' wire]
          snd (feedChunks respFrameGrammar (MaxFrameBytes size) chunks)
            `shouldBe` Right ()
          snd (feedChunks respFrameGrammar (MaxFrameBytes (size - 1)) chunks)
            `shouldBe` Left (DecodeLimitExceeded (size - 1))

    it "rejects an incomplete frame as soon as it holds more than the limit" $ do
      let decoder = newDecoder respValueGrammar (MaxFrameBytes 8)
          wire = "$10\r\n0123456789\r\n"
      either Just (const Nothing) (snd (feedDecoder decoder (BS8.take 8 wire)))
        `shouldBe` Nothing
      either Just (const Nothing) (snd (feedDecoder decoder (BS8.take 9 wire)))
        `shouldBe` Just (DecodeLimitExceeded 8)

    it "reports end of input inside every frame type and accepts it between frames" $
      forM_ (map fst valueSamples <> resp3OnlySamples) $ \wire ->
        forM_ [0 .. BS8.length wire] $ \splitAt' -> do
          let expected
                | splitAt' == 0 || splitAt' == BS8.length wire = Right ()
                | otherwise = Left DecodeEndOfInput
          snd (feedChunks respFrameGrammar NoDecodeLimit [BS8.take splitAt' wire])
            `shouldBe` expected

    it "reports end of input to a single-frame step fed an empty chunk" $ do
      endOfInput (decodeStep respValueGrammar NoDecodeLimit "")
      endOfInput (decodeStep respValueGrammar NoDecodeLimit "*2\r\n+a\r\n")

    it "returns the frames before a malformed frame and stops there" $ do
      let (frames, result) =
            feedChunks respValueGrammar NoDecodeLimit ["+OK\r\n:1\r\n$3\r\nabcd\r\n+never\r\n"]
      frames `shouldBe` [RespSimpleString "OK", RespInteger 1]
      result `shouldSatisfy` either isMalformed (const False)

    it "keeps a partial frame across an empty chunk" $ do
      let (_, first) = feedDecoder (newDecoder respValueGrammar NoDecodeLimit) "$3\r\nab"
      case first of
        Left err -> expectationFailure (show err)
        Right decoder -> do
          let (none, second) = feedDecoder decoder ""
          none `shouldBe` []
          case second of
            Left err -> expectationFailure (show err)
            Right decoder' ->
              fst (feedDecoder decoder' "c\r\n") `shouldBe` [RespBulkString "abc"]

-- | Wire samples for every 'RespData' constructor.
valueSamples :: [(BS8.ByteString, RespData)]
valueSamples =
  [ ("+OK\r\n", RespSimpleString "OK")
  , ("+\r\n", RespSimpleString "")
  , ("-ERR boom\r\n", RespError "ERR boom")
  , (":-42\r\n", RespInteger (-42))
  , (":12345678901234567890123\r\n", RespInteger 12345678901234567890123)
  , ("$7\r\nfoo\r\n\NUL\255\r\n", RespBulkString "foo\r\n\NUL\255")
  , ("$0\r\n\r\n", RespBulkString "")
  , ("$-1\r\n", RespNullBulkString)
  , ("*0\r\n", RespArray [])
  , ( "*3\r\n+a\r\n:1\r\n*1\r\n$1\r\nb\r\n"
    , RespArray [RespSimpleString "a", RespInteger 1, RespArray [RespBulkString "b"]]
    )
  , ("~2\r\n+a\r\n+b\r\n", RespSet (S.fromList [RespSimpleString "a", RespSimpleString "b"]))
  , ("%1\r\n+k\r\n*1\r\n:1\r\n", RespMap (M.fromList [(RespSimpleString "k", RespArray [RespInteger 1])]))
  ]

valueWire :: BS8.ByteString
valueWire = foldMap fst valueSamples

-- | Complete RESP3 values that 'RespData' cannot represent.
resp3OnlySamples :: [BS8.ByteString]
resp3OnlySamples =
  [ "_\r\n"
  , "#t\r\n"
  , ",1.5\r\n"
  , "(12345678901234567890\r\n"
  , "!3\r\nerr\r\n"
  , "=7\r\ntxt:a\r\n\r\n"
  , ">2\r\n+message\r\n$7\r\npayload\r\n"
  , "|1\r\n+key\r\n#f\r\n"
  , "*-1\r\n"
  , "$?\r\n;2\r\nab\r\n;1\r\n\n\r\n;0\r\n"
  , "*?\r\n:1\r\n$?\r\n;1\r\nx\r\n;0\r\n.\r\n"
  , "~?\r\n.\r\n"
  , "%?\r\n+k\r\n_\r\n.\r\n"
  , ">?\r\n+m\r\n.\r\n"
  , "*2\r\n:1\r\n#f\r\n"
  , "%1\r\n+k\r\n,inf\r\n"
  ]

frameSamples :: [RespFrame]
frameSamples =
  [RespFrame wire (Just value) | (wire, value) <- valueSamples]
    <> [RespFrame wire Nothing | wire <- resp3OnlySamples]

frameWire :: BS8.ByteString
frameWire = foldMap respFrameBytes frameSamples

-- | Feed chunks in order, then end the input.
feedChunks :: RespGrammar a -> DecodeLimit -> [BS8.ByteString] -> ([a], Either DecodeError ())
feedChunks grammar limit = go [] (newDecoder grammar limit)
  where
    go acc decoder [] = (acc, finishDecoder decoder)
    go acc decoder (chunk : rest) =
      case feedDecoder decoder chunk of
        (frames, Right next) -> go (acc <> frames) next rest
        (frames, Left err)   -> (acc <> frames, Left err)

assertEverySplit :: (Eq a, Show a) => RespGrammar a -> DecodeLimit -> BS8.ByteString -> [a] -> Expectation
assertEverySplit grammar limit wire expected =
  forM_ [0 .. BS8.length wire] $ \splitAt' -> do
    let result = feedChunks grammar limit [BS8.take splitAt' wire, BS8.drop splitAt' wire]
    (splitAt', result) `shouldBe` (splitAt', (expected, Right ()))

endOfInput :: DecodeStep a -> Expectation
endOfInput = \case
  DecodeMore continue ->
    case continue "" of
      DecodeFailed DecodeEndOfInput -> pure ()
      _ -> expectationFailure "an empty chunk did not end the input"
  _ -> expectationFailure "decoder did not wait for more input"

isUnknownType :: DecodeError -> Bool
isUnknownType (DecodeUnknownType _) = True
isUnknownType _                     = False

isMalformed :: DecodeError -> Bool
isMalformed (DecodeMalformed _) = True
isMalformed _                   = False

assertImmediateFailure :: BS8.ByteString -> Expectation
assertImmediateFailure input =
  case StrictParse.parse parseRespData input of
    StrictParse.Fail {} -> return ()
    StrictParse.Partial _ -> expectationFailure "malformed delimiter waited for more input"
    StrictParse.Done {} -> expectationFailure "malformed delimiter parsed successfully"
