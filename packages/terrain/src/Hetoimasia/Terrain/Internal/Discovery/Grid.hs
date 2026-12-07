-- | The grid a closure and the whole-source readers of a rebuilt history work on.
--
-- Every coordinate at which terrain, or what names a void, can differ is a /boundary/, of one of
-- two kinds. A /content/ boundary is where the terrain can differ: the cuts of the compiled
-- lattice, the ends of the retained runs and the changed cells. A /name/ boundary is where only
-- the name of a void can: the ends of the areas and the coordinates forest nodes name. The grid
-- cuts every axis at each boundary, and one level to each side of a content boundary only, so a
-- closure's own records add no cut that was not already there and:
--
-- * a box holds one content under one name, and a run covers a whole box or none of it;
-- * a box more than one tile wide along an axis has the same content beyond both of its ends on
--   that axis, so where its void does not connect along the axis each coordinate is a void of its
--   own and nothing connects any two of them: the box is a /family/ along that axis
--   ('familyAxes');
-- * two boxes that share a face have the same extent on the other two axes.
--
-- The grid is a product of three interval sequences and is never built: a box is named by its
-- lowest corner and a neighbour is found by one boundary lookup on one axis.
--
-- State, ownership and lifetime: none. Pure values and functions over the boundaries the caller
-- holds.
module Hetoimasia.Terrain.Internal.Discovery.Grid
  ( Bound
  , Bounds (..)
  , tileBounds
  , recordBounds
  , nextCut
  , prevCut
  , BoxKey (..)
  , boxKeyOf
  , boxTile
  , keyAlong
  , setAlong
  , directions
  , stepTile
  , familyAxes
  , connects
  ) where

import Data.Bits ((.|.))
import Data.Int (Int64)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Word (Word8)
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Internal.Cell (bottomLevel, topExclusive)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Axis (..), Connectivity (..), keyParameters)
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Opening (CellOpenings, connectCells)

-- | A boundary: its kind, an axis and a coordinate.
type Bound = (Boundary, Axis, Int64)

-- | Where the boundaries beyond the lattice are looked up: the least at or above a coordinate of an
-- axis, and the greatest at or below it.
data Bounds m = Bounds
  { boundAtLeast ∷ Boundary → Axis → Int64 → m (Maybe Int64)
  , boundAtMost ∷ Boundary → Axis → Int64 → m (Maybe Int64)
  }

-- | The boundaries of one tile: both ends of it on each axis.
tileBounds ∷ TileCoord → [Bound]
tileBounds (TileCoord x y z) =
  [(Content, axis, v) | (axis, c) ← [(AxisX, x), (AxisY, y), (AxisZ, z)], v ← [axisValue c, axisValue c + 1]]

-- | The boundaries a retained record makes: the ends of a run or an area, and the coordinates a
-- node names, written by a forest record or by a run. An obligation makes none.
recordBounds ∷ RecordKey → Record → [Bound]
recordBounds key record = case (key, record) of
  (KeyRun (Column x y) lo, _)
    | Just (hi, RunValue _ origin) ← recordRun record →
        [(Content, axis, v) | (axis, v) ← [(AxisX, axisValue x), (AxisX, axisValue x + 1), (AxisY, axisValue y), (AxisY, axisValue y + 1), (AxisZ, lo), (AxisZ, hi)]]
          -- the name a run writes may be one another level holds without any record there
          <> maybe [] nodeBounds origin
  (KeyArea (TileCoord x y z), RecArea (x1, y1, z1) _) →
    [(Name, axis, v) | (axis, v) ← [(AxisX, axisValue x), (AxisX, x1), (AxisY, axisValue y), (AxisY, y1), (AxisZ, axisValue z), (AxisZ, z1)]]
  (KeyLink node, _) → nodeBounds node
  _ → []
  where
    nodeBounds node = case node of
      SrcNode source → [(Name, axis, v) | (axis, c) ← keyParameters source, v ← [axisValue c, axisValue c + 1]]
      RunNode (Column x y) z → named (TileCoord x y (AxisCoord z))
      CellNode (Column x y) z → named (TileCoord x y (AxisCoord z))
      BornNode _ tile → named tile
      RebuiltNode _ tile _ → named tile
      -- the spaces of a function source cut no box of a recipe's grid, which only a recipe's closure reads
      PocketNode _ → []
      SkyNode → []
    named tile = [(Name, axis, v) | (_, axis, v) ← tileBounds tile]

