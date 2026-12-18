-- | An independent small-space portal and flood model for the discovery, pocket
-- and chunk specs.
--
-- The oracle shares no code with the library. It is given what each cell holds
-- as plain data ('Content'), derives each shape's height from the approved
-- reference of
-- "Test.Terrain.CornerOracle" (mask 15 the full block, mask 0 air), takes a
-- cell's base to be open wherever that height is zero (so a lone corner opens
-- an eighth of its base and two opposite corners open none), decides whether two
-- face-adjacent cells connect by testing exact rational sample points of the
-- shared face for membership in both open regions, and floods an explicit
-- finite window cell by cell. Its expected topology therefore comes from
-- authored geometry and the stated ground, never from the production portal
-- routine.
--
-- The sampling is a deliberate approximation of the exact overlap area: every
-- open region here is a union of polygons whose corners lie on multiples of
-- @1/2@, so any overlap of positive area is at least @1/32@ of the face and
-- contains a sample of a 32 × 32 grid. Edge, point and crease contacts contain no
-- sample, because the samples lie off every line through such corners (see
-- 'samples').
module Test.Terrain.ConnectivityOracle
  ( -- * Content
    Content (..)
  , contentOf

    -- * Geometry
  , connectsAlong
  , topOpens
  , hasVoid
  , openOn
  , samples

    -- * Flood
  , Cell3
  , Window (..)
  , inWindow
  , windowCells
  , flood
  ) where

import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Shape (Side (..))
import Test.Terrain.CornerOracle (surfaceHeightReference)

-- | What a cell holds, as far as connectivity cares.
-- A 'CShape' holds a corner mask from 1 to 14; the full block is 'CBlock'.
data Content = CAir | CBlock | CShape Int
  deriving stock (Eq, Ord, Show)

-- | The model's reading of a cell value.
contentOf ∷ Maybe (String, Int) → Content
contentOf Nothing = CAir
contentOf (Just (_, 15)) = CBlock
contentOf (Just (_, 0)) = CAir
contentOf (Just (_, mask)) = CShape mask

-- | A cell by coordinates.
type Cell3 = (Integer, Integer, Integer)

-- | Whether the cell holds any empty space.
hasVoid ∷ Content → Bool
hasVoid CBlock = False
hasVoid _ = True

-- | The height of the solid's top above the cell-local point @(x, y)@, or
-- 'Nothing' where there is no solid (air).
topHeight ∷ Content → Rational → Rational → Maybe Rational
topHeight CAir _ _ = Nothing
topHeight CBlock _ _ = Just 1
topHeight (CShape mask) x y = surfaceHeightReference mask x y

-- | Whether a point of a cell face is open air. A face is named by its plane;
-- coordinates are @(u, v)@ as in the issue: @(y, z)@ on East and West, @(x, z)@
-- on North and South and @(x, y)@ on Top and Bottom.
openOn ∷ Content → FaceKind → (Rational, Rational) → Bool
openOn content face (u, v) = case face of
  WallFace East → above (topHeight content 1 u) v
  WallFace West → above (topHeight content 0 u) v
  WallFace North → above (topHeight content u 0) v
  WallFace South → above (topHeight content u 1) v
  TopFace → maybe True (< 1) (topHeight content u v)
  BottomFace → maybe True (== 0) (topHeight content u v)
  where
    above Nothing _ = True
    above (Just h) z = z > h

-- | The sample points of a 32 × 32 grid over the unit square: the centre of each
-- grid cell in the first coordinate and a quarter of the way up in the second,
-- so that no point lies on a line @x = c@, @y = c@, @x + y = c@ or @x - y = c@ for
-- a multiple @c@ of @1/2@. A zero-thickness line (a lowered side at the base)
-- therefore holds no sample, and a region bounded by such lines
-- holds one only when it has area.
samples ∷ [(Rational, Rational)]
samples = [((fromIntegral a + 0.5) / 32, (fromIntegral b + 0.25) / 32) | a ← [0 .. 31 ∷ Int], b ← [0 .. 31 ∷ Int]]

