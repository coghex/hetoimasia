-- | Pure queries over a source plus retained removals.
--
-- Every function takes the immutable 'Source' and the 'Changes' of a session
-- ('emptyChanges' for the source alone) and answers from those two values
-- only, so a query consults the retained changes whether or not any cell is
-- resident, and the answer does not depend on the order or the history of
-- earlier requests.
--
-- * 'cellAt' answers one cell: 'Air' or a material with a shape of either
--   family; 'cellShapeKey' gives the cell's tagged key.
--
-- * 'columnRuns' answers a complete finite half-open range of one column as
--   coalesced runs. The runs cover the whole requested interval, air included,
--   with no gap and no two adjacent equal runs. A range longer than
--   'limitRangeLevels', or one that would return more than 'limitReturnedRuns'
--   runs, is refused with the limit; it is never truncated.
--
-- * 'highestOccupied' answers the highest level holding a solid cell with its
--   tagged shape key, or 'Nothing' for a column with none.
--
-- == Cost
--
-- Each query steps from one interval boundary to the next across the source's
-- layers, the column's patches and its removed intervals. A long run of air, of
-- solid or of removed cells is one step however many levels it spans, so a
-- query at a great depth, or across a wide gap, does work proportional to the
-- intervals it meets, not to the levels between them, and allocates no cell
-- for them. 'columnRuns' stops pulling runs as soon as it has found one more
-- than the limit allows.
--
-- State, ownership and lifetime: none. Every function is pure.
module Hetoimasia.Terrain.Query
  ( QueryLimits (..)
  , defaultQueryLimits
  , QueryError (..)
  , Run (..)
  , Occupied (..)
  , cellAt
  , columnRuns
  , columnRunsOf
  , returnedRunBytes
  , highestOccupied
  , highestOccupiedOf
  ) where

import Control.Applicative ((<|>))
import Data.Int (Int64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (ChangeRun (..), Changes, Replacement (..), emptyChanges)
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Internal.Cell (ZRange (..), bottomLevel, topExclusive)
import Hetoimasia.Terrain.Internal.Changes (canonicalRun)
import Hetoimasia.Terrain.Internal.Column
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Source (Source)
import Hetoimasia.Terrain.Shape (ShapeKey, cornerMaskValue)

-- | The caller's bounds on a range answer.
data QueryLimits = QueryLimits
  { limitReturnedRuns ∷ !Int
  , limitRangeLevels ∷ !Int
  }
  deriving stock (Eq, Show)

-- | The initial approved bounds: 1,024 returned runs and an 8,192-level range.
defaultQueryLimits ∷ QueryLimits
defaultQueryLimits = QueryLimits {limitReturnedRuns = 1024, limitRangeLevels = 8192}

-- | Why a range query was refused. Nothing partial is returned.
data QueryError
  = -- | The requested range spans more levels than the limit: the levels and
    -- the limit.
    RangeTooLarge !Integer !Int
  | -- | The answer would hold more runs than the limit; the field is the limit.
    TooManyRuns !Int
  deriving stock (Eq, Show)

-- | A maximal stretch of one value inside a range answer.
data Run = Run
  { runRange ∷ !ZRange
  , runCell ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | The highest solid cell of a column: its level, its material and its tagged
-- shape key, the key 'cellShapeKey' gives for that cell. A side solid and a
-- corner solid of one material are different keys.
data Occupied = Occupied
  { occupiedLevel ∷ !AxisCoord
  , occupiedMaterial ∷ !MaterialId
  , occupiedShape ∷ !ShapeKey
  }
  deriving stock (Eq, Show)

-- | The cell at a tile.
cellAt ∷ Source → Changes → TileCoord → Cell
cellAt source changes (TileCoord x y z) =
  cellIn (columnView source changes (Column x y)) (axisValue z)

-- | The coalesced runs of one column over @[lo, hi)@, covering it exactly, or a
-- refusal.
columnRuns ∷ QueryLimits → Source → Changes → Column → ZRange → Either QueryError [Run]
columnRuns limits source changes column range@(ZRange lo hi)
  | zRangeLevels range > toInteger (limitRangeLevels limits) =
      Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits))
  | otherwise = answerRuns (limitReturnedRuns limits) (runsIn (columnView source changes column) lo hi)

