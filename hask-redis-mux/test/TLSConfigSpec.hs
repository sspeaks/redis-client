{-# LANGUAGE OverloadedStrings #-}

module Main where

import qualified Data.ByteString                 as BS
import           Data.X509
import           Data.X509.Validation            (FailedReason (NameMismatch))
import           Database.Redis.Client.TLSConfig (parseTLSVerificationBypass,
                                                  validateServerName)
import           Test.Hspec

main :: IO ()
main = hspec $ do
  describe "parseTLSVerificationBypass" $ do
    it "enables certificate verification bypass only for exactly 1" $
      parseTLSVerificationBypass (Just "1") `shouldBe` Right True

    mapM_ keepsVerificationEnabled
      [ Nothing
      , Just ""
      , Just "0"
      , Just "false"
      ]

    mapM_ rejectsInvalidValue
      [ "true"
      , "TRUE"
      , "yes"
      , "01"
      , " false "
      ]

  describe "validateServerName" $ do
    let onlyAddress = certificateFor [AltNameIP $ BS.pack [10, 0, 0, 5]]
        both = certificateFor
          [AltNameDNS "redis.test", AltNameIP $ BS.pack [10, 0, 0, 5]]

    it "accepts an IP address the certificate lists, with or without names" $ do
      validateServerName "10.0.0.5" onlyAddress `shouldBe` []
      validateServerName "10.0.0.5" both `shouldBe` []

    it "refuses an IP address the certificate does not list" $ do
      validateServerName "10.0.0.6" onlyAddress `shouldNotBe` []
      validateServerName "10.0.0.6" both `shouldBe` [NameMismatch "10.0.0.6"]
      validateServerName "10.0.0.5" (certificateFor []) `shouldNotBe` []

    it "leaves host names to the standard check" $ do
      validateServerName "redis.test" both `shouldBe` []
      validateServerName "other.test" both
        `shouldBe` [NameMismatch "other.test"]
      validateServerName "other.test" onlyAddress `shouldNotBe` []

-- | A certificate with only the fields the name check reads.
certificateFor :: [AltName] -> Certificate
certificateFor names = Certificate
  { certVersion = 2
  , certSerial = 1
  , certSignatureAlg = SignatureALG HashSHA256 PubKeyALG_RSA
  , certIssuerDN = DistinguishedName []
  , certValidity = error "certValidity is not part of the name check"
  , certSubjectDN = DistinguishedName []
  , certPubKey = PubKeyUnknown [] BS.empty
  , certExtensions = Extensions $
      if null names
        then Nothing
        else Just [extensionEncode False $ ExtSubjectAltName names]
  }

keepsVerificationEnabled :: Maybe String -> Spec
keepsVerificationEnabled value =
  it ("keeps certificate verification enabled for " ++ show value) $
    parseTLSVerificationBypass value `shouldBe` Right False

rejectsInvalidValue :: String -> Spec
rejectsInvalidValue value =
  it ("rejects invalid value " ++ show value) $
    case parseTLSVerificationBypass (Just value) of
      Left message -> do
        message `shouldContain` "REDIS_CLIENT_TLS_INSECURE"
        message `shouldContain` "exactly 1"
      Right _ -> expectationFailure "invalid TLS verification bypass value was accepted"
