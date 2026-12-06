-- | Pure content operations of the terrain service: demand construction, the
-- real work of a load job, removal preparation and snapshot restriction.
--
-- Everything here is a pure function of immutable values. The owner thread
-- calls these between its transactions; nothing here reads or writes service
-- state, so a failed or abandoned computation leaves the arena as it was.
module Hetoimasia.Terrain.Runtime.Internal.Content
  ( -- * Demands
    tileDemand
  , columnDemands
  , columnRegionCount
  , realPieces

    -- * Jobs
  , runJob
  , columnsSegmentStats

    -- * Removal
  , Prepared (..)
  , prepareRemoval
  , prepareNarrowing
  , rebuildCell
  , chargeEdit

    -- * Replacement
  , ReplaceVerdict (..)
  , judgeReplacement

    -- * Snapshots
  , restrictResident

    -- * Accounting
  , regionLevelsInteger
  ) where

import Data.List (sort)
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Discovery (replacementSeals)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Palette (Palette, internCell)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Segment (segmentMetadataBytes, segmentPayloadBytes)
import Hetoimasia.Terrain.Shape (CornerMask, cornerMaskValue)
import Hetoimasia.Terrain.Source (Source)

-- | The levels of one vertical region.
regionLevelsInteger ∷ Integer
regionLevelsInteger = 32

-- | The demand of one cell: its region and the one-cell coverage inside it.
tileDemand ∷ TileCoord → RegionDemand
tileDemand tile = let (region, local) = decomposeTile tile in RegionDemand region (coverageTile local)

-- | The lowest and highest vertical region a finite half-open range of one column spans.
columnRegionSpan ∷ ZRange → (Integer, Integer)
columnRegionSpan range = (zRangeLo range `div` regionLevelsInteger, (zRangeHi range - 1) `div` regionLevelsInteger)

-- | How many regions 'columnDemands' demands of a range, from its ends alone.
columnRegionCount ∷ ZRange → Int
columnRegionCount range = let (first, final) = columnRegionSpan range in fromInteger (final - first + 1)

-- | The regions a finite half-open range of one column spans, each with the
-- column's levels inside it. A range is at most the caller's level limit, so
-- the list is short.
columnDemands ∷ Column → ZRange → Either String [RegionDemand]
columnDemands column range = traverse piece [first .. final]
  where
    lo = zRangeLo range
    hi = zRangeHi range
    (first, final) = columnRegionSpan range
    x = toInteger (axisValue (columnX column))
    y = toInteger (axisValue (columnY column))
    piece rz = do
      let zLo = max lo (rz * regionLevelsInteger) - rz * regionLevelsInteger
          zHi = min hi ((rz + 1) * regionLevelsInteger) - rz * regionLevelsInteger
      anchor ← either (Left . show) Right (tileCoord x y (rz * regionLevelsInteger))
      let (RegionCoord rx ry _, local) = decomposeTile anchor
          lx = fromIntegral (localX local)
          ly = fromIntegral (localY local)
      cover ← either (Left . show) Right (coverageBox lx (lx + 1) ly (ly + 1) (fromInteger zLo) (fromInteger zHi))
      Right (RegionDemand (RegionCoord rx ry (fromInteger rz)) cover)

-- | The real columns and level ranges a region-local coverage names.
realPieces ∷ RegionCoord → Coverage → Either String [(Column, ZRange)]
realPieces (RegionCoord rx ry rz) cover =
  sequence
    [ (,) <$> either (Left . show) Right (mkColumn (toInteger rx * 16 + toInteger lx) (toInteger ry * 16 + toInteger ly))
        <*> either (Left . show) Right (mkZRange (toInteger rz * 32 + toInteger lo) (toInteger rz * 32 + toInteger hi))
    | ((lx, ly), intervals) ← coverageIntervals cover
    , (lo, hi) ← intervals
    ]

-- | Segment count and payload bytes of the given columns.
columnsSegmentStats ∷ Resident → [Column] → (Word64, Word64, Word64)
columnsSegmentStats resident columns =
  ( fromIntegral (sum [length segs | segs ← per])
  , fromIntegral (sum [segmentPayloadBytes s | segs ← per, s ← segs])
  , fromIntegral (sum [segmentMetadataBytes s | segs ← per, s ← segs])
  )
  where
    per = [residentSegments resident c | c ← columns]

