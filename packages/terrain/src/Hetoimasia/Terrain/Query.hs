{-# LANGUAGE TypeFamilies #-}

-- | Pure queries over a source plus retained removals.
--
-- Every function takes the immutable 'Source' and the 'Changes' of a session
-- ('emptyChanges' for the source alone) and answers from those two values
-- only, so a query consults the retained changes whether or not any cell is
-- resident, and the answer does not depend on the order or the history of
-- earlier requests.
--
-- * 'cellAt' answers one cell: 'Air' or a material with a corner mask;
--   'cellShapeKey' gives the cell's key.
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
-- == One interface over two kinds of source
--
-- Every answer above is a method of 'Ground', which a recipe 'Source' and a function source held with its packed chunks
-- ('HeldSource', "Hetoimasia.Terrain.Generated") both instantiate, and a retained removal or replacement applies on top of either
-- the same way. Over a recipe an answer is the value itself, as it always was. Over a function source it is the same value
-- under 'GroundFailure': the read names the chunk the caller does not hold, or the column whose sky level is outside the stated
-- levels. The caller, never a read, decides where the function runs. A read asks only for what it reads:
--
-- * a cell below the lowest level, at or above the highest or at or above its column's sky level asks for no chunk;
--
-- * a column read asks for the chunks its range meets between the lowest level and the sky level, one chunk at a time as it
--   steps up, and a range longer than 'limitRangeLevels' is refused before any chunk is asked for;
--
-- * 'highestOccupied' starts at the highest level a retained run reaches or at the column's sky level, goes down one run at a
--   time and one chunk at a time, and stops at the first solid cell, or at the lowest level, where the named material answers.
--
-- State, ownership and lifetime: none. Every function is pure.
module Hetoimasia.Terrain.Query
  ( QueryLimits (..)
  , defaultQueryLimits
  , QueryError (..)
  , Run (..)
  , Occupied (..)
  , Ground (..)
  , returnedRunBytes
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
import Hetoimasia.Terrain.Internal.Generated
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
-- shape key, the key 'cellShapeKey' gives for that cell.
data Occupied = Occupied
  { occupiedLevel ∷ !AxisCoord
  , occupiedMaterial ∷ !MaterialId
  , occupiedShape ∷ !ShapeKey
  }
  deriving stock (Eq, Show)

-- | A source the answers above read: a recipe 'Source', or a function source held with its packed chunks. 'Answer' is what a read
-- of this kind returns in place of a bare value: the value itself over a recipe, and the value or the 'GroundFailure' that
-- keeps it unknown over a function source.
class Ground g where
  type Answer g a

  -- | The cell at a tile.
  cellAt ∷ g → Changes → TileCoord → Answer g Cell

  -- | The coalesced runs of one column over @[lo, hi)@, covering it exactly, or a refusal.
  columnRuns ∷ QueryLimits → g → Changes → Column → ZRange → Answer g (Either QueryError [Run])

  -- | 'columnRuns' of a column whose retained runs are given as a list instead of an overlay, as 'highestOccupiedOf' takes
  -- them: checked ranges, ascending and disjoint, each consumed once. The answer and the refusals are 'columnRuns' of the
  -- overlay these runs make. A reader that keeps its runs packed builds no overlay and holds only the answer so far: at
  -- most the returned-run limit, and nothing of the runs once it returns.
  columnRunsOf ∷ QueryLimits → g → Column → ZRange → [(ZRange, ChangeRun)] → Answer g (Either QueryError [Run])

  -- | The highest solid cell of a column, or 'Nothing' for an empty column.
  highestOccupied ∷ g → Changes → Column → Answer g (Maybe Occupied)

  -- | 'highestOccupied' of a column whose retained runs are given as a list instead of an overlay: checked ranges
  -- ('mkZRange'), ascending and disjoint (as a store holds them), each consumed once, holding the answer so far and nothing
  -- of the runs, so a reader that keeps its runs packed builds no map to ask this. Levels at or above @Just ceiling@ that no
  -- run covers are air (a caller that has already read them as holding nothing); 'Nothing' reads the source at every level,
  -- which is 'highestOccupied' of the overlay these runs make.
  highestOccupiedOf ∷ g → Column → Maybe Int64 → [(ZRange, ChangeRun)] → Answer g (Maybe Occupied)

  -- | The runs of @[lo, hi)@ of a column in ascending order, not coalesced across the steps that end at a boundary of the
  -- source or of a retained run. It is what a materialization makes known.
  columnCells ∷ g → Changes → Column → Int64 → Int64 → Answer g [(Int64, Int64, Cell)]

-- | A recipe answers every read in full: nothing is ever missing.
instance Ground Source where
  type Answer Source a = a

  cellAt source changes (TileCoord x y z) =
    cellIn (columnView source changes (Column x y)) (axisValue z)

  columnRuns limits source changes column range@(ZRange lo hi)
    | zRangeLevels range > toInteger (limitRangeLevels limits) =
        Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits))
    | otherwise = answerRuns (limitReturnedRuns limits) (runsIn (columnView source changes column) lo hi)

  columnRunsOf limits source column range@(ZRange lo hi) retained
    | zRangeLevels range > toInteger (limitRangeLevels limits) =
        Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits))
    | otherwise =
        answerRuns (limitReturnedRuns limits) (runsUnder (columnView source emptyChanges column) lo hi [(a, b, canonicalRun run) | (ZRange a b, run) ← retained])

  highestOccupied source changes column = case highestIn (columnView source changes column) of
    Just (level, cell) → do
      (material, key) ← cellOccupant cell
      Just (Occupied (AxisCoord level) material key)
    Nothing → Nothing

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

  columnCells source changes column = runsIn (columnView source changes column)

