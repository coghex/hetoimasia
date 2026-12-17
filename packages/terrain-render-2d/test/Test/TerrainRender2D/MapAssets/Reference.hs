-- | An independent reference for the TRA-14 corner maps: the frontmost visible
-- surface of a corner solid at a canvas position, worked out from a hand-stated
-- height function per mask alone.
--
-- It shares nothing with the baker or with the terrain's piece and facet tables.
-- A mask's surface is @z = h(x, y)@ over the unit footprint, planar on the
-- diamond that joins the midpoints of the sides and on the triangle it leaves
-- at each corner; the five planes are stated from the four corner heights. The
-- solid is the closure of the points with @0 < z < h@: a mask with a single high
-- corner leaves the triangle opposite it, where @h@ is zero, without volume, so
-- a line that meets only that triangle meets nothing. The points that project to
-- one canvas position are the line @(x0 + z/3, y0 + z/3, z)@, and the frontmost
-- is found by trying every height at which the line meets a footprint edge, a
-- cut or a plane and keeping the highest feasible one, rather than by clipping
-- an interval or casting a ray at the production solid. The expected bytes of
-- each facet are -- hand-stated, not computed.
module Test.TerrainRender2D.MapAssets.Reference
  ( RefFacet (..)
  , RefHit (..)
  , RefMixed (..)
  , refFrontmost
  , refMixed
  , refCubeFacets
  , refNormal
  , expectedBytes
  , refHeight
  ) where

import Data.List (nub)

-- | A facet by what bounds the solid there.
data RefFacet
  = -- | A top facet: the plane @z = a x + b y + c@, named by its gradient @(a, b)@.
    RefTop (Rational, Rational)
  | -- | The wall on the east side (@x = 1@).
    RefWallEast
  | -- | The wall on the south side (@y = 1@).
    RefWallSouth
  | -- | The wall on the north side (@y = 0@).
    RefWallNorth
  | -- | The wall on the west side (@x = 0@).
    RefWallWest
  | RefBottom
  deriving stock (Eq, Show)

-- | The outward plane normal of a facet, not normalized.
refNormal ∷ RefFacet → (Rational, Rational, Rational)
refNormal (RefTop (a, b)) = (negate a, negate b, 1)
refNormal RefWallEast = (1, 0, 0)
refNormal RefWallSouth = (0, 1, 0)
refNormal RefWallNorth = (0, -1, 0)
refNormal RefWallWest = (-1, 0, 0)
refNormal RefBottom = (0, 0, -1)

-- | The profile bytes of a facet's unit normal, stated by hand:
-- @round (128 + 127 n)@ with @n@ one of 0, ±1, ±1/sqrt 2 (±0.70711, giving 218
-- and 38), ±1/sqrt 3 (±0.57735, giving 201 and 55) or, for the gradients of a
-- half each way, ±1/sqrt 6 (±0.40825, giving 180 and 76) and 2/sqrt 6 (0.81650,
-- giving 232).
expectedBytes ∷ RefFacet → (Int, Int, Int)
expectedBytes (RefTop (a, b)) = case (a, b) of
  (0, 0) → (128, 128, 255)
  (-1, 0) → (218, 128, 218)
  (1, 0) → (38, 128, 218)
  (0, -1) → (128, 218, 218)
  (0, 1) → (128, 38, 218)
  (-1, -1) → (201, 201, 201)
  (1, 1) → (55, 55, 201)
  (1, -1) → (55, 201, 201)
  (-1, 1) → (201, 55, 201)
  (-0.5, -0.5) → (180, 180, 232)
  (0.5, 0.5) → (76, 76, 232)
  (0.5, -0.5) → (76, 180, 232)
  (-0.5, 0.5) → (180, 76, 232)
  _ → error ("no hand-stated bytes for the gradient " <> show (a, b))
expectedBytes RefWallEast = (255, 128, 128)
expectedBytes RefWallSouth = (128, 255, 128)
expectedBytes RefWallNorth = (128, 1, 128)
expectedBytes RefWallWest = (1, 128, 128)
expectedBytes RefBottom = (128, 128, 1)