-- | Do a load job's work on real resident detail and measure what it stored.
-- The cost attributes columns to the region (its own columns), never the shared
-- index's growth, as the residency model charges.
runJob ∷ Source → Changes → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Cost)
runJob source changes palette0 resident0 region cover = do
  pieces ← realPieces region cover
  let columns = Set.toList (Set.fromList [c | (c, _) ← pieces])
      (segmentsBefore, payloadBefore, _) = columnsSegmentStats resident0 columns
  (palette, resident) ← either (Left . show) Right (materializeColumns (fromInteger regionLevelsInteger) source changes palette0 resident0 pieces)
  let (segmentsAfter, payloadAfter, _) = columnsSegmentStats resident columns
      grew a b = if a > b then a - b else 0
  Right (palette, resident, Cost (coverageColumns cover) (grew segmentsAfter segmentsBefore) (grew payloadAfter payloadBefore))

-- | The staged result of a removal, ready to publish. Nothing in it has been
-- published: the owner publishes it, with the success settlement, in one
-- transaction. It holds the content change only. The resident detail is rebuilt
-- from the current residency inside the commit ('rebuildCell'), because loads
-- and evictions may change residency while the commit waits for its grant.
data Prepared = Prepared
  { preparedChanged ∷ !Bool
  , preparedChanges ∷ !Changes
  , -- | The removed interval as retained changes of its own, to join the changed
    -- region's working set. Built here, where a failure is an ordinary refusal,
    -- so that nothing fallible is left for after the commit has mutated.
    preparedWorking ∷ !Changes
  , -- | The retained-edit bytes the removal adds. Coalescing can make the real
    -- retained size shrink; the model accounts retained bytes monotonically, so
    -- a decrease is reported as zero added bytes (conservative).
    preparedRetained ∷ !Word64
  }

-- | Remove a whole cell from source plus changes. Removing air changes nothing.
-- Total: it returns a typed refusal and builds no partial value.
prepareRemoval ∷ ChangeLimits → Source → Changes → TileCoord → Either String Prepared
prepareRemoval limits source changes tile = do
  outcome ← either (Left . show) Right (removeCell limits source tile changes)
  if not (removeChanged outcome)
    then Right (Prepared False changes emptyChanges 0)
    else do
      let TileCoord x y z = tile
          column = Column x y
          level = toInteger (axisValue z)
      range ← either (Left . show) Right (mkZRange level (level + 1))
      working ← either (Left . show) Right (changesFromIntervals limits [(column, range)])
      let changes' = removeResult outcome
          before = changesBytes changes
          after = changesBytes changes'
      Right
        Prepared
          { preparedChanged = True
          , preparedChanges = changes'
          , preparedWorking = working
          , preparedRetained = if after > before then fromIntegral (after - before) else 0
          }

-- | Narrow a cell the caller observed, from source plus changes. When the current cell is not the observed one (a duplicate, a
-- changed or a removed cell) nothing changes ('preparedChanged' is false): the arbitration settles that request stale at the
-- revision it finds, in admission order, as a removal of air commits unchanged. A pair that is no narrowing or a result over the
-- run limit is a typed refusal; nothing partial is built. A success always changes the cell.
prepareNarrowing ∷ ChangeLimits → Source → Changes → TileCoord → Cell → CornerMask → Either String Prepared
prepareNarrowing limits source changes tile expected target = case narrowCell limits source tile expected target changes of
  Left StaleObservation → Right (Prepared False changes emptyChanges 0)
  Left refusal → Left (show refusal)
  Right changes' → do
    let TileCoord x y z = tile
        column = Column x y
        level = toInteger (axisValue z)
        tag = if cornerMaskValue target == 0 then ReplaceAir else ReplaceMask target
    range ← either (Left . show) Right (mkZRange level (level + 1))
    working ← either (Left . show) Right (changesFromReplacements limits [(column, range, tag)])
    let before = changesBytes changes
        after = changesBytes changes'
    Right
      Prepared
        { preparedChanged = True
        , preparedChanges = changes'
        , preparedWorking = working
        , preparedRetained = if after > before then fromIntegral (after - before) else 0
        }

