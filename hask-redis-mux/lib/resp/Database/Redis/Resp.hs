{-# LANGUAGE BangPatterns      #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Serialization, parsing and incremental decoding for RESP.
--
-- 'RespData' covers RESP2 simple strings, errors, integers, bulk strings
-- (including null bulk strings), and non-null arrays. It also exposes
-- RESP3-shaped maps and sets because Redis commands can return those aggregate
-- forms. It has no constructors for RESP3 session/scalar types such as pushes,
-- attributes, streamed encodings, booleans, doubles, big numbers, bulk errors,
-- verbatim strings, or module-specific replies.
--
-- One grammar frames every RESP3 type. 'respValueGrammar' (and
-- 'parseRespData') decode it into 'RespData' and reject values outside that
-- subset. 'respFrameGrammar' frames any RESP3 value and returns its original
-- bytes, with a 'RespData' only when the value is inside the subset; protocol
-- adapters use it to forward values they do not interpret byte-for-byte.
--
-- Incremental decoding is owned here: 'decodeStep' decodes one frame and
-- 'Decoder' drains every complete frame from a stream of chunks. Both take an
-- explicit 'DecodeLimit', report the end of input explicitly, and fail with a
-- single 'DecodeError' that callers map into their own error types.
--
-- @since 0.1.0.0
module Database.Redis.Resp
  ( RespData (..)
  , Encodable (..)
  , parseRespData
  , parseStrict
    -- * Incremental decoding
  , RespGrammar
  , respValueGrammar
  , RespFrame (..)
  , respFrameGrammar
  , DecodeLimit (..)
  , DecodeError (..)
  , renderDecodeError
  , DecodeStep (..)
  , decodeStep
  , Decoder
  , newDecoder
  , feedDecoder
  , finishDecoder
  ) where

import           Control.Applicative              ((<|>))
import           Control.Monad                    (replicateM_, void)
import qualified Data.Attoparsec.ByteString       as StrictParse
import qualified Data.Attoparsec.ByteString.Char8 as Char8
import           Data.ByteString                  (ByteString)
import qualified Data.ByteString                  as BS
import qualified Data.ByteString.Builder          as Builder
import qualified Data.ByteString.Char8            as BS8
import qualified Data.ByteString.Unsafe           as BSU
import           Data.List                        (intercalate)
import qualified Data.Map                         as M
import qualified Data.Set                         as S
import           Data.Word                        (Word8)

-- | A value in the RESP wire protocol. Each constructor corresponds to a RESP type prefix.
data RespData where
  RespSimpleString :: !ByteString -> RespData
  RespError :: !ByteString -> RespData
  RespInteger :: !Integer -> RespData
  RespBulkString :: !ByteString -> RespData
  RespNullBulkString :: RespData
  RespArray :: ![RespData] -> RespData
  RespMap :: !(M.Map RespData RespData) -> RespData
  RespSet :: !(S.Set RespData) -> RespData
  deriving (Eq, Ord)

instance Show RespData where
  show :: RespData -> String
  show = BS8.unpack . byteShow

byteShow :: RespData -> ByteString
byteShow (RespSimpleString !s) = s
byteShow (RespError !s) = "ERROR: " <> s
byteShow (RespInteger !i) = BS8.pack . show $ i
byteShow (RespBulkString !s) = s
byteShow RespNullBulkString = "NULL"
byteShow (RespArray !xs) = BS8.intercalate "\n" (map byteShow xs)
byteShow (RespSet !s) = BS8.intercalate "\n" (map byteShow (S.toList s))
byteShow (RespMap !m) = BS8.intercalate "\n" (map showPair (M.toList m))
  where
    showPair (k, v) = byteShow k <> ": " <> byteShow v

-- | Types that can be serialized to the RESP wire format.
class Encodable a where
  encode :: a -> Builder.Builder

instance Encodable RespData where
  encode :: RespData -> Builder.Builder
  encode (RespSimpleString !s) = Builder.char8 '+' <> Builder.byteString s <> Builder.byteString "\r\n"
  encode (RespError !s) = Builder.char8 '-' <> Builder.byteString s <> Builder.byteString "\r\n"
  encode (RespInteger !i) = Builder.char8 ':' <> Builder.integerDec i <> Builder.byteString "\r\n"
  encode (RespBulkString !s) = Builder.char8 '$' <> Builder.intDec (BS8.length s) <> Builder.byteString "\r\n" <> Builder.byteString s <> Builder.byteString "\r\n"
  encode RespNullBulkString = Builder.byteString "$-1\r\n"
  encode (RespArray !xs) = Builder.char8 '*' <> Builder.intDec (length xs) <> Builder.byteString "\r\n" <> foldMap encode xs
  encode (RespSet !s) = Builder.char8 '~' <> Builder.intDec (S.size s) <> Builder.byteString "\r\n" <> foldMap encode (S.toList s)
  encode (RespMap !m) = Builder.char8 '%' <> Builder.intDec (M.size m) <> Builder.byteString "\r\n" <> foldMap encodePair (M.toList m)
    where
      encodePair (k, v) = encode k <> encode v

-- ---------------------------------------------------------------------------
-- Grammar
-- ---------------------------------------------------------------------------

-- | Every RESP3 type, keyed by its prefix byte. This is the only prefix table.
data RespType
  = TypeSimpleString
  | TypeError
  | TypeInteger
  | TypeBulkString
  | TypeArray
  | TypeSet
  | TypeMap
  | TypeNull
  | TypeBoolean
  | TypeDouble
  | TypeBigNumber
  | TypeBulkError
  | TypeVerbatimString
  | TypePush
  | TypeAttribute

respType :: Word8 -> Maybe RespType
respType = \case
  43  -> Just TypeSimpleString   -- '+'
  45  -> Just TypeError          -- '-'
  58  -> Just TypeInteger        -- ':'
  36  -> Just TypeBulkString     -- '$'
  42  -> Just TypeArray          -- '*'
  126 -> Just TypeSet            -- '~'
  37  -> Just TypeMap            -- '%'
  95  -> Just TypeNull           -- '_'
  35  -> Just TypeBoolean        -- '#'
  44  -> Just TypeDouble         -- ','
  40  -> Just TypeBigNumber      -- '('
  33  -> Just TypeBulkError      -- '!'
  61  -> Just TypeVerbatimString -- '='
  62  -> Just TypePush           -- '>'
  124 -> Just TypeAttribute      -- '|'
  _   -> Nothing
{-# INLINE respType #-}

-- | What the grammar builds from each value. 'buildOther' receives the parser
-- that frames a value 'RespData' cannot represent: the value decoder fails
-- without running it, the frame decoder runs it and skips the value.
class RespBuild r where
  buildSimpleString   :: ByteString -> r
  buildError          :: ByteString -> r
  buildInteger        :: Integer -> r
  buildBulkString     :: ByteString -> r
  buildNullBulkString :: r
  buildArray          :: [r] -> r
  buildSet            :: [r] -> r
  buildMap            :: [(r, r)] -> r
  buildOther          :: String -> StrictParse.Parser () -> StrictParse.Parser r

instance RespBuild RespData where
  buildSimpleString = RespSimpleString
  {-# INLINE buildSimpleString #-}
  buildError = RespError
  {-# INLINE buildError #-}
  buildInteger = RespInteger
  {-# INLINE buildInteger #-}
  buildBulkString = RespBulkString
  {-# INLINE buildBulkString #-}
  buildNullBulkString = RespNullBulkString
  {-# INLINE buildNullBulkString #-}
  buildArray = RespArray
  {-# INLINE buildArray #-}
  buildSet = RespSet . S.fromList
  {-# INLINE buildSet #-}
  buildMap = RespMap . M.fromList
  {-# INLINE buildMap #-}
  buildOther what _ = fail (what <> " is not supported by RespData")
  {-# INLINE buildOther #-}

-- | A framed value: 'Nothing' when it is outside 'RespData'.
instance RespBuild (Maybe RespData) where
  buildSimpleString = Just . RespSimpleString
  buildError = Just . RespError
  buildInteger = Just . RespInteger
  buildBulkString = Just . RespBulkString
  buildNullBulkString = Just RespNullBulkString
  buildArray = fmap RespArray . sequence
  buildSet = fmap (RespSet . S.fromList) . sequence
  buildMap = fmap (RespMap . M.fromList) . traverse (\(k, v) -> (,) <$> k <*> v)
  buildOther _ skip = Nothing <$ skip

-- | The RESP3 grammar for one value. It is inlined, like 'decodeStep', so the
-- value decoder compiles to direct 'RespData' construction at each call site;
-- an out-of-line continuation-passing call costs several times more per frame.
-- Length headers are tried before the rarer null and streamed forms because a
-- lookahead byte costs more than backtracking on those forms.
respValue :: RespBuild r => StrictParse.Parser r
respValue =
  StrictParse.anyWord8 >>= \prefix ->
    case respType prefix of
      Just kind -> respTyped kind
      Nothing   -> fail ("unknown RESP type byte " <> show (BS.singleton prefix))
{-# INLINE respValue #-}

respTyped :: RespBuild r => RespType -> StrictParse.Parser r
respTyped = \case
  TypeSimpleString -> parseSimpleString
  TypeError -> parseErrorLine
  TypeInteger -> parseInteger
  TypeBulkString -> parseBulkString
  TypeArray -> parseAggregate "RESP3 null or streamed array" parseArray
  TypeSet -> parseAggregate "RESP3 null or streamed set" parseSet
  TypeMap -> parseAggregate "RESP3 null or streamed map" parseMap
  TypeNull -> buildOther "RESP3 null" crlf
  TypeBoolean -> buildOther "RESP3 boolean" (StrictParse.anyWord8 >> crlf)
  TypeDouble -> buildOther "RESP3 double" (void line)
  TypeBigNumber -> buildOther "RESP3 big number" (void line)
  TypeBulkError -> buildOther "RESP3 bulk error" skipBlobOrStream
  TypeVerbatimString -> buildOther "RESP3 verbatim string" skipBlobOrStream
  TypePush -> buildOther "RESP3 push" (skipAggregate 1)
  TypeAttribute -> buildOther "RESP3 attribute" (skipAggregate 2)
{-# INLINE respTyped #-}

parseSimpleString :: RespBuild r => StrictParse.Parser r
parseSimpleString = do
  !s <- line
  pure $! buildSimpleString s
{-# INLINE parseSimpleString #-}

parseErrorLine :: RespBuild r => StrictParse.Parser r
parseErrorLine = do
  !s <- line
  pure $! buildError s
{-# INLINE parseErrorLine #-}

parseInteger :: RespBuild r => StrictParse.Parser r
parseInteger = do
  !i <- Char8.signed Char8.decimal
  crlf
  pure $! buildInteger i
{-# INLINE parseInteger #-}

parseBulkString :: RespBuild r => StrictParse.Parser r
parseBulkString =
  ( do
      !len <- Char8.decimal
      crlf
      !s <- StrictParse.take len
      crlf
      pure $! buildBulkString s
  ) <|> (nullLength >> (pure $! buildNullBulkString))
    <|> buildOther "RESP3 streamed string" skipStreamedBlob
{-# INLINE parseBulkString #-}

-- | A 'RespData' aggregate, or a null or streamed one, which 'RespData'
-- cannot represent.
parseAggregate :: RespBuild r => String -> (Int -> StrictParse.Parser r) -> StrictParse.Parser r
parseAggregate what build =
  ( do
      !len <- Char8.decimal
      crlf
      build len
  ) <|> buildOther what (skipStreamedValues <|> nullLength)
{-# INLINE parseAggregate #-}

parseArray :: RespBuild r => Int -> StrictParse.Parser r
parseArray len = do
  !xs <- StrictParse.count len respValue
  pure $! buildArray xs
{-# INLINABLE parseArray #-}

parseSet :: RespBuild r => Int -> StrictParse.Parser r
parseSet len = do
  !xs <- StrictParse.count len respValue
  pure $! buildSet xs
{-# INLINABLE parseSet #-}

parseMap :: RespBuild r => Int -> StrictParse.Parser r
parseMap len = do
  !pairs <- StrictParse.count len ((,) <$> respValue <*> respValue)
  pure $! buildMap pairs
{-# INLINABLE parseMap #-}

-- | Frame any RESP3 value without building it.
skipValue :: StrictParse.Parser ()
skipValue = void (respValue :: StrictParse.Parser (Maybe RespData))

skipAggregate :: Int -> StrictParse.Parser ()
skipAggregate valuesPerEntry =
  StrictParse.peekWord8' >>= \case
    63 -> skipStreamedValues
    _ -> do
      len <- Char8.signed Char8.decimal
      crlf
      if len == (-1)
        then pure ()
        else if len < 0
          then fail "invalid RESP aggregate length"
          else if len > maxBound `div` valuesPerEntry
            then fail "RESP aggregate length overflow"
            else replicateM_ (len * valuesPerEntry) skipValue

skipBlobOrStream :: StrictParse.Parser ()
skipBlobOrStream =
  StrictParse.peekWord8' >>= \case
    63 -> skipStreamedBlob
    _ -> do
      len <- Char8.signed Char8.decimal
      crlf
      if len == (-1)
        then pure ()
        else if len < 0
          then fail "invalid RESP bulk length"
          else StrictParse.take len >> crlf

nullLength :: StrictParse.Parser ()
nullLength = StrictParse.word8 45 >> StrictParse.word8 49 >> crlf

skipStreamedBlob :: StrictParse.Parser ()
skipStreamedBlob = StrictParse.word8 63 >> crlf >> chunks
  where
    chunks = do
      _ <- StrictParse.word8 59
      len <- Char8.decimal
      crlf
      if len == 0
        then pure ()
        else StrictParse.take len >> crlf >> chunks

skipStreamedValues :: StrictParse.Parser ()
skipStreamedValues = StrictParse.word8 63 >> crlf >> go
  where
    go =
      StrictParse.peekWord8' >>= \case
        46 -> StrictParse.word8 46 >> crlf
        _  -> skipValue >> go

line :: StrictParse.Parser ByteString
line = do
  !s <- StrictParse.takeTill (\c -> c == 13 || c == 10)
  crlf
  pure s
{-# INLINE line #-}

crlf :: StrictParse.Parser ()
crlf = StrictParse.word8 13 >> void (StrictParse.word8 10)
{-# INLINE crlf #-}

-- | Attoparsec parser for a single RESP value. Can be composed with other parsers
-- or used with 'parseStrict' for one-shot parsing. It fails, without waiting
-- for more input, on a RESP3 value 'RespData' cannot represent and on an
-- unknown type byte.
parseRespData :: Char8.Parser RespData
parseRespData = respValue
{-# INLINE parseRespData #-}

-- | Parse exactly one complete RESP value with no trailing bytes.
parseStrict :: BS8.ByteString -> Either String RespData
parseStrict = StrictParse.parseOnly (parseRespData <* StrictParse.endOfInput)

-- ---------------------------------------------------------------------------
-- Incremental decoding
-- ---------------------------------------------------------------------------

-- | What a decoder produces from each top-level frame.
newtype RespGrammar a = RespGrammar (StrictParse.Parser a)

-- | Decode each frame into 'RespData'. RESP3 values outside 'RespData' are
-- 'DecodeMalformed'.
respValueGrammar :: RespGrammar RespData
respValueGrammar = RespGrammar parseRespData
{-# INLINE respValueGrammar #-}

-- | One complete RESP3 frame: its exact wire bytes and, when the value is
-- inside 'RespData', the decoded value.
data RespFrame = RespFrame
  { respFrameBytes :: !ByteString
  , respFrameValue :: !(Maybe RespData)
  }
  deriving (Eq, Show)

-- | Frame every RESP3 value, including pushes, attributes and streamed
-- encodings, keeping its original bytes.
respFrameGrammar :: RespGrammar RespFrame
respFrameGrammar = RespGrammar $ do
  (bytes, value) <- StrictParse.match respValue
  pure $! RespFrame bytes value

-- | The most bytes one top-level frame may occupy on the wire.
data DecodeLimit
  = NoDecodeLimit
  | MaxFrameBytes !Int
  deriving (Eq, Show)

limitBytes :: DecodeLimit -> Int
limitBytes NoDecodeLimit         = maxBound
limitBytes (MaxFrameBytes bytes) = bytes

-- | Why decoding stopped. A decoder that has failed must not be fed again:
-- bytes after a failed frame are not frame boundaries.
data DecodeError
  = DecodeMalformed !String
    -- ^ The bytes break the RESP grammar, or the value is outside what the
    -- grammar decodes.
  | DecodeUnknownType !ByteString
    -- ^ A frame starts with a byte that is not a RESP type. Carries the input
    -- from that byte on, as far as it has been received, so a caller that
    -- tolerates non-RESP lines can resynchronize.
  | DecodeLimitExceeded !Int
    -- ^ The frame is larger than the given 'MaxFrameBytes'.
  | DecodeEndOfInput
    -- ^ The input ended before the frame was complete.
  deriving (Eq, Show)

-- | A one-line description of a 'DecodeError'.
renderDecodeError :: DecodeError -> String
renderDecodeError = \case
  DecodeMalformed message -> "malformed RESP: " <> message
  DecodeUnknownType bytes ->
    "invalid RESP data type: " <> show (BS.take 32 bytes)
  DecodeLimitExceeded limit -> "RESP frame exceeds " <> show limit <> " byte limit"
  DecodeEndOfInput -> "input ended inside a RESP frame"

-- | The result of decoding one frame.
data DecodeStep a
  = DecodeDone !a !ByteString
    -- ^ The frame and the input after it.
  | DecodeMore !(ByteString -> DecodeStep a)
    -- ^ More input is needed. Feeding an empty chunk means the input has
    -- ended and gives 'DecodeEndOfInput'.
  | DecodeFailed !DecodeError

-- | Decode one frame from the start of the input. Inlined so the grammar is
-- inlined into the caller's decoding loop.
decodeStep :: RespGrammar a -> DecodeLimit -> ByteString -> DecodeStep a
decodeStep (RespGrammar parser) limit = start
  where
    !maxBytes = limitBytes limit

    start input
      | BS.null input = DecodeMore firstChunk
      | Nothing <- respType (BSU.unsafeHead input) = DecodeFailed (DecodeUnknownType input)
      | otherwise = step (BS.length input) (StrictParse.parse parser input)

    firstChunk chunk
      | BS.null chunk = DecodeFailed DecodeEndOfInput
      | otherwise = start chunk

    step !fed = \case
      StrictParse.Done rest value
        | fed - BS.length rest > maxBytes -> DecodeFailed (DecodeLimitExceeded maxBytes)
        | otherwise -> DecodeDone value rest
      StrictParse.Partial continue
        | fed > maxBytes -> DecodeFailed (DecodeLimitExceeded maxBytes)
        | otherwise -> DecodeMore $ \chunk ->
            if BS.null chunk
              then DecodeFailed DecodeEndOfInput
              else step (fed + BS.length chunk) (continue chunk)
      StrictParse.Fail _ contexts message ->
        DecodeFailed (DecodeMalformed (intercalate ", " (contexts <> [message])))
{-# INLINE decodeStep #-}

-- | Decoding state for a stream of chunks: the grammar, the limit and any
-- partly received frame.
data Decoder a = Decoder !(RespGrammar a) !DecodeLimit !(Maybe (ByteString -> DecodeStep a))

-- | A decoder at a frame boundary.
newDecoder :: RespGrammar a -> DecodeLimit -> Decoder a
newDecoder grammar' limit = Decoder grammar' limit Nothing

-- | Feed one chunk and return every frame it completes, in wire order, with
-- the decoder for the next chunk. On failure the frames completed before the
-- failed frame are still returned. An empty chunk changes nothing; use
-- 'finishDecoder' at the end of input.
feedDecoder :: Decoder a -> ByteString -> ([a], Either DecodeError (Decoder a))
feedDecoder decoder@(Decoder grammar' limit pending) chunk
  | BS.null chunk = ([], Right decoder)
  | otherwise = go [] (maybe (decodeStep grammar' limit) id pending chunk)
  where
    go acc = \case
      DecodeDone value rest
        | BS.null rest -> (reverse (value : acc), Right (newDecoder grammar' limit))
        | otherwise -> go (value : acc) (decodeStep grammar' limit rest)
      DecodeMore continue -> (reverse acc, Right (Decoder grammar' limit (Just continue)))
      DecodeFailed err -> (reverse acc, Left err)

-- | End the input: succeeds at a frame boundary, and fails with
-- 'DecodeEndOfInput' when a frame is partly received.
finishDecoder :: Decoder a -> Either DecodeError ()
finishDecoder (Decoder _ _ Nothing)  = Right ()
finishDecoder (Decoder _ _ (Just _)) = Left DecodeEndOfInput
