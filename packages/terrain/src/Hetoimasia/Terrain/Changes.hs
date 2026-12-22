-- | Retained replacements: the session changes, separate from the source and
-- from any resident detail.
--
-- 'Changes' holds, per column, a sorted, disjoint, coalesced set of half-open
-- level runs. A run is tagged 'ReplaceAir' or 'ReplaceMask', or it holds an
-- /exact/ cell ('exactRuns'): the final cell of every level it covers, whatever
-- the source holds there. It is not an operation log: an edit inside a run
-- splits it, an edit next to a run holding an equal value grows it, and every
-- level outside the edit keeps its value. The source plus these changes is the
-- authority for what a cell holds; resident detail is a reconstructible cache.
--
-- A run tagged 'ReplaceMask' limits each of its levels to that corner mask of
-- the level's own source material, so a run that spans a source material
-- boundary reads each level with its own material, and a level whose source
-- cell is air reads as air under that tag. A mask is never zero: zero is air.
-- An exact run is the only run that creates material or changes it: a solid in
-- a source-air gap, a material other than the source's, a shape the source
-- lacks, and exact corner contents, which no tag states. An exact cell is a
-- solid, and a corner solid's mask is never zero.
--
-- One rule decides how an edit retains its final cell over the source cell of
-- its level: no run when they are equal, the air tag for air, the mask tag for
-- a corner solid of the source's own material at that level, and an exact run
-- otherwise. Equal contents therefore have one form, and a level restored to its
-- source cell holds no run.
--
-- 'removeCell' removes a whole cell: whatever the cell held, a ramp, a narrowed
-- cell or an exact cell included, is gone. It does not reshape a neighbour.
-- 'narrowCell' is the conditional edit: it clears corners of a cell the caller
-- observed, and only while that cell is still current; the result keeps what
-- every surviving corner held. 'replaceCells' is the conditional exchange: it gives up to
-- three observed cells over a function source ('maxReplacedCells'), or two over a
-- recipe ('maxRecipeReplacedCells'), their exact final cells together, and only while every
-- observation is still current. All three return a complete new value or a
-- typed refusal, and the previous 'Changes' is untouched either way. The
-- revision counter, admission reservation and cancellation arbitration that
-- surround a commit are later service concerns, not this module's.
--
-- The three edits take any ground of 'Ground': a recipe 'Source', or a
-- function source held with its packed chunks. Over a recipe each answers its
-- value, as it always has. Over a function source the /source cell/ of a level
-- is the ground's own cell there ('cellAt' under 'emptyChanges') and the
-- materials the source declares are the function source's ('groundMaterials');
-- each answers its value or the 'GroundFailure' its read of a cell meets, as
-- 'cellAt' does. A refusal decided from the request alone ('InvalidNarrowing',
-- 'InvalidReplacement') reads no ground. Any other edit reads at most the cell
-- now at each tile it names and the ground's own cell there, so it asks for a
-- chunk only where 'cellAt' of such a tile asks for one: none below the lowest
-- stated level, at or above the highest or at or above a column's sky level
-- inside the stated levels. Where the chunk of a tile it names is not held, an
-- edit may name it even when a retained run fixes the cell now; a caller holds
-- the chunk of a tile it edits.
--
-- An empty 'Changes' ('emptyChanges') is a fresh session.
--
-- Exact corner contents ('CornerExact') are a whole value like any other: an
-- observation matches only the same material and fill at every corner, two runs
-- that differ in one of them never join, and retaining, packing, importing and
-- listing runs keeps them exactly, whatever ground they will be read over. Over a
-- function source the edits take them. A recipe takes none: a replacement naming
-- them in any observed or final cell and a narrowing observing them are malformed
-- and change nothing. An overlay imported over a recipe can still hold them, and
-- 'removeCell' clears such a cell as it clears any other.
--
-- Accounting has two families of figures. 'changeIntervalBytes',
-- 'changeColumnBytes' and 'runsMeetingLevels' describe an overlay that holds
-- only air runs, as every removal-only client builds one, and keep their
-- values. 'replacementRunBytes' and 'replacementRunsMeetingLevels' bound any
-- overlay: alternating values can occupy one run per level. 'changesBytes' and
-- 'changeIntervalCount' charge and count the runs actually retained, of any
-- kind, and 'ChangeLimits' bounds that same count. A mask run and an exact run
-- are charged alike: two endpoints and one payload word, which holds the kind,
-- a palette material index and a shape value, or the palette index and fill of
-- each corner of exact contents.
--
-- A reader holds changes in a /packed/ form ('packChanges', 'ChangesBuilder'),
-- whose size is a fixed cost for each run and column and no map node: 16 bytes
-- an air run, 24 a mask or exact run, 32 a column, and 'packedOverlayBytes' for
-- the whole value. So a packed value takes at most 'changesBytes' of itself and
-- 'packedOverlayBytes'. An edit of a packed value, and the questions that
-- return a column's runs as a list, build the map form of what they touch,
-- which these figures do not cover. Both forms answer alike and compare equal.
--
-- State, ownership and lifetime: none. Every value is immutable and every
-- function pure; a caller that wants a session owns the value it keeps.
module Hetoimasia.Terrain.Changes
  ( Changes
  , Replacement (..)
  , ChangeRun (..)
  , emptyChanges
  , removedIntervals
  , removedColumns
  , replacementRuns
  , exactRuns
  , hasExactCells
  , replacedColumns
  , changeIntervalCount
  , changeColumnCount
  , changesBytes
  , changeColumnBytes
  , changeIntervalBytes
  , runsMeetingLevels
  , replacementRunBytes
  , replacementRunsMeetingLevels
  , addChangeRuns
  , RunSizes
  , noRunSizes
  , sizeRun
  , runCapacities
  , gatheredChunkRuns
  , gatheredOverheadBytes
  , gatheredStepBytes
  , gatheredFoldBytes
  , gatheredColumnFoldBytes

    -- * Removal
  , ChangeLimits (..)
  , ChangeError (..)
  , RemoveOutcome (..)
  , removeCell

    -- * Narrowing
  , NarrowError (..)
  , narrowedCell
  , narrowCell

    -- * Replacing observed cells
  , CellReplacement (..)
  , ReplaceError (..)
  , ReplaceOutcome (..)
  , replaceCells
  , maxReplacedCells
  , maxRecipeReplacedCells
  , resolveReplacements
  , resolveReplacementsOver
  , observationStale
  , observationStaleOver

    -- * Merging and restoring
  , MergeError (..)
  , mergeChanges
  , changesFromIntervals
  , changesFromReplacements
  , changesFromRuns

    -- * The packed form a reader holds
  , ChangesBuilder
  , PackError (..)
  , newChangesBuilder
  , appendChangeRun
  , finishChanges
  , finishChangesAtCapacity
  , packChanges
  , packedOverlayBytes
  ) where

