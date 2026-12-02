{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE GADTs               #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeFamilies        #-}

-- | The environment-style command API ("Database.Redis.Env"): commands run
-- in an application's own @ReaderT@/@StateT@ stack, against a standalone or
-- a cluster client, and throw 'RedisClientError' that 'tryRedis' catches.
module Main (main) where

import           ClusterFakeNode
import           Control.Concurrent                    (forkIO, killThread)
import           Control.Concurrent.MVar               (MVar, newEmptyMVar,
                                                        putMVar, takeMVar,
                                                        tryPutMVar)
import           Control.Exception                     (AsyncException (..),
                                                        ErrorCall (..),
                                                        SomeException,
                                                        fromException, throwIO,
                                                        toException, try)
import           Control.Monad                         (void)
import           Control.Monad.IO.Class                (MonadIO, liftIO)
import           Control.Monad.Reader                  (MonadReader, ReaderT,
                                                        asks, runReaderT)
import           Control.Monad.State                   (StateT, modify,
                                                        runStateT)
import qualified Control.Monad.State                   as State
import           Data.ByteString                       (ByteString)
import qualified Data.ByteString                       as BS
import qualified Data.ByteString.Lazy                  as LBS
import           Data.IORef                            (IORef,
                                                        atomicModifyIORef',
                                                        newIORef, readIORef)
import           Data.Time.Clock                       (getCurrentTime)
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionStatus (..))
import           Database.Redis.Cluster                (NodeAddress (..),
                                                        SlotRange (..),
                                                        fromSlotRanges)
import           Database.Redis.Cluster.Client         (ClusterClient,
                                                        ClusterCommandClient,
                                                        ClusterConfig (..),
                                                        closeClusterClient,
                                                        runClusterCommandClient)
import           Database.Redis.Cluster.ConnectionPool (PoolConfig (..))
import           Database.Redis.Command                (ClientReplyValues (..),
                                                        RedisClientError (..),
                                                        RedisLifecycleFailure (..))
import qualified Database.Redis.Command                as Command
import           Database.Redis.Env                    (HasRedis (..), tryRedis)
import qualified Database.Redis.Env                    as Redis
import           Database.Redis.Internal.Multiplexer   (MultiplexerException (..))
import           Database.Redis.Resp                   (RespData (..))
import           Database.Redis.Standalone
import           System.Timeout                        (timeout)
import           Test.Hspec

-- ---------------------------------------------------------------------------
-- An application stack
-- ---------------------------------------------------------------------------

-- | An application environment holding a client of either backend.
data Env client = Env
  { envName  :: !ByteString
  , envRedis :: !client
  }

instance HasRedis (Env StandaloneClient) where
  type RedisClientOf (Env StandaloneClient) = StandaloneClient
  redisClient = envRedis

instance HasRedis (Env (ClusterClient FakeConnection)) where
  type RedisClientOf (Env (ClusterClient FakeConnection)) =
    ClusterClient FakeConnection
  redisClient = envRedis

type App client = ReaderT (Env client) (StateT [ByteString] IO)

runApp :: Env client -> App client a -> IO (a, [ByteString])
runApp env action = runStateT (runReaderT action env) []

-- | User code written once against the class, not against a backend.
bumpVisits
  :: (MonadReader env m, HasRedis env, MonadIO m)
  => ByteString
  -> m Integer
bumpVisits page = Redis.incr ("visits:" <> page)

-- | Discarded, voided and printed results need no annotation.
unannotatedCalls :: (MonadReader env m, HasRedis env, MonadIO m) => m ()
unannotatedCalls = do
  _ <- Redis.set "k" "v"
  void (Redis.del ["k"])
  n <- Redis.incr "k"
  liftIO (print n)

-- ---------------------------------------------------------------------------
-- Specs
-- ---------------------------------------------------------------------------

