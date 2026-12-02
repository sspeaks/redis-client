{-# LANGUAGE DataKinds #-}

module AppConfig
  ( RunState (..)
  , defaultRunState
  , resolveRunStateCredentials
  , plaintextAuthenticationPolicy
  , enforcePlaintextAuthenticationPolicy
  , warnIfInsecurePlaintextAuthentication
  , runStateAuthentication
  , runCommandsAgainstTLSHost
  , runCommandsAgainstPlaintextHost
  ) where

import           Control.Exception               (bracket, throwIO)
import           CredentialConfig                (resolveRedisPassword)
import qualified Data.ByteString                 as BS
import qualified Data.ByteString.Char8           as BS8
import           Data.Maybe                      (fromMaybe)
import           Database.Redis.Client           (Client (..),
                                                  ConnectionStatus (..),
                                                  PlainTextClient, TLSClient)
import           Database.Redis.Cluster          (NodeAddress (..))
import           Database.Redis.Cluster.Client   (ClusterAuthentication (..))
import           Database.Redis.Command          (RedisClientError (..),
                                                  RedisCommandClient,
                                                  runRedisCommandClient)
import           Database.Redis.Command.Internal (ClientState (..))
import           Database.Redis.Connector        (clusterPlaintextConnector,
                                                  clusterTLSConnector,
                                                  connectNode)
import           System.IO                       (hPutStrLn, stderr)

data RunState = RunState
  { host                       :: String,
    port                       :: Maybe Int,
    username                   :: String,
    password                   :: String,
    useTLS                     :: Bool,
    allowInsecurePlaintextAuth :: Bool,
    pinnedProxyVerboseTraffic  :: Bool,
    allowHighScaleFill         :: Bool,
    dataGBs                    :: Int,
    flush                      :: Bool,
    forceFlush                 :: Bool,
    serial                     :: Bool,
    numConnections             :: Maybe Int,
    useCluster                 :: Bool,
    tunnelMode                 :: String,
    keySize                    :: Int,
    valueSize                  :: Int,
    pipelineBatchSize          :: Int,
    numProcesses               :: Maybe Int,
    processIndex               :: Maybe Int,
    benchOperation             :: String,
    benchDuration              :: Int,
    muxCount                   :: Int
  }

defaultRunState :: RunState
defaultRunState = RunState
  { host = ""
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
  , numConnections = Just 2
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
  }

resolveRunStateCredentials :: RunState -> IO RunState
resolveRunStateCredentials state = do
  resolvedPassword <- resolveRedisPassword
  pure state {password = resolvedPassword}

plaintextAuthenticationPolicy :: RunState -> Either String (Maybe String)
plaintextAuthenticationPolicy state
  | null (password state) || useTLS state = Right Nothing
  | not (allowInsecurePlaintextAuth state) =
      Left "Refusing to send Redis credentials over plaintext. Enable TLS with --tls, or explicitly acknowledge the risk with --allow-insecure-plaintext-auth."
  | otherwise =
      Right . Just $
        "WARNING: INSECURE PLAINTEXT AUTHENTICATION ENABLED for "
          ++ show (host state)
          ++ ". Redis credentials will be sent unencrypted."

enforcePlaintextAuthenticationPolicy :: RunState -> IO ()
enforcePlaintextAuthenticationPolicy state =
  case plaintextAuthenticationPolicy state of
    Left message -> ioError $ userError message
    Right _      -> pure ()

warnIfInsecurePlaintextAuthentication :: RunState -> IO ()
warnIfInsecurePlaintextAuthentication state =
  case plaintextAuthenticationPolicy state of
    Left message         -> ioError $ userError message
    Right Nothing        -> pure ()
    Right (Just warning) -> hPutStrLn stderr warning

-- | The library authentication for the configured credentials: none without
-- a password, @AUTH password@ for the @default@ user, and
-- @HELLO 2 AUTH user password@ for a named ACL user.
runStateAuthentication :: RunState -> Maybe ClusterAuthentication
runStateAuthentication state
  | null (password state) = Nothing
  | username state == "default" =
      Just $ ClusterPassword $ BS8.pack (password state)
  | otherwise =
      Just $ ClusterACL
        (BS8.pack $ username state)
        (BS8.pack $ password state)

-- | Seconds allowed for connecting, TLS and authentication together.
connectionDeadlineSeconds :: Int
connectionDeadlineSeconds = 300

runCommandsAgainstTLSHost :: RunState -> RedisCommandClient TLSClient a -> IO a
runCommandsAgainstTLSHost st action = do
  bracket (connectTLSHost st) close $ \client ->
    runCommandsOn client action

runCommandsAgainstPlaintextHost :: RunState -> RedisCommandClient PlainTextClient a -> IO a
runCommandsAgainstPlaintextHost st action = do
  enforcePlaintextAuthenticationPolicy st
  bracket (connectPlaintextHost st) close
    $ \client -> runCommandsOn client action

-- | Run a command program on one connection and rethrow its failure. A
-- transport failure rethrows its original cause.
runCommandsOn
  :: (Client client)
  => client 'Connected
  -> RedisCommandClient client a
  -> IO a
runCommandsOn client action =
  runRedisCommandClient (ClientState client BS.empty) action
    >>= either rethrow pure
  where
    rethrow (RedisTransportError cause) = throwIO cause
    rethrow failure                     = throwIO failure

connectTLSHost :: RunState -> IO (TLSClient 'Connected)
connectTLSHost st =
  connectNode connectionDeadlineSeconds (runStateAuthentication st)
    (clusterTLSConnector (host st))
    (NodeAddress (host st) $ fromMaybe 6380 (port st))

connectPlaintextHost :: RunState -> IO (PlainTextClient 'Connected)
connectPlaintextHost st =
  connectNode connectionDeadlineSeconds (runStateAuthentication st)
    clusterPlaintextConnector
    (NodeAddress (host st) $ fromMaybe 6379 (port st))
