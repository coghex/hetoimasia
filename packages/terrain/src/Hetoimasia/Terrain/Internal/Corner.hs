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
-- over the whole square. Every other mask is folded along one diagonal into
-- two triangles that interpolate their corner heights. The crease is chosen
-- so that a lone high or low corner is joined to its two neighbours, and two
-- opposite high corners are separated by the line joining the two lows. A
-- crease is an internal cut shared by both triangles, so the surface is
-- continuous across it.
--
-- The solid over a patch is the region between the base and the surface
-- above the patch's footprint. It is convex. The solid of a mask is the union
-- of the solids over its patches that have positive volume; a patch whose
-- corners are all at the base is flat and thin, and has no solid.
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
  | creaseJoinsNortheastSouthwest value =
      [patch [northWest, northEast, southWest], patch [northEast, southEast, southWest]]
  | otherwise =
      [patch [northWest, northEast, southEast], patch [northWest, southEast, southWest]]
  where
    value = fromIntegral (cornerMaskValue mask) ∷ Int
    height ∷ Int → Rational
    height bit = if testBit value bit then 1 else 0
    northWest = V3 0 0 (height 0)
    northEast = V3 1 0 (height 1)
    southEast = V3 1 1 (height 2)
    southWest = V3 0 1 (height 3)

-- | Whether the crease of a folded mask runs between the north-east and
-- south-west corners, rather than between the north-west and south-east
-- corners. A lone high corner and a lone low corner join their two
-- neighbours, and two opposite high corners are separated by the line joining
-- the two lows.
creaseJoinsNortheastSouthwest ∷ Int → Bool
creaseJoinsNortheastSouthwest value = value `elem` [1, 4, 5, 11, 14]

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

-- | The vertical half-space over the edge from @a@ to @b@, away from @c@.
wall ∷ V3 → V3 → V3 → (Maybe Side, Plane)
wall a@(V3 ax ay _) (V3 bx by _) c = (side, Plane normal (dot normal a))
  where
    outward = V3 (by - ay) (ax - bx) 0
    normal = if dot outward (c `minus` a) > 0 then scaleBy (-1) outward else outward
    side
      | ay == 0 && by == 0 = Just North
      | ax == 1 && bx == 1 = Just East
      | ay == 1 && by == 1 = Just South
      | ax == 0 && bx == 0 = Just West
      | otherwise = Nothing

-- | The plane through three corners with an upward normal. The corners are
-- not collinear in the footprint, so the vertical component is nonzero.
top ∷ V3 → V3 → V3 → Plane
top a b c = Plane normal (dot normal a)
  where
    raw = cross (b `minus` a) (c `minus` a)
    V3 _ _ rise = raw
    normal = if rise < 0 then scaleBy (-1) raw else raw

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
