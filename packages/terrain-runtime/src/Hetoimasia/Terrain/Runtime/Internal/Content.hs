-- | Pure content operations of the terrain service: demand construction, the
-- real work of a load job, the verdicts of edits and snapshot restriction.
--
-- Everything here is a pure function of immutable values. The owner thread
-- calls these between its transactions; nothing here reads or writes service
-- state, so a failed or abandoned computation leaves the arena as it was.
module Hetoimasia.Terrain.Runtime.Internal.Content
  ( -- * Demands
    tileDemand
  , columnDemands
  , columnRegionCount
  , checkPieces

    -- * Jobs
  , runJob
  , columnsSegmentStats

    -- * Removal
  , EditVerdict (..)
  , judgeRemoval
  , judgeNarrowing
  , judgeRemovalOver
  , judgeNarrowingOver
  , rebuildCell
  , chargeEdit

    -- * Replacement
  , ReplaceVerdict (..)
  , judgeReplacement
  , judgeReplacementOver

    -- * Snapshots
  , restrictResident

    -- * Accounting
  , regionLevelsInteger
  ) where

import Data.List (sort, sortOn)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Discovery (replacementSeals)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Segment (segmentMetadataBytes, segmentPayloadBytes)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Source (Source)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Runtime.Backed.LoadJob (chargeEdit, checkPieces, columnsSegmentStats, regionLevelsInteger, runJob)

-- | The demand of one cell: its region and the one-cell coverage inside it.
tileDemand ∷ TileCoord → RegionDemand
tileDemand tile = let (region, local) = decomposeTile tile in RegionDemand region (coverageTile local) False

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
      Right (RegionDemand (RegionCoord rx ry (fromInteger rz)) cover False)

-- | What a removal or a narrowing is over the cell as it was read: all that is kept of the edit while it is staged. The changes it was
-- decided from end with its preparation. The slot plans the edit again from the store, and the resident detail is rebuilt from the
-- current residency inside the commit ('rebuildCell'), because loads and evictions may change residency while the commit waits for its
-- grant.
data EditVerdict
  = -- | The cell changes.
    EditChanges
  | -- | It does not: a removal of air, or a narrowing whose observed cell is not the cell now.
    EditKeeps
  deriving stock (Eq, Show)

-- | Judge the removal of a whole cell from source plus changes. Removing air changes nothing.
-- Total: it returns a typed refusal and builds no partial value.
judgeRemoval ∷ ChangeLimits → Source → Changes → TileCoord → Either String EditVerdict
judgeRemoval limits source changes tile = removalVerdict (removeCell limits source tile changes)

-- | 'judgeRemoval' over a function source held with its chunks, read by the kernel's removal over function ground: the
-- 'GroundFailure' a read of the tile meets, or the verdict.
judgeRemovalOver ∷ ChangeLimits → HeldSource s → Changes → TileCoord → Either GroundFailure (Either String EditVerdict)
judgeRemovalOver limits ground changes tile = removalVerdict <$> removeCell limits ground tile changes

-- | The verdict of the kernel's outcome, decided before it is returned: an answer in hand holds nothing of the outcome or its overlay,
-- which the credits of the preparation cover only until its safe point.
removalVerdict ∷ Either ChangeError RemoveOutcome → Either String EditVerdict
removalVerdict = \case
  Left refusal → Left (show refusal)
  Right outcome
    | removeChanged outcome → Right EditChanges
    | otherwise → Right EditKeeps

-- | Judge the narrowing of a cell the caller observed, from source plus changes. When the current cell is not the observed one (a
-- duplicate, a changed or a removed cell) nothing changes ('EditKeeps'): the arbitration settles that request stale at the
-- revision it finds, in admission order, as a removal of air commits unchanged. A pair that is no narrowing or a result over the
-- run limit is a typed refusal; nothing partial is built. A success always changes the cell. 'Nothing' observed is a cell the arena
-- cannot hold: no cell is that one, so nothing changes either.
judgeNarrowing ∷ ChangeLimits → Source → Changes → TileCoord → Maybe Cell → CornerMask → Either String EditVerdict
judgeNarrowing limits source changes tile observed target =
  narrowingVerdict (maybe (Left StaleObservation) (\expected → narrowCell limits source tile expected target changes) observed)

-- | 'judgeNarrowing' over a function source held with its chunks, read by the kernel's narrowing over function ground: the
-- 'GroundFailure' a read of the tile meets, or the verdict.
judgeNarrowingOver ∷ ChangeLimits → HeldSource s → Changes → TileCoord → Maybe Cell → CornerMask → Either GroundFailure (Either String EditVerdict)
judgeNarrowingOver limits ground changes tile observed target =
  narrowingVerdict <$> maybe (Right (Left StaleObservation)) (\expected → narrowCell limits ground tile expected target changes) observed

-- | The verdict of the kernel's outcome, decided before it is returned as a removal's is ('removalVerdict').
narrowingVerdict ∷ Either NarrowError Changes → Either String EditVerdict
narrowingVerdict = \case
  Left StaleObservation → Right EditKeeps
  Left refusal → Left (show refusal)
  Right changed → changed `seq` Right EditChanges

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

-- | 'judgeReplacement' over a function source held with its chunks, read with the stated levels alone ('chunkGround'), as the
-- kernel's replacement over function ground decides it: stale, unchanged or advancing. It never seals: over function ground no
-- replacement is put to the detour test. The cells are read in tile order, as the kernel reads them, so a read that fails names the
-- same chunk whatever order the request gives them in: the 'GroundFailure' it meets, or the verdict.
judgeReplacementOver ∷ HeldSource s → Changes → [CellReplacement] → Either GroundFailure ReplaceVerdict
judgeReplacementOver ground changes entries = Q.readingGround ground $ \cellOf → do
  verdict <$> traverse (cellOf changes . replaceTile) ordered
  where
    ordered = sortOn replaceTile entries
    verdict currents
      | or (zipWith (observationStaleOver (Q.groundMaterials ground)) ordered currents) = ReplaceStale
      | and (zipWith (\e current → replaceFinal e == current) ordered currents) = ReplaceUnchanged
      | otherwise = ReplaceAdvances

-- | THE RESIDENT DETAIL OF AN EDITED CELL IS PATCHED, NEVER RE-DERIVED: the segment holding the cell
-- keeps every other cell as it was and the cell becomes the one the edit left (air for a removal, the
-- corner solid of a narrowing, a replacement's final cell: 'patchResidentCell'), over the residency as it is now. A re-derivation
-- would rebuild the whole segment from the runs the edit read, which are only those around its cell.
-- An edit adds no material: the palette holds the cell's material already, and interning it changes
-- nothing. Measures the accounted bytes of that one segment before and after, which is all the edit changes. Bounded and pure.
rebuildCell ∷ Palette → Resident → TileCoord → Cell → Either String (Palette, Resident, Word64, Word64)
rebuildCell palette0 resident tile cell = do
  let TileCoord x y z = tile
      column = Column x y
      bytesOf r = maybe 0 (\s → fromIntegral (segmentPayloadBytes s + segmentMetadataBytes s)) (residentSegmentAt r column (axisValue z))
  (palette, resident') ← either (Left . show) Right (patchResidentCell palette0 resident column (axisValue z) cell)
  Right (palette, resident', bytesOf resident, bytesOf resident')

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