main :: IO ()
main = hspec $ do
  describe "Commands in an application stack" $ do
    it "run in ReaderT Env (StateT s IO) and can use the app state between commands" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":1\r\n:2\r\n"
      (result, logged) <- runApp (Env "app" client) $ do
        first <- bumpVisits "home"
        modify (("first=" <> showBytes first) :)
        seen <- State.gets length
        second <- bumpVisits "home"
        modify (("second=" <> showBytes second) :)
        name <- asks envName
        pure (name, seen, first, second)
      result `shouldBe` ("app", 1, 1, 2)
      logged `shouldBe` ["second=2", "first=1"]
      closeStandaloneClient client

    it "send the same frame as the class method" $ do
      (client, replies, sent) <- mockStandaloneClient
      putMVar replies "+OK\r\n"
      (ok, _) <- runApp (Env "app" client) $ Redis.set "k" "v"
      ok `shouldBe` ()
      readIORef sent `shouldReturn` "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n"
      closeStandaloneClient client

    it "return each command's natural type" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies "$1\r\nv\r\n"
      (value, _) <- runApp (Env "app" client) $ Redis.get "k"
      value `shouldBe` Just "v"
      (unannotatedCalls :: App StandaloneClient ()) `seq` closeStandaloneClient client

    it "decode a stored value to the caller's type through an As variant" $ do
      (client, replies, sent) <- mockStandaloneClient
      putMVar replies "$1\r\nv\r\n"
      (value, _) <- runApp (Env "app" client) $ Redis.getAs "k"
      value `shouldBe` RespBulkString "v"
      readIORef sent `shouldReturn` "*2\r\n$3\r\nGET\r\n$1\r\nk\r\n"
      closeStandaloneClient client

  describe "The same user code on both backends" $ do
    it "runs against a standalone client" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":7\r\n"
      (visits, _) <- runApp (Env "app" client) (bumpVisits "home")
      visits `shouldBe` 7
      closeStandaloneClient client

    it "runs against a cluster client" $
      withCluster [onAnyNode ["INCR", "visits:home"] [respond $ RespInteger 9]] $
        \client -> do
          (visits, _) <- runApp (Env "app" client) (bumpVisits "home")
          visits `shouldBe` 9

    it "runs inside runStandaloneClient, whose client is its own environment" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":3\r\n"
      result <- runStandaloneClient client (bumpVisits "home")
      result `shouldBe` Right 3
      closeStandaloneClient client

    it "runs inside runClusterCommandClient, whose client is its own environment" $
      withCluster [onAnyNode ["INCR", "visits:home"] [respond $ RespInteger 4]] $
        \client -> do
          result <- runClusterCommandClient client
            (bumpVisits "home" :: ClusterCommandClient FakeConnection Integer)
          result `shouldBe` Right 4

    it "keeps the class methods working inside runStandaloneClient" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":5\r\n"
      result <- runStandaloneClient client (Command.incr "k")
      result `shouldBe` (Right 5 :: Either RedisClientError Integer)
      closeStandaloneClient client

  describe "Errors (ADR-0002)" $ do
    it "a Redis error reply throws RedisClientError in the caller's monad" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies "-ERR boom\r\n"
      outcome <- try $ runApp (Env "app" client) (bumpVisits "home")
      case outcome of
        Left (err :: RedisClientError) -> err `shouldBe` RedisServerError "ERR boom"
        Right _ -> expectationFailure "expected a thrown RedisClientError"
      closeStandaloneClient client

    it "tryRedis returns a failed command as Left and keeps the app state from before it" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":1\r\n-ERR boom\r\n"
      (outcome, logged) <- runApp (Env "app" client) $ do
        first <- bumpVisits "home"
        modify (("first=" <> showBytes first) :)
        failed <- tryRedis (bumpVisits "home")
        modify ("after" :)
        pure failed
      outcome `shouldBe` Left (RedisServerError "ERR boom")
      logged `shouldBe` ["after", "first=1"]
      closeStandaloneClient client

    it "tryRedis returns Right when the command succeeds" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies ":1\r\n"
      (outcome, _) <- runApp (Env "app" client) (tryRedis (bumpVisits "home"))
      outcome `shouldBe` Right 1
      closeStandaloneClient client

    it "tryRedis classifies a cluster failure the way the cluster runner does" $
      withCluster [onAnyNode ["INCR", "visits:home"] [respond $ RespError "ERR nope"]] $
        \client -> do
          (outcome, _) <- runApp (Env "app" client) (tryRedis (bumpVisits "home"))
          direct <- runClusterCommandClient client
            (bumpVisits "home" :: ClusterCommandClient FakeConnection Integer)
          outcome `shouldBe` Left (RedisServerError "ERR nope")
          direct `shouldBe` outcome

    it "tryRedis does not catch exceptions that are not RedisClientError" $ do
      (client, _, _) <- mockStandaloneClient
      outcome <- try $ runApp (Env "app" client) $
        tryRedis (liftIO (throwIO (ErrorCall "app bug")) :: App StandaloneClient ())
      case outcome of
        Left (ErrorCall message) -> message `shouldBe` "app bug"
        Right _ -> expectationFailure "tryRedis caught a non-Redis exception"
      closeStandaloneClient client

    it "tryRedis rethrows an asynchronous exception" $ do
      (client, _, _) <- mockStandaloneClient
      outcome <- try $ runApp (Env "app" client) $
        tryRedis (liftIO (throwIO ThreadKilled) :: App StandaloneClient ())
      case outcome of
        Left ThreadKilled -> pure ()
        Left other -> expectationFailure ("unexpected exception: " <> show other)
        Right _ -> expectationFailure "tryRedis caught an asynchronous exception"
      closeStandaloneClient client

    it "cancelling a waiting command propagates the cancellation, not a Left" $ do
      (client, _, sentEvent) <- mockStandaloneClientWithEvent
      finished <- newEmptyMVar
      thread <- forkIO $ do
        outcome <- try $ runApp (Env "app" client) (tryRedis (bumpVisits "home"))
        putMVar finished outcome
      _ <- timeout 1000000 (takeMVar sentEvent)
      killThread thread
      outcome <- timeout 1000000 (takeMVar finished)
      case outcome of
        Just (Left (err :: SomeException)) ->
          fromException err `shouldBe` Just ThreadKilled
        Just (Right _) -> expectationFailure "cancellation became a result"
        Nothing -> expectationFailure "the cancelled command did not finish"
      closeStandaloneClient client

    it "a transport failure throws RedisTransportError" $ do
      client <- createStandaloneClient
        (const $ ResetConnected <$> newIORef 0)
        (NodeAddress "127.0.0.1" 6379)
      (first, _) <- runApp (Env "app" client) (tryRedis (bumpVisits "home"))
      first `shouldSatisfy` isTransportError
      (later, _) <- runApp (Env "app" client) (tryRedis (bumpVisits "home"))
      later `shouldBe` Left
        (RedisTransportError $ toException $ MultiplexerDead "Multiplexer destroyed")
      closeStandaloneClient client

    it "a closed client throws RedisClientClosed" $ do
      (client, _, _) <- mockStandaloneClient
      closeStandaloneClient client
      (outcome, _) <- runApp (Env "app" client) (tryRedis (bumpVisits "home"))
      outcome `shouldBe` Left (RedisLifecycleError RedisClientClosed)

    it "an unsupported CLIENT REPLY mode throws RedisClientError" $ do
      (client, _, _) <- mockStandaloneClient
      (outcome, _) <- runApp (Env "app" client) (tryRedis (Redis.clientReply OFF))
      outcome `shouldSatisfy` isUnsupportedOperation
      closeStandaloneClient client

    it "runStandaloneClient still returns a failed command as Left" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies "-ERR boom\r\n"
      result <- runStandaloneClient client (bumpVisits "home")
      result `shouldBe` Left (RedisServerError "ERR boom")
      closeStandaloneClient client

    it "tryRedis works inside runStandaloneClient" $ do
      (client, replies, _) <- mockStandaloneClient
      putMVar replies "-ERR boom\r\n"
      result <- runStandaloneClient client (tryRedis (bumpVisits "home"))
      result `shouldBe` Right (Left (RedisServerError "ERR boom"))
      closeStandaloneClient client

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

