-- | The real work of a load job: what its pieces make resident from the source and the replacements its gather read.
--
-- Pure: no state, thread or disposal. The terrain owner runs 'runJob' between its transactions. It lives in this private
-- library, which no client reaches, so that this package's suite can run that same work.
module Hetoimasia.Terrain.Runtime.Backed.LoadJob
  ( runJob
  , runGeneratedJob
  , chargeEdit
  , realPieces
  , checkPieces
  , columnsSegmentStats
  , regionLevelsInteger
  ) where

import Data.Foldable (traverse_)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Segment (segmentMetadataBytes, segmentPayloadBytes)
import Hetoimasia.Terrain.Generated (HeldSource)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Source (Source)

-- | The levels of one vertical region.
regionLevelsInteger ∷ Integer
regionLevelsInteger = 32

-- | The real columns and level ranges a region-local coverage names.
realPieces ∷ RegionCoord → Coverage → Either String [(Column, ZRange)]
realPieces region cover = concat <$> traverse (columnPieces region) (coverageIntervals cover)

-- | Whether 'realPieces' would answer them, with the same refusal if not: each column's pieces are made, looked at and
-- dropped before the next, so nothing of the coverage is held to answer.
checkPieces ∷ RegionCoord → Coverage → Either String ()
checkPieces region cover = traverse_ (columnPieces region) (coverageIntervals cover)

-- | The pieces of one column of a coverage: the column, over each of its intervals.
columnPieces ∷ RegionCoord → ((Int, Int), [(Int, Int)]) → Either String [(Column, ZRange)]
columnPieces (RegionCoord rx ry rz) ((lx, ly), intervals) = do
  column ← either (Left . show) Right (mkColumn (toInteger rx * 16 + toInteger lx) (toInteger ry * 16 + toInteger ly))
  traverse (\(lo, hi) → (,) column <$> either (Left . show) Right (mkZRange (toInteger rz * 32 + toInteger lo) (toInteger rz * 32 + toInteger hi))) intervals

-- | Segment count and payload bytes of the given columns.
columnsSegmentStats ∷ Resident → [Column] → (Word64, Word64, Word64)
columnsSegmentStats resident = totals . foldl' column (Totals 0 0 0)
  where
    -- one pass of each column's segments, all its regions', so that no list of them is held
    column before c = foldl' segment before (residentSegments resident c)
    segment (Totals segments payload metadata) s =
      Totals (segments + 1) (payload + fromIntegral (segmentPayloadBytes s)) (metadata + fromIntegral (segmentMetadataBytes s))
    totals (Totals segments payload metadata) = (segments, payload, metadata)

-- | Do a load job's work on real resident detail and measure what it stored.
-- The cost attributes columns to the region (its own columns), never the shared
-- index's growth, as the residency model charges.
--
-- WHAT IT HOLDS IS WHAT IS CHARGED: one column's pieces at a time, made as the column is reached and held by nothing
-- after it is resident, and four running sums for the cost. No list of the region's pieces or columns is made.
runJob ∷ Source → Changes → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Cost)
runJob source changes = runJobWith (\palette resident pieces → either (Left . show) Right (materializeColumns (fromInteger regionLevelsInteger) source changes palette resident pieces))