import Control.Monad (guard)
import Control.Monad.ST (ST, runST)
import Data.Bits (complement, (.&.))
import Data.Int (Int64)
import Data.List (find, nub, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isNothing)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Internal.Cell (ZRange (..), contentsNaming, exactCorners, maskedCell)
import Hetoimasia.Terrain.Internal.Changes
import Hetoimasia.Terrain.Internal.Overlay (Builder, PackError (..), appendRun, finishBuilder, finishBuilderAtCapacity, newBuilder)
import Hetoimasia.Terrain.Internal.Shape (CornerMask, cornerMaskValue, keyCorner)
import Hetoimasia.Terrain.Internal.Source (Source, sourceMaterialList)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Query (Answer, Ground (..))

-- | The columns that hold at least one air run, in column order.
removedColumns ∷ Changes → [Column]
removedColumns = airColumns

-- | The columns that hold at least one run of any kind, in column order.
replacedColumns ∷ Changes → [Column]
replacedColumns = columnKeys

-- | A column's removed intervals in ascending order: its air runs, disjoint
-- and with no two adjacent. A level narrowed to a nonzero mask is not removed
-- and is in none of them, so a client that rebuilds changes from these
-- intervals ('changesFromIntervals') keeps only what was removed.
removedIntervals ∷ Changes → Column → [ZRange]
removedIntervals changes column =
  [ZRange lo hi | (lo, hi, Tagged ReplaceAir) ← columnRunList changes column]

-- | A column's tagged runs, air or mask, in ascending order, disjoint and with
-- no two adjacent runs of the same tag. An exact run is not listed here: see
-- 'exactRuns'. A client that rebuilds changes from these runs with
-- 'changesFromReplacements' loses the exact runs, so it checks 'hasExactCells'
-- first.
replacementRuns ∷ Changes → Column → [(ZRange, Replacement)]
replacementRuns changes column =
  [(ZRange lo hi, p) | (lo, hi, Tagged p) ← columnRunList changes column]

-- | A column's exact runs in ascending order: the cell every level of the run
-- holds, whatever the source holds there. Disjoint, with no two adjacent runs
-- of one cell.
exactRuns ∷ Changes → Column → [(ZRange, Cell)]
exactRuns changes column =
  [(ZRange lo hi, c) | (lo, hi, Exact c) ← columnRunList changes column]

