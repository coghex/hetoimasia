-- | What the chunk step of the discovery model reads from two chunks' pocket answers alone: which faces of a chunk have
-- openings, the chunk across a face, and which pockets of two neighbouring chunks connect across the face they share.
--
-- Two pockets, one of each chunk, connect across the shared face exactly when an opening of one and an opening of the other
-- lie at the same position of the face, over levels that overlap, and the two cells' contents connect along the face's axis:
-- their portals on it overlap over positive area, which "Hetoimasia.Terrain.Internal.Connectivity.Kind" answers from
-- "Hetoimasia.Terrain.Opening". Neither chunk's cells are read: an opening exists only onto a covered cell, and records what its
-- own cell holds, so the two answers decide it.
--
-- State, ownership and lifetime: none. Pure functions of immutable values.
module Hetoimasia.Terrain.Internal.Discovery.Faces
  ( chunkAcross
  , openingFaceBits
  , facePairs
  , settledPockets
  ) where

import Data.Bits ((.&.))
import Data.Word (Word8)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Internal.Connectivity.Kind (Kind, joined, kindAir)
import Hetoimasia.Terrain.Internal.Discovery.Records (faceBits, settleBottom, settleTop)
import Hetoimasia.Terrain.Internal.Generated (generatedShapeKey, regionSupported)
import Hetoimasia.Terrain.Internal.Pockets (ChunkPockets, FaceContent (..), FaceRun (..), Pocket (..), PocketId, pocketList)
import Hetoimasia.Terrain.Internal.Shape (ShapeKey (..), cornerMaskValue)
import Hetoimasia.Terrain.Opening (oppositeFace)
import Hetoimasia.Terrain.Shape (Side (..))

-- | The chunk across a face of a chunk, when it is a supported region.
chunkAcross ∷ FaceKind → RegionCoord → Maybe RegionCoord
chunkAcross face (RegionCoord x y z)
  | regionSupported across = Just across
  | otherwise = Nothing
  where
    across = case face of
      TopFace → RegionCoord x y (z + 1)
      BottomFace → RegionCoord x y (z - 1)
      WallFace North → RegionCoord x (y - 1) z
      WallFace South → RegionCoord x (y + 1) z
      WallFace East → RegionCoord (x + 1) y z
      WallFace West → RegionCoord (x - 1) y z

-- | The faces of a chunk on which one of its pockets has an opening.
openingFaceBits ∷ ChunkPockets → Word8
openingFaceBits pockets = faceBits [openingFace o | p ← pocketList pockets, o ← pocketOpenings p]

-- | The kind of what a pocket's cell holds at an opening.
contentKind ∷ FaceContent → Kind
contentKind FaceAir = kindAir
contentKind (FaceSlope shape) = case generatedShapeKey shape of
  CornerKey mask → cornerMaskValue mask

-- | Where an opening lies on its face, as seen from either chunk: the column along a wall, both coordinates on the top or
-- bottom.
lateral ∷ FaceKind → FaceRun → Int
lateral face o = case face of
  WallFace East → openingY o
  WallFace West → openingY o
  WallFace North → openingX o
  WallFace South → openingX o
  _ → openingX o * 16 + openingY o

-- | The pairs of pockets that connect across a face of the first chunk, the second chunk lying across it: the first chunk's
-- pocket, then the second's, each pair once however many openings it shares, ascending.
--
-- The list is produced lazily from the two chunks' supplied ground and builds no index or set of its own: each pair is found
-- by scanning the openings of its two pockets, so what a consumer holds while it walks the list does not grow with the face.
-- The time does: it grows with the pockets of the two chunks and their openings.
facePairs ∷ FaceKind → ChunkPockets → ChunkPockets → [(PocketId, PocketId)]
facePairs face mine theirs =
  [ (pocketId p, pocketId q)
  | p ← pocketList mine
  , any ((== face) . openingFace) (pocketOpenings p)
  , q ← pocketList theirs
  , or [meets o o' | o ← pocketOpenings p, openingFace o == face, o' ← pocketOpenings q, openingFace o' == across]
  ]
  where
    across = oppositeFace face
    vertical = face == TopFace || face == BottomFace
    meets o o' =
      lateral face o == lateral across o'
        && (vertical || max (openingLo o) (openingLo o') < min (openingHi o) (openingHi o'))
        && connects (contentKind (openingContent o)) (contentKind (openingContent o'))
    -- the lower cell of an axis first: east, south and up are the positive steps
    connects ours theirs' = case face of
      WallFace East → joined 0 ours theirs'
      WallFace West → joined 0 theirs' ours
      WallFace South → joined 1 ours theirs'
      WallFace North → joined 1 theirs' ours
      TopFace → joined 2 ours theirs'
      BottomFace → joined 2 theirs' ours

-- | The pockets a chunk obligation settles, ascending, each with the faces it settles: those of the obligation's top and
-- bottom settle bits on which the pocket has an opening.
settledPockets ∷ Word8 → ChunkPockets → [(PocketId, [FaceKind])]
settledPockets faces pockets =
  [ (pocketId p, settled)
  | p ← pocketList pockets
  , let settled = [face | face ← flagged, any ((== face) . openingFace) (pocketOpenings p)]
  , not (null settled)
  ]
  where
    flagged = [TopFace | faces .&. settleTop /= 0] <> [BottomFace | faces .&. settleBottom /= 0]
