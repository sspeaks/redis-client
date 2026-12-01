module Main where

import           Data.List         (isInfixOf)
import           FlushConfirmation
import           Test.Hspec

main :: IO ()
main = hspec $ do
  describe "canonicalFlushTarget" $ do
    it "includes the effective plaintext standalone target and scope" $
      canonicalFlushTarget "localhost" Nothing False False
        `shouldBe` "redis://localhost:6379?tls=false&scope=single-node"

    it "includes the effective TLS cluster target and all-primary scope" $
      canonicalFlushTarget "redis.example" Nothing True True
        `shouldBe` "redis+cluster://redis.example:6380?tls=true&scope=all-primaries"

    it "brackets IPv6 hosts and preserves an explicit port" $
      canonicalFlushTarget "2001:db8::1" (Just 7000) False True
        `shouldBe` "redis+cluster://[2001:db8::1]:7000?tls=false&scope=all-primaries"

  describe "confirmation policy" $ do
    let target = "redis://localhost:6379?tls=false&scope=single-node"

    it "refuses a non-interactive flush without --force-flush" $
      nonInteractiveConfirmation False target `shouldSatisfy` isLeft

    it "names --force-flush when refusing a non-interactive flush" $
      nonInteractiveConfirmation False target
        `shouldSatisfy` either ("--force-flush" `isInfixOf`) (const False)

    it "accepts a non-interactive flush with --force-flush" $
      nonInteractiveConfirmation True target `shouldBe` Right ()

    it "accepts y and yes in any case, ignoring surrounding spaces" $
      mapM_ (\answer -> interactiveConfirmation (Just answer) target `shouldBe` Right ())
        ["y", "Y", "yes", "YES", "Yes", "  y  "]

    it "cancels on EOF, an empty answer, no, or anything else" $
      mapM_ (\answer -> interactiveConfirmation answer target `shouldSatisfy` isLeft)
        [Nothing, Just "", Just "n", Just "no", Just "N", Just "yep", Just target]

isLeft :: Either a b -> Bool
isLeft (Left _) = True
isLeft _        = False