-- | 'columnRuns' of a column whose retained runs are given as a list instead of an overlay, as 'highestOccupiedOf' takes
-- them: checked ranges, ascending and disjoint, each consumed once. The answer and the refusals are 'columnRuns' of the
-- overlay these runs make. A reader that keeps its runs packed builds no overlay and holds only the answer so far: at
-- most the returned-run limit, and nothing of the runs once it returns.
columnRunsOf ∷ QueryLimits → Source → Column → ZRange → [(ZRange, ChangeRun)] → Either QueryError [Run]
columnRunsOf limits source column range@(ZRange lo hi) retained
  | zRangeLevels range > toInteger (limitRangeLevels limits) =
      Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits))
  | otherwise =
      answerRuns (limitReturnedRuns limits) (runsUnder (columnView source emptyChanges column) lo hi [(a, b, canonicalRun run) | (ZRange a b, run) ← retained])

-- | The answer of the coalesced runs of a column, refused at the first run past the returned-run limit. Every run is
-- built before the answer is, so it holds nothing of the view, overlay or list it was read from. It is gathered
-- backwards in a loop and reversed, so it holds 'returnedRunBytes' a run at its fullest, with no stack behind it.
answerRuns ∷ Int → [(Int64, Int64, Cell)] → Either QueryError [Run]
answerRuns limit = collect 0 []
  where
    bound = max 0 limit
    collect ∷ Int → [Run] → [(Int64, Int64, Cell)] → Either QueryError [Run]
    collect !_ found [] = Right $! reverse found
    collect !count found ((a, b, c) : rest)
      | count >= bound = Left (TooManyRuns bound)
      | otherwise = let !run = Run (ZRange a b) c in collect (count + 1) (run : found) rest

-- | The most bytes one run of a column answer holds: its list cell, the run, its range and its cell, three words each. A
-- material's name is the source's or the palette's, shared.
returnedRunBytes ∷ Int
returnedRunBytes = 96

-- | 'highestOccupied' of a column whose retained runs are given as a list instead of an overlay: checked ranges ('mkZRange'), ascending and disjoint (as a store holds them), each
-- consumed once, holding the answer so far and nothing of the runs, so a reader that keeps its runs packed builds no map to ask this. Levels at or above
-- @Just ceiling@ that no run covers are air (a caller that has already read them as holding nothing); 'Nothing' reads the source at every level, which is
-- 'highestOccupied' of the overlay these runs make.
highestOccupiedOf ∷ Source → Column → Maybe Int64 → [(ZRange, ChangeRun)] → Maybe Occupied
highestOccupiedOf source column ceilingMay = go bottomLevel Nothing
  where
    ceiling' = maybe topExclusive (min topExclusive) ceilingMay
    view = columnView source emptyChanges column
    -- @from@ is the level above every run seen, @found@ the highest solid cell below it
    go ∷ Int64 → Maybe (Int64, Cell) → [(ZRange, ChangeRun)] → Maybe Occupied
    go !from !found [] = occupied (highestBetween view from ceiling' <|> found)
    go !from !found ((ZRange lo hi, run) : rest) =
      let start = max from lo
          !gap = highestBetween view from (min start ceiling')
          !inside = if hi > start then within start hi run else Nothing
       in go (max from hi) (inside <|> gap <|> found) rest
    within lo hi = \case
      Tagged ReplaceAir → Nothing
      Tagged (ReplaceMask mask)
        | cornerMaskValue mask == 0 → Nothing
        | otherwise → do
            (level, under) ← highestBetween view lo hi
            (material, _) ← cellOccupant under
            Just (level, cornerCell material mask)
      Exact exact → case exact of
        Air → Nothing
        CornerSolid _ mask | cornerMaskValue mask == 0 → Nothing
        _ → Just (hi - 1, exact)
    occupied found = do
      (level, cell) ← found
      (material, key) ← cellOccupant cell
      Just (Occupied (AxisCoord level) material key)

-- | The highest solid cell of a column, or 'Nothing' for an empty column.
highestOccupied ∷ Source → Changes → Column → Maybe Occupied
highestOccupied source changes column = case highestIn (columnView source changes column) of
  Just (level, cell) → do
    (material, key) ← cellOccupant cell
    Just (Occupied (AxisCoord level) material key)
  Nothing → Nothing