-- | Whether any run holds an exact cell.
hasExactCells ∷ Changes → Bool
hasExactCells changes = changeExactRuns changes > 0

-- | The total number of retained runs of any kind.
changeIntervalCount ∷ Changes → Int
changeIntervalCount = changeRuns

-- | The number of columns with at least one retained run.
changeColumnCount ∷ Changes → Int
changeColumnCount = columnCount

-- | Conservative accounted bytes of one retained air run: two endpoints.
changeIntervalBytes ∷ Int
changeIntervalBytes = 16

-- | The most retained air runs of one column that can meet a range of @levels@
-- levels, for an overlay that holds only air runs: air runs are coalesced, so
-- two of them are a level apart, and @levels / 2 + 1@ of them can meet it. It
-- does not bound an overlay that holds masks: see
-- 'replacementRunsMeetingLevels'.
runsMeetingLevels ∷ Integral a ⇒ a → a
runsMeetingLevels levels = max 0 levels `div` 2 + 1

-- | Conservative accounted bytes of one retained run that carries a payload, a
-- mask or an exact cell: two endpoints and one word.
replacementRunBytes ∷ Int
replacementRunBytes = 24

-- | The most retained runs of one column, of any kind, that can meet a range
-- of @levels@ levels: alternating values leave no gap, so one per level.
replacementRunsMeetingLevels ∷ Integral a ⇒ a → a
replacementRunsMeetingLevels = max 0

-- | Conservative accounted bytes of one column's index entry: the key, the
-- map header and a pointer.
changeColumnBytes ∷ Int
changeColumnBytes = 48

-- | The runs of one chunk of a gather's packed runs: a gather keeps the runs it reads as 'replacementRunBytes' each, in chunks of at most this many runs of
-- one column (1,536 bytes), so a column of @n@ runs is held in at most @ceiling (n / 64)@ chunks.
gatheredChunkRuns ∷ Int
gatheredChunkRuns = 64

-- | What one step of a gather holds in flight beside what it keeps (one rule, for a read's pin credit and a load's). A step folds its records one at a time,
-- so it holds: the read's entries still encoded, at most 257 of them (256 and the one past the last that is checked against it) as list cells and pairs of byte strings (128 bytes each: 32,896); the one record
-- decoded at a time, with the widest origin it can name (1,024); one group of at most 'gatheredChunkRuns' runs waiting to be packed or added to an overlay
-- (96 bytes each: 6,144), the same runs as triples while they are packed (104 bytes each: 6,656), and the builder's buffer (4,096) with the chunk's bytes
-- strict, short and appended (3 × 1,536): 55,424 bytes, or 56,960 where every run of the group is of exact corner contents (24 bytes more each decoded), kept at 57,344. It is live from the step's read to its end and held by nothing after. An
-- accounting figure, not a heap measurement.
gatheredStepBytes ∷ Integral a ⇒ a
gatheredStepBytes = 57344

-- | What a consumer of delivered runs holds beside them while it folds over them: one decoded run (a list cell, a four-tuple and two boxed ends, 96 bytes)
-- and the one air run a surface read adds above its window (32). An accounting figure, not a heap measurement.
gatheredFoldBytes ∷ Integral a ⇒ a
gatheredFoldBytes = 128

-- | What folding a column read's answer from its runs holds beside the runs and the answer: the column's view of the
-- source, the decoding of the run in hand and the lazy lists between them. An accounting figure, set above the heap a
-- fold was measured to hold.
gatheredColumnFoldBytes ∷ Integral a ⇒ a
gatheredColumnFoldBytes = 2048

-- | What a gather that keeps its runs packed holds beyond the 'replacementRunBytes' of each run and the 'changeColumnBytes' of each column it keeps: each
-- chunk, its cell in the column's list and its array's header (48 bytes), at most @ceiling (runs / 'gatheredChunkRuns')@ of them and one more for each column,
-- and the step in flight ('gatheredStepBytes'). An accounting figure, not a heap measurement.
gatheredOverheadBytes ∷ Integral a ⇒ a → a → a
gatheredOverheadBytes runs columns = (ceilDiv (max 0 runs) (fromIntegral gatheredChunkRuns) + max 0 columns) * 48 + gatheredStepBytes
  where
    ceilDiv a d = (a + d - 1) `div` d

