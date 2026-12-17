-- | An independent reference for the height of a corner mask.
--
-- This is the approved equal-quarter formula, stated in exact 'Rational'
-- arithmetic. It imports nothing from the engine and calls no engine height,
-- piece, key or rotation function, so agreement with the engine is evidence and
-- not a restatement.
--
-- The corners are named clockwise from the north-west with X increasing east and
-- Y south, and the mask bits are north-west 1, north-east 2, south-east 4 and
-- south-west 8. Joining the midpoints of adjacent sides leaves a diamond and
-- one triangle at each corner, and the height is planar on each of the five.
module Test.Terrain.CornerOracle
  ( surfaceHeightReference
  , referenceMasks
  , referenceCoordinates
  , referenceTriangles
  , onReferenceCut
  ) where

import Data.Bits (shiftR, (.&.))

-- | The normalized height inside a corner-defined cell, or 'Nothing' for the
-- empty mask. A mask outside @0..15@ and a point outside the unit square are
-- errors.
surfaceHeightReference ∷ Int → Rational → Rational → Maybe Rational
surfaceHeightReference mask x y
  | mask < 0 || mask > 15 || x < 0 || x > 1 || y < 0 || y > 1 =
      error "surfaceHeightReference: expected a four-bit mask and unit-cell coordinates"
  | mask == 0 = Nothing
  -- One formula, turned: each corner's triangle starts from its own height and
  -- follows its two sides.
  | x + y <= 1 / 2 = Just (a + (b - a) * x + (d - a) * y)
  | x - y >= 1 / 2 = Just (b + (c - b) * y + (a - b) * (1 - x))
  | x + y >= 3 / 2 = Just (c + (d - c) * (1 - x) + (b - c) * (1 - y))
  | y - x >= 1 / 2 = Just (d + (a - d) * (1 - y) + (c - d) * x)
  | otherwise = Just ((a + b + c + d) / 4 + (x - 1 / 2) * (b + c - a - d) / 2 + (y - 1 / 2) * (c + d - a - b) / 2)
  where
    corner bit = fromIntegral ((mask `shiftR` bit) .&. 1) ∷ Rational
    a = corner 0
    b = corner 1
    c = corner 2
    d = corner 3

-- | Every mask the reference accepts.
referenceMasks ∷ [Int]
referenceMasks = [0 .. 15]

-- | The 17 sample coordinates @i/16@, @i = 0..16@, endpoints included. Their
-- grid has points on every cut and to both sides of it.
referenceCoordinates ∷ [Rational]
referenceCoordinates = [fromIntegral i / 16 | i ← [0 .. 16 ∷ Int]]

-- | Eight triangles that cover the square, each of area 1/8, on each of which
-- the reference is linear: the four corner triangles and the diamond divided
-- about its centre.
referenceTriangles ∷ [[(Rational, Rational)]]
referenceTriangles =
  [[(0, 0), north, west], [(1, 0), east, north], [(1, 1), south, east], [(0, 1), west, south]]
    <> [[centre, p, q] | (p, q) ← [(north, east), (east, south), (south, west), (west, north)]]
  where
    north = (1 / 2, 0)
    east = (1, 1 / 2)
    south = (1 / 2, 1)
    west = (0, 1 / 2)
    centre = (1 / 2, 1 / 2)

-- | Whether a point lies on a side of the diamond.
onReferenceCut ∷ (Rational, Rational) → Bool
onReferenceCut (x, y) = abs (x - 1 / 2) + abs (y - 1 / 2) == 1 / 2
