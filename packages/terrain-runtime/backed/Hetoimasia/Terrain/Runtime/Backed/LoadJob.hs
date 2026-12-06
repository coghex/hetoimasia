-- | The real work of a load job: what its pieces make resident from the source and the replacements its gather read.
--
-- Pure: no state, thread or disposal. The terrain owner runs 'runJob' between its transactions. It lives in this private
-- library, which no client reaches, so that this package's suite can run that same work and watch it take its pieces
-- ('runJobWatching').
module Hetoimasia.Terrain.Runtime.Backed.LoadJob
  ( runJob
  , runJobWatching
  , realPieces
  , columnsSegmentStats
  , regionLevelsInteger
  ) where

import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Segment (segmentMetadataBytes, segmentPayloadBytes)
import Hetoimasia.Terrain.Source (Source)

-- | The levels of one vertical region.
regionLevelsInteger ∷ Integer
regionLevelsInteger = 32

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
runJob = runJobWatching id

-- | 'runJob', its pieces passed through @watch@ on their way to being made resident, for a suite to read the heap as one
-- of them is taken. The production owner runs 'runJob'.
runJobWatching ∷ ([(Column, ZRange)] → [(Column, ZRange)]) → Source → Changes → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Cost)
runJobWatching watch source changes palette0 resident0 region cover = do
  pieces ← realPieces region cover
  let columns = Set.toList (Set.fromList [c | (c, _) ← pieces])
      (segmentsBefore, payloadBefore, _) = columnsSegmentStats resident0 columns
  (palette, resident) ← either (Left . show) Right (materializeColumns (fromInteger regionLevelsInteger) source changes palette0 resident0 (watch pieces))
  let (segmentsAfter, payloadAfter, _) = columnsSegmentStats resident columns
      grew a b = if a > b then a - b else 0
  Right (palette, resident, Cost (coverageColumns cover) (grew segmentsAfter segmentsBefore) (grew payloadAfter payloadBefore))
