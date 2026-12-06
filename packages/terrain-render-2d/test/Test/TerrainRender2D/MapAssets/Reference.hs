-- | An independent reference for the TRA-14 corner maps: the frontmost visible
-- surface of a corner solid at a canvas position, worked out from a hand-stated
-- height function per mask alone.
--
-- It shares nothing with the baker or with the terrain's piece and facet tables.
-- A mask's surface is @z = h(x, y)@ over the unit footprint, written as a
-- maximum or minimum of planes (a single high corner is @max 0 (1 - x - y)@ for
-- the north-west corner, two opposite high corners are @|x + y - 1|@ or
-- @|x - y|@, a single low corner is @min 1 (x + y)@ for the north-west corner,
-- and every other mask is one plane). The solid is the closure of the points
-- with @0 < z < h@: a mask with a single high corner leaves the half of its
-- footprint where @h@ is zero without volume, so a line that meets only that
-- half meets nothing. The points that project to one canvas position are the
-- line @(x0 + z/3, y0 + z/3, z)@, and the frontmost is found by trying every
-- height at which the line meets a footprint edge, a crease or a plane and
-- keeping the highest feasible one, rather than by clipping an interval or
-- casting a ray at the production solid. The expected bytes of each facet are
-- hand-stated, not computed.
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
-- and 38) or ±1/sqrt 3 (±0.57735, giving 201 and 55).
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
  _ → error ("no hand-stated bytes for the gradient " <> show (a, b))
expectedBytes RefWallEast = (255, 128, 128)
expectedBytes RefWallSouth = (128, 255, 128)
expectedBytes RefWallNorth = (128, 1, 128)
expectedBytes RefWallWest = (1, 128, 128)
expectedBytes RefBottom = (128, 128, 1)

-- | A height function: a plane @z = a x + b y + c@, or the larger or smaller of two.
data H = P Rational Rational Rational | Hi H H | Lo H H

-- | The height of a corner mask, @1..15@: bit 1 is the north-west corner
-- @(0, 0)@, 2 the north-east @(1, 0)@, 4 the south-east @(1, 1)@ and 8 the
-- south-west @(0, 1)@, a set bit being height one.
heightOf ∷ Int → H
heightOf mask = case mask of
  1 → Hi zero (P (-1) (-1) 1)
  2 → Hi zero (P 1 (-1) 0)
  4 → Hi zero (P 1 1 (-1))
  8 → Hi zero (P (-1) 1 0)
  3 → P 0 (-1) 1
  6 → P 1 0 0
  12 → P 0 1 0
  9 → P (-1) 0 1
  5 → Hi (P (-1) (-1) 1) (P 1 1 (-1))
  10 → Hi (P 1 (-1) 0) (P (-1) 1 0)
  14 → Lo one (P 1 1 0)
  13 → Lo one (P (-1) 1 1)
  11 → Lo one (P (-1) (-1) 2)
  7 → Lo one (P 1 (-1) 1)
  15 → one
  _ → error ("no corner mask " <> show mask)
  where
    zero = P 0 0 0
    one = P 0 0 1

-- | The height at a point and the gradients of every plane that attains it.
evalH ∷ H → Rational → Rational → (Rational, [(Rational, Rational)])
evalH (P a b c) x y = (a * x + b * y + c, [(a, b)])
evalH (Hi f g) x y = pick (>) (evalH f x y) (evalH g x y)
evalH (Lo f g) x y = pick (<) (evalH f x y) (evalH g x y)

pick ∷ (Rational → Rational → Bool) → (Rational, [(Rational, Rational)]) → (Rational, [(Rational, Rational)]) → (Rational, [(Rational, Rational)])
pick better (v, vs) (w, ws)
  | v == w = (v, nub (vs <> ws))
  | better v w = (v, vs)
  | otherwise = (w, ws)

-- | The height of a mask at a point of the unit square.
refHeight ∷ Int → Rational → Rational → Rational
refHeight mask x y = fst (evalH (heightOf mask) x y)

-- | The planes of a height function and, for each pair of operands of a maximum
-- or minimum, the plane where they tie (the crease).
planesOf ∷ H → [(Rational, Rational, Rational)]
planesOf (P a b c) = [(a, b, c)]
planesOf (Hi f g) = planesOf f <> planesOf g <> creases f g
planesOf (Lo f g) = planesOf f <> planesOf g <> creases f g

creases ∷ H → H → [(Rational, Rational, Rational)]
creases f g = [(a - a', b - b', c - c') | (a, b, c) ← leaves f, (a', b', c') ← leaves g]
  where
    leaves (P p q r) = [(p, q, r)]
    leaves (Hi u v) = leaves u <> leaves v
    leaves (Lo u v) = leaves u <> leaves v

-- | Whether a point of the footprint is in the closure of the points of positive
-- height. Only a mask with a single high corner has a half of zero height.
supported ∷ Int → Rational → Rational → Bool
supported 1 x y = x + y <= 1
supported 2 x y = x >= y
supported 4 x y = x + y >= 1
supported 8 x y = y >= x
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
    h = heightOf mask
    xAt z = x0 + z / 3
    yAt z = y0 + z / 3
    -- Footprint edges, the base, and the planes and creases of the height: a x + b y + c = k z along the line.
    along (a, b, c) k = (a * x0 + b * y0 + c, (a + b) / 3 - k)
    solve (alpha, beta) = [negate alpha / beta | beta /= 0]
    candidates =
      [0]
        <> [3 * (edge - x0) | edge ← [0, 1]]
        <> [3 * (edge - y0) | edge ← [0, 1]]
        <> concat [solve (along plane 1) | plane ← planesOf h]
        <> concat [solve (along plane 0) | plane ← planesOf h]
    inside z =
      z >= 0
        && xAt z >= 0
        && xAt z <= 1
        && yAt z >= 0
        && yAt z <= 1
        && z <= fst (evalH h (xAt z) (yAt z))
        && supported mask (xAt z) (yAt z)
    feasible = [z | z ← nub candidates, inside z]
    top = maximum feasible
    bottom = minimum feasible
    (value, gradients) = evalH h (xAt top) (yAt top)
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
