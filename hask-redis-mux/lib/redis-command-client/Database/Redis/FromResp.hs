{-# LANGUAGE OverloadedStrings #-}

-- | Typeclass for converting 'RespData' values into user-chosen Haskell types.
--
-- This module provides 'FromResp' together with a collection of instances for
-- common types so that Redis commands can return typed values instead of raw
-- 'RespData'.
--
-- @since 0.1.0.0
module Database.Redis.FromResp
  ( FromResp (..)
  ) where

import           Data.ByteString           (ByteString)
import qualified Data.ByteString.Char8     as BS8
import           Data.Text                 (Text)
import qualified Data.Text.Encoding        as TE
import           Database.Redis.RedisError (RedisClientError (..))
import           Database.Redis.Resp       (RespData (..))

-- | Convert a 'RespData' value to a Haskell type.
--
-- Redis error replies are always returned as 'RedisServerError'. Other
-- incompatible values are returned as 'RedisConversionError'.
class FromResp a where
  fromResp :: RespData -> Either RedisClientError a

-- | Identity instance – always succeeds.
instance FromResp RespData where
  fromResp :: RespData -> Either RedisClientError RespData
  fromResp = rejectServerError

-- | Extracts the payload of 'RespBulkString' or 'RespSimpleString'.
instance FromResp ByteString where
  fromResp :: RespData -> Either RedisClientError ByteString
  fromResp (RespError message)   = Left $ RedisServerError message
  fromResp (RespBulkString bs)   = Right bs
  fromResp (RespSimpleString bs) = Right bs
  fromResp rd                    = Left (RedisConversionError rd)

-- | 'Nothing' for 'RespNullBulkString', otherwise delegates to the 'ByteString' instance.
instance FromResp (Maybe ByteString) where
  fromResp :: RespData -> Either RedisClientError (Maybe ByteString)
  fromResp RespNullBulkString = Right Nothing
  fromResp rd                 = Just <$> fromResp rd

-- | Extracts 'RespInteger' payload.
instance FromResp Integer where
  fromResp :: RespData -> Either RedisClientError Integer
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp (RespInteger i)     = Right i
  fromResp rd                  = Left (RedisConversionError rd)

-- | Interprets @RespSimpleString \"OK\"@ and @RespInteger 1@ as 'True',
-- @RespInteger 0@ as 'False'.
instance FromResp Bool where
  fromResp :: RespData -> Either RedisClientError Bool
  fromResp (RespError message)     = Left $ RedisServerError message
  fromResp (RespSimpleString "OK") = Right True
  fromResp (RespInteger 1)         = Right True
  fromResp (RespInteger 0)         = Right False
  fromResp rd                      = Left (RedisConversionError rd)

-- | Extracts each element of a 'RespArray' as a 'ByteString'.
instance FromResp [ByteString] where
  fromResp :: RespData -> Either RedisClientError [ByteString]
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp (RespArray xs)      = traverse fromResp xs
  fromResp rd                  = Left (RedisConversionError rd)

-- | Extracts each element of a 'RespArray' as 'RespData'.
instance FromResp [RespData] where
  fromResp :: RespData -> Either RedisClientError [RespData]
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp (RespArray xs)      = Right xs
  fromResp rd                  = Left (RedisConversionError rd)

-- | Discards successful responses without hiding Redis error replies.
instance FromResp () where
  fromResp :: RespData -> Either RedisClientError ()
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp _                   = Right ()

-- | UTF-8 decode a 'ByteString' payload into 'Text'.
instance FromResp Text where
  fromResp :: RespData -> Either RedisClientError Text
  fromResp rd = case fromResp rd of
    Right (bs :: ByteString) -> case TE.decodeUtf8' bs of
      Right t -> Right t
      Left _  -> Left (RedisConversionError rd)
    Left e -> Left e

-- | 'Nothing' for 'RespNullBulkString', otherwise delegates to the 'Text' instance.
instance FromResp (Maybe Text) where
  fromResp :: RespData -> Either RedisClientError (Maybe Text)
  fromResp RespNullBulkString = Right Nothing
  fromResp rd                 = Just <$> fromResp rd

-- | 'Nothing' for 'RespNullBulkString', otherwise delegates to the 'Integer'
-- instance. @ZRANK@ replies this way for a missing member.
instance FromResp (Maybe Integer) where
  fromResp :: RespData -> Either RedisClientError (Maybe Integer)
  fromResp RespNullBulkString = Right Nothing
  fromResp rd                 = Just <$> fromResp rd

-- | Parses a bulk or simple string holding a decimal number, as Redis replies
-- to @INCRBYFLOAT@ and @ZSCORE@. @inf@ and @-inf@ are infinities.
instance FromResp Double where
  fromResp :: RespData -> Either RedisClientError Double
  fromResp rd = case fromResp rd of
    Left err -> Left err
    Right (bs :: ByteString) -> maybe (Left (RedisConversionError rd)) Right (parseDouble bs)

-- | 'Nothing' for 'RespNullBulkString', otherwise delegates to the 'Double' instance.
instance FromResp (Maybe Double) where
  fromResp :: RespData -> Either RedisClientError (Maybe Double)
  fromResp RespNullBulkString = Right Nothing
  fromResp rd                 = Just <$> fromResp rd

-- | Decodes each element of a 'RespArray' with the @Maybe ByteString@
-- instance, as @MGET@ and @HMGET@ reply.
instance FromResp [Maybe ByteString] where
  fromResp :: RespData -> Either RedisClientError [Maybe ByteString]
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp (RespArray xs)      = traverse fromResp xs
  fromResp rd                  = Left (RedisConversionError rd)

-- | Pairs a flat field\/value 'RespArray', as @HGETALL@ replies.
instance FromResp [(ByteString, ByteString)] where
  fromResp :: RespData -> Either RedisClientError [(ByteString, ByteString)]
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp rd@(RespArray xs)   = either (const (Left (RedisConversionError rd))) Right (pairs xs)
    where
      pairs (field : value : rest) = (:) <$> ((,) <$> fromResp field <*> fromResp value) <*> pairs rest
      pairs []                     = Right []
      pairs [_]                    = Left (RedisConversionError rd)
  fromResp rd                  = Left (RedisConversionError rd)

-- | Longitude\/latitude pairs, with 'Nothing' for a missing member, as
-- @GEOPOS@ replies.
instance FromResp [Maybe (Double, Double)] where
  fromResp :: RespData -> Either RedisClientError [Maybe (Double, Double)]
  fromResp (RespError message) = Left $ RedisServerError message
  fromResp rd@(RespArray xs)   = either (const (Left (RedisConversionError rd))) Right (traverse position xs)
    where
      position RespNullBulkString         = Right Nothing
      position (RespArray [lon, lat])     = Just <$> ((,) <$> fromResp lon <*> fromResp lat)
      position other                      = Left (RedisConversionError other)
  fromResp rd                  = Left (RedisConversionError rd)

parseDouble :: ByteString -> Maybe Double
parseDouble bs = case BS8.unpack bs of
  "inf"      -> Just (1 / 0)
  "+inf"     -> Just (1 / 0)
  "-inf"     -> Just (-1 / 0)
  '+' : rest -> readDouble rest
  text       -> readDouble text
  where
    readDouble text = case reads (normalise text) of
      [(value, "")] -> Just value
      _             -> Nothing
    -- 'reads' needs a digit on both sides of the decimal point.
    normalise ('-' : rest) = '-' : normalise rest
    normalise ('.' : rest) = '0' : '.' : rest
    normalise text         = text

rejectServerError :: RespData -> Either RedisClientError RespData
rejectServerError (RespError message) = Left $ RedisServerError message
rejectServerError response            = Right response
