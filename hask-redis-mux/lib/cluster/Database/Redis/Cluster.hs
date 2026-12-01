{-# LANGUAGE OverloadedStrings #-}

-- | Redis cluster topology model and slot routing.
--
-- Provides types for representing cluster nodes and slot ranges, the opaque
-- cluster topology, plus functions to compute hash slots, parse
-- @CLUSTER SLOTS@ responses, and look up which node owns a given slot.
--
-- @since 0.1.0.0
module Database.Redis.Cluster
  ( ClusterNode (..),
    SlotRange (..),
    ClusterTopology,
    NodeRole (..),
    NodeAddress (..),
    calculateSlot,
    extractHashTag,
    parseClusterSlots,
    fromSlotRanges,
    topologyUpdateTime,
    topologyNodes,
    masters,
    ownerOf,
    findNodeForSlot,
    findNodeAddressForSlot,
  )
where

import           Data.ByteString                          (ByteString)
import qualified Data.ByteString                          as BS
import           Data.Word                                (Word16)
import           Database.Redis.Cluster.Internal.Topology (ClusterNode (..),
                                                           ClusterTopology,
                                                           NodeAddress (..),
                                                           NodeRole (..),
                                                           SlotRange (..),
                                                           findNodeForSlot,
                                                           fromSlotRanges,
                                                           masters, ownerOf,
                                                           parseClusterSlots,
                                                           topologyNodes,
                                                           topologyUpdateTime)
import           Database.Redis.Crc16                     (crc16)

-- | Calculate the hash slot (0–16383) for a Redis key.
-- Respects hash tags: non-empty bytes inside the first brace candidate are hashed.
calculateSlot :: ByteString -> Word16
calculateSlot key =
  let !hashKey = extractHashTag key
  in crc16 hashKey
{-# INLINE calculateSlot #-}

-- | Extract the Redis Cluster hash tag from a key, if present.
-- The first opening brace and the first closing brace after it form the only
-- candidate. The enclosed bytes are used when non-empty; otherwise the full key
-- is returned.
-- Examples:
--   "{user}:profile" -> "user"
--   "prefix{user}:profile" -> "user"
--   "key" -> "key"
--   "{}" -> "{}"
--   "{user" -> "{user"
--   "foo{}{bar}" -> "foo{}{bar}"
extractHashTag :: ByteString -> ByteString
extractHashTag key =
  case BS.break (== 0x7b) key of
    (_, rest)
      | BS.null rest -> key
      | otherwise ->
          case BS.break (== 0x7d) (BS.tail rest) of
            (tag, closing)
              | not (BS.null tag) && not (BS.null closing) -> tag
              | otherwise -> key

-- | The 'NodeAddress' that serves a slot. Same as 'ownerOf'.
findNodeAddressForSlot :: ClusterTopology -> Word16 -> Maybe NodeAddress
findNodeAddressForSlot = ownerOf
{-# INLINE findNodeAddressForSlot #-}