data MockClient (a :: ConnectionStatus) where
  MockConnected
    :: !(MVar ByteString)
    -> !(IORef ByteString)
    -> !(MVar ())
    -> MockClient 'Connected

instance Client MockClient where
  connect = error "MockClient: connect not supported"
  close _ = pure ()
  send (MockConnected _ sent sentEvent) bytes = liftIO $ do
    atomicModifyIORef' sent $ \old -> (old <> LBS.toStrict bytes, ())
    void $ tryPutMVar sentEvent ()
  receive (MockConnected replies _ _) = liftIO $ takeMVar replies

-- | A connection whose socket fails on the first read.
data ResetClient (a :: ConnectionStatus) where
  ResetConnected :: !(IORef Int) -> ResetClient 'Connected

instance Client ResetClient where
  connect = error "ResetClient: connect not supported"
  close _ = pure ()
  send _ _ = pure ()
  receive _ = liftIO $ throwIO $ userError "connection reset by peer"

mockStandaloneClient :: IO (StandaloneClient, MVar ByteString, IORef ByteString)
mockStandaloneClient = do
  (client, replies, sent, _) <- newMockStandaloneClient
  pure (client, replies, sent)

mockStandaloneClientWithEvent :: IO (StandaloneClient, MVar ByteString, MVar ())
mockStandaloneClientWithEvent = do
  (client, replies, _, sentEvent) <- newMockStandaloneClient
  pure (client, replies, sentEvent)

newMockStandaloneClient
  :: IO (StandaloneClient, MVar ByteString, IORef ByteString, MVar ())
newMockStandaloneClient = do
  replies <- newEmptyMVar
  sent <- newIORef BS.empty
  sentEvent <- newEmptyMVar
  client <- createStandaloneClient
    (const $ pure $ MockConnected replies sent sentEvent)
    (NodeAddress "127.0.0.1" 6379)
  pure (client, replies, sent, sentEvent)

withCluster :: [Rule] -> (ClusterClient FakeConnection -> IO a) -> IO a
withCluster rules action = do
  fake <- scriptedCluster rules
  now <- getCurrentTime
  topology <- either fail pure $
    fromSlotRanges now [("node-1", node)] [SlotRange 0 16383 "node-1" []]
  client <- fakeClusterClient clusterConfig topology fake
  result <- action client
  closeClusterClient client
  pure result
  where
    node = NodeAddress "127.0.0.1" 7000
    clusterConfig = ClusterConfig
      { clusterSeedNode = node
      , clusterPoolConfig = PoolConfig
          { maxConnectionsPerNode = 1
          , connectionTimeout = 5
          , maxRetries = 1
          , useTLS = False
          }
      , clusterMaxRetries = 1
      , clusterRetryDelay = 1
      , clusterTopologyRefreshInterval = 600
      , clusterMultiplexerCount = 1
      }

showBytes :: Integer -> ByteString
showBytes = Command.showBS

isTransportError :: Either RedisClientError a -> Bool
isTransportError (Left (RedisTransportError _)) = True
isTransportError _                              = False

isUnsupportedOperation :: Either RedisClientError a -> Bool
isUnsupportedOperation (Left (RedisLifecycleError (RedisUnsupportedOperation _))) = True
isUnsupportedOperation _ = False