-- | A plane @z = a x + b y + c@.
type P = (Rational, Rational, Rational)

-- | The five parts of the footprint, each as the functions @a x + b y + c@ that
-- are at least zero on it, with the plane of a corner mask's surface there. Bit
-- 1 of the mask is the north-west corner @(0, 0)@, 2 the north-east @(1, 0)@, 4
-- the south-east @(1, 1)@ and 8 the south-west @(0, 1)@, a set bit being height
-- one. A mask outside @1..15@ is an error.
partsOf ∷ Int → [([P], P)]
partsOf mask
  | mask < 1 || mask > 15 = error ("no corner mask " <> show mask)
  | otherwise =
      [ ([outside cut | cut ← cutLines], ((ne + se - nw - sw) / 2, (se + sw - nw - ne) / 2, (3 * nw + ne + sw - se) / 4))
      ]
        <> zipWith
          (\cut plane → ([cut], plane))
          cutLines
          [(ne - nw, sw - nw, nw), (ne - nw, se - ne, nw), (se - sw, se - ne, ne + sw - se), (se - sw, sw - nw, nw)]
  where
    high bit = if mask `div` bit `mod` 2 == 1 then 1 else 0
    (nw, ne, se, sw) = (high 1, high 2, high 4, high 8) ∷ (Rational, Rational, Rational, Rational)
    outside (a, b, c) = (negate a, negate b, negate c)

-- | The four lines that cut the corner triangles off, each positive on its
-- triangle: @x + y = 1/2@ at the north-west corner, @x - y = 1/2@ at the
-- north-east, @x + y = 3/2@ at the south-east and @y - x = 1/2@ at the south-west.
cutLines ∷ [P]
cutLines = [(-1, -1, 1 / 2), (1, -1, -1 / 2), (1, 1, -3 / 2), (-1, 1, -1 / 2)]

valueAt ∷ P → Rational → Rational → Rational
valueAt (a, b, c) x y = a * x + b * y + c

-- | The planes of the parts that hold a point of the unit square.
planesAt ∷ Int → Rational → Rational → [P]
planesAt mask x y = [plane | (bounds, plane) ← partsOf mask, all (\bound → valueAt bound x y >= 0) bounds]

-- | The height of a mask at a point of the unit square.
refHeight ∷ Int → Rational → Rational → Rational
refHeight mask x y = case planesAt mask x y of
  plane : _ → valueAt plane x y
  [] → error "refHeight: a point outside the footprint's parts"

-- | Whether a point of the footprint is in the closure of the points of positive
-- height. Only a mask with a single high corner has a part of zero height, the
-- triangle opposite that corner.
supported ∷ Int → Rational → Rational → Bool
supported 1 x y = x + y <= 3 / 2
supported 2 x y = y - x <= 1 / 2
supported 4 x y = x + y >= 1 / 2
supported 8 x y = x - y <= 1 / 2
supported _ _ _ = True

-- | What the reference finds on the line through a canvas position.
data RefHit = RefHit
  { refFacet ∷ !RefFacet
  -- ^ The facet the frontmost point lies on: a top facet before a wall before the base.
  , refFacets ∷ ![RefFacet]
  -- ^ Every facet that holds the frontmost point.
  , refTight ∷ !Int
  -- ^ How many facets hold it: 1 for the interior of a facet.
  , refSpan ∷ !(Rational, Rational)
  -- ^ The lowest and highest heights of the line inside the solid.
  , refPoint ∷ !(Rational, Rational, Rational)
  }
  deriving stock (Eq, Show)

-- | The cell-frame points of a canvas position: @x = x0 + z / 3@, @y = y0 + z / 3@.
lineAt ∷ (Rational, Rational) → (Rational, Rational)
lineAt (u, v) = ((along + across) / 2, (along - across) / 2)
  where
    across = (u - 48) / 48
    along = (v - 16) / 24

