{-# LANGUAGE CPP               #-}
{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE GADTs             #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           AppConfig                     (RunState (..), defaultRunState)
import           ClusterSetup                  (createClusterClientFromState,
                                                createClusterClientFromStateWithMuxCount)
import           Control.Concurrent            (threadDelay)
import           Control.Exception             (SomeException, fromException,
                                                try)
import           Control.Monad.IO.Class        (liftIO)
import           Data.ByteString               (ByteString)
import qualified Data.ByteString               as BS
import qualified Data.ByteString.Builder       as Builder
import qualified Data.ByteString.Char8         as BS8
import qualified Data.ByteString.Lazy          as LBS
import           Data.IORef                    (IORef, atomicModifyIORef',
                                                newIORef, readIORef)
import           Database.Redis.Client         (Client (..),
                                                ConnectionStatus (..))
import           Database.Redis.Cluster        (NodeAddress (..))
import           Database.Redis.Cluster.Client (ClusterAuthenticationException (..),
                                                ClusterClient,
                                                closeClusterClient)
import           Database.Redis.Command        (encodeCommandBuilder)
import           Database.Redis.Resp           (Encodable (encode),
                                                RespData (..))
import           System.Timeout                (timeout)
import           Test.Hspec

-- | A fake transport that records what is sent, replies from a script, and
-- counts graceful closes and aborts.
data SetupClient (status :: ConnectionStatus) where
  SetupConnected
    :: !(IORef ByteString)
    -> !(IORef [ByteString])
    -> !(IORef Int)
    -> !(IORef Int)
    -> SetupClient 'Connected

instance Client SetupClient where
  connect = error "SetupClient: connect not supported"
  close (SetupConnected _ _ closes _) =
    liftIO $ atomicModifyIORef' closes $ \count -> (count + 1, ())
  abort (SetupConnected _ _ _ aborts) =
    liftIO $ atomicModifyIORef' aborts $ \count -> (count + 1, ())
  send (SetupConnected sent _ _ _) lbs =
    liftIO $ atomicModifyIORef' sent $ \old ->
      (old <> LBS.toStrict lbs, ())
  receive (SetupConnected _ responses _ _) =
    liftIO $ receiveNext responses

data SetupRecord = SetupRecord
  { recordSent   :: IORef ByteString
  , recordCloses :: IORef Int
  , recordAborts :: IORef Int
  }

receiveNext :: IORef [ByteString] -> IO ByteString
receiveNext responses = do
  next <- atomicModifyIORef' responses $ \case
    []       -> ([], Nothing)
    (x : xs) -> (xs, Just x)
  case next of
    Just response -> return response
    Nothing       -> threadDelay 1000 >> receiveNext responses

main :: IO ()
main = hspec $ describe "cluster executable setup" $ do
  it "maps the default user to password AUTH before topology discovery" $ do
    (connector, record) <- setupConnector $
      authenticatedReplies (RespSimpleString "OK") <> [validClusterSlots]
    client <- createClusterClientFromState
      (credentialState "default" "password-secret")
      connector
    readIORef (recordSent record) `shouldReturn`
      commandBytes ["AUTH", "password-secret"]
        <> libraryInfoBytes
        <> commandBytes ["CLUSTER", "SLOTS"]
    closeClusterClient client

  it "maps a named ACL user to HELLO 2 AUTH before topology discovery" $ do
    (connector, record) <- setupConnector $
      authenticatedReplies
        (RespArray [RespBulkString "proto", RespInteger 2])
        <> [validClusterSlots]
    client <- createClusterClientFromState
      (credentialState "acl-user" "acl-secret")
      connector
    readIORef (recordSent record) `shouldReturn`
      commandBytes ["HELLO", "2", "AUTH", "acl-user", "acl-secret"]
        <> libraryInfoBytes
        <> commandBytes ["CLUSTER", "SLOTS"]
    closeClusterClient client

  it "keeps unauthenticated cluster construction compatible" $ do
    (connector, record) <- setupConnector [validClusterSlots]
    client <- createClusterClientFromState
      (defaultRunState
        { host = "127.0.0.1"
        , port = Just 6379
        })
      connector
    readIORef (recordSent record) `shouldReturn`
      commandBytes ["CLUSTER", "SLOTS"]
    closeClusterClient client

  mapM_ (\muxCount -> do
    it ("authenticates through the library with " <> show muxCount
          <> " multiplexers per node") $ do
      (connector, record) <- setupConnector $
        authenticatedReplies (RespSimpleString "OK") <> [validClusterSlots]
      client <- createClusterClientFromStateWithMuxCount
        (credentialState "default" "password-secret")
        muxCount
        connector
      readIORef (recordSent record) `shouldReturn`
        commandBytes ["AUTH", "password-secret"]
          <> libraryInfoBytes
          <> commandBytes ["CLUSTER", "SLOTS"]
      closeClusterClient client

    it ("fails fast and aborts the connection once when AUTH is rejected with "
          <> show muxCount <> " multiplexers per node") $ do
      let secret = "rejected-secret"
      (connector, record) <- setupConnector
        [ RespError $ "WRONGPASS " <> secret
        , validClusterSlots
        ]
      outcome <- timeout 5000000 $ try $
        createClusterClientFromStateWithMuxCount
          (credentialState "default" $ BS8.unpack secret)
          muxCount
          connector
        :: IO (Maybe (Either SomeException (ClusterClient SetupClient)))
      case outcome of
        Nothing -> expectationFailure "rejected AUTH did not fail fast"
        Just (Right client) -> do
          closeClusterClient client
          expectationFailure "rejected AUTH unexpectedly created a client"
        Just (Left err) -> do
          fromException err `shouldBe`
            Just (ClusterAuthenticationFailed seedNode)
          show err `shouldNotContain` BS8.unpack secret
      readIORef (recordSent record) `shouldReturn`
        commandBytes ["AUTH", secret]
      readIORef (recordAborts record) `shouldReturn` 1
      readIORef (recordCloses record) `shouldReturn` 0
    )
    [1, 4 :: Int]

setupConnector
  :: [RespData]
  -> IO (NodeAddress -> IO (SetupClient 'Connected), SetupRecord)
setupConnector responses = do
  sent <- newIORef BS.empty
  encodedResponses <- newIORef $ map encodeResp responses
  closes <- newIORef 0
  aborts <- newIORef 0
  return
    ( const $ return $ SetupConnected sent encodedResponses closes aborts
    , SetupRecord sent closes aborts
    )

-- | Replies to the authentication command and the two @CLIENT SETINFO@
-- commands the library sends after it.
authenticatedReplies :: RespData -> [RespData]
authenticatedReplies authReply =
  [authReply, RespSimpleString "OK", RespSimpleString "OK"]

libraryInfoBytes :: ByteString
libraryInfoBytes =
  commandBytes ["CLIENT", "SETINFO", "LIB-NAME", "hask-redis-mux"]
    <> commandBytes
      ["CLIENT", "SETINFO", "LIB-VER", BS8.pack VERSION_hask_redis_mux]

seedNode :: NodeAddress
seedNode = NodeAddress "127.0.0.1" 6379

credentialState :: String -> String -> RunState
credentialState authUsername authPassword = defaultRunState
  { host = "127.0.0.1"
  , port = Just 6379
  , username = authUsername
  , password = authPassword
  , allowInsecurePlaintextAuth = True
  }

validClusterSlots :: RespData
validClusterSlots =
  RespArray
    [ RespArray
        [ RespInteger 0
        , RespInteger 16383
        , RespArray
            [ RespBulkString "127.0.0.1"
            , RespInteger 6379
            , RespBulkString "test-node-id"
            ]
        ]
    ]

encodeResp :: RespData -> ByteString
encodeResp =
  LBS.toStrict . Builder.toLazyByteString . encode

commandBytes :: [ByteString] -> ByteString
commandBytes =
  LBS.toStrict . Builder.toLazyByteString . encodeCommandBuilder