-- | The conservative accounted size of the retained changes: each column's
-- entry, each air run at 'changeIntervalBytes' and each mask or exact run at
-- 'replacementRunBytes'. An accounting figure, not a heap measurement.
changesBytes ∷ Changes → Int
changesBytes changes =
  changeColumnCount changes * changeColumnBytes
    + (changeRuns changes - changePayloadRuns changes) * changeIntervalBytes
    + changePayloadRuns changes * replacementRunBytes

-- | The caller's bound on retained runs of any kind. The field keeps its name
-- from the removal-only overlay.
newtype ChangeLimits = ChangeLimits
  { limitRemovedIntervals ∷ Int
  }
  deriving stock (Eq, Show)

-- | Why a removal was refused.
data ChangeError
  = -- | The result would hold more runs than the limit; the field is the
    -- limit.
    TooManyRemovedIntervals !Int
  deriving stock (Eq, Show)

-- | A successful removal: whether anything changed and the complete result. When
-- 'removeChanged' is false the result is the very value that was passed in.
data RemoveOutcome = RemoveOutcome
  { removeChanged ∷ !Bool
  , removeResult ∷ !Changes
  }
  deriving stock (Eq, Show)

-- | Remove the cell at a tile. Removing air, or a cell already removed, reports
-- @changed = False@ and records nothing. Otherwise the cell's level takes the
-- air tag, splitting a run it sits inside and coalescing with a neighbouring
-- air run; a level that an exact run held over a source cell that is air holds
-- no run afterwards. A result that would exceed the limit is refused and nothing
-- is recorded. Over a function source it answers the 'GroundFailure' a read of
-- the tile meets instead (see the module header).
removeCell ∷ Ground g ⇒ ChangeLimits → g → TileCoord → Changes → Answer g (Either ChangeError RemoveOutcome)
removeCell limits ground tile@(TileCoord x y z) changes = readingGround ground $ \cellOf → do
  current ← cellOf changes tile
  case cellShapeKey current of
    Nothing → pure (Right (RemoveOutcome False changes))
    Just _ → do
      own ← cellOf emptyChanges tile
      let updated = assignRange (Column x y) level (level + 1) (retainEdit own Air) changes
      pure $
        if changeRuns updated > limitRemovedIntervals limits
          then Left (TooManyRemovedIntervals (limitRemovedIntervals limits))
          else Right (RemoveOutcome True updated)
  where
    level = axisValue z

-- | Why a conditional edit changed nothing. The first two depend only on what
-- the caller supplied and the cell they observed.
data NarrowError
  = -- | The expected cell and target are not a narrowing: the expected cell is
    -- air or a corner solid with mask 0, or the target equals the observed
    -- corners or sets one they do not, or the ground is a recipe and the expected
    -- cell holds exact corner contents. Decided before the current cell is read.
    InvalidNarrowing
  | -- | The pair is well formed, but the current cell differs from the
    -- expected one: in shape, or in the material or fill of any corner.
    StaleObservation
  | -- | The result would hold more runs than the limit; the field is the
    -- limit.
    NarrowTooManyRuns !Int
  deriving stock (Eq, Show)

-- | The cell a valid narrowing leaves, and 'Nothing' for an invalid pair. An
-- observed cell is a solid: a corner solid with a nonzero mask, or exact corner
-- contents. The target must be a strict subset of the observed corners, and
-- the result keeps the material and fill of every corner it leaves, in the one
-- form of that cell: 'Air' for target 0, a corner solid when one material is
-- full at each, and exact contents otherwise. It is a rule over values, whatever
-- the ground: 'narrowCell' refuses exact contents over a recipe.
narrowedCell ∷ Cell → CornerMask → Maybe Cell
narrowedCell expected target = do
  observed ← cornerMaskValue . keyCorner <$> cellShapeKey expected
  guard (wanted .&. complement observed == 0 && wanted /= observed)
  pure (maskedCell target expected)
  where
    wanted = cornerMaskValue target

