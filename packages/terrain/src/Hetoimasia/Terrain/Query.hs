{-# LANGUAGE TypeFamilies #-}

-- | Pure queries over a source plus retained removals.
--
-- Every function takes the immutable 'Source' and the 'Changes' of a session
-- ('emptyChanges' for the source alone) and answers from those two values
-- only, so a query consults the retained changes whether or not any cell is
-- resident, and the answer does not depend on the order or the history of
-- earlier requests.
--
-- * 'cellAt' answers one cell, exactly as it is held: 'Air', a material with
--   a corner mask, or exact corner contents; 'cellShapeKey' gives the cell's
--   key, which depends only on the raised corners.
--
-- * 'columnRuns' answers a complete finite half-open range of one column as
--   coalesced runs. The runs cover the whole requested interval, air included,
--   with no gap and no two adjacent equal runs. A range longer than
--   'limitRangeLevels', or one that would return more than 'limitReturnedRuns'
--   runs, is refused with the limit; it is never truncated.
--
-- * 'highestOccupied' answers the highest level holding a solid cell with its
--   'Occupant' and tagged shape key, or 'Nothing' for a column with none. The
--   occupant is the uniform material or the exact contents of every corner,
--   never one material chosen to stand for several.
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
-- ('HeldSource', "Hetoimasia.Terrain.Generated") both instantiate ('Hetoimasia.Terrain.Generated.HeldGround' is the second kind with
-- its source's type parameter hidden, and answers as it does), and a retained removal or replacement applies on top of either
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
--   time and one chunk at a time, and stops at the first solid cell. Below the lowest level the named material answers,
--   or, where the source states air there, the first solid cell a retained run gives, if any.
--
-- The edits of retained changes ('Hetoimasia.Terrain.Changes.removeCell', 'Hetoimasia.Terrain.Changes.narrowCell' and
-- 'Hetoimasia.Terrain.Changes.replaceCells') take any ground of this class too. Each reads the ground through 'readingGround'
-- (the cell now at a tile it names, and the ground's own cell there, which is 'cellAt' under 'emptyChanges') and through
-- 'groundMaterials', so an edit asks for a chunk only where 'cellAt' of a tile it names asks for one.
--
-- == Exact corner contents
--
-- Retained runs can hold exact corner contents ('CornerExact'). Over a function source every read answers them whole, from an
-- overlay and from a list of runs alike. A recipe does not take them ('groundTakesExactCorners'): 'columnRuns', 'columnRunsOf'
-- and 'highestOccupiedOf' refuse with 'ExactCornersInRuns' when they reach such a run, while 'cellAt' and 'highestOccupied',
-- which have no refusal to answer, return the value as it is held, with no promise that a recipe supports it.
--
-- State, ownership and lifetime: none. Every function is pure.
module Hetoimasia.Terrain.Query
  ( QueryLimits (..)
  , defaultQueryLimits
  , QueryError (..)
  , Run (..)
  , Occupied
  , mkOccupied
  , occupiedLevel
  , occupiedCell
  , occupiedOccupant
  , occupiedShape
  , Ground (..)
  , returnedRunBytes
  , returnedExactRunBytes
  ) where

import Data.Functor.Identity (Identity (..))
import Data.Int (Int64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Internal.Cell (ZRange (..), bottomLevel, exactCorners, maskedCell, topExclusive)
import Hetoimasia.Terrain.Internal.Changes (ChangeRun (..), Changes, Replacement (..), canonicalRun, emptyChanges)
import Hetoimasia.Terrain.Internal.Column
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Generated
import Hetoimasia.Terrain.Internal.Source (Source, sourceMaterialList)
import Hetoimasia.Terrain.Shape (ShapeKey, cornerMaskValue, keyCorner)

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
  | -- | A retained run the read reached holds exact corner contents, which a
    -- recipe does not take: 'columnRuns', 'columnRunsOf' and 'highestOccupiedOf'
    -- over a recipe are refused rather than answer them. No read over a function
    -- source is.
    ExactCornersInRuns
  deriving stock (Eq, Show)

-- | A maximal stretch of one value inside a range answer.
data Run = Run
  { runRange ∷ !ZRange
  , runCell ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | The highest solid cell of a column: its level and the cell, exactly as it is
-- held. The constructor is private and 'mkOccupied' is the only way to make one,
-- so the occupant and the shape key are always the ones 'cellOccupant' gives for
-- that cell: no value pairs contents with a shape they do not raise. A corner
-- solid is kept as its level, its material and its key, the layout an answer has
-- always had, so an ordinary answer holds no more than it did; exact contents are
-- kept with their key. The occupant and the cell are made when asked for.
data Occupied
  = OccupiedUniform !AxisCoord !MaterialId !ShapeKey
  | OccupiedExact !AxisCoord {-# UNPACK #-} !CornerContents !ShapeKey
  deriving stock (Eq, Show)

-- | The occupied level holding a cell, or 'Nothing' for air, which occupies no level. The answer is built before it is
-- returned, so a holder of it keeps no reference to the cell or the read it came from.
mkOccupied ∷ AxisCoord → Cell → Maybe Occupied
mkOccupied level cell = case (cell, cellShapeKey cell) of
  (CornerSolid material _, Just key) → Just $! OccupiedUniform level material key
  (CornerExact contents, Just key) → Just $! OccupiedExact level contents key
  _ → Nothing

-- | The level of the occupied cell.
occupiedLevel ∷ Occupied → AxisCoord
occupiedLevel = \case
  OccupiedUniform level _ _ → level
  OccupiedExact level _ _ → level

-- | The cell at the occupied level, exactly as it is held.
occupiedCell ∷ Occupied → Cell
occupiedCell = \case
  OccupiedUniform _ material key → CornerSolid material (keyCorner key)
  OccupiedExact _ contents _ → CornerExact contents

-- | The occupant of the cell, as 'cellOccupant' gives it: the uniform material, or the exact contents of every corner.
occupiedOccupant ∷ Occupied → Occupant
occupiedOccupant = \case
  OccupiedUniform _ material _ → UniformMaterial material
  OccupiedExact _ contents _ → PerCornerMaterials contents

-- | The tagged shape key of the cell, as 'cellShapeKey' gives it: the raised corners alone decide it.
occupiedShape ∷ Occupied → ShapeKey
occupiedShape = \case
  OccupiedUniform _ _ key → key
  OccupiedExact _ _ key → key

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
  -- ('mkZRange'), disjoint, __highest first__, each consumed once. The read starts at the top (the ceiling, or the highest level
  -- of the source) and walks down, the ground between runs and under a mask included, and answers at the first solid cell it
  -- reaches. It holds only the run in hand and the level it is at, never forces the list past the run that settles the answer,
  -- and asks a source for no ground below the answer: over a function source ("Hetoimasia.Terrain.Generated") that is no chunk
  -- below it, and no sky level where a run at or above the highest level settles it. Levels at or above @Just ceiling@ that no
  -- run covers are air (a caller that has already read them as holding nothing); 'Nothing' reads the source at every level,
  -- which is 'highestOccupied' of the overlay these runs make, except that over a recipe a run holding exact corner contents
  -- that settles the answer refuses the read ('ExactCornersInRuns') where 'highestOccupied' returns the value. A run below the
  -- one that settles the answer is not read.
  highestOccupiedOf ∷ g → Column → Maybe Int64 → [(ZRange, ChangeRun)] → Answer g (Either QueryError (Maybe Occupied))

  -- | The materials the ground declares, in the order it declares them: a recipe's, or the function source's.
  groundMaterials ∷ g → [MaterialId]

  -- | Whether the edits and the refusing reads of this ground take exact corner contents ('CornerExact'): a function source's
  -- do and a recipe's do not.
  groundTakesExactCorners ∷ g → Bool

  -- | The answer of a computation that reads cells of this ground: it is given 'cellAt' of the ground, in a monad where over a
  -- recipe every read answers, and over a function source the first read that fails ends the computation with its
  -- 'GroundFailure'. It reads nothing but what it asks for, so it is how a pure edit of retained changes answers over either
  -- kind of ground.
  readingGround ∷ g → (∀ m. Monad m ⇒ (Changes → TileCoord → m Cell) → m a) → Answer g a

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

  highestOccupied source changes column = occupiedOf (highestIn (columnView source changes column))

  highestOccupiedOf source column ceilingMay = occupiedFromRuns . go ceiling'
    where
      ceiling' = maybe topExclusive (min topExclusive) ceilingMay
      view = columnView source emptyChanges column
      -- @top@ is the level every cell at or above which is known not to be solid: the answer is the first solid cell below it,
      -- reached from the highest run down, and nothing is kept of a run or a gap once it is passed
      go ∷ Int64 → [(ZRange, ChangeRun)] → Maybe (Int64, Cell)
      go !top = \case
        [] → highestBetween view bottomLevel top
        (ZRange lo hi, run) : rest → case highestBetween view hi top of
          Nothing → case if hi > lo then within lo hi run else Nothing of
            -- a run that reaches the bottom level has nothing below it, so no run after it is looked at
            Nothing | lo <= bottomLevel → Nothing
            Nothing → go (min top lo) rest
            found → found
          found → found
      within lo hi = \case
        Tagged ReplaceAir → Nothing
        Tagged (ReplaceMask mask)
          | cornerMaskValue mask == 0 → Nothing
          | otherwise → do
              (level, under) ← highestBetween view lo hi
              -- a source holds air and corner solids only, so a nonzero tag keeps the level solid
              case maskedCell mask under of
                Air → Nothing
                cell → Just (level, cell)
        Exact exact → case exact of
          Air → Nothing
          CornerSolid _ mask | cornerMaskValue mask == 0 → Nothing
          _ → Just (hi - 1, exact)

  groundMaterials = sourceMaterialList

  groundTakesExactCorners _ = False

  readingGround source edit = runIdentity (edit (\changes tile → Identity (cellAt source changes tile)))


-- | A function source answers from the chunks its caller holds, and names the chunk it lacks.
instance Ground (HeldSource s) where
  type Answer (HeldSource s) a = Either GroundFailure a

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
    Right . occupiedOf <$> groundHighestOf held column ceilingMay [(a, b, run) | (ZRange a b, run) ← retained]

  groundMaterials (HeldSource generated _) = generatedMaterialList generated

  groundTakesExactCorners _ = True

  readingGround held edit = edit (cellAt held)

-- | A held source whose type parameter is hidden answers as the held source inside it.
instance Ground HeldGround where
  type Answer HeldGround a = Either GroundFailure a

  cellAt (HeldGround held) = cellAt held
  columnRuns limits (HeldGround held) = columnRuns limits held
  columnRunsOf limits (HeldGround held) = columnRunsOf limits held
  highestOccupied (HeldGround held) = highestOccupied held
  highestOccupiedOf (HeldGround held) = highestOccupiedOf held
  groundMaterials (HeldGround held) = groundMaterials held
  groundTakesExactCorners (HeldGround held) = groundTakesExactCorners held
  readingGround (HeldGround held) edit = readingGround held edit


-- | The occupant of a solid cell found over a recipe and supplied runs. Only a run can hold exact corner contents there, and
-- a recipe takes none.
occupiedFromRuns ∷ Maybe (Int64, Cell) → Either QueryError (Maybe Occupied)
occupiedFromRuns = \case
  Just (_, CornerExact _) → Left ExactCornersInRuns
  found → Right (occupiedOf found)

-- | The occupant of a found solid cell.
occupiedOf ∷ Maybe (Int64, Cell) → Maybe Occupied
occupiedOf found = do
  (level, cell) ← found
  mkOccupied (AxisCoord level) cell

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

-- | The answer of the coalesced runs of a recipe's column, refused at the first run past the returned-run limit or holding
-- exact corner contents, which only a retained run can put there. Every run is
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
      | exactCorners c = Left ExactCornersInRuns
      | otherwise = let !run = Run (ZRange a b) c in collect (count + 1) (run : found) rest

-- | The most bytes one run of a column answer holds when its cell is air or a corner solid, one an exact run gives included:
-- its list cell, the run, its range and its cell, three words each. A material's name is the source's or the palette's,
-- shared. A run holding exact corner contents is bounded by 'returnedExactRunBytes' instead.
returnedRunBytes ∷ Int
returnedRunBytes = 96

-- | The most bytes one run of a column answer holds when its cell is exact corner contents: its list cell, the run and its
-- range (three words each) and the cell with its contents in it (six). Material names are shared, as in 'returnedRunBytes'.
-- The live service charges it for a column read of an arena whose runs may hold such contents.
returnedExactRunBytes ∷ Int
returnedExactRunBytes = 120