-- | 'runJob' over a function source's held chunks: the pieces are made resident reading the source only for the levels no
-- segment holds, and the resident cells they touch are kept as they are ('materializeReusing'), so a load asks for no chunk its
-- own cells do not need. A level whose chunk is not held refuses the load, naming it.
--
-- What a load of an ordinary arena reserves (68 payload bytes a segment, 4 bytes a decoded cell) covers ordinary cells only, so exact
-- corner contents among the cells it reads or keeps refuse it whole, before any detail of them is built: there is nothing then to
-- publish. An arena that accepts them reserves what they take ('exactReserveCost', 'exactScratchBytes'), and its loads keep them. Its
-- cost is all payload, the growth of what its columns' segments are charged in all: a segment that holds exact contents has more
-- metadata than the ordinary 32 bytes 'costSegments' stands for.
--
-- The region's credit is given and answered ('chargeEdit'). In such an arena a load that joins segments may shrink what they hold: that
-- is credited, and what a load grows spends the credit first, so the region is charged the most its detail has held and never more
-- than 'exactColumnStoredBytes' a column. An ordinary arena's loads are charged their growth and leave the credit as it is.
runGeneratedJob ∷ ExactCorners → Word64 → HeldSource s → Changes → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Cost, Word64)
runGeneratedJob exact credit held changes palette0 resident0 region cover = case exact of
  RefuseExactCorners → (\(palette, resident, cost) → (palette, resident, cost, credit)) <$> runJobWith (settled materializeReusingOrdinary) palette0 resident0 region cover
  AcceptExactCorners → do
    (palette, resident, Stored _ was, Stored _ now) ← runJobMeasured whole (settled materializeReusing) palette0 resident0 region cover
    let !(!charged, !credit') = chargeEdit credit was now
    Right (palette, resident, Cost (coverageColumns cover) 0 charged, credit')
  where
    settled reusing palette resident pieces = case reusing (fromInteger regionLevelsInteger) held changes palette resident pieces of
      Left failure → Left (show failure)
      Right (Left refusal) → Left (show refusal)
      Right (Right done) → Right done
    whole (_, payload, metadata) = Stored 0 (payload + metadata)

-- | A load's work with its way of making a column's pieces resident.
runJobWith ∷ (Palette → Resident → [(Column, ZRange)] → Either String (Palette, Resident)) → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Cost)
runJobWith materializeOf palette0 resident0 region cover = do
  (palette, resident, Stored segmentsBefore payloadBefore, Stored segmentsAfter payloadAfter) ← runJobMeasured (\(segments, payload, _) → Stored segments payload) materializeOf palette0 resident0 region cover
  Right (palette, resident, Cost (coverageColumns cover) (grew segmentsAfter segmentsBefore) (grew payloadAfter payloadBefore))
  where
    grew a b = if a > b then a - b else 0

-- | The same work, answering what the job's columns held before and after it, given which of a column's figures to count.
runJobMeasured ∷ ((Word64, Word64, Word64) → Stored) → (Palette → Resident → [(Column, ZRange)] → Either String (Palette, Resident)) → Palette → Resident → RegionCoord → Coverage → Either String (Palette, Resident, Stored, Stored)
runJobMeasured counted materializeOf palette0 resident0 region cover = go (Stored 0 0) (Stored 0 0) palette0 resident0 (coverageIntervals cover)
  where
    go !before@(Stored segmentsBefore payloadBefore) !after@(Stored segmentsAfter payloadAfter) !palette !resident = \case
      [] → Right (palette, resident, before, after)
      next : rest → do
        pieces ← columnPieces region next
        let columns = take 1 (map fst pieces)
            Stored segments payload = counted (columnsSegmentStats resident columns)
        (palette', resident') ← materializeOf palette resident pieces
        let Stored segments' payload' = counted (columnsSegmentStats resident' columns)
        go (Stored (segmentsBefore + segments) (payloadBefore + payload)) (Stored (segmentsAfter + segments') (payloadAfter + payload')) palette' resident' rest

-- | What an edit, or a load of an arena whose cells may hold exact corner contents, that took a region's detail from @was@ to @now@
-- accounted bytes adds to the region's charge, and the room its charge then has beyond the detail. A region's charge is never lowered:
-- what is shrunk is credited, and a later growth spends the credit first, so a cell changed back and forth accumulates nothing. The
-- charge added is never more than the region grew.
chargeEdit ∷ Word64 → Word64 → Word64 → (Word64, Word64)
chargeEdit credit was now
  | now >= was = let grown = now - was; spent = min grown credit in (grown - spent, credit - spent)
  | otherwise = (0, credit + (was - now))

-- | Segments and payload bytes, summed over a job's columns.
data Stored = Stored !Word64 !Word64

-- | Segments, payload bytes and metadata bytes, summed as segments are read.
data Totals = Totals !Word64 !Word64 !Word64
