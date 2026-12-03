-- | Exact volume relations between the solids and voids of two cells in one position, by their shape keys.
--
-- The solid of every catalog cell is the region @0 <= z <= H(x, y)@ over the unit footprint, and
-- its void is the region above it ('Hetoimasia.Terrain.Geometry.surfaceHeight'; air has height
-- zero and a full block height one). Every height function is piecewise planar, and every line
-- along which two planes can meet lies on one of the footprint's two diagonals or two medians.
-- Those four lines cut the footprint into eight triangles, each with the centre and two of the
-- eight boundary lattice points of @{0, 1/2, 1}²@ as vertices, so a height function is affine on
-- each. Whether a region of positive area exists is then decided exactly, over 'Rational' values
-- and with no sampling, from the heights at those vertices:
--
-- * where one height exceeds another, an affine difference is positive somewhere in a triangle
--   exactly when it is positive at a vertex;
-- * where two voids overlap, both heights lie below one on a convex subset of a triangle, which is
--   clipped exactly and has positive area or none.
--
-- State, ownership and lifetime: none. Pure functions of two cells.
module Hetoimasia.Terrain.Internal.Discovery.Volume
  ( solidAdded
  , voidAdded
  , voidsOverlap
  ) where

import Hetoimasia.Terrain.Geometry (surfaceHeight)
import Hetoimasia.Terrain.Shape (ShapeKey)

-- | A footprint point.
type P = (Rational, Rational)

-- | The height of a cell's surface at a footprint point of the unit square: zero for air.
heightAt ∷ Maybe ShapeKey → P → Rational
heightAt key (x, y) = case surfaceHeight key x y of
  Right (Just h) → h
  _ → 0

-- | The eight triangles of the footprint, each by its three vertices.
sectors ∷ [(P, P, P)]
sectors = [(centre, a, b) | (a, b) ← zip ring (drop 1 ring <> take 1 ring)]
  where
    centre = (1 / 2, 1 / 2)
    ring = [(0, 0), (1 / 2, 0), (1, 0), (1, 1 / 2), (1, 1), (1 / 2, 1), (0, 1), (0, 1 / 2)]

-- | The heights of a cell at the three vertices of a triangle.
vertexHeights ∷ Maybe ShapeKey → (P, P, P) → (Rational, Rational, Rational)
vertexHeights key (a, b, c) = (heightAt key a, heightAt key b, heightAt key c)

-- | Whether the solid of the second cell has positive volume inside the void of the first: the
-- second cell's surface lies above the first's over a region of positive area.
solidAdded ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
solidAdded old final = any exceeds sectors
  where
    exceeds sector =
      let (a1, a2, a3) = vertexHeights old sector
          (b1, b2, b3) = vertexHeights final sector
       in maximum [b1 - a1, b2 - a2, b3 - a3] > 0

-- | Whether the void of the second cell has positive volume outside the void of the first: its
-- surface lies below the first's over a region of positive area.
voidAdded ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
voidAdded old final = solidAdded final old

-- | Whether the voids of two cells share positive volume: both surfaces lie below the top of the
-- cell over a common region of positive area.
voidsOverlap ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
voidsOverlap one two = any common sectors
  where
    common sector =
      let (a1, a2, a3) = vertexHeights one sector
          (b1, b2, b3) = vertexHeights two sector
          start = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
          -- A surface at the top of the cell over the whole triangle leaves no void there, and the closed
          -- half-plane below it would still hold the triangle: such a triangle shares nothing.
          open = not (all (== 1) [a1, a2, a3]) && not (all (== 1) [b1, b2, b3])
          clipped = clip (a1 - 1, a2 - 1, a3 - 1) (clip (b1 - 1, b2 - 1, b3 - 1) start)
       in open && positiveArea clipped

-- | A point of a triangle by its barycentric weights.
type B = (Rational, Rational, Rational)

-- | The value of the affine function with the given vertex values at a barycentric point.
valueAt ∷ (Rational, Rational, Rational) → B → Rational
valueAt (v1, v2, v3) (u, v, w) = u * v1 + v * v2 + w * v3

-- | Clip a convex polygon to the closed half-plane where an affine function is at most zero.
clip ∷ (Rational, Rational, Rational) → [B] → [B]
clip _ [] = []
clip values polygon = concat (zipWith step polygon (drop 1 polygon <> take 1 polygon))
  where
    inside p = valueAt values p <= 0
    step p q = case (inside p, inside q) of
      (True, True) → [q]
      (True, False) → [cut p q]
      (False, True) → [cut p q, q]
      (False, False) → []
    cut p q =
      let fp = valueAt values p
          fq = valueAt values q
          t = fp / (fp - fq)
       in blend t p q

blend ∷ Rational → B → B → B
blend t (a1, a2, a3) (b1, b2, b3) = (a1 + t * (b1 - a1), a2 + t * (b2 - a2), a3 + t * (b3 - a3))

-- | Whether a polygon in barycentric coordinates has positive area (twice the signed area of its
-- first two weights, which are an affine image of the plane).
positiveArea ∷ [B] → Bool
positiveArea polygon = case polygon of
  _ : _ : _ : _ → abs (shoelace [(u, v) | (u, v, _) ← polygon]) > 0
  _ → False

shoelace ∷ [(Rational, Rational)] → Rational
shoelace points = sum (zipWith cross points (drop 1 points <> take 1 points))
  where
    cross (x1, y1) (x2, y2) = x1 * y2 - x2 * y1