lattice ∷ Connectivity → Axis → Set Int64
lattice conn AxisX = cXCuts conn
lattice conn AxisY = cYCuts conn
lattice conn AxisZ = cZCuts conn

-- | The least cut above a coordinate: of the name boundaries and of the content boundaries and
-- their two neighbours. The top of the world is a cut, so a coordinate below it has one.
nextCut ∷ Monad m ⇒ Connectivity → Bounds m → Axis → Int64 → m Int64
nextCut conn bounds axis v = do
  -- c - 1 > v, c > v and c + 1 > v
  found ← mapM atLeast [(v + 2, -1), (v + 1, 0), (v, 1)]
  named ← boundAtLeast bounds Name axis (v + 1)
  pure (minimum (topExclusive : [c | Just c ← named : found, c > v]))
  where
    atLeast (from, offset) = do
      kept ← boundAtLeast bounds Content axis from
      pure (fmap (+ offset) (least kept (Set.lookupGE from (lattice conn axis))))
    least (Just a) (Just b) = Just (min a b)
    least a Nothing = a
    least Nothing b = b

-- | The greatest cut at or below a coordinate. The bottom of the world is a cut.
prevCut ∷ Monad m ⇒ Connectivity → Bounds m → Axis → Int64 → m Int64
prevCut conn bounds axis v = do
  -- c + 1 <= v, c <= v and c - 1 <= v
  found ← mapM atMost [(v - 1, 1), (v, 0), (v + 1, -1)]
  named ← boundAtMost bounds Name axis v
  pure (maximum (bottomLevel : [c | Just c ← named : found, c <= v]))
  where
    atMost (to, offset) = do
      kept ← boundAtMost bounds Content axis to
      pure (fmap (+ offset) (greatest kept (Set.lookupLE to (lattice conn axis))))
    greatest (Just a) (Just b) = Just (max a b)
    greatest a Nothing = a
    greatest Nothing b = b

-- | A box, named by its lowest corner, in the order z, y, x: the least key of a set of boxes holds
-- the lowest tile of the set in that order.
data BoxKey = BoxKey !Int64 !Int64 !Int64
  deriving stock (Eq, Ord, Show)

boxKeyOf ∷ TileCoord → BoxKey
boxKeyOf (TileCoord x y z) = BoxKey (axisValue z) (axisValue y) (axisValue x)

-- | The lowest tile of a box. A key is only made of supported coordinates.
boxTile ∷ BoxKey → TileCoord
boxTile (BoxKey z y x) = TileCoord (AxisCoord x) (AxisCoord y) (AxisCoord z)

keyAlong ∷ Axis → BoxKey → Int64
keyAlong AxisX (BoxKey _ _ x) = x
keyAlong AxisY (BoxKey _ y _) = y
keyAlong AxisZ (BoxKey z _ _) = z

setAlong ∷ Axis → Int64 → BoxKey → BoxKey
setAlong AxisX v (BoxKey z y _) = BoxKey z y v
setAlong AxisY v (BoxKey z _ x) = BoxKey z v x
setAlong AxisZ v (BoxKey _ y x) = BoxKey v y x

-- | The six directions: an axis and whether upwards along it.
directions ∷ [(Axis, Bool)]
directions = [(axis, up) | axis ← [AxisX, AxisY, AxisZ], up ← [False, True]]

-- | The tile one step from a tile, inside the world.
stepTile ∷ Axis → Bool → TileCoord → Maybe TileCoord
stepTile axis up tile
  | v < bottomLevel || v >= topExclusive = Nothing
  | otherwise = Just (boxTile (setAlong axis v key))
  where
    key = boxKeyOf tile
    v = keyAlong axis key + (if up then 1 else -1)

-- | Whether the voids of two face neighbours meet over positive area.
connects ∷ TileCoord → CellOpenings → TileCoord → CellOpenings → Bool
connects a x b y = not (null (connectCells a x b y))

-- | The axes (bit 0 X, 1 Y, 2 Z) along which a box is a family: those on which it is more than one
-- tile wide and its content does not connect to itself. @upper@ gives the box's upper end on an axis.
familyAxes ∷ BoxKey → (Axis → Int64) → CellOpenings → Word8
familyAxes key upper openings = foldr (.|.) 0 (zipWith bit [1, 2, 4] [AxisX, AxisY, AxisZ])
  where
    tile = boxTile key
    bit value axis
      | upper axis - keyAlong axis key > 1
      , Just next ← stepTile axis True tile
      , not (connects tile openings next openings) =
          value
      | otherwise = 0
