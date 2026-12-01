{-# LANGUAGE OverloadedStrings #-}

-- | The cluster topology: which node owns each hash slot.
--
-- 'ClusterTopology' is opaque. A topology is built from a @CLUSTER SLOTS@
-- reply ('parseClusterSlots') or from slot ranges ('fromSlotRanges'), is
-- patched by MOVED replies ('applyMoved') and is replaced by a refreshed
-- snapshot ('commitRefresh'). Everything else reads it through 'ownerOf',
-- 'masters', 'topologyNodes' and 'refreshCandidates'.
--
-- Internally a topology is one confirmed snapshot plus a set of provisional
-- routes. The snapshot holds each node once, with its slot ranges, and a
-- slot index derived from those ranges when the snapshot is built. A
-- provisional route is a slot that a MOVED reply sent somewhere else; it
-- overrides the snapshot for that slot until a refreshed snapshot agrees
-- with it.
--
-- Nodes that leave the topology are not evicted from the multiplexer pool.
-- A provisional route may point at an address no snapshot has named yet,
-- so leaving the snapshot does not mean a node is unreachable or unused;
-- and closing a node's multiplexers would fail any command already queued
-- on them. A departed node costs one idle multiplexer until the client is
-- closed.
module Database.Redis.Cluster.Internal.Topology
  ( -- * Nodes
    NodeRole (..)
  , NodeAddress (..)
  , ClusterNode (..)
  , SlotRange (..)
    -- * Topology
  , ClusterTopology
  , parseClusterSlots
  , fromSlotRanges
  , topologyUpdateTime
    -- * Routing
  , ownerOf
  , findNodeForSlot
  , masters
  , topologyNodes
  , refreshCandidates
    -- * Changes
  , applyMoved
  , commitRefresh
  ) where

import           Control.Monad         (foldM, unless, when)
import           Data.ByteString       (ByteString)
import qualified Data.ByteString       as BS
import qualified Data.ByteString.Char8 as BS8
import           Data.IntMap.Strict    (IntMap)
import qualified Data.IntMap.Strict    as IntMap
import           Data.List             (find, foldl')
import           Data.Map.Strict       (Map)
import qualified Data.Map.Strict       as Map
import           Data.Time             (UTCTime)
import           Data.Vector           (Vector)
import qualified Data.Vector           as V
import           Data.Word             (Word16)
import           Database.Redis.Resp   (RespData (..))

-- | Node role in the cluster
data NodeRole = Master | Replica
  deriving (Show, Eq)

-- | Network address for connecting to a cluster node.
data NodeAddress = NodeAddress
  { nodeHost :: String,
    nodePort :: Int
  }
  deriving (Show, Eq, Ord)

-- | A cluster node with its identity, address, role, and slot assignments.
data ClusterNode = ClusterNode
  { nodeId          :: ByteString,
    nodeAddress     :: NodeAddress,
    nodeRole        :: NodeRole,
    nodeSlotsServed :: [SlotRange],
    nodeReplicas    :: [ByteString] -- Node IDs of replicas
  }
  deriving (Show, Eq)

-- | A contiguous range of hash slots and the nodes responsible for them.
data SlotRange = SlotRange
  { slotStart    :: Word16, -- 0-16383
    slotEnd      :: Word16,
    slotMaster   :: ByteString, -- Node ID reference
    slotReplicas :: [ByteString] -- Node ID references
  }
  deriving (Show, Eq)

-- | Who a confirmed snapshot says owns a slot.
data SlotOwner
  = Unowned
  | Owner !ByteString !NodeAddress
  deriving (Show, Eq)

-- | A snapshot of the cluster topology. Build one with 'parseClusterSlots'
-- or 'fromSlotRanges'.
data ClusterTopology = ClusterTopology
  { confirmedNodes    :: !(Map ByteString ClusterNode)
    -- ^ The snapshot's nodes. Each slot range is stored here once.
  , confirmedOwners   :: !(Vector SlotOwner)
    -- ^ 16384 entries, derived from 'confirmedNodes' when the snapshot is
    -- built and never patched. The routing hot path reads it.
  , provisionalRoutes :: !(IntMap NodeAddress)
    -- ^ Slots a MOVED reply sent somewhere the snapshot does not say.
  , updateTime        :: !UTCTime
  }
  deriving (Show, Eq)

-- | When the confirmed snapshot was taken.
topologyUpdateTime :: ClusterTopology -> UTCTime
topologyUpdateTime = updateTime

slotCount :: Int
slotCount = 16384

-- | Build a topology from node addresses and the slot ranges they serve.
--
-- Every node a range names must have an address. A node is a master when it
-- is some range's 'slotMaster' and a replica when it is listed in some
-- range's 'slotReplicas'; it may not be both. A listed node no range names
-- is a master without slots. Ranges may leave slots unowned but may not
-- overlap.
fromSlotRanges
  :: UTCTime
  -> [(ByteString, NodeAddress)]
  -> [SlotRange]
  -> Either String ClusterTopology
fromSlotRanges currentTime addresses ranges = do
  mapM_ validateAddress addresses
  addressMap <- foldM addAddress Map.empty addresses
  withRanges <- foldM (addRange addressMap) Map.empty ranges
  let slotless =
        Map.fromList
          [ (nodeIdBS, ClusterNode nodeIdBS address Master [] [])
          | (nodeIdBS, address) <- Map.toList addressMap
          , not (Map.member nodeIdBS withRanges)
          ]
      nodes = Map.union withRanges slotless
  owners <- foldM (assignRange nodes) (V.replicate slotCount Unowned) ranges
  return ClusterTopology
    { confirmedNodes = nodes
    , confirmedOwners = owners
    , provisionalRoutes = IntMap.empty
    , updateTime = currentTime
    }
  where
    validateAddress (nodeIdBS, address)
      | BS.null nodeIdBS = Left "topology node has an empty node ID"
      | null (nodeHost address) =
          Left $ "topology node " ++ show nodeIdBS ++ " has an empty host"
      | nodePort address < 1 || nodePort address > 65535 =
          Left $
            "topology node " ++ show nodeIdBS ++ " has port outside 1-65535: "
              ++ show (nodePort address)
      | otherwise = Right ()

    addAddress addressMap (nodeIdBS, address) =
      case Map.lookup nodeIdBS addressMap of
        Just existing
          | existing /= address ->
              Left $
                "CLUSTER SLOTS node " ++ show nodeIdBS
                  ++ " has conflicting addresses "
                  ++ show existing ++ " and " ++ show address
        _ -> Right $ Map.insert nodeIdBS address addressMap

    addRange addressMap nodes range = do
      when (slotStart range > slotEnd range
              || fromIntegral (slotEnd range) >= slotCount) $
        Left $
          "topology slot range " ++ show (slotStart range) ++ "-"
            ++ show (slotEnd range) ++ " is invalid"
      let replicaIds = unique (slotReplicas range)
      withMaster <-
        insertNode addressMap range replicaIds Master (slotMaster range) nodes
      foldM
        (\acc replicaId -> insertNode addressMap range [] Replica replicaId acc)
        withMaster
        replicaIds

    insertNode addressMap range replicaIds role nodeIdBS nodes = do
      address <- case Map.lookup nodeIdBS addressMap of
        Nothing -> Left $ "topology node " ++ show nodeIdBS ++ " has no address"
        Just address -> Right address
      case Map.lookup nodeIdBS nodes of
        Nothing ->
          Right $
            Map.insert nodeIdBS
              (ClusterNode nodeIdBS address role [range] replicaIds)
              nodes
        Just node -> do
          unless (nodeRole node == role) $
            Left $
              "CLUSTER SLOTS node " ++ show nodeIdBS
                ++ " appears as both master and replica"
          Right $
            Map.insert nodeIdBS
              node
                { nodeSlotsServed = nodeSlotsServed node ++ [range],
                  nodeReplicas = unique (nodeReplicas node ++ replicaIds)
                }
              nodes

    assignRange nodes owners range =
      case find isAssigned rangeSlots of
        Just overlappingSlot ->
          Left $
            "CLUSTER SLOTS response assigns slot " ++ show overlappingSlot
              ++ " more than once"
        Nothing ->
          Right $ owners V.// [(fromIntegral slot, owner) | slot <- rangeSlots]
      where
        rangeSlots = [slotStart range .. slotEnd range]
        isAssigned slot = owners V.! fromIntegral slot /= Unowned
        owner =
          Owner (slotMaster range)
            (maybe (NodeAddress "" 0) nodeAddress $
              Map.lookup (slotMaster range) nodes)

-- | Parse and validate a complete @CLUSTER SLOTS@ response.
--
-- Successful topologies must cover every slot exactly once. Gaps and all
-- overlaps, including duplicate ranges for the same node, are rejected because
-- they represent incomplete or ambiguous routing snapshots. A node may own
-- multiple disjoint ranges when its address and role remain consistent.
-- Node records require a non-empty printable ASCII endpoint other than @?@, a
-- port in @1-65535@, and a non-empty node ID. Additional node metadata fields
-- are accepted and ignored.
parseClusterSlots :: RespData -> UTCTime -> Either String ClusterTopology
parseClusterSlots (RespArray slots) currentTime = do
  parsed <- mapM (uncurry parseSlotRange) (zip [0 :: Int ..] slots)
  let ranges = map fst parsed
      addresses = concatMap snd parsed
  topology <- fromSlotRanges currentTime addresses ranges
  case V.findIndex (== Unowned) (confirmedOwners topology) of
    Just missingSlot ->
      Left $ "CLUSTER SLOTS response does not cover slot " ++ show missingSlot
    Nothing -> Right topology
  where
    parseSlotRange
      :: Int
      -> RespData
      -> Either String (SlotRange, [(ByteString, NodeAddress)])
    parseSlotRange rangeIndex (RespArray (RespInteger start : RespInteger end : masterInfo : replicaInfos)) = do
      (startSlot, endSlot) <- validateSlotRange rangeIndex start end
      master <- parseNodeInfo ("master in slot range " ++ show start ++ "-" ++ show end) masterInfo
      replicas <- mapM
        (uncurry $ parseIndexedReplica start end)
        (zip [0 :: Int ..] replicaInfos)
      let range = SlotRange
            { slotStart = startSlot,
              slotEnd = endSlot,
              slotMaster = fst master,
              slotReplicas = unique (map fst replicas)
            }
      return (range, master : replicas)
    parseSlotRange rangeIndex other =
      Left $
        "CLUSTER SLOTS entry " ++ show rangeIndex
          ++ " must be an array containing start, end, and a master node: "
          ++ show other

    parseIndexedReplica
      :: Integer
      -> Integer
      -> Int
      -> RespData
      -> Either String (ByteString, NodeAddress)
    parseIndexedReplica start end replicaIndex =
      parseNodeInfo $
        "replica " ++ show replicaIndex
          ++ " in slot range " ++ show start ++ "-" ++ show end

    validateSlotRange :: Int -> Integer -> Integer -> Either String (Word16, Word16)
    validateSlotRange rangeIndex start end
      | start < 0 =
          Left $ rangeError rangeIndex $ "start slot is negative: " ++ show start
      | end < 0 =
          Left $ rangeError rangeIndex $ "end slot is negative: " ++ show end
      | start > end =
          Left $
            rangeError rangeIndex $
              "start slot " ++ show start ++ " exceeds end slot " ++ show end
      | end >= fromIntegral slotCount =
          Left $
            rangeError rangeIndex $
              "end slot " ++ show end ++ " is outside 0-" ++ show (slotCount - 1)
      | otherwise = Right (fromInteger start, fromInteger end)

    rangeError :: Int -> String -> String
    rangeError rangeIndex message =
      "CLUSTER SLOTS entry " ++ show rangeIndex ++ " has invalid range: " ++ message

    parseNodeInfo :: String -> RespData -> Either String (ByteString, NodeAddress)
    parseNodeInfo context (RespArray (RespBulkString host : RespInteger port : RespBulkString nodeIdBS : _))
      | BS.null host =
          Left $ "CLUSTER SLOTS " ++ context ++ " has an empty host"
      | host == "?" =
          Left $ "CLUSTER SLOTS " ++ context ++ " has unusable host \"?\""
      | BS.any isInvalidHostByte host =
          Left $ "CLUSTER SLOTS " ++ context ++ " has a non-printable host"
      | port < 1 || port > 65535 =
          Left $
            "CLUSTER SLOTS " ++ context ++ " has port outside 1-65535: "
              ++ show port
      | BS.null nodeIdBS =
          Left $ "CLUSTER SLOTS " ++ context ++ " has an empty node ID"
      | otherwise =
          Right (nodeIdBS, NodeAddress (BS8.unpack host) (fromInteger port))
    parseNodeInfo context other =
      Left $
        "CLUSTER SLOTS " ++ context
          ++ " must be an array containing bulk-string host, integer port, and bulk-string node ID: "
          ++ show other

    isInvalidHostByte byte = byte < 0x21 || byte > 0x7e
parseClusterSlots other _ = Left $ "Expected array of slot ranges, got: " ++ show other

unique :: Eq a => [a] -> [a]
unique = foldr (\item items -> if item `elem` items then items else item : items) []

-- | The address that serves a slot: a provisional MOVED route when there is
-- one, otherwise the confirmed owner. 'Nothing' for an unowned or
-- out-of-range slot. O(1) when there are no provisional routes.
ownerOf :: ClusterTopology -> Word16 -> Maybe NodeAddress
ownerOf topology slot
  | index >= slotCount = Nothing
  | IntMap.null (provisionalRoutes topology) = confirmed
  | otherwise =
      case IntMap.lookup index (provisionalRoutes topology) of
        Just address -> Just address
        Nothing      -> confirmed
  where
    index = fromIntegral slot
    confirmed =
      case V.unsafeIndex (confirmedOwners topology) index of
        Owner _ address -> Just address
        Unowned         -> Nothing
{-# INLINE ownerOf #-}

-- | The ID of the node that serves a slot. A slot on a provisional route
-- has the ID of the known node at that address, or 'Nothing' when no known
-- node has it.
findNodeForSlot :: ClusterTopology -> Word16 -> Maybe ByteString
findNodeForSlot topology slot
  | fromIntegral slot >= slotCount = Nothing
  | otherwise =
      case IntMap.lookup (fromIntegral slot) (provisionalRoutes topology) of
        Just address -> nodeId <$> nodeAtAddress address (confirmedNodes topology)
        Nothing ->
          case confirmedOwners topology V.! fromIntegral slot of
            Owner nodeIdBS _ -> Just nodeIdBS
            Unowned          -> Nothing

nodeAtAddress :: NodeAddress -> Map ByteString ClusterNode -> Maybe ClusterNode
nodeAtAddress address = find ((== address) . nodeAddress) . Map.elems

-- | Every known node, by ID, with the slots it serves. Provisional routes
-- move their slot to the known node at the new address, which becomes a
-- master; a route to an address no known node has removes the slot from
-- its old owner only.
topologyNodes :: ClusterTopology -> Map ByteString ClusterNode
topologyNodes topology
  | IntMap.null routes = confirmedNodes topology
  | otherwise =
      IntMap.foldlWithKey' addRoute
        (Map.map removeRouted $ confirmedNodes topology)
        routes
  where
    routes = provisionalRoutes topology

    removeRouted node =
      node {nodeSlotsServed = concatMap subtractRouted $ nodeSlotsServed node}

    subtractRouted range =
      let (_, fromStart) =
            IntMap.split (fromIntegral (slotStart range) - 1) routes
          (inRange, _) =
            IntMap.split (fromIntegral (slotEnd range) + 1) fromStart
       in splitAround range (map fromIntegral $ IntMap.keys inRange)

    splitAround range [] = [range]
    splitAround range (slot : rest)
      | slot == slotStart range =
          if slot == slotEnd range
            then []
            else splitAround range {slotStart = slot + 1} rest
      | otherwise =
          range {slotEnd = slot - 1}
            : if slot == slotEnd range
                then []
                else splitAround range {slotStart = slot + 1} rest

    addRoute nodes slot address =
      case nodeAtAddress address nodes of
        Nothing -> nodes
        Just node ->
          let slotWord = fromIntegral slot
           in Map.insert (nodeId node)
                node
                  { nodeRole = Master
                  , nodeSlotsServed =
                      nodeSlotsServed node
                        ++ [SlotRange slotWord slotWord (nodeId node) []]
                  }
                nodes

-- | Masters in the topology, in node-ID order. Every master selection in
-- the client derives from this list.
masters :: ClusterTopology -> [ClusterNode]
masters topology =
  [ node
  | node <- Map.elems $ topologyNodes topology
  , nodeRole node == Master
  ]

-- | Addresses worth asking for a fresh snapshot: provisional route targets
-- first, since a MOVED reply is newer than the snapshot, then masters that
-- serve at least one slot, in node-ID order.
refreshCandidates :: ClusterTopology -> [NodeAddress]
refreshCandidates topology =
  uniqueInOrder $
    IntMap.elems (provisionalRoutes topology)
      ++ [ nodeAddress node
         | node <- masters topology
         , not $ null $ nodeSlotsServed node
         ]

uniqueInOrder :: Ord a => [a] -> [a]
uniqueInOrder = go Map.empty
  where
    go _ [] = []
    go seen (item : items)
      | Map.member item seen = go seen items
      | otherwise = item : go (Map.insert item () seen) items

-- | Record a MOVED reply: the slot is served at the address until a refreshed
-- snapshot says otherwise. A route that matches the snapshot is not
-- provisional, and an out-of-range slot is ignored.
applyMoved :: Word16 -> NodeAddress -> ClusterTopology -> ClusterTopology
applyMoved slot address topology
  | index >= slotCount = topology
  | confirmedAddress topology slot == Just address =
      topology {provisionalRoutes = IntMap.delete index routes}
  | otherwise =
      topology {provisionalRoutes = IntMap.insert index address routes}
  where
    index = fromIntegral slot
    routes = provisionalRoutes topology

confirmedAddress :: ClusterTopology -> Word16 -> Maybe NodeAddress
confirmedAddress topology slot =
  case confirmedOwners topology V.!? fromIntegral slot of
    Just (Owner _ address) -> Just address
    _                      -> Nothing

-- | Replace the current topology with a refreshed snapshot.
--
-- The given routes and the current topology's provisional routes are
-- applied on top of the snapshot, the current ones last, so a MOVED reply
-- learned while the snapshot was being fetched is not lost. Routes the
-- snapshot already agrees with stop being provisional.
commitRefresh
  :: [(Word16, NodeAddress)]
  -> ClusterTopology
  -> ClusterTopology
  -> ClusterTopology
commitRefresh explicitRoutes refreshed current =
  foldl'
    (\topology (slot, address) -> applyMoved slot address topology)
    refreshed {provisionalRoutes = IntMap.empty}
    (explicitRoutes ++ currentRoutes)
  where
    currentRoutes =
      [ (fromIntegral slot, address)
      | (slot, address) <- IntMap.toList (provisionalRoutes current)
      ]