-- | Whether a lower cell connects to the cell one step up an axis (0 east, 1
-- south, 2 up): some sample of the shared face is open air on both sides.
connectsAlong ∷ Int → Content → Content → Bool
connectsAlong axis lower upper = connectTable Lazy.! (axis, index lower, index upper)

index ∷ Content → Int
index CAir = 0
index CBlock = 1
index (CShape s) = 1 + s

fromIndex ∷ Int → Content
fromIndex 0 = CAir
fromIndex 1 = CBlock
fromIndex n = CShape (n - 1)

connectTable ∷ Lazy.Map (Int, Int, Int) Bool
connectTable = Lazy.fromList [((axis, a, b), compute axis (fromIndex a) (fromIndex b)) | axis ← [0, 1, 2], a ← [0 .. 15], b ← [0 .. 15]]

compute ∷ Int → Content → Content → Bool
compute axis lower upper
  | not (hasVoid lower && hasVoid upper) = False
  | otherwise = any (\p → openOn lower lowerFace p && openOn upper upperFace p) samples
  where
    (lowerFace, upperFace) = case axis of
      0 → (WallFace East, WallFace West)
      1 → (WallFace South, WallFace North)
      _ → (TopFace, BottomFace)

-- | Whether the cell's top face has positive open area.
topOpens ∷ Content → Bool
topOpens content = topTable Lazy.! index content

topTable ∷ Lazy.Map Int Bool
topTable = Lazy.fromList [(n, let c = fromIndex n in hasVoid c && any (openOn c TopFace) samples) | n ← [0 .. 15]]

-- ---------------------------------------------------------------------------
-- Flood

-- | A finite window of cells, each axis half-open.
data Window = Window
  { windowX ∷ !(Integer, Integer)
  , windowY ∷ !(Integer, Integer)
  , windowZ ∷ !(Integer, Integer)
  }
  deriving stock (Eq, Show)

inWindow ∷ Window → Cell3 → Bool
inWindow (Window (x0, x1) (y0, y1) (z0, z1)) (x, y, z) = x0 <= x && x < x1 && y0 <= y && y < y1 && z0 <= z && z < z1

-- | Every cell of a window.
windowCells ∷ Window → [Cell3]
windowCells (Window (x0, x1) (y0, y1) (z0, z1)) = [(x, y, z) | z ← [z0 .. z1 - 1], y ← [y0 .. y1 - 1], x ← [x0 .. x1 - 1]]

-- | The cell one step along an axis, in either direction.
neighbour ∷ Int → Integer → Cell3 → Cell3
neighbour 0 d (x, y, z) = (x + d, y, z)
neighbour 1 d (x, y, z) = (x, y + d, z)
neighbour _ d (x, y, z) = (x, y, z + d)

-- | The connected components of the void cells of a window, by flooding face by
-- face. Cells outside the window or the supported world are walls. The
-- component numbers are arbitrary.
flood ∷ (Cell3 → Maybe Content) → Window → Map.Map Cell3 Int
flood content window = snd (foldl' visit (0, Map.empty) cells)
  where
    cells = [c | c ← windowCells window, maybe False hasVoid (content c)]
    visit (next, assigned) start
      | Map.member start assigned = (next, assigned)
      | otherwise = (next + 1, go [start] (Map.insert start next assigned))
      where
        go [] acc = acc
        go (c : rest) acc =
          let new = [n | n ← adjacent c, not (Map.member n acc)]
              acc' = foldl' (\m n → Map.insert n next m) acc new
           in go (new ++ rest) acc'
    adjacent c = mapMaybe (\(axis, d) → step c axis d) [(axis, d) | axis ← [0, 1, 2], d ← [1, -1]]
    step c axis d = do
      let n = neighbour axis d c
          (lower, upper) = if d == 1 then (c, n) else (n, c)
      cl ← content lower
      cu ← content upper
      if inWindow window n && connectsAlong axis cl cu then Just n else Nothing
