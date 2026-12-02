{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import           Control.Concurrent              (threadDelay)
import           Control.Exception               (SomeException, bracket,
                                                  throwIO, try)
import           Control.Monad.IO.Class          (liftIO)
import qualified Control.Monad.State             as State
import qualified Data.ByteString                 as BS
import qualified Data.ByteString.Char8           as BS8
import qualified Data.ByteString.Lazy            as LBS
import           Data.IORef                      (IORef, atomicModifyIORef',
                                                  newIORef, readIORef)
import qualified Data.Map.Strict                 as Map
import           Database.Redis
import           Database.Redis.Cluster          (calculateSlot,
                                                  findNodeAddressForSlot)
import           Database.Redis.Command.Internal (ClientState (..),
                                                  RedisCommandClient (..),
                                                  parseWith)
import           Test.Hspec

defaultPassword :: ByteString
defaultPassword = "redis-client-e2e-password"

aclUsername :: ByteString
aclUsername = "redis-client-e2e-acl"

aclPassword :: ByteString
aclPassword = "redis-client-e2e-acl-password"

seedNode :: NodeAddress
seedNode = NodeAddress "redis-auth1.local" 6379

testClusterConfig :: ClusterConfig
testClusterConfig = ClusterConfig
  { clusterSeedNode = seedNode
  , clusterPoolConfig = PoolConfig
      { maxConnectionsPerNode = 2
      , connectionTimeout = 10
      }
  , clusterMaxRetries = 5
  , clusterRetryDelay = 100000
  , clusterTopologyRefreshInterval = 600
  , clusterMultiplexerCount = 1
  }

main :: IO ()
main = hspec $ describe "authenticated Redis Cluster interoperability" $ do
  it "requires authentication before topology discovery" $ do
    result <- try $ createClusterClient testClusterConfig clusterPlaintextConnector
      :: IO (Either SomeException (ClusterClient PlainTextClient))
    case result of
      Left _ -> return ()
      Right client -> do
        closeClusterClient client
        expectationFailure "Unauthenticated topology discovery succeeded"

  it "uses password authentication across masters and after replacement" $ do
    counts <- newIORef Map.empty
    let connector = trackingConnector counts
    bracket
      (createClusterClientWithAuthentication
        testClusterConfig (ClusterPassword defaultPassword) connector)
      closeClusterClient $ \client -> do
        (firstAddress, firstKey, secondAddress, secondKey) <-
          keysOnTwoMasters client

        runCluster client (set firstKey "password-first")
          `shouldReturn` ()
        runCluster client (set secondKey "password-second")
          `shouldReturn` ()
        runCluster client (get firstKey)
          `shouldReturn` Just "password-first"
        runCluster client ping
          `shouldReturn` "PONG"
        firstConnections <- connectionCount counts firstAddress
        secondConnections <- connectionCount counts secondAddress
        firstConnections `shouldSatisfy` (> 0)
        secondConnections `shouldSatisfy` (> 0)
        refreshTopology client >>= either throwIO pure

        replacementAddress <-
          if firstAddress /= seedNode
            then return firstAddress
            else if secondAddress /= seedNode
              then return secondAddress
              else expectationFailure "Expected a non-seed master"
                >> return firstAddress
        replacementKey <-
          if replacementAddress == firstAddress
            then return firstKey
            else return secondKey

        connectionsBefore <- connectionCount counts replacementAddress
        killed <- killNormalClients
          (ClusterPassword defaultPassword) replacementAddress
        killed `shouldSatisfy` (> 0)
        threadDelay 250000

        runCluster client (get replacementKey)
          `shouldReturn`
            if replacementKey == firstKey
              then Just "password-first"
              else Just "password-second"
        connectionsAfter <- connectionCount counts replacementAddress
        connectionsAfter `shouldSatisfy` (> connectionsBefore)

  it "uses ACL authentication while retaining RESP2 on separate masters" $ do
    counts <- newIORef Map.empty
    bracket
      (createClusterClientWithAuthentication testClusterConfig
        (ClusterACL aclUsername aclPassword) (trackingConnector counts))
      closeClusterClient $ \client -> do
        (_, firstKey, _, secondKey) <- keysOnTwoMasters client

        slots <- runCluster client clusterSlots
        slots `shouldSatisfy` \case
          RespArray ranges -> not $ null ranges
          _                -> False

        runCluster client (set firstKey "acl-first")
          `shouldReturn` ()
        runCluster client (set secondKey "acl-second")
          `shouldReturn` ()
        runCluster client (get firstKey)
          `shouldReturn` Just "acl-first"
        runCluster client (get secondKey)
          `shouldReturn` Just "acl-second"

trackingConnector
  :: IORef (Map.Map NodeAddress Int)
  -> Connector PlainTextClient
trackingConnector counts address = do
  atomicModifyIORef' counts $ \current ->
    (Map.insertWith (+) address 1 current, ())
  clusterPlaintextConnector address

connectionCount
  :: IORef (Map.Map NodeAddress Int)
  -> NodeAddress
  -> IO Int
connectionCount counts address =
  Map.findWithDefault 0 address <$> readIORef counts

keysOnTwoMasters
  :: ClusterClient PlainTextClient
  -> IO (NodeAddress, ByteString, NodeAddress, ByteString)
keysOnTwoMasters client = do
  topology <- clusterTopologySnapshot client
  let masters =
        [ nodeAddress node
        | node <- Map.elems $ topologyNodes topology
        , nodeRole node == Master
        ]
  case masters of
    firstAddress : secondAddress : _ -> do
      firstKey <- keyForAddress topology firstAddress
      secondKey <- keyForAddress topology secondAddress
      return (firstAddress, firstKey, secondAddress, secondKey)
    _ -> expectationFailure "Expected at least two cluster masters"
      >> return (seedNode, "missing-first", seedNode, "missing-second")

keyForAddress :: ClusterTopology -> NodeAddress -> IO ByteString
keyForAddress topology expected = findKey (0 :: Int)
  where
    findKey index
      | index > 100000 =
          expectationFailure ("Could not find key for " ++ show expected)
            >> return "missing-key"
      | findNodeAddressForSlot topology (calculateSlot candidate)
          == Just expected =
          return candidate
      | otherwise = findKey $ index + 1
      where
        candidate = BS8.pack $ "authenticated-e2e-key-" ++ show index

killNormalClients
  :: ClusterAuthentication
  -> NodeAddress
  -> IO Integer
killNormalClients authentication address =
  bracket (clusterPlaintextConnector address) close $ \admin -> do
    runDirect admin $ case authentication of
      ClusterPassword password     -> auth "default" password
      ClusterACL username password -> auth username password

    response <- runRaw admin ["CLIENT", "KILL", "TYPE", "normal", "SKIPME", "yes"]
    case response of
      RespInteger killed -> return killed
      other -> expectationFailure
        ("Unexpected CLIENT KILL response: " ++ show other) >> return 0

runDirect
  :: PlainTextClient 'Connected
  -> RedisCommandClient PlainTextClient a
  -> IO a
runDirect client command =
  State.evalStateT
    (unRedisCommandClient command)
    (ClientState client BS.empty)

runRaw
  :: PlainTextClient 'Connected
  -> [ByteString]
  -> IO RespData
runRaw client arguments = runDirect client $ RedisCommandClient $ do
  ClientState connected _ <- State.get
  liftIO $ send connected $
    LBS.fromStrict $ encodeCommand arguments
  parseWith $ liftIO $ receive connected

runCluster
  :: ClusterClient PlainTextClient
  -> ClusterCommandClient PlainTextClient a
  -> IO a
runCluster client command =
  runClusterCommandClient client command >>= either throwIO pure
