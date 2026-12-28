module Database.Redis.Client.TLSConfig
  ( tlsInsecureEnvironmentVariable
  , parseTLSVerificationBypass
  , validateServerCertificate
  , validateServerName
  ) where

import qualified Data.ByteString            as BS
import           Data.IP                    (IPv4, fromIPv4)
import           Data.X509                  (AltName (AltNameIP), Certificate,
                                             CertificateChain,
                                             ExtSubjectAltName (..),
                                             HashALG (HashSHA256),
                                             certExtensions, extensionGet)
import           Data.X509.CertificateStore (CertificateStore)
import           Data.X509.Validation       (FailedReason, ServiceID,
                                             ValidationCache,
                                             ValidationHooks (hookValidateName),
                                             defaultChecks, defaultHooks,
                                             validate)
import           Text.Read                  (readMaybe)

tlsInsecureEnvironmentVariable :: String
tlsInsecureEnvironmentVariable = "REDIS_CLIENT_TLS_INSECURE"

parseTLSVerificationBypass :: Maybe String -> Either String Bool
parseTLSVerificationBypass Nothing = Right False
parseTLSVerificationBypass (Just "") = Right False
parseTLSVerificationBypass (Just "0") = Right False
parseTLSVerificationBypass (Just "false") = Right False
parseTLSVerificationBypass (Just "1") = Right True
parseTLSVerificationBypass (Just value) =
  Left $
    tlsInsecureEnvironmentVariable
      ++ " must be exactly 1 to disable TLS certificate verification, or 0, false, or empty to keep verification enabled; received "
      ++ show value
      ++ "."

-- | The standard certificate validation, with 'validateServerName' as its
-- name check.
validateServerCertificate
  :: CertificateStore
  -> ValidationCache
  -> ServiceID
  -> CertificateChain
  -> IO [FailedReason]
validateServerCertificate =
  validate HashSHA256
    defaultHooks {hookValidateName = validateServerName}
    defaultChecks

-- | Check that a certificate is for the given host name or IP address.
--
-- Older versions of @crypton-x509-validation@, such as 1.6, read the IP
-- addresses in a certificate only when it also lists a DNS name, so they refuse
-- a certificate made for an IP address alone. An IPv4 address that the
-- certificate lists is accepted here; every other case is left to the standard
-- check.
validateServerName :: String -> Certificate -> [FailedReason]
validateServerName host certificate
  | Just ip <- readMaybe host
  , listsAddress ip = []
  | otherwise = hookValidateName defaultHooks host certificate
  where
    listsAddress :: IPv4 -> Bool
    listsAddress ip =
      case extensionGet (certExtensions certificate) of
        Just (ExtSubjectAltName names) ->
          AltNameIP (BS.pack $ map fromIntegral $ fromIPv4 ip) `elem` names
        Nothing -> False