-- | Narrow the cell at a tile from an observed cell to a corner mask, while the
-- observation still holds. An invalid pair is refused first, then a current
-- cell that is not the expected one, then a result over the limit; each leaves
-- the previous value untouched. Over a recipe an expected cell holding exact
-- corner contents makes the pair invalid. A success always changes the cell: its level
-- takes the target as an air tag for 0 and a mask tag otherwise, keeping the
-- observed material in every read; a level that an exact run held follows the
-- retention rule instead, so it holds an exact run again when the source cell
-- of the level has another material or none (a cell in a source-air gap), and
-- no run when the result is the source cell. Splits a run it sits inside and
-- coalesces with equal neighbours. Over a function source it answers the
-- 'GroundFailure' a read of the tile meets instead (see the module header); an
-- invalid pair reads no ground.
narrowCell ∷ Ground g ⇒ ChangeLimits → g → TileCoord → Cell → CornerMask → Changes → Answer g (Either NarrowError Changes)
narrowCell limits ground tile@(TileCoord x y z) expected target changes = readingGround ground $ \cellOf → case narrowedCell expected target of
  _ | exactCorners expected && not (groundTakesExactCorners ground) → pure (Left InvalidNarrowing)
  Nothing → pure (Left InvalidNarrowing)
  Just _ → do
    -- The overlay's own cell, so an exact run keeps the identifier it already
    -- holds instead of the caller's copy.
    current ← cellOf changes tile
    case narrowedCell current target of
      _ | current /= expected → pure (Left StaleObservation)
      Just final → do
        own ← cellOf emptyChanges tile
        let updated = assignRange (Column x y) level (level + 1) (retainEdit own final) changes
        pure $
          if changeRuns updated > limitRemovedIntervals limits
            then Left (NarrowTooManyRuns (limitRemovedIntervals limits))
            else Right updated
      Nothing → pure (Left InvalidNarrowing)
  where
    level = axisValue z

-- | The rewrite of a removal or a narrowing: a level that an exact run holds
-- follows the retention rule ('retainFinal'); any other level takes the air tag
-- or the mask tag of its final cell, as it always has.
retainEdit ∷ Cell → Cell → Maybe ChangeRun → Rewrite
retainEdit source final (Just (Exact _)) = retainFinal source final
retainEdit source final _ = case final of
  Air → Set (Tagged ReplaceAir)
  CornerSolid _ mask → Set (Tagged (ReplaceMask mask))
  -- exact contents are left only of exact contents, which an exact run holds: the rule above. A tag states none
  CornerExact {} → retainFinal source final

-- | One observed position and the cell it is to hold: the tile, the cell the
-- caller observed there and the exact final cell.
data CellReplacement = CellReplacement
  { replaceTile ∷ !TileCoord
  , replaceObserved ∷ !Cell
  , replaceFinal ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | Why an exchange changed nothing. The first depends only on the request and
-- the source's declared materials; the second on the observations.
data ReplaceError
  = -- | The request is malformed: no entry, more than the ground takes
    -- ('maxReplacedCells', or 'maxRecipeReplacedCells' over a recipe), two entries naming
    -- one tile, a corner solid with mask 0 as an observed or a final cell, a
    -- final cell naming at any corner a material the source does not declare,
    -- or, over a recipe, exact corner contents as any observed or final cell.
    -- Decided before any current cell is read.
    InvalidReplacement
  | -- | The request is well formed, but some observed cell differs from the
    -- current cell: in shape, or in the material or fill of any corner; an
    -- observed cell naming an undeclared material is such a difference. Neither
    -- cell changes.
    StaleReplacement
  | -- | The result would hold more runs than the limit; the field is the
    -- limit.
    ReplaceTooManyRuns !Int
  deriving stock (Eq, Show)

-- | A successful exchange: whether any cell changed, and the complete result.
-- When 'replaceChanged' is false the result is the very value that was passed
-- in.
data ReplaceOutcome = ReplaceOutcome
  { replaceChanged ∷ !Bool
  , replaceResult ∷ !Changes
  }
  deriving stock (Eq, Show)

-- | Give one to three observed cells ('maxReplacedCells'; over a recipe at most
-- 'maxRecipeReplacedCells') their final cells together, while every
-- observation still holds. The final cell is air, a solid of a material the
-- source declares with a corner mask, or, over a function source, exact corner
-- contents of materials it declares; the materials and shape need not be the
-- source's. The entries are
-- a set: their order changes neither the outcome nor the result. An invalid
-- request is refused first, then a stale observation, then a result over the
-- limit, which only the finished result is held to; each leaves the previous
-- value untouched, and a refusal never applies some of the entries alone. A final cell equal to its observed cell changes nothing, and
-- the value passed in is then the result, which the limit still bounds; a final
-- cell equal to the source cell of its level leaves no run there. An exact run
-- keeps the source's own identifier for each material it names. Over a function source it
-- answers the 'GroundFailure' a read of a tile it names meets instead (see the
-- module header); a malformed request reads no ground, and a request with a
-- stale observation that also lacks a chunk may answer either. It reads the
-- tiles it names in ascending tile order, so their order changes neither the
-- outcome nor the failure it names.
replaceCells ∷ Ground g ⇒ ChangeLimits → g → [CellReplacement] → Changes → Answer g (Either ReplaceError ReplaceOutcome)
replaceCells limits ground entries changes = readingGround ground $ \cellOf → case resolveWith (groundTakesExactCorners ground) declared entries of
  Nothing → pure (Left InvalidReplacement)
  Just given → do
    -- The entries in tile order, so a failure of the ground is the same
    -- whatever order the request gives them in. Every observation is read
    -- against the value passed in, never against a partly applied one, so the
    -- entries are a set.
    let resolved = sortOn replaceTile given
    currents ← traverse (cellOf changes . replaceTile) resolved
    if or (zipWith (observationStaleOver declared) resolved currents)
      then pure (Left StaleReplacement)
      else do
        let changing = filter (\e → replaceFinal e /= replaceObserved e) resolved
        owns ← traverse (cellOf emptyChanges . replaceTile) changing
        let updated = foldl' apply changes (zip changing owns)
        pure $
          if changeRuns updated > limitRemovedIntervals limits
            then Left (ReplaceTooManyRuns (limitRemovedIntervals limits))
            else Right (ReplaceOutcome (not (null changing)) updated)
  where
    declared = groundMaterials ground
    apply acc (e, own) =
      let TileCoord x y z = replaceTile e
          level = axisValue z
       in assignRange (Column x y) level (level + 1) (const (retainFinal own (replaceFinal e))) acc

-- | The entries of a request over a recipe, each cell naming the source's own identifier for its material (an observed
-- cell of a material the source does not declare is left as it is, and is stale),
-- or 'Nothing' when the request is malformed: no entry, more than 'maxRecipeReplacedCells', two entries naming one tile, a
-- corner solid with mask 0 or exact corner contents as an observed or a final cell, or a final cell naming a material the
-- source does not declare. Decided from the request and the source's declared materials alone,
-- before any current cell is read. The one rule 'replaceCells' and the discovery model share.
resolveReplacements ∷ Source → [CellReplacement] → Maybe [CellReplacement]
resolveReplacements source = resolveWith False (sourceMaterialList source)

