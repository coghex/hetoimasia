-- | The surface of a corner mask as convex planar patches, behind
-- "Hetoimasia.Terrain.Geometry".
--
-- On the unit footprint, X increases east and Y south. Each of the four
-- corners is at height 0 or 1 according to its mask bit (north-west 1,
-- north-east 2, south-east 4, south-west 8). The footprint is divided into
-- convex patches, triangles or quadrilaterals, and the surface is planar on
-- each, with exact rational planes.
--
-- A mask whose four corners lie in one plane, the two diagonal sums being
-- equal (the full block, the four single-side slopes, and air), is one patch
-- over the whole square. For every other mask each side's midpoint is at the
-- mean height of the side's two corners, and joining adjacent midpoints cuts
-- the footprint into five patches: a diamond and, at each corner, a triangle of
-- an eighth of the footprint. The midpoints of opposite sides have equal sums,
-- so the diamond is planar whatever the mask. Each corner therefore raises a
-- quarter of the cell's volume, and two patches share an edge, an internal cut,
-- on which their heights agree.
--
-- The solid over a patch is the region between the base and the surface
-- above the patch's footprint. It is convex. The solid of a mask is the union
-- of the solids over its patches that have positive volume, at most five. A
-- patch whose corners are all at the base has no solid: the triangle opposite
-- a single high corner.
--
-- State, ownership and lifetime: none. Pure functions over immutable values.
module Hetoimasia.Terrain.Internal.Corner
  ( Patch (..)
  , cornerPatches
  , patchHasVolume
  , cornerHeight
  ) where

import Data.Bits (testBit)
import Data.Maybe (mapMaybe)
import Hetoimasia.Terrain.Internal.Polytope
import Hetoimasia.Terrain.Internal.Shape

-- | One convex patch of the footprint and the solid under the surface over it.
data Patch = Patch
  { patchEdges ∷ ![(Maybe Side, Plane)]
  -- ^ The vertical half-spaces over the footprint's edges, normals pointing
  -- out. An edge on a cell side carries that side; an internal cut, which is
  -- shared with another patch, carries none.
  , patchTop ∷ !Plane
  -- ^ The plane of the surface over the footprint, normal pointing up.
  , patchCorners ∷ ![V3]
  -- ^ The footprint's corners in order around it, with their heights.
  }

-- | The patches of a mask, including a patch that is flat at the base.
cornerPatches ∷ CornerMask → [Patch]
cornerPatches mask
  | height 0 + height 2 == height 1 + height 3 = [patch [northWest, northEast, southEast, southWest]]
  | otherwise =
      [ patch [north, east, south, west]
      , patch [northWest, north, west]
      , patch [northEast, east, north]
      , patch [southEast, south, east]
      , patch [southWest, west, south]
      ]
  where
    value = fromIntegral (cornerMaskValue mask) ∷ Int
    height ∷ Int → Rational
    height bit = if testBit value bit then 1 else 0
    northWest = V3 0 0 (height 0)
    northEast = V3 1 0 (height 1)
    southEast = V3 1 1 (height 2)
    southWest = V3 0 1 (height 3)
    north = midpoint northWest northEast
    east = midpoint northEast southEast
    south = midpoint southEast southWest
    west = midpoint southWest northWest
    midpoint a b = scaleBy (1 / 2) (a `plus` b)

-- | The patch over a strictly convex footprint whose corners, given in order
-- around it, lie in one plane.
patch ∷ [V3] → Patch
patch corners = case corners of
  a : b : c : _
    | all (\corner → planeValue surface corner == 0) corners →
        Patch
          { patchEdges = zipWith edge corners (drop 1 corners <> take 1 corners)
          , patchTop = surface
          , patchCorners = corners
          }
    where
      surface = top a b c
  _ → error "Internal.Corner.patch: a patch has three or more coplanar corners"
  where
    -- The mean of the corners is strictly inside a convex footprint.
    inside = scaleBy (1 / fromIntegral (length corners)) (foldr plus (V3 0 0 0) corners)
    edge a b = wall a b inside

-- | The vertical half-space over the edge from @a@ to @b@, away from @c@. The
-- larger component of its normal is one, so a cell side's normal is a unit.
wall ∷ V3 → V3 → V3 → (Maybe Side, Plane)
wall a@(V3 ax ay _) (V3 bx by _) c = (side, Plane normal (dot normal a))
  where
    outward = scaleBy (1 / max (abs (by - ay)) (abs (ax - bx))) (V3 (by - ay) (ax - bx) 0)
    normal = if dot outward (c `minus` a) > 0 then scaleBy (-1) outward else outward
    side
      | ay == 0 && by == 0 = Just North
      | ax == 1 && bx == 1 = Just East
      | ay == 1 && by == 1 = Just South
      | ax == 0 && bx == 0 = Just West
      | otherwise = Nothing

-- | The plane through three corners, its normal pointing up with a vertical
-- component of one. The corners are not collinear in the footprint, so the
-- cross product's vertical component is nonzero.
top ∷ V3 → V3 → V3 → Plane
top a b c = Plane normal (dot normal a)
  where
    raw = cross (b `minus` a) (c `minus` a)
    V3 _ _ rise = raw
    normal = scaleBy (1 / rise) raw

-- | Whether the patch has positive volume: some corner is above the base.
patchHasVolume ∷ Patch → Bool
patchHasVolume = any (\(V3 _ _ h) → h > 0) . patchCorners

-- | The surface height at a footprint point of the unit square. Every patch
-- whose closed footprint holds the point reports its plane's height there;
-- these agree on a shared edge, and a patch flat at the base reports zero.
cornerHeight ∷ CornerMask → Rational → Rational → Rational
cornerHeight mask x y = maximum (0 : mapMaybe heightIn (cornerPatches mask))
  where
    heightIn p
      | all (\(_, plane) → planeValue plane (V3 x y 0) <= 0) (patchEdges p) = Just (surfaceAt (patchTop p))
      | otherwise = Nothing
    surfaceAt (Plane (V3 nx ny nz) offset) = (offset - nx * x - ny * y) / nz
