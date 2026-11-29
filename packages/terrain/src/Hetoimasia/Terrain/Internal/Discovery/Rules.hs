-- | The rules the ordinary edit path and the replacement path share, so that the two cannot disagree about them: how a rebuilt class
-- is named and allocated, which class a node belongs to once rebuilt classes have been merged, and which class a piece of a rebuilt
-- source grid is in.
--
-- State, ownership and lifetime: none. Pure functions of the records they are given.
module Hetoimasia.Terrain.Internal.Discovery.Rules
  ( allocateClasses
  , classRoot
  , pieceClassOf
  , pieceNodeOf
  , rootKnownIn
  ) where

import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Internal.Connectivity.Index (ComponentKey)
import Hetoimasia.Terrain.Internal.Discovery.Limits (maxLinkChain)
import Hetoimasia.Terrain.Internal.Discovery.Records

-- | The checked class allocator: the identity of the first of @n@ fresh classes and the header's next identity, or 'Nothing' when
-- the identities are exhausted. The next identity is never zero once a replacement has been staged, which is what marks the history
-- as live.
allocateClasses ∷ Header → Word64 → Maybe (Word64, Word64)
allocateClasses hdr n
  | hNextClass hdr > maxBound - n = Nothing
  | otherwise = Just (hNextClass hdr, max 1 (hNextClass hdr + n))

-- | The rebuilt class a node belongs to as far as the forest has merged rebuilt classes: the identity of the root of its chain while the
-- chain ends in a rebuilt class, and 'Nothing' otherwise (a class joined to a run or a source component keeps that space, which no
-- rebuilt identity names, so a class whose identity is zero is never confused with one).
classRoot ∷ Map RecordKey Record → Node → Maybe Word64
classRoot links start = case go (maxLinkChain + 1) start of
  ClassNode c → Just c
  FamNode c _ _ _ → Just c
  _ → case start of
    ClassNode c → Just c
    FamNode c _ _ _ → Just c
    _ → Nothing
  where
    go ∷ Int → Node → Node
    go n node
      | n <= 0 = node
      | otherwise = case Map.lookup (KeyLink node) links of
          Just (RecChild q) → go (n - 1) q
          _ → node

-- | The node of the piece of a rebuilt source component's grid that holds void @i@ of a cell, from the scanned membership.
pieceNodeOf ∷ Map RecordKey Record → ComponentKey → TileCoord → Int → Maybe Node
pieceNodeOf members key (TileCoord x y z) i = do
  cx ← cutOf 0 (axisValue x)
  cy ← cutOf 1 (axisValue y)
  cz ← cutOf 2 (axisValue z)
  case Map.lookup (KeyPiece key cz cy cx i) members of
    Just (RecPiece node) → Just node
    _ → Nothing
  where
    cutOf a v = case Map.lookupLE (KeyCut key a v) members of
      Just (KeyCut k a' c, RecCut) | k == key && a' == a → Just c
      _ → Nothing

-- | The rebuilt class of the piece of a rebuilt source component's grid that holds void @i@ of a cell, from the scanned membership and
-- links: 'Nothing' when the piece is in the source component's own space.
pieceClassOf ∷ Map RecordKey Record → Map RecordKey Record → ComponentKey → TileCoord → Int → Maybe Word64
pieceClassOf links members key tile i = case pieceNodeOf members key tile i of
  Just node → classRoot links node
  -- a cell of the component that has no piece (a source cell an edit restored) is in the class the component's root was joined to
  Nothing → case Map.lookup (KeyLink (SrcNode key)) links of
    Just (RecChild q@(ClassNode _)) → classRoot links q
    _ → Nothing

-- | Whether the chain of a node ends in a root that is known: a node with no link is an implicit root and is not counted here.
rootKnownIn ∷ Map RecordKey Record → Node → Bool
rootKnownIn links = go (maxLinkChain + 1)
  where
    go ∷ Int → Node → Bool
    go n node
      | n <= 0 = False
      | otherwise = case Map.lookup (KeyLink node) links of
          Just (RecRoot root) → rootKnown root
          Just (RecChild q) → go (n - 1) q
          _ → False
