-- | Exact volume relations between the solids and voids of two cells in one position, by their shape keys.
--
-- The solid of every catalog cell is the region @0 <= z <= H(x, y)@ over the unit footprint, and
-- its void is the region above it ('Hetoimasia.Terrain.Geometry.surfaceHeight'; air has height
-- zero and a full block height one). At every footprint point @H@ is a weighted mean of the four
-- corner heights, with weights that are the same for every mask, are nonnegative, and tend to one
-- for a corner as the point nears it. So the corner bits decide every relation:
--
-- * one surface rises above another over a region of positive area exactly when some corner is high
--   in the first and low in the second: near that corner it does, and with no such corner no point
--   can be higher;
-- * the voids of two cells that are not full always share volume: at the centre each surface is the
--   mean of its corners, which is below one, and so both stay below one around it.
--
-- State, ownership and lifetime: none. Pure functions of two cells.
module Hetoimasia.Terrain.Internal.Discovery.Volume
  ( solidAdded
  , voidAdded
  , voidsOverlap
  ) where

import Data.Bits (complement, (.&.))
import Hetoimasia.Terrain.Shape (ShapeKey, cornerMaskValue, keyCorner)

-- | The high corners of a cell as mask bits: none for air.
highCorners ∷ Maybe ShapeKey → Int
highCorners = maybe 0 (cornerMaskValue . keyCorner)

-- | Whether the solid of the second cell has positive volume inside the void of the first: some
-- corner rises.
solidAdded ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
solidAdded old final = highCorners final .&. complement (highCorners old) /= 0

-- | Whether the void of the second cell has positive volume outside the void of the first: some
-- corner falls.
voidAdded ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
voidAdded old final = solidAdded final old

-- | Whether the voids of two cells share positive volume: neither cell is a full block.
voidsOverlap ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
voidsOverlap one two = open one && open two
  where
    open key = highCorners key /= 15
