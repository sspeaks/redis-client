module FlushConfirmation
  ( canonicalFlushTarget
  , nonInteractiveConfirmation
  , interactiveConfirmation
  , confirmFlush
  ) where

import           Data.Char  (isSpace, toLower)
import           Data.List  (dropWhileEnd)
import           Data.Maybe (fromMaybe)
import           System.IO  (hFlush, hIsTerminalDevice, isEOF, stdin, stdout)

canonicalFlushTarget :: String -> Maybe Int -> Bool -> Bool -> String
canonicalFlushTarget host port tls cluster =
  scheme ++ "://" ++ bracketIPv6 host ++ ":" ++ show effectivePort
    ++ "?tls=" ++ (if tls then "true" else "false") ++ "&scope=" ++ scope
  where
    scheme = if cluster then "redis+cluster" else "redis"
    effectivePort = fromMaybe (if tls then 6380 else 6379) port
    scope = if cluster then "all-primaries" else "single-node"

    bracketIPv6 value
      | ':' `elem` value && not ('[' `elem` value) = "[" ++ value ++ "]"
      | otherwise = value

-- | Without a terminal there is no one to ask, so a flush needs
-- @--force-flush@.
nonInteractiveConfirmation :: Bool -> String -> Either String ()
nonInteractiveConfirmation forced target
  | forced = Right ()
  | otherwise =
      Left $ "Refusing to flush " ++ target
        ++ ": stdin is not a terminal, so there is no one to confirm."
        ++ " Pass --force-flush to flush without a prompt."

-- | Only an explicit @y@ or @yes@ (any case) confirms; EOF, an empty answer
-- and anything else cancel.
interactiveConfirmation :: Maybe String -> String -> Either String ()
interactiveConfirmation response target =
  case map toLower . trim <$> response of
    Just answer | answer `elem` ["y", "yes"] -> Right ()
    _ -> Left $ "Flush cancelled; nothing was sent to " ++ target ++ "."
  where
    trim = dropWhileEnd isSpace . dropWhile isSpace

-- | Ask before a flush. @--force-flush@ skips the prompt.
confirmFlush :: Bool -> String -> IO (Either String ())
confirmFlush forced target
  | forced = pure (Right ())
  | otherwise = do
      isTTY <- hIsTerminalDevice stdin
      if isTTY
        then do
          putStr $ "DANGER: --flush will issue FLUSHALL against " ++ target ++ ". Continue? [y/N] "
          hFlush stdout
          eof <- isEOF
          response <- if eof then pure Nothing else Just <$> getLine
          pure $ interactiveConfirmation response target
        else pure $ nonInteractiveConfirmation False target