-- | 'resolveReplacements' over a function source, against the materials it declares. Its ground takes exact corner contents, so
-- a cell may hold them: each corner's material becomes the source's own identifier, and a final cell with a corner of an
-- undeclared material is malformed. It takes up to 'maxReplacedCells' entries; a caller that serves fewer refuses the rest itself.
resolveReplacementsOver ∷ [MaterialId] → [CellReplacement] → Maybe [CellReplacement]
resolveReplacementsOver = resolveWith True

-- | The rule of both, given whether the ground is a function source, which takes exact corner contents and a third entry.
resolveWith ∷ Bool → [MaterialId] → [CellReplacement] → Maybe [CellReplacement]
resolveWith takesExact declared entries = case (shaped, traverse own entries) of
  (True, Just resolved) | not (any malformed resolved) → Just resolved
  _ → Nothing
  where
    -- Entries naming distinct tiles, at least one and at most the cap. Reads one list cell past the cap,
    -- so a long or endless request is refused without being traversed.
    shaped = not (null prefix) && length prefix <= most && length (nub tiles) == length prefix
    prefix = take (most + 1) entries
    tiles = map replaceTile prefix
    most = if takesExact then maxReplacedCells else maxRecipeReplacedCells
    malformed e = unaccepted (replaceObserved e) || unaccepted (replaceFinal e)
    unaccepted = \case
      Air → False
      CornerSolid _ mask → cornerMaskValue mask == 0
      CornerExact {} → not takesExact
    -- Both cells with the source's own identifier for their materials, so an exact run, and a command held
    -- until its settlement, retain references the source owns, never the caller's copies.
    own e = (\final → e {replaceObserved = fromMaybe (replaceObserved e) (ownCell declared (replaceObserved e)), replaceFinal = final}) <$> ownCell declared (replaceFinal e)

-- | The source's own copy of a cell, from its declared materials: 'Nothing' when it names, at any corner, a material the source
-- does not declare.
ownCell ∷ [MaterialId] → Cell → Maybe Cell
ownCell declared cell = case cell of
  Air → Just Air
  CornerSolid material mask → (`CornerSolid` mask) <$> own material
  CornerExact contents → CornerExact <$> contentsNaming own contents
  where
    own material = find (== material) declared

-- | Whether an entry's observation is stale against the cell now at its tile: the cell differs in
-- shape or in any corner's material or fill, or the observed cell names a material the source does not declare.
observationStale ∷ Source → CellReplacement → Cell → Bool
observationStale source = observationStaleOver (sourceMaterialList source)

