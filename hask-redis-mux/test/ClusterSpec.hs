{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import           Control.Exception                        (SomeException,
                                                           evaluate, try)
import qualified Data.ByteString                          as BS
import qualified Data.ByteString.Char8                    as BS8
import           Data.Either                              (isLeft)
import qualified Data.Map.Strict                          as Map
import           Data.Maybe                               (isJust)
import qualified Data.Set                                 as Set
import           Data.Time.Clock                          (UTCTime,
                                                           getCurrentTime)
import           Data.Time.Clock.POSIX                    (posixSecondsToUTCTime)
import           Database.Redis.Cluster
import           Database.Redis.Cluster.Internal.Topology (applyMoved,
                                                           commitRefresh,
                                                           refreshCandidates)
import           Database.Redis.Resp                      (RespData (..))
import           Test.Hspec

main :: IO ()
main = hspec spec

spec :: Spec
spec = do
  describe "Hash tag extraction" $ do
    it "extracts hash tag from valid key" $ do
      extractHashTag "{user}:profile" `shouldBe` "user"
      extractHashTag "{user}:settings" `shouldBe` "user"
      extractHashTag "prefix{user}:profile" `shouldBe` "user"
      extractHashTag "prefix{user}" `shouldBe` "user"

    it "returns full key when no hash tag present" $ do
      extractHashTag "simple-key" `shouldBe` "simple-key"
      extractHashTag "key:with:colons" `shouldBe` "key:with:colons"

    it "uses only the first brace candidate" $ do
      extractHashTag "{first}{second}" `shouldBe` "first"
      extractHashTag "prefix{first}{second}" `shouldBe` "first"
      extractHashTag "prefix{}{second}" `shouldBe` "prefix{}{second}"
      extractHashTag "prefix{{first}}suffix" `shouldBe` "{first"

    it "falls back to the full key for empty or unmatched tags" $ do
      extractHashTag "{}" `shouldBe` "{}"
      extractHashTag "prefix{}suffix" `shouldBe` "prefix{}suffix"
      extractHashTag "{user" `shouldBe` "{user"
      extractHashTag "prefix{user" `shouldBe` "prefix{user"
      extractHashTag "user}" `shouldBe` "user}"

    it "handles special characters in hash tags" $ do
      extractHashTag "{user:1}" `shouldBe` "user:1"
      extractHashTag "{a-b}" `shouldBe` "a-b"
      extractHashTag "{tag.with.dots}" `shouldBe` "tag.with.dots"

    it "handles binary bytes without text decoding" $ do
      extractHashTag (BS.pack [0x00, 0x7b, 0xff, 0x7d, 0x01])
        `shouldBe` BS.singleton 0xff

  describe "Slot calculation" $ do
    it "matches Redis CLUSTER KEYSLOT vectors" $ do
      let vectors =
            [ ("simple-key", 6985),
              ("foo{bar}zap", 5061),
              ("{bar}zap", 5061),
              ("foo{}{bar}", 8363),
              ("foo{bar", 15278),
              ("foo}bar", 7223),
              ("foo{bar}{zap}", 5061),
              ("foo{{bar}}zap", 4015),
              ("a{tag}", 8338),
              ("b{tag}", 8338)
            ]
      mapM_ (\(key, slot) -> calculateSlot key `shouldBe` slot) vectors

    it "matches Redis CLUSTER KEYSLOT for binary keys" $ do
      calculateSlot (BS.pack [0x00, 0x7b, 0xff, 0x7d, 0x01])
        `shouldBe` 7920

    it "calculates same slot for keys with same hash tag" $ do
      let slot1 = calculateSlot "{user}:profile"
          slot2 = calculateSlot "{user}:settings"
      slot1 `shouldBe` slot2

    it "co-locates prefixed keys for multi-key routing" $ do
      calculateSlot "user:1{tenant}" `shouldBe` calculateSlot "user:2{tenant}"

    it "calculates different slots for different keys (usually)" $ do
      let slot1 = calculateSlot "key1"
          slot2 = calculateSlot "key2"
      -- Note: This could theoretically fail if both keys hash to same slot,
      -- but probability is very low
      slot1 `shouldNotBe` slot2

    it "handles empty key" $ do
      let slot = calculateSlot ""
      slot `shouldSatisfy` (< 16384)

    it "handles very long keys" $ do
      let longKey = BS8.replicate 1000 'x'
          slot = calculateSlot longKey
      slot `shouldSatisfy` (< 16384)

  describe "Topology parsing" $ do
    it "builds a complete topology with O(1) lookups" $ do
      currentTime <- getCurrentTime
      let response = clusterSlots
            [ slotRange 0 8191 (nodeRecord "127.0.0.1" 7000 "node-1") [],
              slotRange 8192 16383 (nodeRecord "redis-2.example" 7001 "node-2") []
            ]
      case parseClusterSlots response currentTime of
        Left err -> expectationFailure $ "Parsing failed: " ++ err
        Right topology -> do
          Map.size (topologyNodes topology) `shouldBe` 2
          findNodeAddressForSlot topology 0 `shouldBe` Just (NodeAddress "127.0.0.1" 7000)
          findNodeAddressForSlot topology 8191 `shouldBe` Just (NodeAddress "127.0.0.1" 7000)
          findNodeAddressForSlot topology 8192 `shouldBe` Just (NodeAddress "redis-2.example" 7001)
          findNodeAddressForSlot topology 16383 `shouldBe` Just (NodeAddress "redis-2.example" 7001)
          mapM_
            (\slot -> findNodeForSlot topology slot `shouldSatisfy` isJust)
            [0 .. 16383]

    it "allows one node to own multiple disjoint ranges" $ do
      currentTime <- getCurrentTime
      let response = clusterSlots
            [ slotRange 0 100 (nodeRecord "127.0.0.1" 7000 "node-1") [],
              slotRange 101 16383 (nodeRecord "127.0.0.1" 7000 "node-1") []
            ]
      case parseClusterSlots response currentTime of
        Left err -> expectationFailure $ "Parsing failed: " ++ err
        Right topology ->
          case Map.lookup "node-1" (topologyNodes topology) of
            Nothing -> expectationFailure "node-1 was not recorded"
            Just node -> nodeSlotsServed node `shouldBe`
              [ SlotRange 0 100 "node-1" [],
                SlotRange 101 16383 "node-1" []
              ]

    it "parses response with replicas" $ do
      currentTime <- getCurrentTime
      let response = clusterSlots
            [ slotRange
                0
                16383
                (nodeRecord "127.0.0.1" 7000 "master-1")
                [nodeRecord "127.0.0.1" 7003 "replica-1"]
            ]
      case parseClusterSlots response currentTime of
        Left err -> expectationFailure $ "Parsing failed: " ++ err
        Right topology -> do
          nodeReplicas (topologyNodes topology Map.! "master-1")
            `shouldBe` ["replica-1"]
          nodeRole (topologyNodes topology Map.! "replica-1")
            `shouldBe` Replica

    it "rejects negative, reversed, out-of-range, and overflow-sized ranges" $ do
      currentTime <- getCurrentTime
      let invalidRanges =
            [ slotRange (-1) 16383 validMaster [],
              slotRange 0 (-1) validMaster [],
              slotRange 10 9 validMaster [],
              slotRange 0 16384 validMaster [],
              slotRange 16384 16384 validMaster [],
              slotRange 0 (10 ^ (100 :: Int)) validMaster []
            ]
      mapM_
        (\entry ->
          parseClusterSlots (clusterSlots [entry]) currentTime
            `shouldSatisfy` isLeft)
        invalidRanges

    it "rejects ports outside the Redis TCP range before conversion" $ do
      currentTime <- getCurrentTime
      let invalidPorts = [-1, 0, 65536, 10 ^ (100 :: Int)]
      mapM_
        (\port ->
          shouldFailWith
            "port outside 1-65535"
            (clusterSlots [slotRange 0 16383 (nodeRecord "127.0.0.1" port "node-1") []])
            currentTime)
        invalidPorts

    it "accepts the minimum and maximum valid TCP ports" $ do
      currentTime <- getCurrentTime
      let response = clusterSlots
            [ slotRange 0 8191 (nodeRecord "127.0.0.1" 1 "node-low") [],
              slotRange 8192 16383 (nodeRecord "127.0.0.2" 65535 "node-high") []
            ]
      case parseClusterSlots response currentTime of
        Left err -> expectationFailure $ "Parsing failed: " ++ err
        Right topology -> do
          findNodeAddressForSlot topology 0
            `shouldBe` Just (NodeAddress "127.0.0.1" 1)
          findNodeAddressForSlot topology 16383
            `shouldBe` Just (NodeAddress "127.0.0.2" 65535)

    it "rejects empty or unusable hosts and node IDs" $ do
      currentTime <- getCurrentTime
      mapM_
        (\host ->
          parseClusterSlots
            (clusterSlots [slotRange 0 16383 (nodeRecord host 7000 "node-1") []])
            currentTime
            `shouldSatisfy` isLeft)
        ["", "?", "bad host", BS.pack [0x7f], BS.pack [0xff]]
      shouldFailWith
        "empty node ID"
        (clusterSlots [slotRange 0 16383 (nodeRecord "127.0.0.1" 7000 "") []])
        currentTime

    it "rejects invalid node record shapes" $ do
      currentTime <- getCurrentTime
      let invalidRecords =
            [ RespBulkString "not-an-array",
              RespArray [],
              RespArray [RespBulkString "127.0.0.1"],
              RespArray [RespInteger 1, RespInteger 7000, RespBulkString "node-1"],
              RespArray [RespBulkString "127.0.0.1", RespBulkString "7000", RespBulkString "node-1"],
              RespArray [RespBulkString "127.0.0.1", RespInteger 7000, RespInteger 1]
            ]
      mapM_
        (\record ->
          parseClusterSlots (clusterSlots [slotRange 0 16383 record []]) currentTime
            `shouldSatisfy` isLeft)
        invalidRecords

    it "rejects missing slot coverage" $ do
      currentTime <- getCurrentTime
      shouldFailWith "does not cover slot 0" (clusterSlots []) currentTime
      shouldFailWith
        "does not cover slot 101"
        (clusterSlots
          [ slotRange 0 100 validMaster [],
            slotRange 102 16383 (nodeRecord "127.0.0.2" 7001 "node-2") []
          ])
        currentTime

    it "rejects exact, contained, partial, and out-of-order overlaps" $ do
      currentTime <- getCurrentTime
      let node2Record = nodeRecord "127.0.0.2" 7001 "node-2"
          overlapCases :: [(String, Int, RespData)]
          overlapCases =
            [ ( "exact duplicate for the same node",
                0,
                clusterSlots
                  [ slotRange 0 16383 validMaster [],
                    slotRange 0 16383 validMaster []
                  ]
              ),
              ( "contained range with conflicting ownership",
                100,
                clusterSlots
                  [ slotRange 0 16383 validMaster [],
                    slotRange 100 200 node2Record []
                  ]
              ),
              ( "partial overlap for the same node",
                100,
                clusterSlots
                  [ slotRange 0 100 validMaster [],
                    slotRange 100 16383 validMaster []
                  ]
              ),
              ( "out-of-order partial overlap with conflicting ownership",
                100,
                clusterSlots
                  [ slotRange 100 16383 validMaster [],
                    slotRange 0 100 node2Record []
                  ]
              )
            ]
      mapM_
        (\(label, overlappingSlot, response) ->
          case parseClusterSlots response currentTime of
            Left err ->
              err `shouldContain`
                ("assigns slot " ++ show overlappingSlot ++ " more than once")
            Right _ ->
              expectationFailure $
                "Expected overlap validation failure for " ++ label)
        overlapCases

    it "rejects conflicting addresses and roles for a repeated node ID" $ do
      currentTime <- getCurrentTime
      let conflictingAddress = clusterSlots
            [ slotRange 0 100 validMaster [],
              slotRange 101 16383 (nodeRecord "127.0.0.2" 7001 "node-1") []
            ]
          conflictingRole = clusterSlots
            [ slotRange
                0
                100
                validMaster
                [nodeRecord "127.0.0.2" 7001 "node-2"],
              slotRange 101 16383 (nodeRecord "127.0.0.2" 7001 "node-2") []
            ]
      shouldFailWith "conflicting addresses" conflictingAddress currentTime
      shouldFailWith "both master and replica" conflictingRole currentTime

    it "is total across a deterministic matrix of malformed nested RESP values" $ do
      currentTime <- getCurrentTime
      mapM_
        (\(label, response) -> do
          result <- try $ evaluate $
            case parseClusterSlots response currentTime of
              Left err       -> length err
              Right topology -> forceTopology topology
          case (result :: Either SomeException Int) of
            Left err ->
              expectationFailure $
                "Synchronous exception for malformed case " ++ label
                  ++ ": " ++ show err
            Right _ -> return ()
          case parseClusterSlots response currentTime of
            Left err -> length err `shouldSatisfy` (> 0)
            Right _ ->
              expectationFailure $
                "Expected Left for malformed case " ++ label)
        malformedTopologyResponses

  describe "Node lookup" $ do
    it "returns Nothing for invalid or unowned slots" $ do
      currentTime <- getCurrentTime
      let emptyTopology = either error id $ fromSlotRanges currentTime [] []
          partialTopology =
            either error id $ fromSlotRanges currentTime
              [("node-1", NodeAddress "127.0.0.1" 7000)]
              [SlotRange 0 0 "node-1" []]
      findNodeForSlot emptyTopology 0 `shouldBe` Nothing
      findNodeAddressForSlot emptyTopology 0 `shouldBe` Nothing
      findNodeForSlot partialTopology 1 `shouldBe` Nothing
      findNodeAddressForSlot partialTopology 1 `shouldBe` Nothing
      findNodeForSlot partialTopology 16384 `shouldBe` Nothing
      findNodeAddressForSlot partialTopology 16384 `shouldBe` Nothing

    it "rejects slot ranges with unusable addresses" $ do
      currentTime <- getCurrentTime
      fromSlotRanges currentTime
        [("node-1", NodeAddress "" 7000)]
        [SlotRange 0 16383 "node-1" []]
        `shouldSatisfy` isLeft
      fromSlotRanges currentTime
        [("node-1", NodeAddress "127.0.0.1" 0)]
        [SlotRange 0 16383 "node-1" []]
        `shouldSatisfy` isLeft
      fromSlotRanges currentTime [] [SlotRange 0 16383 "node-1" []]
        `shouldSatisfy` isLeft

  describe "Topology construction" $ do
    it "builds nodes, roles and replicas from slot ranges" $ do
      let nodes = topologyNodes twoMasters
      Map.keys nodes `shouldBe` ["master-a", "master-b", "replica-a"]
      nodeRole <$> Map.lookup "replica-a" nodes `shouldBe` Just Replica
      nodeReplicas <$> Map.lookup "master-a" nodes `shouldBe` Just ["replica-a"]
      map nodeId (masters twoMasters) `shouldBe` ["master-a", "master-b"]
      ownerOf twoMasters 0 `shouldBe` Just addressA
      ownerOf twoMasters 16383 `shouldBe` Just addressB
      findNodeForSlot twoMasters 8192 `shouldBe` Just "master-b"

    it "rejects overlapping ranges and nodes with two roles" $ do
      fromSlotRanges epoch [("a", addressA), ("b", addressB)]
        [SlotRange 0 10 "a" [], SlotRange 10 20 "b" []]
        `shouldSatisfy` isLeft
      fromSlotRanges epoch [("a", addressA), ("b", addressB)]
        [SlotRange 0 10 "a" ["b"], SlotRange 11 20 "b" []]
        `shouldSatisfy` isLeft

  describe "MOVED routes" $ do
    it "routes a moved slot to the new address and leaves others alone" $ do
      let moved = applyMoved 5 addressC twoMasters
      ownerOf moved 5 `shouldBe` Just addressC
      ownerOf moved 4 `shouldBe` Just addressA
      ownerOf moved 6 `shouldBe` Just addressA

    it "takes the slot from its old owner in the node view" $ do
      let moved = applyMoved 5 addressC twoMasters
          rangesOf nodeIdBS =
            maybe [] nodeSlotsServed $ Map.lookup nodeIdBS (topologyNodes moved)
      map (\r -> (slotStart r, slotEnd r)) (rangesOf "master-a")
        `shouldBe` [(0, 4), (6, 8191)]
      map (\r -> (slotStart r, slotEnd r)) (rangesOf "replica-a")
        `shouldBe` [(0, 4), (6, 8191)]
      findNodeForSlot moved 5 `shouldBe` Nothing

    it "gives the slot to the known node at the new address" $ do
      let moved = applyMoved 5 addressB twoMasters
          masterB = Map.lookup "master-b" (topologyNodes moved)
      findNodeForSlot moved 5 `shouldBe` Just "master-b"
      map (\r -> (slotStart r, slotEnd r)) . nodeSlotsServed <$> masterB
        `shouldBe` Just [(8192, 16383), (5, 5)]

    it "promotes a replica that a MOVED reply names" $ do
      let moved = applyMoved 5 addressReplica twoMasters
      nodeRole <$> Map.lookup "replica-a" (topologyNodes moved)
        `shouldBe` Just Master
      findNodeForSlot moved 5 `shouldBe` Just "replica-a"

    it "drops the route when MOVED names the confirmed owner again" $ do
      let restored = applyMoved 5 addressA $ applyMoved 5 addressC twoMasters
      restored `shouldBe` twoMasters

    it "ignores slots outside the slot space" $
      applyMoved 16384 addressC twoMasters `shouldBe` twoMasters

    it "offers route targets as refresh candidates before serving masters" $ do
      refreshCandidates twoMasters `shouldBe` [addressA, addressB]
      refreshCandidates (applyMoved 5 addressC twoMasters)
        `shouldBe` [addressC, addressA, addressB]

    it "stops offering a master whose every slot moved away" $ do
      let single = fromRanges [("a", addressA)] [SlotRange 0 1 "a" []]
          moved = applyMoved 0 addressB $ applyMoved 1 addressB single
      refreshCandidates moved `shouldBe` [addressB]

  describe "Refresh commits" $ do
    it "keeps routes learned while the snapshot was fetched" $ do
      let current = applyMoved 5 addressC twoMasters
          committed = commitRefresh [] twoMasters current
      ownerOf committed 5 `shouldBe` Just addressC

    it "stops treating a route as provisional once a snapshot confirms it" $ do
      let current = applyMoved 5 addressC twoMasters
          confirming =
            fromRanges [("c", addressC)] [SlotRange 0 16383 "c" []]
          later = fromRanges [("b", addressB)] [SlotRange 0 16383 "b" []]
          committed = commitRefresh [] confirming current
      ownerOf committed 5 `shouldBe` Just addressC
      committed `shouldBe` confirming
      ownerOf (commitRefresh [] later committed) 5 `shouldBe` Just addressB

    it "applies explicit routes before the current topology's routes" $ do
      let current = applyMoved 5 addressC twoMasters
          committed = commitRefresh [(5, addressB), (6, addressB)] twoMasters current
      ownerOf committed 5 `shouldBe` Just addressC
      ownerOf committed 6 `shouldBe` Just addressB

    it "takes the snapshot's nodes and update time" $ do
      let later = posixSecondsToUTCTime 60
          refreshed =
            either error id $
              fromSlotRanges later [("b", addressB)] [SlotRange 0 16383 "b" []]
          committed = commitRefresh [] refreshed twoMasters
      topologyUpdateTime committed `shouldBe` later
      Map.keys (topologyNodes committed) `shouldBe` ["b"]

epoch :: UTCTime
epoch = posixSecondsToUTCTime 0

addressA, addressB, addressC, addressReplica :: NodeAddress
addressA = NodeAddress "10.0.0.1" 7000
addressB = NodeAddress "10.0.0.2" 7000
addressC = NodeAddress "10.0.0.3" 7000
addressReplica = NodeAddress "10.0.0.4" 7000

fromRanges :: [(BS.ByteString, NodeAddress)] -> [SlotRange] -> ClusterTopology
fromRanges addresses = either error id . fromSlotRanges epoch addresses

-- | Masters A (0-8191, with a replica) and B (8192-16383).
twoMasters :: ClusterTopology
twoMasters =
  fromRanges
    [ ("master-a", addressA)
    , ("master-b", addressB)
    , ("replica-a", addressReplica)
    ]
    [ SlotRange 0 8191 "master-a" ["replica-a"]
    , SlotRange 8192 16383 "master-b" []
    ]

clusterSlots :: [RespData] -> RespData
clusterSlots = RespArray

slotRange :: Integer -> Integer -> RespData -> [RespData] -> RespData
slotRange start end master replicas =
  RespArray (RespInteger start : RespInteger end : master : replicas)

nodeRecord :: BS.ByteString -> Integer -> BS.ByteString -> RespData
nodeRecord host port nodeIdBS =
  RespArray
    [ RespBulkString host,
      RespInteger port,
      RespBulkString nodeIdBS
    ]

validMaster :: RespData
validMaster = nodeRecord "127.0.0.1" 7000 "node-1"

malformedTopologyResponses :: [(String, RespData)]
malformedTopologyResponses =
  labelCases "top-level value" malformedTopLevel
    ++ labelCases "slot-range entry" (map (clusterSlots . pure) malformedRangeEntries)
    ++ labelCases "range start" (map rangeWithStart malformedIntegerValues)
    ++ labelCases "range end" (map rangeWithEnd malformedIntegerValues)
    ++ labelCases "master node" (map rangeWithMaster malformedNodeValues)
    ++ labelCases "replica node" (map rangeWithReplica malformedNodeValues)
    ++ labelCases "node host" (map (rangeWithNodeField 0) malformedBulkStringValues)
    ++ labelCases "node port" (map (rangeWithNodeField 1) malformedIntegerValues)
    ++ labelCases "node ID" (map (rangeWithNodeField 2) malformedBulkStringValues)
  where
    malformedAtoms =
      [ RespSimpleString "simple",
        RespError "ERR malformed",
        RespInteger 7,
        RespBulkString "bulk",
        RespNullBulkString,
        RespSet (Set.fromList [RespInteger 1, RespNullBulkString]),
        RespMap (Map.fromList [(RespBulkString "key", RespArray [RespNullBulkString])])
      ]
    nestedArrays =
      [ RespArray [],
        RespArray [RespNullBulkString],
        RespArray [RespArray []],
        RespArray [RespArray [RespArray [RespNullBulkString]]]
      ]
    malformedTopLevel = malformedAtoms ++ nestedArrays
    malformedRangeEntries = malformedAtoms ++ nestedArrays
    malformedNodeValues = malformedAtoms ++ nestedArrays
    malformedIntegerValues =
      [ RespSimpleString "0",
        RespError "ERR integer",
        RespBulkString "0",
        RespNullBulkString,
        RespSet (Set.singleton (RespInteger 0)),
        RespMap (Map.singleton (RespBulkString "0") (RespInteger 0))
      ] ++ nestedArrays
    malformedBulkStringValues =
      [ RespSimpleString "text",
        RespError "ERR bulk",
        RespInteger 1,
        RespNullBulkString,
        RespSet (Set.singleton (RespBulkString "text")),
        RespMap (Map.singleton (RespBulkString "key") (RespBulkString "value"))
      ] ++ nestedArrays
    rangeWithStart value =
      clusterSlots [RespArray [value, RespInteger 16383, validMaster]]
    rangeWithEnd value =
      clusterSlots [RespArray [RespInteger 0, value, validMaster]]
    rangeWithMaster value =
      clusterSlots [slotRange 0 16383 value []]
    rangeWithReplica value =
      clusterSlots [slotRange 0 16383 validMaster [value]]
    rangeWithNodeField fieldIndex value =
      clusterSlots
        [ slotRange
            0
            16383
            (RespArray (replaceAt fieldIndex value validNodeFields))
            []
        ]
    validNodeFields =
      [ RespBulkString "127.0.0.1",
        RespInteger 7000,
        RespBulkString "node-1"
      ]

labelCases :: String -> [RespData] -> [(String, RespData)]
labelCases position =
  zipWith
    (\index response -> (position ++ " #" ++ show index, response))
    [0 :: Int ..]

replaceAt :: Int -> a -> [a] -> [a]
replaceAt index replacement values =
  take index values ++ [replacement] ++ drop (index + 1) values

forceTopology :: ClusterTopology -> Int
forceTopology topology =
  length (show topology)
    + Map.foldl'
        (\total node ->
          total
            + BS.length (nodeId node)
            + length (nodeHost (nodeAddress node))
            + nodePort (nodeAddress node)
            + length (nodeSlotsServed node)
            + length (nodeReplicas node))
        0
        (topologyNodes topology)

shouldFailWith :: String -> RespData -> UTCTime -> Expectation
shouldFailWith expected response currentTime =
  case parseClusterSlots response currentTime of
    Left err -> err `shouldContain` expected
    Right _ -> expectationFailure $ "Expected topology validation failure containing: " ++ expected
