-- | An independent, deliberately naive model of terrain content, and the
-- builders the storage and discovery specs share.
--
-- The model reads ground stated for a function source ('StatedGround') as
-- plain data and answers by scanning its bands, cells and removals for every
-- level it is asked about: a cell, the runs of a column range and the highest
-- solid cell of a column. It shares no code with the library, nor with the code
-- that builds a function source from stated ground
-- ("Test.Terrain.StatedSource"): it does not step across intervals, does not
-- use a map and does not mirror the encoding selection.
-- Every comparison in the specs is between the library and this model, or
-- against a literal.
module Test.Terrain.Model
  ( -- * Builders
    lowest
  , highest
  , topEnd
  , mustTile
  , mustColumn
  , mustRange
  , mustMaterial
  , cellOf
  , fromCell
  , occupantModel

    -- * Ground stated for a function source, and the model's reading of it
  , Removal
  , StatedGround (..)
  , statedCell
  , statedRuns
  , statedHighest
  ) where

import Data.List (group)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Shape

lowest, highest, topEnd ∷ Integer
lowest = -4611686018427387904
highest = 4611686018427387903
topEnd = 4611686018427387904

mustTile ∷ Integer → Integer → Integer → TileCoord
mustTile x y z = either (error . show) id (tileCoord x y z)

mustColumn ∷ Integer → Integer → Column
mustColumn x y = either (error . show) id (mkColumn x y)

mustRange ∷ Integer → Integer → ZRange
mustRange lo hi = either (error . show) id (mkZRange lo hi)

mustMaterial ∷ String → MaterialId
mustMaterial = either (error . show) id . mkMaterialId

-- | The corner solid of a material and a corner mask, @1..15@ (mask 15 is the full block).
cellOf ∷ String → Int → Cell
cellOf material mask = CornerSolid (mustMaterial material) (either (error . show) id (mkCornerMask mask))

-- | The model's reading of a library cell: the material and the corner mask.
fromCell ∷ Cell → Maybe (String, Int)
fromCell Air = Nothing
fromCell (CornerSolid material mask) = Just (materialIdString material, cornerMaskValue mask)
fromCell (CornerExact contents) = error ("the model holds no exact corner contents: " <> show contents)

-- | The model's reading of an occupant: the uniform material's text.
occupantModel ∷ Occupant → String
occupantModel (UniformMaterial material) = materialIdString material
occupantModel (PerCornerMaterials contents) = error ("the model holds no exact corner contents: " <> show contents)

-- | The model's value of a corner mask: air for zero.
cornerModel ∷ String → Int → Maybe (String, Int)
cornerModel material mask = if mask == 0 then Nothing else Just (material, mask)

-- | A removed interval in a column: @(x, y, lo, hi)@.
type Removal = (Integer, Integer, Integer, Integer)

-- | Ground stated as plain data, for a function source: the materials it
-- declares, the level at and above which every column is air, the bands it
-- holds below that level, and the cells that differ from the bands. Every cell
-- is stated below the sky level; at and above it every cell is air.
data StatedGround = StatedGround
  { statedMaterials ∷ [String]
  -- ^ The declared materials, in order.
  , statedSky ∷ Integer
  -- ^ Every column is air at and above this level.
  , statedBands ∷ [(Integer, String, Int)]
  -- ^ From the lowest level up: each band holds a material with a corner mask
  -- (15 is the full block) up to its exclusive top, starting where the band
  -- below it ends, the first at the lowest level. Above the last band is air.
  , statedCells ∷ [((Integer, Integer, Integer), Maybe (String, Int))]
  -- ^ The cells that differ from the bands: air, or a material with a corner
  -- mask.
  }
  deriving stock (Eq, Show)

-- | The cell at @(x, y, z)@ of stated ground with the removals applied, found
-- by scanning every removal, cell and band.
statedCell ∷ StatedGround → [Removal] → (Integer, Integer, Integer) → Maybe (String, Int)
statedCell ground removals (x, y, z)
  | or [rx == x && ry == y && lo <= z && z < hi | (rx, ry, lo, hi) ← removals] = Nothing
  | z >= statedSky ground = Nothing
  | (value : _) ← [value | (cell, value) ← statedCells ground, cell == (x, y, z)] = value >>= uncurry cornerModel
  | (found : _) ← [cornerModel material mask | (bottom, (top, material, mask)) ← zip bottoms bands, bottom <= z, z < top] = found
  | otherwise = Nothing
  where
    bands = statedBands ground
    bottoms = lowest : [top | (top, _, _) ← bands]

-- | The runs of @[lo, hi)@ of a column of stated ground with the removals
-- applied, level by level then grouped.
statedRuns ∷ StatedGround → [Removal] → Integer → Integer → Integer → Integer → [(Integer, Integer, Maybe (String, Int))]
statedRuns ground removals x y lo hi = go lo (group [statedCell ground removals (x, y, z) | z ← [lo .. hi - 1]])
  where
    go _ [] = []
    go start (g : gs) = let end = start + toInteger (length g) in (start, end, headOr g) : go end gs
    headOr (v : _) = v
    headOr [] = Nothing

-- | The highest solid level of a column of stated ground with the removals
-- applied. The answer must be the top of some stretch, so only the level below
-- each boundary of a band, a stated cell of the column, a removal of the column
-- or the sky is tried.
statedHighest ∷ StatedGround → [Removal] → Integer → Integer → Maybe (Integer, (String, Int))
statedHighest ground removals x y =
  case [(z, v) | z ← candidates, Just v ← [statedCell ground removals (x, y, z)]] of
    [] → Nothing
    found → Just (maximum' found)
  where
    boundaries =
      [topEnd, statedSky ground]
        <> [top | (top, _, _) ← statedBands ground]
        <> concat [[z, z + 1] | ((cx, cy, z), _) ← statedCells ground, cx == x, cy == y]
        <> concat [[lo, hi] | (rx, ry, lo, hi) ← removals, rx == x, ry == y]
    candidates = [b - 1 | b ← boundaries, b - 1 >= lowest, b - 1 <= highest]
    maximum' = foldr1 (\a b → if fst a >= fst b then a else b)