-- | A function source answers from the chunks its caller holds, and names the chunk it lacks.
instance Ground HeldSource where
  type Answer HeldSource a = Either GroundFailure a

  cellAt held changes (TileCoord x y z) = groundCellAt held changes (Column x y) (axisValue z)

  columnRuns limits held changes column range@(ZRange lo hi)
    | zRangeLevels range > toInteger (limitRangeLevels limits) =
        Right (Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits)))
    | otherwise = answerStream (limitReturnedRuns limits) (groundRuns held column changes lo hi)

  columnRunsOf limits held column range@(ZRange lo hi) retained
    | zRangeLevels range > toInteger (limitRangeLevels limits) =
        Right (Left (RangeTooLarge (zRangeLevels range) (limitRangeLevels limits)))
    | otherwise =
        answerStream (limitReturnedRuns limits) (groundRunsUnder held column lo hi [(a, b, canonicalRun run) | (ZRange a b, run) ← retained])

  highestOccupied held changes column = occupiedOf <$> groundHighest held column changes

  highestOccupiedOf held column ceilingMay retained =
    occupiedOf <$> groundHighestOf held column ceilingMay [(a, b, run) | (ZRange a b, run) ← retained]

  columnCells held changes column lo hi = streamList (groundRuns held column changes lo hi)

-- | The occupant of a found solid cell.
occupiedOf ∷ Maybe (Int64, Cell) → Maybe Occupied
occupiedOf found = do
  (level, cell) ← found
  (material, key) ← cellOccupant cell
  Just (Occupied (AxisCoord level) material key)

-- | The runs of a stream, or the failure that ended it.
streamList ∷ Stream → Either GroundFailure [(Int64, Int64, Cell)]
streamList = \case
  Done → Right []
  Halt failure → Left failure
  Emit a b c rest → ((a, b, c) :) <$> streamList rest

-- | 'answerRuns' of a stream that may end in a failure: the first of a run past the limit and a level that cannot be answered,
-- in ascending order, decides.
answerStream ∷ Int → Stream → Either GroundFailure (Either QueryError [Run])
answerStream limit = collect 0 []
  where
    bound = max 0 limit
    collect ∷ Int → [Run] → Stream → Either GroundFailure (Either QueryError [Run])
    collect !_ found Done = Right $! Right $! reverse found
    collect !_ _ (Halt failure) = Left failure
    collect !count found (Emit a b c rest)
      | count >= bound = Right (Left (TooManyRuns bound))
      | otherwise = let !run = Run (ZRange a b) c in collect (count + 1) (run : found) rest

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