-- | The frontmost point of the closed corner solid on the line through a canvas
-- position, and every facet that holds it.
refFrontmost ∷ Int → (Rational, Rational) → Maybe RefHit
refFrontmost mask position = case feasible of
  [] → Nothing
  _ →
    Just
      RefHit
        { refFacet = case tight of
            first : _ → first
            [] → RefBottom
        , refFacets = tight
        , refTight = length tight
        , refSpan = (bottom, top)
        , refPoint = (x0 + top / 3, y0 + top / 3, top)
        }
  where
    (x0, y0) = lineAt position
    xAt z = x0 + z / 3
    yAt z = y0 + z / 3
    -- Footprint edges, the base, the planes of the height and the cuts: a x + b y + c = k z along the line.
    along (a, b, c) k = (a * x0 + b * y0 + c, (a + b) / 3 - k)
    solve (alpha, beta) = [negate alpha / beta | beta /= 0]
    candidates =
      [0]
        <> [3 * (edge - x0) | edge ← [0, 1]]
        <> [3 * (edge - y0) | edge ← [0, 1]]
        <> concat [solve (along plane 1) | (_, plane) ← partsOf mask]
        <> concat [solve (along line 0) | line ← cutLines]
    inside z =
      z >= 0
        && xAt z >= 0
        && xAt z <= 1
        && yAt z >= 0
        && yAt z <= 1
        && z <= refHeight mask (xAt z) (yAt z)
        && supported mask (xAt z) (yAt z)
    feasible = [z | z ← nub candidates, inside z]
    top = maximum feasible
    bottom = minimum feasible
    value = refHeight mask (xAt top) (yAt top)
    gradients = nub [(a, b) | (a, b, _) ← planesAt mask (xAt top) (yAt top)]
    tight =
      [RefTop gradient | top == value, gradient ← gradients]
        <> [RefWallEast | xAt top == 1]
        <> [RefWallSouth | yAt top == 1]
        <> [RefWallNorth | yAt top == 0]
        <> [RefWallWest | xAt top == 0]
        <> [RefBottom | top == 0]

-- | What a mixed pair holds at a canvas position.
data RefMixed = RefClear | RefKnown !RefFacet | RefFog !RefFacet
  deriving stock (Eq, Show)

-- | The frontmost height of the unit cube on the line through a canvas position,
-- the lowest height of the line inside it, and the footprint point at the front.
cubeAt ∷ (Rational, Rational) → (Rational, Rational, Rational, Rational)
cubeAt position = (top, low, x0 + top / 3, y0 + top / 3)
  where
    (x0, y0) = lineAt position
    top = minimum [1, 3 * (1 - x0), 3 * (1 - y0)]
    low = maximum [0, negate (3 * x0), negate (3 * y0)]

-- | Every facet of the unit cube that holds the frontmost point of the line
-- through a canvas position; empty where the line misses the cube.
refCubeFacets ∷ (Rational, Rational) → [RefFacet]
refCubeFacets position
  | top < low = []
  | otherwise =
      [RefTop (0, 0) | top == 1]
        <> [RefWallEast | x == 1]
        <> [RefWallSouth | y == 1]
        <> [RefWallNorth | y == 0]
        <> [RefWallWest | x == 0]
        <> [RefBottom | top == 0]
  where
    (top, low, x, y) = cubeAt position

-- | The part of the frontmost surface of the solid-plus-cover cube at a canvas
-- position: known where the cube's frontmost point lies in the closed corner
-- solid, fog elsewhere, each with the cube facet's normal.
refMixed ∷ Int → (Rational, Rational) → RefMixed
refMixed mask position
  | top < low = RefClear
  | otherwise = if known then RefKnown facet else RefFog facet
  where
    (top, low, x, y) = cubeAt position
    (x0, _) = lineAt position
    facet
      | top == 1 = RefTop (0, 0)
      | top == 3 * (1 - x0) = RefWallEast
      | otherwise = RefWallSouth
    known = top <= refHeight mask x y && supported mask x y