-- | 'observationStale' against a list of declared materials.
observationStaleOver ∷ [MaterialId] → CellReplacement → Cell → Bool
observationStaleOver declared e current = current /= replaceObserved e || isNothing (ownCell declared (replaceObserved e))

-- | Canonical changes from removed intervals, as an offload or reload hands them
-- back: overlapping and touching inputs are merged, whatever their order. A
-- result with more runs than the limit is refused. No cell of an interval is
-- visited. The result holds air runs only.
changesFromIntervals ∷ ChangeLimits → [(Column, ZRange)] → Either ChangeError Changes
changesFromIntervals limits intervals
  | changeRuns changes > limitRemovedIntervals limits =
      Left (TooManyRemovedIntervals (limitRemovedIntervals limits))
  | otherwise = Right changes
  where
    changes = foldl' (\acc (column, ZRange lo hi) → assignRange column lo hi (const (Set (Tagged ReplaceAir))) acc) emptyChanges intervals

-- | Canonical changes from tagged replacement runs, air or mask, as a reload of a store's runs hands
-- them back: a later run replaces what an earlier one set at the same levels, touching runs of one tag
-- coalesce and whatever the order; a mask of zero is air. A result with more runs than the limit is
-- refused. No cell of a run is visited. The result holds no exact run.
changesFromReplacements ∷ ChangeLimits → [(Column, ZRange, Replacement)] → Either ChangeError Changes
changesFromReplacements limits runs
  | changeRuns changes > limitRemovedIntervals limits =
      Left (TooManyRemovedIntervals (limitRemovedIntervals limits))
  | otherwise = Right changes
  where
    changes = foldl' (\acc (column, ZRange lo hi, tag) → assignRange column lo hi (const (Set (Tagged (canonical tag)))) acc) emptyChanges runs
    -- a mask of zero limits every corner away: it is air
    canonical (ReplaceMask m) | cornerMaskValue m == 0 = ReplaceAir
    canonical tag = tag

-- | Canonical changes from retained runs of every kind, tagged or exact, as a reload of a store's runs hands them
-- back: a later run replaces what an earlier one set at the same levels, touching runs of one value coalesce
-- whatever the order, and a mask of zero is air. Exact corner contents are kept whole: the runs are of no ground, and
-- the reads and edits over a recipe refuse such a run where they meet it. A result with more runs than the limit is
-- refused. No cell of a run is visited. 'changesFromReplacements' is this function over tagged runs alone.
changesFromRuns ∷ ChangeLimits → [(Column, ZRange, ChangeRun)] → Either ChangeError Changes
changesFromRuns limits runs
  | changeRuns changes > limitRemovedIntervals limits =
      Left (TooManyRemovedIntervals (limitRemovedIntervals limits))
  | otherwise = Right changes
  where
    changes = addChangeRuns emptyChanges runs

-- | The overlay with these runs added to it, in order, as 'changesFromRuns' adds them to an empty one: a caller that
-- reads its runs a batch at a time adds each batch as it arrives and keeps no list of the runs. A later run replaces what
-- an earlier one set at the same levels, and a mask of zero is air. The result is in the map form.
addChangeRuns ∷ Changes → [(Column, ZRange, ChangeRun)] → Changes
addChangeRuns = foldl' (\acc (column, ZRange lo hi, run) → assignRange column lo hi (const (Set (canonicalRun run))) acc)

-- | A packed overlay being written, run by run, in arrays allocated at its capacities.
newtype ChangesBuilder s = ChangesBuilder (Builder s)

-- | A builder for at most @columns@ columns of @palette@'s materials, with room for @airRuns@ air runs and
-- @otherRuns@ mask or exact runs; any mix that takes no more bytes fits, so a caller that does not know the mix gives
-- all its runs as @otherRuns@. It allocates 32 bytes a column, 16 bytes an air run and 'replacementRunBytes' another at
-- once, and nothing more as runs arrive. A capacity above 2^30 is refused ('PackOverCapacity').
newChangesBuilder ∷ Palette → Int → Int → Int → ST s (Either PackError (ChangesBuilder s))
newChangesBuilder palette columns airRuns otherRuns = fmap ChangesBuilder <$> newBuilder palette columns airRuns otherRuns

-- | Add one run. A column's runs are given together, ascending and disjoint, as a store holds them; a run that touches
-- the one before it with the same value extends it, and a mask of zero is air, as 'changesFromRuns' holds them.
appendChangeRun ∷ ChangesBuilder s → Column → ZRange → ChangeRun → ST s (Either PackError ())
appendChangeRun (ChangesBuilder builder) column (ZRange lo hi) = appendRun builder column lo hi