-- | What a replacement is over the cells as they were read. It is decided in this order: an observation that differs,
-- then no change, then the detour test.
data ReplaceVerdict
  = -- | An observed cell is not the cell now.
    ReplaceStale
  | -- | Every final cell equals the cell now.
    ReplaceUnchanged
  | -- | It changes a cell and the detour test does not certify the solid it adds: its closure is built first.
    ReplaceSeals
  | -- | It changes a cell and may proceed.
    ReplaceAdvances
  deriving stock (Eq, Show)

-- | Judge resolved entries over source plus changes. The changes hold the runs of the columns around every entry, at the
-- levels the detour test reads. Total and pure: nothing of the changes is kept by the verdict.
judgeReplacement ∷ Source → Changes → [CellReplacement] → ReplaceVerdict
judgeReplacement source changes entries
  | any (\e → observationStale source e (cellOf (replaceTile e))) entries = ReplaceStale
  | all (\e → replaceFinal e == cellOf (replaceTile e)) entries = ReplaceUnchanged
  | replacementSeals cellOf entries = ReplaceSeals
  | otherwise = ReplaceAdvances
  where
    cellOf = Q.cellAt source changes

-- | THE RESIDENT DETAIL OF AN EDITED CELL IS PATCHED, NEVER RE-DERIVED: the segment holding the cell
-- keeps every other cell as it was and the cell becomes the one the edit left (air for a removal, the
-- corner solid of a narrowing: 'replaceResidentCell'), over the residency as it is now. A re-derivation
-- would rebuild the whole segment from the runs the edit read, which are only those around its cell.
-- An edit adds no material: the palette holds the cell's material already, and interning it changes
-- nothing. Measures the accounted bytes of that one segment before and after, which is all the edit changes. Bounded and pure.
rebuildCell ∷ Palette → Resident → TileCoord → Cell → Either String (Palette, Resident, Word64, Word64)
rebuildCell palette0 resident tile cell = do
  let TileCoord x y z = tile
      column = Column x y
      bytesOf r = maybe 0 (\s → fromIntegral (segmentPayloadBytes s + segmentMetadataBytes s)) (residentSegmentAt r column (axisValue z))
  (packed, palette) ← either (Left . show) Right (internCell cell palette0)
  resident' ← either (Left . show) Right (replaceResidentCell resident column (axisValue z) packed)
  Right (palette, resident', bytesOf resident, bytesOf resident')

-- | What an edit that took a region's detail from @was@ to @now@ accounted bytes adds to the region's charge, and the room its
-- charge then has beyond the detail. A region's charge is never lowered: what an edit shrinks is credited, and a later growth
-- spends the credit first, so a cell changed back and forth accumulates nothing. The charge added is never more than the
-- edit grew the region.
chargeEdit ∷ Word64 → Word64 → Word64 → (Word64, Word64)
chargeEdit credit was now
  | now >= was = let grown = now - was; spent = min grown credit in (grown - spent, credit - spent)
  | otherwise = (0, credit + (was - now))

-- | Keep only the resident detail inside the given regions. The result shares no
-- unaccounted detail with the original: a snapshot built from it holds exactly
-- what its holds charge.
restrictResident ∷ [RegionCoord] → Resident → Resident
restrictResident regions resident = foldl trim resident (residentColumns resident)
  where
    footprint column =
      sort
        [ (toInteger rz * 32, toInteger rz * 32 + 32)
        | RegionCoord rx ry rz ← regions
        , axisValue (columnX column) `div` 16 == rx
        , axisValue (columnY column) `div` 16 == ry
        ]
    trim acc column = case footprint column of
      [] → discardColumn column acc
      keeps → foldl (\r (a, b) → discardIn column a b r) acc (gapsBetween keeps)
    discardIn column a b r = either (const r) (\range → discardRange column range r) (mkZRange a b)
    -- The complement of the kept ranges inside the supported levels.
    gapsBetween keeps =
      let lowest = -(2 ^ (62 ∷ Int))
          highest = 2 ^ (62 ∷ Int)
          edges = [lowest] <> concat [[a, b] | (a, b) ← keeps] <> [highest]
          pairs (a : b : rest) = (a, b) : pairs rest
          pairs _ = []
       in [(a, b) | (a, b) ← pairs edges, a < b]
