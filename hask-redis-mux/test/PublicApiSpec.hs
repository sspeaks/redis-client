{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           Control.Exception             (AsyncException (ThreadKilled),
                                                IOException, displayException,
                                                fromException, throwIO,
                                                toException, try)
import           Control.Monad                 (filterM, forM, forM_, void)
import           Control.Monad.IO.Class        (MonadIO (..))
import           Data.Char                     (isAlphaNum, isSpace)
import           Data.List                     (isPrefixOf)
import           Database.Redis
import qualified Database.Redis.Cluster.Client as ClusterClient
import           System.Directory              (doesFileExist)
import           Test.Hspec

main :: IO ()
main = hspec $ do
  naturalResultTypesSpec
  publicApiSpec
  supportedInterfaceSpec

publicApiSpec :: Spec
publicApiSpec = describe "Database.Redis timeout-aware public API" $ do
  it "exports all reconciled commands for direct and cluster clients" $ do
    let directCommands :: [RedisCommandClient PlainTextClient ()]
        directCommands =
          [ void (append "key" "value")
          , void (strlen "key")
          , void (setex "key" 1 "value")
          , void (incrby "key" 1)
          , void (decrby "key" 1)
          , void (incrbyfloat "key" 1.5)
          , void (getdel "key")
          , void (getex "key" ["EX", "1"])
          , void (persist "key")
          , void (keyType "key")
          , void (rename "source" "destination")
          , void (renamenx "source" "destination")
          , void (unlink ["key"])
          , void (pfadd "key" ["element"])
          , void (pfcount ["key"])
          , void (pfmerge "destination" ["source"])
          , void (srem "key" ["member"])
          , void (sdiff ["key"])
          , void (sinter ["key"])
          , void (sunion ["key"])
          , void (spop "key")
          , void (srandmember "key")
          , void (hgetall "key")
          , void (hlen "key")
          , void (hsetnx "key" "field" "value")
          , void (hincrby "key" "field" 1)
          , void (hincrbyfloat "key" "field" 1.5)
          , void (linsert "key" "BEFORE" "pivot" "element")
          , void (lset "key" 0 "element")
          , void (ltrim "key" 0 1)
          , void (lrem "key" 1 "element")
          , void (zrem "key" ["member"])
          , void (zcard "key")
          , void (zscore "key" "member")
          , void (zrank "key" "member")
          , void (zrevrank "key" "member")
          , void (zcount "key" "-inf" "+inf")
          , void (zincrby "key" 1.5 "member")
          , void (zrangestore "destination" "source" "-inf" "+inf" ["BYSCORE"])
          ]
        clusterCommands :: [ClusterCommandClient PlainTextClient ()]
        clusterCommands =
          [ void (append "key" "value")
          , void (strlen "key")
          , void (setex "key" 1 "value")
          , void (incrby "key" 1)
          , void (decrby "key" 1)
          , void (incrbyfloat "key" 1.5)
          , void (getdel "key")
          , void (getex "key" ["EX", "1"])
          , void (persist "key")
          , void (keyType "key")
          , void (rename "source" "destination")
          , void (renamenx "source" "destination")
          , void (unlink ["key"])
          , void (pfadd "key" ["element"])
          , void (pfcount ["key"])
          , void (pfmerge "destination" ["source"])
          , void (srem "key" ["member"])
          , void (sdiff ["key"])
          , void (sinter ["key"])
          , void (sunion ["key"])
          , void (spop "key")
          , void (srandmember "key")
          , void (hgetall "key")
          , void (hlen "key")
          , void (hsetnx "key" "field" "value")
          , void (hincrby "key" "field" 1)
          , void (hincrbyfloat "key" "field" 1.5)
          , void (linsert "key" "BEFORE" "pivot" "element")
          , void (lset "key" 0 "element")
          , void (ltrim "key" 0 1)
          , void (lrem "key" 1 "element")
          , void (zrem "key" ["member"])
          , void (zcard "key")
          , void (zscore "key" "member")
          , void (zrank "key" "member")
          , void (zrevrank "key" "member")
          , void (zcount "key" "-inf" "+inf")
          , void (zincrby "key" 1.5 "member")
          , void (zrangestore "destination" "source" "-inf" "+inf" ["BYSCORE"])
          ]
    directCommands `seq` clusterCommands `seq` (pure () :: IO ())

  it "exports the documented standalone lifecycle facade" $ do
    let runDefault
          :: StandaloneCommandClient RespData
          -> IO (Either RedisClientError RespData)
        runDefault = runRedis defaultStandaloneConfig
    runDefault `seq` (pure () :: IO ())

  it "exports the documented cluster lifecycle facade" $ do
    let withCluster
          :: ClusterConfig
          -> Connector PlainTextClient
          -> (ClusterClient PlainTextClient -> IO RespData)
          -> IO RespData
        withCluster = withClusterClient
        runCommand
          :: ClusterClient PlainTextClient
          -> ClusterCommandClient PlainTextClient RespData
          -> IO (Either RedisClientError RespData)
        runCommand = runClusterCommandClient
    withCluster `seq` runCommand `seq` (pure () :: IO ())

  it "keeps Database.Redis cluster call sites source compatible" $ do
    let createClient
          :: ClusterConfig
          -> Connector PlainTextClient
          -> IO (ClusterClient PlainTextClient)
        createClient = createClusterClient
        runCommand
          :: ClusterClient PlainTextClient
          -> ClusterCommandClient PlainTextClient value
          -> IO (Either RedisClientError value)
        runCommand = runClusterCommandClient
    createClient `seq` runCommand `seq` (pure () :: IO ())

  it "keeps Database.Redis.Cluster.Client call sites source compatible" $ do
    let createClient
          :: ClusterConfig
          -> Connector PlainTextClient
          -> IO (ClusterClient PlainTextClient)
        createClient = ClusterClient.createClusterClient
        runCommand
          :: ClusterClient PlainTextClient
          -> ClusterCommandClient PlainTextClient value
          -> IO (Either RedisClientError value)
        runCommand = ClusterClient.runClusterCommandClient
        runKeyed
          :: ClusterClient PlainTextClient
          -> ByteString
          -> [ByteString]
          -> IO (Either RedisClientError RespData)
        runKeyed = ClusterClient.executeKeyedClusterCommand
        runKeyless
          :: ClusterClient PlainTextClient
          -> RedisCommandClient PlainTextClient RespData
          -> IO (Either RedisClientError RespData)
        runKeyless = ClusterClient.executeKeylessClusterCommand
    createClient `seq` runCommand `seq` runKeyed `seq` runKeyless
      `seq` (pure () :: IO ())

  it "exports one RESP frame forwarding operation from Database.Redis.Cluster.Client" $ do
    let forward
          :: ClusterClient PlainTextClient
          -> RespData
          -> IO RespData
        forward = ClusterClient.forwardClusterFrame
        masters
          :: ClusterClient PlainTextClient
          -> IO [NodeAddress]
        masters = ClusterClient.clusterMasterAddresses
        connectDedicated
          :: ClusterClient PlainTextClient
          -> NodeAddress
          -> IO (PlainTextClient 'Connected)
        connectDedicated = ClusterClient.connectClusterNode
    forward `seq` masters `seq` connectDedicated `seq` (pure () :: IO ())

  it "exports master fan-out and topology snapshots for the abstract cluster client" $ do
    let fanOut
          :: ClusterClient PlainTextClient
          -> [ByteString]
          -> IO [(NodeAddress, Either RedisClientError RespData)]
        fanOut = forEachMaster
        snapshot
          :: ClusterClient PlainTextClient
          -> IO ClusterTopology
        snapshot = clusterTopologySnapshot
        moduleFanOut
          :: ClusterClient PlainTextClient
          -> [ByteString]
          -> IO [(NodeAddress, Either RedisClientError RespData)]
        moduleFanOut = ClusterClient.forEachMaster
        moduleSnapshot
          :: ClusterClient PlainTextClient
          -> IO ClusterTopology
        moduleSnapshot = ClusterClient.clusterTopologySnapshot
    fanOut `seq` snapshot `seq` moduleFanOut `seq` moduleSnapshot
      `seq` (pure () :: IO ())

  it "keeps the cluster client's fields out of public modules" $ do
    clientSource <- findSource
      [ "lib/cluster/Database/Redis/Cluster/Client.hs"
      , "hask-redis-mux/lib/cluster/Database/Redis/Cluster/Client.hs"
      ]
    rootSource <- findSource
      [ "lib/redis/Database/Redis.hs"
      , "hask-redis-mux/lib/redis/Database/Redis.hs"
      ]
    clientExports <- takeWhile (/= "  ) where") . lines <$> readFile clientSource
    rootFacade <- readFile rootSource
    forM_ [unlines clientExports, rootFacade] $ \exports -> do
      exports `shouldNotContain` "ClusterClient ("
      exports `shouldNotContain` "ClusterClient(..)"
      forM_ clusterClientFields $ \field ->
        exports `shouldNotContain` field

  it "exports the unified server error" $ do
    RedisServerError "ERR full server cause"
      `shouldBe` RedisServerError "ERR full server cause"

  it "preserves synchronous transport exceptions as structured causes" $ do
    result <- tryRedisClient $ ioError $ userError "transport failed"
    case result of
      Left (RedisTransportError cause) ->
        fromException cause
          `shouldSatisfy` maybe False
            (\(_ :: IOException) -> True)
      _ -> expectationFailure "transport cause was not preserved"

  it "rethrows asynchronous cancellation instead of returning Left" $ do
    result <- try (tryRedisClient $ throwIO ThreadKilled)
      :: IO (Either AsyncException (Either RedisClientError ()))
    result `shouldBe` Left ThreadKilled

  it "exports the explicit unsafe CLIENT REPLY mode error" $ do
    ClientReplyModeUnsupported SKIP
      `shouldBe` ClientReplyModeUnsupported SKIP

  it "exports the uncertain-write error constructor and accessors" $ do
    let failure = ClientReplyUncertainWrite
          { clientReplyPrimaryError = toException $ userError "transfer failed"
          , clientReplyCloseError = toException $ userError "close failed"
          }
    displayException (clientReplyPrimaryError failure)
      `shouldContain` "transfer failed"
    displayException (clientReplyCloseError failure)
      `shouldContain` "close failed"
    show failure `shouldContain` "CLIENT REPLY SKIP transfer failed"

  it "documents synchronous reply-mode rejection and safe sequential transitions" $ do
    commandSource <- findSource
      [ "lib/redis-command-client/Database/Redis/Command.hs"
      , "hask-redis-mux/lib/redis-command-client/Database/Redis/Command.hs"
      ]
    source <- readFile commandSource
    source `shouldContain` "@SKIP@ is not composable through 'clientReply'"
    source `shouldContain` "atomically bind it to the command"
    source `shouldContain` "synchronously reject @OFF@ and"
    source `shouldContain` "/before/ connection acquisition,"
    source `shouldContain` "queueing, bytes sent, slot allocation, or reply-stream/state mutation"
    source `shouldContain` "without reading a reply, so it returns 'Nothing'"
    source `shouldContain` "every intervening command /must/ use"
    source `shouldContain` "ordinary reply-waiting commands are invalid and may block or"
    source `shouldContain` "consumes its own @OK@ reply, and restores normal replies"
    source `shouldContain` "closes the physical"
    source `shouldContain` "If close succeeds, the original"
    source `shouldContain` "transfer error is rethrown unchanged"
    source `shouldContain` "If transfer and close both fail"
    source `shouldContain` "synchronously, 'ClientReplyUncertainWrite' retains both failures"
    source `shouldContain` "asynchronous transfer failure takes precedence"
    source `shouldContain` "asynchronous close failure takes precedence"
    source `shouldContain` "When exactly one failure is asynchronous"
    source `shouldContain` "synchronous counterpart is reported to standard error"
    source `shouldContain` "If both failures are"
    source `shouldContain` "asynchronous, the transfer failure wins and the close failure is reported"
    source `shouldContain` "This exception never wraps an asynchronous exception"
    source `shouldContain` "connection passed to this function must not be reused"

  it "keeps raw cluster frame execution out of public facades" $ do
    clientSource <- findSource
      [ "lib/cluster/Database/Redis/Cluster/Client.hs"
      , "hask-redis-mux/lib/cluster/Database/Redis/Cluster/Client.hs"
      ]
    rootSource <- findSource
      [ "lib/redis/Database/Redis.hs"
      , "hask-redis-mux/lib/redis/Database/Redis.hs"
      ]
    cabalSource <- findSource
      [ "hask-redis-mux.cabal"
      , "hask-redis-mux/hask-redis-mux.cabal"
      ]
    publicExports <- takeWhile (/= ") where") . lines <$> readFile clientSource
    unlines publicExports `shouldNotContain` "executeRawClusterCommand"
    unlines publicExports `shouldNotContain` "RawClusterRoute"
    rootFacade <- readFile rootSource
    rootFacade `shouldNotContain`
      "Database.Redis.Cluster.Internal.RawCommand"
    rootFacade `shouldNotContain`
      "Database.Redis.Cluster.Internal.CommandGrammar"
    rootFacade `shouldNotContain`
      "Database.Redis.Cluster.Internal.CommandMetadata"
    rootFacade `shouldNotContain`
      "Database.Redis.Internal.Multiplexer"
    rootFacade `shouldNotContain`
      "Database.Redis.Internal.MultiplexPool"
    rootFacade `shouldNotContain` "executeRawClusterCommand"
    rootFacade `shouldNotContain` "RawClusterRoute"
    rootFacade `shouldNotContain` "sendClientReplySkipAndCommand"
    topLevelReexports <- takeWhile (/= "library resp") . lines <$> readFile cabalSource
    unlines topLevelReexports `shouldNotContain`
      "Database.Redis.Cluster.Internal"

  it "exports redaction-safe credentials configured per connection" $ do
    let standaloneCredentials :: StandaloneConfig PlainTextClient -> Maybe Authentication
        standaloneCredentials = standaloneAuthentication
        clusterCredentials :: ClusterConfig -> Maybe Authentication
        clusterCredentials = clusterAuthentication
        poolCredentials :: PoolConfig -> Maybe Authentication
        poolCredentials = poolAuthentication
        rejected :: RuntimeAuthenticationUnsupported
        rejected = RuntimeAuthenticationUnsupported
        failed :: AuthenticationFailed
        failed = AuthenticationFailed (NodeAddress "localhost" 6379)
    show (Password "public-password")
      `shouldBe` "Password <redacted>"
    show (ACL "public-user" "public-password")
      `shouldBe` "ACL <redacted> <redacted>"
    standaloneCredentials defaultStandaloneConfig `shouldBe` Nothing
    show (PoolConfig 2 5 (Just $ Password "public-password"))
      `shouldNotContain` "public-password"
    clusterCredentials `seq` poolCredentials `seq` rejected `seq` failed
      `seq` return ()

  it "exports and enforces the documented direct TLS deadline" $ do
    result <- try $ connectTLSWithTimeout 0 "redis.example.net" 6380
      :: IO (Either ConnectionSetupException (TLSClient 'Connected))
    assertImmediateTimeout (NodeAddress "redis.example.net" 6380) result

  it "exports and enforces the single-connection setup deadline" $ do
    let endpoint = NodeAddress "redis.example.net" 6379
    result <- try $ connectNode 0 Nothing clusterPlaintextConnector endpoint
      :: IO (Either ConnectionSetupException (PlainTextClient 'Connected))
    case result of
      Left timeoutError ->
        timeoutError `shouldBe` ConnectionSetupTimeout ConnectorSetup endpoint 0
      Right _ ->
        expectationFailure "timeout-aware helper unexpectedly connected"

  it "exposes no connector that already carries a deadline" $ do
    connectorSource <- findSource
      [ "lib/cluster/Database/Redis/Connector.hs"
      , "hask-redis-mux/lib/cluster/Database/Redis/Connector.hs"
      ]
    clientSource <- findSource
      [ "lib/cluster/Database/Redis/Cluster/Client.hs"
      , "hask-redis-mux/lib/cluster/Database/Redis/Cluster/Client.hs"
      ]
    rootSource <- findSource
      [ "lib/redis/Database/Redis.hs"
      , "hask-redis-mux/lib/redis/Database/Redis.hs"
      ]
    connectorExports <- takeWhile (/= "  ) where") . lines
      <$> readFile connectorSource
    clientExports <- takeWhile (/= "  ) where") . lines
      <$> readFile clientSource
    rootFacade <- readFile rootSource
    forM_ [unlines connectorExports, rootFacade] $ \exports ->
      forM_
        [ "withConnectionTimeout"
        , "ConnectionSupervisor"
        , "ConnectorWithTimeout"
        , "Database.Redis.Internal.Connector"
        ] $ \name -> exports `shouldNotContain` name
    forM_ [unlines clientExports, rootFacade] $ \exports ->
      forM_
        [ "createClusterClientWithBoundedConnector"
        , "createClusterClientWithFactories"
        ] $ \name -> exports `shouldNotContain` name

assertImmediateTimeout
  :: NodeAddress
  -> Either ConnectionSetupException client
  -> Expectation
assertImmediateTimeout endpoint = \case
  Left timeoutError -> do
    connectionTimeoutPhase timeoutError `shouldBe` DNSResolution
    connectionTimeoutEndpoint timeoutError `shouldBe` endpoint
    connectionTimeoutSeconds timeoutError `shouldBe` 0
  Right _ ->
    expectationFailure "timeout-aware helper unexpectedly connected"

clusterClientFields :: [String]
clusterClientFields =
  [ "clusterTopology\n"
  , "clusterTopology,"
  , "clusterTopology "
  , "clusterConnectionPool"
  , "clusterConnector"
  , "clusterRefreshLock"
  , "clusterMultiplexPool"
  , "clusterNodeTransport"
  ]

findSource :: [FilePath] -> IO FilePath
findSource candidates = do
  matches <- filterM doesFileExist candidates
  case matches of
    path : _ -> return path
    [] -> expectationFailure "Could not locate public API source" >> fail "unreachable"

-- | A backend that answers every command with one canned reply.
newtype Canned a = Canned {runCanned :: RespData -> IO a}

instance Functor Canned where
  fmap f (Canned run) = Canned (fmap f . run)

instance Applicative Canned where
  pure value = Canned (const (pure value))
  Canned runF <*> Canned runA = Canned (\reply -> runF reply <*> runA reply)

instance Monad Canned where
  Canned run >>= next = Canned (\reply -> run reply >>= \a -> runCanned (next a) reply)

instance MonadIO Canned where
  liftIO = Canned . const

instance RedisCommands Canned where
  interpretCommandDescriptor _ = Canned pure

-- | A caller's own result type, decoded through an @…As@ variant.
newtype Stored = Stored ByteString
  deriving (Eq, Show)

instance FromResp Stored where
  fromResp (RespBulkString value) = Right (Stored value)
  fromResp reply                  = Left (RedisConversionError reply)

-- | The calls from the issue: a discarded result, a voided result and a
-- result that is only printed all compile with no annotation, for any
-- backend.
unannotatedCalls :: (RedisCommands m) => m ()
unannotatedCalls = do
  _ <- set "k" "v"
  void (del ["k"])
  n <- incr "k"
  liftIO (print n)

naturalResultTypesSpec :: Spec
naturalResultTypesSpec = describe "natural command result types" $ do
  it "needs no annotation on any backend" $ do
    let direct :: RedisCommandClient PlainTextClient ()
        direct = unannotatedCalls
        standalone :: StandaloneCommandClient ()
        standalone = unannotatedCalls
        cluster :: ClusterCommandClient PlainTextClient ()
        cluster = unannotatedCalls
    direct `seq` standalone `seq` cluster `seq` (pure () :: IO ())

  it "decodes each reply to its natural type" $ do
    runCanned (set "k" "v") (RespSimpleString "OK") `shouldReturn` ()
    runCanned (get "k") (RespBulkString "v") `shouldReturn` Just "v"
    runCanned (get "k") RespNullBulkString `shouldReturn` Nothing
    runCanned (incr "k") (RespInteger 3) `shouldReturn` 3
    runCanned (del ["k"]) (RespInteger 1) `shouldReturn` 1
    runCanned (expire "k" 1) (RespInteger 0) `shouldReturn` False
    runCanned (mget ["a", "b"]) (RespArray [RespBulkString "x", RespNullBulkString])
      `shouldReturn` [Just "x", Nothing]
    runCanned (hgetall "h") (RespArray (RespBulkString <$> ["f", "v"]))
      `shouldReturn` [("f", "v")]
    runCanned (zscore "z" "m") (RespBulkString "1.5") `shouldReturn` Just 1.5
    runCanned (zrank "z" "m") RespNullBulkString `shouldReturn` Nothing
    runCanned (incrbyfloat "k" 0.5) (RespBulkString "10.5") `shouldReturn` 10.5
    runCanned ping (RespSimpleString "PONG") `shouldReturn` "PONG"

  it "reports a reply of the wrong shape as a conversion error" $
    runCanned (incr "k") (RespBulkString "nope")
      `shouldThrow` (== RedisConversionError (RespBulkString "nope"))

  it "keeps server errors for commands that return ()" $
    runCanned (set "k" "v") (RespError "ERR denied")
      `shouldThrow` (== RedisServerError "ERR denied")

  it "decodes stored values to a caller's type through the As variants" $ do
    runCanned (getAs "k") (RespBulkString "v") `shouldReturn` Stored "v"
    runCanned (getAs "k") (RespBulkString "v") `shouldReturn` RespBulkString "v"
    runCanned (hgetAs "h" "f") (RespBulkString "v") `shouldReturn` Stored "v"
    runCanned (lrangeAs "l" 0 (-1)) (RespArray [RespBulkString "a"])
      `shouldReturn` [RespBulkString "a"]
    runCanned (zrangeAs "z" 0 (-1) False) (RespArray [RespBulkString "a"])
      `shouldReturn` ["a" :: ByteString]

-- ---------------------------------------------------------------------------
-- The supported interface (ADR-0010)
-- ---------------------------------------------------------------------------

supportedInterfaceSpec :: Spec
supportedInterfaceSpec = describe "the supported interface (ADR-0010)" $ do
  it "re-exports no Internal module from the main library" $ do
    modules <- mainLibraryModules
    modules `shouldNotSatisfy` null
    filter (elem "Internal" . moduleComponents) modules `shouldBe` []

  it "exports none of the removed or moved names from any supported module" $ do
    exports <- supportedExports
    forM_ exports $ \(moduleName, section) -> do
      let names = exportedWords section
      forM_ removedNames $ \name ->
        (moduleName, name `elem` names) `shouldBe` (moduleName, False)
      forM_ ["ClientState (..)", "RedisCommandClient (..)", "ClusterClient (..)"] $
        \constructors ->
          (moduleName, constructors `isInfixOfString` section)
            `shouldBe` (moduleName, False)

  it "keeps the cluster client's fields out of every supported module" $ do
    exports <- supportedExports
    forM_ exports $ \(moduleName, section) ->
      forM_ clusterClientFieldNames $ \field ->
        (moduleName, field `elem` exportedWords section)
          `shouldBe` (moduleName, False)

  it "keeps runtime auth out of the environment commands (ADR-0011)" $ do
    exports <- supportedExports
    case lookup "Database.Redis.Env" exports of
      Just section -> exportedWords section `shouldNotContain` ["auth"]
      Nothing      -> expectationFailure "Database.Redis.Env is not re-exported"

  it "keeps reconnectBackoffDelays out of Database.Redis" $ do
    exports <- supportedExports
    case lookup "Database.Redis" exports of
      Just section ->
        exportedWords section `shouldNotContain` ["reconnectBackoffDelays"]
      Nothing -> expectationFailure "Database.Redis is not re-exported"

  it "configures a cluster pool with only the fields it reads" $ do
    let config = PoolConfig 2 5 Nothing
    maxConnectionsPerNode config `shouldBe` 2
    connectionTimeout config `shouldBe` 5

  it "configures a standalone client without a multiplexer count" $ do
    let config :: StandaloneConfig PlainTextClient
        config = StandaloneConfig
          (NodeAddress "localhost" 6379) clusterPlaintextConnector 5 Nothing
          Nothing
    standaloneConnectionTimeout config `shouldBe` 5

  it "tells a closed client from a lost connection" $ do
    let lost :: RedisClientError -> Bool
        lost = isConnectionLost
    lost (RedisLifecycleError RedisClientClosed) `shouldBe` False
    lost (RedisServerError "ERR boom") `shouldBe` False

-- | Names ADR-0010 removed from, or moved out of, the supported interface.
removedNames :: [String]
removedNames =
  [ -- Database.Redis.Cluster.Client
    "ClusterError", "MovedError", "AskError", "ClusterDownError"
  , "TryAgainError", "CrossSlotError", "RedisCommandError"
  , "MaxRetriesExceeded", "TopologyError", "ConnectionError"
  , "ConnectionTimeoutError", "ClusterAuthenticationError"
  , "ClusterClientClosed"
    -- Renamed or removed by ADR-0011
  , "ClusterAuthentication", "ClusterPassword", "ClusterACL"
  , "ClusterAuthenticationException", "ClusterAuthenticationFailed"
  , "ClusterRuntimeAuthenticationUnsupported"
  , "createClusterClientWithAuthentication"
  , "withClusterClientAuthentication", "createPoolWithAuthentication"
  , "executeKeyedClusterCommandUsingDelay"
  , "executeKeylessClusterCommandUsingDelay"
  , "RedirectionInfo", "parseRedirectionError"
    -- Database.Redis.Command
  , "unRedisCommandClient", "wrapInRay", "showBS", "parseWith"
  , "parseManyWith", "encodeSetBuilder", "encodeGetBuilder"
  , "geoRadiusFlagToList", "geoSearchFromToList", "geoSearchByToList"
  , "geoSearchOptionToList"
    -- Configuration fields
  , "standaloneMultiplexerCount", "maxRetries", "useTLS"
    -- Internal causes
  , "MultiplexerDead", "MultiplexerException"
  ]

clusterClientFieldNames :: [String]
clusterClientFieldNames =
  [ "clusterTopology"
  , "clusterConnectionPool"
  , "clusterConnector"
  , "clusterRefreshLock"
  , "clusterMultiplexPool"
  , "clusterNodeTransport"
  ]

-- | The modules the main library re-exports, read from the cabal file.
mainLibraryModules :: IO [String]
mainLibraryModules = do
  cabalSource <- findSource
    [ "hask-redis-mux.cabal"
    , "hask-redis-mux/hask-redis-mux.cabal"
    ]
  stanzas <- lines <$> readFile cabalSource
  let mainLibrary =
        takeWhile (not . ("library " `isPrefixOf`))
          . drop 1
          . dropWhile (/= "library")
          $ stanzas
      afterField =
        takeWhile isModuleLine
          . drop 1
          . dropWhile (not . ("reexported-modules:" `isInfixOfString`))
          $ mainLibrary
      isModuleLine line =
        let stripped = dropWhile isSpace line
        in not (null stripped) && not (':' `elem` stripped)
            && not ("--" `isPrefixOf` stripped)
  return
    [ filter (/= ',') (dropWhile isSpace (dropWhile (== ',') (dropWhile isSpace line)))
    | line <- afterField
    ]

-- | Each supported module's export list, read from its source.
supportedExports :: IO [(String, String)]
supportedExports = do
  modules <- mainLibraryModules
  forM modules $ \moduleName -> do
    let relative = map (\c -> if c == '.' then '/' else c) moduleName ++ ".hs"
        candidates =
          [ prefix ++ "lib/" ++ component ++ "/" ++ relative
          | prefix <- ["", "hask-redis-mux/"]
          , component <-
              [ "resp", "client", "crc16", "redis-command-client"
              , "cluster", "redis"
              ]
          ]
    source <- findSource candidates
    contents <- readFile source
    return (moduleName, exportSection contents)

-- | A module's export list. When the list re-exports whole modules, which
-- export what their import lists name, the imports are included too.
exportSection :: String -> String
exportSection contents =
  unlines $
    if any (("module " `isPrefixOf`) . dropWhile isSpace) (drop 1 exportList)
      then exportList ++ imports
      else exportList
  where
    header = dropWhile (not . ("module " `isPrefixOf`)) (lines contents)
    (exportList, rest) = break endsExports header
    imports =
      takeWhile isImportLine (drop 1 rest)
    isImportLine line =
      null line || "import " `isPrefixOf` line || " " `isPrefixOf` line
        || "--" `isPrefixOf` line
    endsExports line =
      let stripped = dropWhile isSpace line
      in stripped == "where" || ") where" `isPrefixOf` stripped

-- | The identifiers in an export list, without its comments.
exportedWords :: String -> [String]
exportedWords = words . map separate . unlines . map dropComment . lines
  where
    separate c
      | isAlphaNum c || c == '_' || c == '\'' || c == '.' = c
      | otherwise = ' '
    dropComment line = go line
      where
        go ('-' : '-' : _) = ""
        go (c : rest)      = c : go rest
        go []              = ""

moduleComponents :: String -> [String]
moduleComponents name = case break (== '.') name of
  (component, [])       -> [component]
  (component, _ : rest) -> component : moduleComponents rest

isInfixOfString :: String -> String -> Bool
isInfixOfString needle haystack =
  any (needle `isPrefixOf`) (suffixes haystack)
  where
    suffixes []               = [[]]
    suffixes whole@(_ : rest) = whole : suffixes rest