-- | The changes of the runs added, in the packed form, holding no spare capacity: arrays left partly unused are copied
-- into exact ones, the two held together until this returns. It ends the builder: a later append or finish is refused
-- ('PackFinished') and changes nothing.
finishChanges ∷ ChangesBuilder s → ST s (Either PackError Changes)
finishChanges (ChangesBuilder builder) = fmap packedChanges <$> finishBuilder builder

-- | 'finishChanges' with no copy, for a caller whose reservation is of the builder's capacities, as a load's is: the
-- changes may hold everything the builder allocated, and finishing holds nothing more.
finishChangesAtCapacity ∷ ChangesBuilder s → ST s (Either PackError Changes)
finishChangesAtCapacity (ChangesBuilder builder) = fmap packedChanges <$> finishBuilderAtCapacity builder

-- | The packed changes of these runs, given as a 'ChangesBuilder' takes them. They answer every question as
-- 'changesFromRuns' of the same runs does and compare equal to them. The list is read twice: once to size the arrays
-- exactly, once to fill them.
packChanges ∷ Palette → [(Column, ZRange, ChangeRun)] → Either PackError Changes
packChanges palette runs = runST $
  newChangesBuilder palette columns air others >>= \case
    Left why → pure (Left why)
    Right builder → do
      let go [] = finishChanges builder
          go ((column, range, run) : rest) = appendChangeRun builder column range run >>= either (pure . Left) (const (go rest))
      go runs
  where
    (columns, air, others) = runCapacities (foldl' (\sizes (column, range, run) → sizeRun sizes column range run) noRunSizes runs)

-- | What runs given in turn take once written, counted as 'appendChangeRun' writes them: their columns, their air runs
-- and their other runs, a run that joins the one before it taking no room.
data RunSizes = RunSizes !Int !Int !Int !(Maybe (Column, Int64, ChangeRun))

noRunSizes ∷ RunSizes
noRunSizes = RunSizes 0 0 0 Nothing

sizeRun ∷ RunSizes → Column → ZRange → ChangeRun → RunSizes
sizeRun (RunSizes n a o previous) column (ZRange lo hi) given
  | joins = RunSizes n' a o next
  | run == Tagged ReplaceAir = RunSizes n' (a + 1) o next
  | otherwise = RunSizes n' a (o + 1) next
  where
    -- the value the builder writes, so the two passes count one thing
    run = canonicalRun given
    -- a column's runs come together, so a new one is a change of column
    same = case previous of
      Just (before, _, _) → before == column
      Nothing → False
    joins = case previous of
      Just (before, end, value) → before == column && end == lo && value == run
      Nothing → False
    next = Just (column, hi, run)
    n' = if same then n else n + 1

-- | The capacities for 'newChangesBuilder': columns, air runs and other runs.
runCapacities ∷ RunSizes → (Int, Int, Int)
runCapacities (RunSizes n a o _) = (n, a, o)

-- | What a packed overlay holds beside its runs and columns, at most: its record and the headers of its two arrays.
-- A fixed figure however many runs and columns there are; the palette is shared.
packedOverlayBytes ∷ Int
packedOverlayBytes = 128

-- | Why two overlays were not merged.
data MergeError
  = -- | An operand holds an exact run: a level the two overlays both replace
    -- has no defined union once one of them names an exact cell, so no union is
    -- formed.
    MergeHoldsExactCells
  deriving stock (Eq, Show)

-- | The union of two sets of tagged replacements, canonical and coalesced. A
-- level replaced by both keeps the corners both leave set: air wins over a mask,
-- and two masks meet bitwise, zero being air. For overlays that hold no exact
-- run the result is symmetric, associative and idempotent with 'emptyChanges' as
-- identity, so offloaded changes merge in any grouping, and two air-only overlays
-- merge to the union of their removals. An operand that holds an exact run is
-- refused with 'MergeHoldsExactCells'; no union of exact cells is defined.
mergeChanges ∷ Changes → Changes → Either MergeError Changes
mergeChanges a b
  | hasExactCells a || hasExactCells b = Left MergeHoldsExactCells
  | otherwise = Right (Map.foldlWithKey' addColumn a (changeColumns b))
  where
    addColumn acc column runs = Map.foldlWithKey' (addRun column) acc runs
    addRun column acc lo (hi ∷ Int64, p) = assignRange column lo hi (Set . maybe p (`meet` p)) acc
    -- Only tagged runs reach here: the guard refused every exact one.
    meet (Tagged x) (Tagged y) = Tagged (meetReplacement x y)
    meet _ y = y
