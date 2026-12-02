{-# LANGUAGE DataKinds  #-}
{-# LANGUAGE GADTs      #-}
{-# LANGUAGE LambdaCase #-}

module Main (main) where

import           Control.Concurrent                    (forkFinally, forkIO,
                                                        killThread, threadDelay)
import           Control.Concurrent.MVar               (MVar, newEmptyMVar,
                                                        putMVar, takeMVar)
import           Control.Exception                     (SomeException)
import qualified Control.Exception                     as Exception
import           Control.Monad                         (forM, replicateM_)
import           Control.Monad.IO.Class                (liftIO)
import           Data.IORef                            (IORef,
                                                        atomicModifyIORef',
                                                        newIORef, readIORef)
import qualified Data.Map.Strict                       as Map
import           Data.Proxy                            (Proxy (..))
import           Database.Redis.Client                 (Client (..),
                                                        ConnectionStatus (..),
                                                        PlainTextClient,
                                                        TLSClient)
import           Database.Redis.Cluster                (NodeAddress (..))
import           Database.Redis.Cluster.ConnectionPool
import           Database.Redis.Connector              (ConnectionPhase (..),
                                                        ConnectionSetupException (..))
import           GHC.Clock                             (getMonotonicTimeNSec)
import           System.Timeout                        (timeout)
import           Test.Hspec

data MockClient (a :: ConnectionStatus) where
  MockConnected :: !Int -> !(IORef Int) -> MockClient 'Connected

instance Client MockClient where
  connect = error "unused"
  close (MockConnected _ closeCount) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send _ _ = return ()
  receive _ = return mempty

data BlockingCloseClient (a :: ConnectionStatus) where
  BlockingCloseConnected
    :: !(MVar ())
    -> !(MVar ())
    -> !(MVar ())
    -> BlockingCloseClient 'Connected

instance Client BlockingCloseClient where
  connect = error "unused"
  close (BlockingCloseConnected started release finished) = liftIO $ do
    putMVar started ()
    takeMVar release
    putMVar finished ()
  send _ _ = return ()
  receive _ = return mempty


-- | A pool whose connector stalls reports a setup timeout labelled with the
-- client type's setup phase, and closes the stalled resource once.
stalledSetupSpec
  :: (Client client)
  => String
  -> (IORef Int -> client 'Connected)
  -> ConnectionPhase
  -> Spec
stalledSetupSpec label mkClient expectedPhase =
  it ("bounds stalled " <> label <> " setup and closes its allocated resource once") $ do
    attempts <- newIORef (0 :: Int)
    closeCount <- newIORef (0 :: Int)
    stalled <- newEmptyMVar
    let config = testPoolConfig { connectionTimeout = 1 }
        connector _ = do
          atomicModifyIORef' attempts $ \count -> (count + 1, ())
          _ <- Exception.onException
            (takeMVar stalled)
            (atomicModifyIORef' closeCount $ \count -> (count + 1, ()))
          return $ mkClient closeCount

    pool <- createPool config connector
    started <- getMonotonicTimeNSec
    result <- (Exception.try $
      withConnection pool node $ \_ -> return ())
      :: IO (Either SomeException ())
    finished <- getMonotonicTimeNSec
    let elapsedSeconds =
          fromIntegral (finished - started) / 1000000000 :: Double

    result `shouldSatisfy` \case
      Left err ->
        Exception.fromException err
          == Just (ConnectionSetupTimeout expectedPhase node 1)
      Right () -> False
    elapsedSeconds `shouldSatisfy` \elapsed ->
      elapsed >= 0.75 && elapsed < 3
    readIORef attempts `shouldReturn` 1
    expectWithin $ awaitIORefValue closeCount 1
    readIORef closeCount `shouldReturn` 1
    getConnectionPoolStats pool node
      `shouldReturn` ConnectionPoolStats 0 0 0
    closePool pool
    readIORef closeCount `shouldReturn` 1

data TLSMockClient (a :: ConnectionStatus) where
  TLSMockConnected :: !(IORef Int) -> TLSMockClient 'Connected

instance Client TLSMockClient where
  connect = error "unused"
  close (TLSMockConnected closeCount) =
    liftIO $ atomicModifyIORef' closeCount $ \count -> (count + 1, ())
  send _ _ = return ()
  receive _ = return mempty
  connectionSetupPhase _ = TLSConnectionSetup

node :: NodeAddress
node = NodeAddress "127.0.0.1" 6379

testPoolConfig :: PoolConfig
testPoolConfig = PoolConfig
  { maxConnectionsPerNode = 1
  , connectionTimeout = 5
  , poolAuthentication = Nothing
  }

createCountingConnector
  :: IO (NodeAddress -> IO (MockClient 'Connected), IORef Int, IORef Int)
createCountingConnector = do
  connectionCount <- newIORef 0
  closeCount <- newIORef 0
  let connector _ = do
        connectionId <- atomicModifyIORef' connectionCount $ \count ->
          let next = count + 1
          in (next, next)
        return $ MockConnected connectionId closeCount
  return (connector, connectionCount, closeCount)

forkResult :: IO a -> IO (MVar (Either SomeException a), IO ())
forkResult action = do
  result <- newEmptyMVar
  thread <- forkFinally action (putMVar result)
  return (result, killThread thread)

awaitWaiters :: ConnectionPool client -> Int -> IO ()
awaitWaiters pool expected = do
  stats <- getConnectionPoolStats pool node
  if statsWaitingCallers stats == expected
    then return ()
    else threadDelay 1000 >> awaitWaiters pool expected

awaitIORefValue :: IORef Int -> Int -> IO ()
awaitIORefValue ref expected = do
  actual <- readIORef ref
  if actual == expected
    then return ()
    else threadDelay 1000 >> awaitIORefValue ref expected

expectWithin :: IO a -> IO a
expectWithin action =
  timeout 2000000 action >>= \case
    Just result -> return result
    Nothing     -> do
      expectationFailure "operation did not complete within two seconds"
      fail "timeout"

isRight :: Either a b -> Bool
isRight = either (const False) (const True)

main :: IO ()
main = hspec $ describe "ConnectionPool lifecycle" $ do
  it "recovers capacity when connector acquisition is cancelled" $ do
    connectionCount <- newIORef (0 :: Int)
    closeCount <- newIORef (0 :: Int)
    connectorStarted <- newEmptyMVar
    releaseConnector <- newEmptyMVar
    let connector _ = do
          attempt <- atomicModifyIORef' connectionCount $ \count ->
            let next = count + 1
            in (next, next)
          if attempt == 1
            then putMVar connectorStarted () >> takeMVar releaseConnector
            else return $ MockConnected attempt closeCount
    pool <- createPool testPoolConfig connector

    (firstResult, cancelFirst) <- forkResult $
      withConnection pool node $ \_ -> return ()
    expectWithin (takeMVar connectorStarted)
    cancelFirst
    firstOutcome <- expectWithin (takeMVar firstResult)
    firstOutcome `shouldSatisfy` either (const True) (const False)

    expectWithin (withConnection pool node $ \_ -> return ())
    readIORef connectionCount `shouldReturn` 2
    getConnectionPoolStats pool node
      `shouldReturn` ConnectionPoolStats 1 1 0
    closePool pool
    readIORef closeCount `shouldReturn` 1

  it "takes the setup phase from the transport" $ do
    connectionSetupPhase (Proxy :: Proxy PlainTextClient)
      `shouldBe` PlaintextConnectionSetup
    connectionSetupPhase (Proxy :: Proxy TLSClient)
      `shouldBe` TLSConnectionSetup
    connectionSetupPhase (Proxy :: Proxy MockClient)
      `shouldBe` ConnectorSetup

  stalledSetupSpec "connector" (MockConnected 1) ConnectorSetup
  stalledSetupSpec "TLS handshake" TLSMockConnected TLSConnectionSetup

  it "removes cancelled saturated waiters before direct handoff" $ do
    (connector, connectionCount, closeCount) <- createCountingConnector
    pool <- createPool testPoolConfig connector
    holderStarted <- newEmptyMVar
    releaseHolder <- newEmptyMVar
    (holderResult, _) <- forkResult $
      withConnection pool node $ \_ ->
        putMVar holderStarted () >> takeMVar releaseHolder
    expectWithin (takeMVar holderStarted)

    (cancelledResult, cancelWaiterThread) <- forkResult $
      withConnection pool node $ \_ -> return ()
    expectWithin (awaitWaiters pool 1)
    cancelWaiterThread
    cancelledOutcome <- expectWithin (takeMVar cancelledResult)
    cancelledOutcome `shouldSatisfy` either (const True) (const False)
    expectWithin (awaitWaiters pool 0)

    (laterResult, _) <- forkResult $
      withConnection pool node $ \_ -> return ()
    expectWithin (awaitWaiters pool 1)
    putMVar releaseHolder ()
    holderOutcome <- expectWithin (takeMVar holderResult)
    holderOutcome `shouldSatisfy` isRight
    laterOutcome <- expectWithin (takeMVar laterResult)
    laterOutcome `shouldSatisfy` isRight

    readIORef connectionCount `shouldReturn` 1
    getConnectionPoolStats pool node
      `shouldReturn` ConnectionPoolStats 1 1 0
    closePool pool
    readIORef closeCount `shouldReturn` 1

  it "cannot lose a connection when cancellation waits behind return accounting" $ do
    (connector, connectionCount, closeCount) <- createCountingConnector
    pool <- createPool testPoolConfig connector
    actionStarted <- newEmptyMVar
    releaseAction <- newEmptyMVar
    (ownerResult, cancelOwner) <- forkResult $
      withConnection pool node $ \_ ->
        putMVar actionStarted () >> takeMVar releaseAction
    expectWithin (takeMVar actionStarted)

    nodes <- readIORef (poolConnections pool)
    nodeState <- maybe (fail "expected a node pool") return (Map.lookup node nodes)
    state <- takeMVar nodeState
    putMVar releaseAction ()
    threadDelay 10000
    cancellationFinished <- newEmptyMVar
    _ <- forkIO $ cancelOwner >> putMVar cancellationFinished ()
    putMVar nodeState state
    expectWithin (takeMVar cancellationFinished)
    _ <- expectWithin (takeMVar ownerResult)

    expectWithin (withConnection pool node $ \_ -> return ())
    readIORef connectionCount `shouldReturn` 1
    getConnectionPoolStats pool node
      `shouldReturn` ConnectionPoolStats 1 1 0
    closePool pool
    readIORef closeCount `shouldReturn` 1

  it "recovers a direct handoff when the selected waiter is cancelled" $
    replicateM_ 25 $ do
      (connector, connectionCount, closeCount) <- createCountingConnector
      pool <- createPool testPoolConfig connector
      holderStarted <- newEmptyMVar
      releaseHolder <- newEmptyMVar
      (holderResult, _) <- forkResult $
        withConnection pool node $ \_ ->
          putMVar holderStarted () >> takeMVar releaseHolder
      expectWithin (takeMVar holderStarted)

      (waiterResult, cancelSelectedWaiter) <- forkResult $
        withConnection pool node $ \_ -> return ()
      expectWithin (awaitWaiters pool 1)

      nodes <- readIORef (poolConnections pool)
      nodeState <- maybe (fail "expected a node pool") return (Map.lookup node nodes)
      state <- takeMVar nodeState
      putMVar releaseHolder ()
      threadDelay 1000
      cancelSelectedWaiter
      putMVar nodeState state

      holderOutcome <- expectWithin (takeMVar holderResult)
      holderOutcome `shouldSatisfy` isRight
      waiterOutcome <- expectWithin (takeMVar waiterResult)
      waiterOutcome `shouldSatisfy` either (const True) (const False)
      expectWithin (withConnection pool node $ \_ -> return ())

      readIORef connectionCount `shouldReturn` 1
      getConnectionPoolStats pool node
        `shouldReturn` ConnectionPoolStats 1 1 0
      closePool pool
      readIORef closeCount `shouldReturn` 1

  it "hands saturated waiters off in FIFO order" $ do
      (connector, _, closeCount) <- createCountingConnector
      pool <- createPool testPoolConfig connector
      holderStarted <- newEmptyMVar
      releaseHolder <- newEmptyMVar
      completionOrder <- newIORef ([] :: [Int])
      (holderResult, _) <- forkResult $
        withConnection pool node $ \_ ->
          putMVar holderStarted () >> takeMVar releaseHolder
      expectWithin (takeMVar holderStarted)
      waiters <- forM [1 .. 8 :: Int] $ \waiterIndex -> do
        waiter <- forkResult $ withConnection pool node $ \_ ->
          atomicModifyIORef' completionOrder $ \completed ->
            (completed <> [waiterIndex], ())
        expectWithin (awaitWaiters pool waiterIndex)
        return waiter
      putMVar releaseHolder ()
      _ <- expectWithin (takeMVar holderResult)
      mapM_ (expectWithin . takeMVar . fst) waiters
      readIORef completionOrder `shouldReturn` [1 .. 8]
      closePool pool
      readIORef closeCount `shouldReturn` 1

  it "wakes every saturated waiter when the pool closes" $ do
      (connector, _, closeCount) <- createCountingConnector
      pool <- createPool testPoolConfig connector
      holderStarted <- newEmptyMVar
      releaseHolder <- newEmptyMVar
      (holderResult, _) <- forkResult $
        withConnection pool node $ \_ ->
          putMVar holderStarted () >> takeMVar releaseHolder
      expectWithin (takeMVar holderStarted)
      waiters <- forM [1 .. 8 :: Int] $ \_ ->
        forkResult $ withConnection pool node $ \_ -> return ()
      expectWithin (awaitWaiters pool 8)
      closePool pool
      mapM_ (\(result, _) -> do
        outcome <- expectWithin (takeMVar result)
        outcome `shouldSatisfy` \case
          Left err -> Exception.fromException err == Just ConnectionPoolClosed
          Right () -> False) waiters
      putMVar releaseHolder ()
      _ <- expectWithin (takeMVar holderResult)
      readIORef closeCount `shouldReturn` 1

  it "does not hand a returned connection to a waiter after terminal close" $
    replicateM_ 25 $ do
      (connector, _, closeCount) <- createCountingConnector
      pool <- createPool testPoolConfig connector
      holderStarted <- newEmptyMVar
      releaseHolder <- newEmptyMVar
      (holderResult, _) <- forkResult $
        withConnection pool node $ \_ ->
          putMVar holderStarted () >> takeMVar releaseHolder
      expectWithin (takeMVar holderStarted)

      (waiterResult, _) <- forkResult $
        withConnection pool node $ \_ -> return ()
      expectWithin (awaitWaiters pool 1)

      nodes <- readIORef (poolConnections pool)
      nodeState <- maybe (fail "expected a node pool") return (Map.lookup node nodes)
      state <- takeMVar nodeState
      (closeResult, _) <- forkResult $ closePool pool
      awaitPoolClosed pool
      putMVar releaseHolder ()
      putMVar nodeState state

      _ <- expectWithin (takeMVar closeResult)
      holderOutcome <- expectWithin (takeMVar holderResult)
      holderOutcome `shouldSatisfy` isRight
      waiterOutcome <- expectWithin (takeMVar waiterResult)
      waiterOutcome `shouldSatisfy` \case
        Left err -> Exception.fromException err == Just ConnectionPoolClosed
        Right () -> False
      readIORef closeCount `shouldReturn` 1

  it "checks out an independent node while another node state is locked" $ do
      (connector, connectionCount, closeCount) <- createCountingConnector
      pool <- createPool testPoolConfig connector
      expectWithin (withConnection pool node $ \_ -> return ())
      nodes <- readIORef (poolConnections pool)
      nodeState <- maybe (fail "expected a node pool") return (Map.lookup node nodes)
      state <- takeMVar nodeState
      let otherNode = NodeAddress "127.0.0.2" 6379
      expectWithin (withConnection pool otherNode $ \_ -> return ())
      putMVar nodeState state
      readIORef connectionCount `shouldReturn` 2
      closePool pool
      readIORef closeCount `shouldReturn` 2

  it "preserves cancellation while an independent transport close finishes" $ do
    actionStarted <- newEmptyMVar
    releaseAction <- newEmptyMVar
    closeStarted <- newEmptyMVar
    releaseClose <- newEmptyMVar
    closeFinished <- newEmptyMVar
    let connector _ =
          return $ BlockingCloseConnected closeStarted releaseClose closeFinished
    pool <- createPool testPoolConfig connector

    (ownerResult, cancelOwner) <- forkResult $
      withConnection pool node $ \_ ->
        putMVar actionStarted () >> takeMVar releaseAction
    expectWithin (takeMVar actionStarted)
    closePool pool
    putMVar releaseAction ()
    expectWithin (takeMVar closeStarted)
    cancelOwner
    ownerOutcome <- expectWithin (takeMVar ownerResult)
    ownerOutcome `shouldSatisfy` either (const True) (const False)
    putMVar releaseClose ()
    expectWithin (takeMVar closeFinished)

  it "preserves accounting after a saturated cancellation storm" $ do
    (connector, connectionCount, closeCount) <- createCountingConnector
    pool <- createPool testPoolConfig connector
    holderStarted <- newEmptyMVar
    releaseHolder <- newEmptyMVar
    (holderResult, _) <- forkResult $
      withConnection pool node $ \_ ->
        putMVar holderStarted () >> takeMVar releaseHolder
    expectWithin (takeMVar holderStarted)

    waiters <- forM [1 .. 64 :: Int] $ \_ ->
      forkResult $ withConnection pool node $ \_ -> return ()
    expectWithin (awaitWaiters pool 64)
    mapM_ snd (take 32 waiters)
    mapM_ (expectWithin . takeMVar . fst) (take 32 waiters)
    expectWithin (awaitWaiters pool 32)

    putMVar releaseHolder ()
    holderOutcome <- expectWithin (takeMVar holderResult)
    holderOutcome `shouldSatisfy` isRight
    mapM_ (\(result, _) -> do
      outcome <- expectWithin (takeMVar result)
      outcome `shouldSatisfy` isRight) (drop 32 waiters)

    replicateM_ 16 $
      expectWithin (withConnection pool node $ \_ -> return ())
    readIORef connectionCount `shouldReturn` 1
    getConnectionPoolStats pool node
      `shouldReturn` ConnectionPoolStats 1 1 0
    closePool pool
    readIORef closeCount `shouldReturn` 1

  it "rejects checkout after close has linearized, including known nodes" $ do
    (connector, connectionCount, closeCount) <- createCountingConnector
    pool <- createPool testPoolConfig connector
    expectWithin (withConnection pool node $ \_ -> return ())

    -- The node is already registered, so this specifically covers the former
    -- registry-clear versus cached-node checkout path.
    closePool pool
    outcome <- Exception.try
      (withConnection pool node $ \_ -> return ())
      :: IO (Either SomeException ())
    outcome `shouldSatisfy` \case
      Left err -> Exception.fromException err == Just ConnectionPoolClosed
      Right () -> False
    readIORef connectionCount `shouldReturn` 1
    readIORef closeCount `shouldReturn` 1

awaitPoolClosed :: ConnectionPool client -> IO ()
awaitPoolClosed pool = do
  closed <- readIORef (poolClosed pool)
  if closed
    then return ()
    else threadDelay 1000 >> awaitPoolClosed pool
