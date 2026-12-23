-- | Region-local coverage and the conservative charges derived from it.
--
-- A 'Coverage' is an exact set of cells inside one region: per column, a
-- sorted list of disjoint, non-adjacent half-open level intervals. It is never
-- widened to a bounding box: two separated intervals stay separate, so a union
-- of disjoint demands does not authorize filling the unknown cells between
-- them. Its constructor is private; every value comes from a checked box.
module Hetoimasia.Terrain.Internal.Residency.Coverage
  ( Coverage
  , CoverageError (..)
  , coverageBox
  , coverageTile
  , coverageUnion
  , coverageDifference
  , coverageIntersects
  , coverageSubset
  , coverageIsEmpty
  , coverageCells
  , coverageColumns
  , coverageSegments
  , coverageColumnSet
  , coverageIntervals
  , coverageWithin

    -- * Charges
  , Cost (..)
  , costBytes
  , reserveCost
  , exactReserveCost
  , exactColumnStoredBytes
  , removalResidentGrowthBytes
  , exactEditResidentGrowthBytes
  , cellsScratchBytes
  , regionMetadataBytes
  , interestRecordBytes
  , holdRecordBytes
  , commandRecordBytes
  , descriptionBytes
  , scratchBytes
  , exactScratchBytes
  , loadRunsBytes
  , removalRetainedBytes
  , removalStagingBytes
  , exactRemovalStagingBytes
  , regionColumnReserveBytes
  , regionSegmentReserveBytes
  , regionSegmentStoredBytes
  , checkedAdd
  , checkedMul
  ) where

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Changes (changeColumnBytes, replacementRunBytes, replacementRunsMeetingLevels)
import Hetoimasia.Terrain.Coordinate (LocalCoord, localX, localY, localZ)
import Hetoimasia.Terrain.Resident (columnIndexBytes)
import Hetoimasia.Terrain.Segment (decodedCellBytes, exactDetailBytes, maxSegmentLevels, maxSegmentPayloadBytes)

-- | A set of cells inside one region.
newtype Coverage = Coverage (Map (Int, Int) [(Int, Int)])
  deriving stock (Eq, Ord, Show)

-- | Why a box was refused.
data CoverageError
  = -- | An end is not above its start.
    EmptyBox
  | -- | The box leaves the region's @16 x 16 x 32@ cells.
    BoxOutsideRegion
  deriving stock (Eq, Show)

-- | The cells @x0 <= x < x1@, @y0 <= y < y1@, @z0 <= z < z1@ (region-local).
coverageBox ∷ Int → Int → Int → Int → Int → Int → Either CoverageError Coverage
coverageBox x0 x1 y0 y1 z0 z1
  | x0 >= x1 || y0 >= y1 || z0 >= z1 = Left EmptyBox
  | x0 < 0 || y0 < 0 || z0 < 0 || x1 > 16 || y1 > 16 || z1 > 32 = Left BoxOutsideRegion
  | otherwise = Right (Coverage (Map.fromList [((x, y), [(z0, z1)]) | x ← [x0 .. x1 - 1], y ← [y0 .. y1 - 1]]))

-- | One cell.
coverageTile ∷ LocalCoord → Coverage
coverageTile local =
  Coverage (Map.singleton (fromIntegral (localX local), fromIntegral (localY local)) [(z, z + 1)])
  where
    z = fromIntegral (localZ local)

normalize ∷ [(Int, Int)] → [(Int, Int)]
normalize = merge . filter (\(a, b) → a < b) . sortPairs
  where
    sortPairs = Set.toAscList . Set.fromList
    merge ((a, b) : (c, d) : rest)
      | c <= b = merge ((a, max b d) : rest)
      | otherwise = (a, b) : merge ((c, d) : rest)
    merge other = other

-- | Remove @cut@ from @from@ (both normalized).
subtractIntervals ∷ [(Int, Int)] → [(Int, Int)] → [(Int, Int)]
subtractIntervals from [] = from
subtractIntervals [] _ = []
subtractIntervals ((a, b) : rest) cuts@((c, d) : cuts')
  | d <= a = subtractIntervals ((a, b) : rest) cuts'
  | c >= b = (a, b) : subtractIntervals rest cuts
  | otherwise =
      [(a, c) | a < c]
        <> (if d < b then subtractIntervals ((d, b) : rest) cuts' else subtractIntervals rest cuts)

overlap ∷ [(Int, Int)] → [(Int, Int)] → Bool
overlap [] _ = False
overlap _ [] = False
overlap xs@((a, b) : xs') ys@((c, d) : ys')
  | b <= c = overlap xs' ys
  | d <= a = overlap xs ys'
  | otherwise = True

coverageUnion ∷ Coverage → Coverage → Coverage
coverageUnion (Coverage a) (Coverage b) = Coverage (Map.unionWith (\x y → normalize (x <> y)) a b)

-- | The cells of the first that are not in the second.
coverageDifference ∷ Coverage → Coverage → Coverage
coverageDifference (Coverage a) (Coverage b) =
  Coverage (Map.filter (not . null) (Map.mapWithKey (\k ivs → subtractIntervals ivs (Map.findWithDefault [] k b)) a))

-- | Whether the two share a cell. It stops at the first column in which they do.
coverageIntersects ∷ Coverage → Coverage → Bool
coverageIntersects (Coverage a) (Coverage b) = any (\(column, ivs) → maybe False (overlap ivs) (Map.lookup column b)) (Map.toAscList a)

coverageIsEmpty ∷ Coverage → Bool
coverageIsEmpty (Coverage a) = Map.null a

-- | Every cell of the first is in the second.
coverageSubset ∷ Coverage → Coverage → Bool
coverageSubset a b = coverageIsEmpty (coverageDifference a b)

-- | The number of cells.
coverageCells ∷ Coverage → Word64
coverageCells (Coverage a) = foldl' (\n ivs → n + sum [fromIntegral (e - s) | (s, e) ← ivs]) 0 (Map.elems a)

-- | The number of columns with at least one cell.
coverageColumns ∷ Coverage → Word64
coverageColumns (Coverage a) = fromIntegral (Map.size a)

-- | The number of separate intervals, each at most one stored segment.
coverageSegments ∷ Coverage → Word64
coverageSegments (Coverage a) = fromIntegral (sum (map length (Map.elems a)))

coverageColumnSet ∷ Coverage → Set (Int, Int)
coverageColumnSet (Coverage a) = Map.keysSet a

-- | Columns with their intervals, ascending.
coverageIntervals ∷ Coverage → [((Int, Int), [(Int, Int)])]
coverageIntervals (Coverage a) = Map.toAscList a

-- | Every cell lies inside the first @x@ columns, first @y@ rows and first @z@
-- levels of its region.
coverageWithin ∷ (Int, Int, Int) → Coverage → Bool
coverageWithin (x, y, z) (Coverage a) =
  all (\((cx, cy), ivs) → cx < x && cy < y && all ((<= z) . snd) ivs) (Map.toList a)

-- ---------------------------------------------------------------------------
-- Charges

-- | What the data layer reports it stored, or the model derives as an upper
-- bound for a reservation. Plain data: a figure is checked where it is used.
data Cost = Cost
  { costColumns ∷ !Word64
  , costSegments ∷ !Word64
  , costPayloadBytes ∷ !Word64
  }
  deriving stock (Eq, Ord, Show)

checkedAdd ∷ Word64 → Word64 → Maybe Word64
checkedAdd a b = let s = toInteger a + toInteger b in if s > toInteger (maxBound ∷ Word64) then Nothing else Just (fromInteger s)

checkedMul ∷ Word64 → Word64 → Maybe Word64
checkedMul a b = let p = toInteger a * toInteger b in if p > toInteger (maxBound ∷ Word64) then Nothing else Just (fromInteger p)

-- | The accounted resident bytes of a cost: 48 per column index entry, 32 per
-- segment of metadata and the payload (the figures of
-- "Hetoimasia.Terrain.Resident" and "Hetoimasia.Terrain.Segment"). 'Nothing' when
-- the arithmetic does not fit.
costBytes ∷ Cost → Maybe Word64
costBytes (Cost columns segments payload) = do
  c ← checkedMul columns (fromIntegral columnIndexBytes)
  s ← checkedMul segments segmentBytes
  cs ← checkedAdd c s
  checkedAdd cs payload
  where
    segmentBytes = 32

-- | The conservative cost of making @delta@ known in one region, whatever else is
-- or becomes known there, and whatever order other work completes or cancels in:
--
-- * a column index entry for every column of @delta@. The data layer keeps one
--   index entry per column across all vertical regions, but a region is charged
--   for its own columns and keeps that charge until it is released, so evicting
--   one region never leaves another under-charged (the model over-charges, never
--   under-charges, the shared index). A job does not depend on any other job to
--   fund its columns.
-- * at most one segment per interval of @delta@ (merging only lowers the count);
-- * the payload bound, 'maxSegmentPayloadBytes' (68) bytes, per interval: an
--   interval becomes, or merges into, one segment of at most 32 cells, and a
--   segment's payload is at most two bytes per cell and one tag bit per cell. Merging into segments that already exist can raise
--   the payload of the merged segment (a uniform 31-cell segment is two bytes,
--   the merged dense segment 68), so a figure proportional to the new cells alone
--   would not bound the growth.
reserveCost ∷ Coverage → Cost
reserveCost delta =
  Cost
    { costColumns = coverageColumns delta
    , costSegments = coverageSegments delta
    , costPayloadBytes = segmentPayloadBound * coverageSegments delta
    }

-- | 'reserveCost' in an arena whose cells may hold exact corner contents, whose loadable extent is @levels@ high. An interval's
-- segment may then hold their detail: 16 more bytes of metadata, a 4-byte map and 8 bytes for each cell the interval adds (the
-- cells it merges with brought theirs), beside the ordinary 100. A column never grows by more than it can hold in all, so its
-- intervals are reserved 'exactColumnStoredBytes' at the most. The figure is all payload: 'costBytes' adds the column entries.
exactReserveCost ∷ Word64 → Coverage → Cost
exactReserveCost levels delta = Cost {costColumns = coverageColumns delta, costSegments = 0, costPayloadBytes = sum (map (column . snd) (coverageIntervals delta))}
  where
    column intervals = min (exactColumnStoredBytes levels) (sum [32 + segmentPayloadBound + exactMetadataBytes + fromIntegral (exactDetailBytes (hi - lo)) | (lo, hi) ← intervals])

-- | What a segment with exact corner contents has of metadata beyond an ordinary one's 32.
exactMetadataBytes ∷ Word64
exactMetadataBytes = 16

-- | The most one column of an extent @levels@ high is ever charged for its segments when its cells may hold exact corner contents,
-- in whatever order loads and edits made them so. It is the most its segments can hold at once, and a region is charged the most its
-- detail has held: what a load or an edit shrinks is credited, and later growth spends the credit first. Segments that touch are one,
-- so at most every other level starts one, each at 48 bytes of metadata and 15 of payload (3 for its shape, 4 for the map, 8 of
-- lanes). A cell that joins two segments adds less than the 52 bytes the second one gives back. One that only lengthens a segment
-- adds its 8 and at most two runs, 16 in all, and beside that many starts an even extent has one such.
exactColumnStoredBytes ∷ Word64 → Word64
exactColumnStoredBytes levels = 63 * ((levels + 1) `div` 2) + (if even levels then 16 else 0)

-- | The most a whole-cell removal can raise the payload of the segment it edits:
-- a segment's payload is at least 2 bytes (uniform) and at most 68 (dense, 32
-- cells, one a corner), and the edit rebuilds exactly that one segment. It bounds every edit that writes ordinary cells, in a
-- segment with exact corner contents too: such an edit adds no level of them, so their map, lanes and metadata do not grow, and the
-- payload beside them is an ordinary one.
removalResidentGrowthBytes ∷ Word64
removalResidentGrowthBytes = segmentPayloadBound - 2

-- | The same for each cell an edit writes in an arena whose cells may hold exact corner contents: beside the ordinary growth, a cell
-- written with them adds its 8 bytes of lanes and, where its segment had none, the segment's 4-byte map and 16 bytes of metadata: 94.
-- Several such cells in one segment add the map and the metadata once, so one of these for each covers them.
exactEditResidentGrowthBytes ∷ Word64
exactEditResidentGrowthBytes = removalResidentGrowthBytes + fromIntegral (exactDetailBytes 1) + exactMetadataBytes

-- | The most payload bytes one segment holds ('maxSegmentPayloadBytes').
segmentPayloadBound ∷ Word64
segmentPayloadBound = fromIntegral maxSegmentPayloadBytes

-- | Fixed metadata charged for each resident region, however little of it is
-- known: the region key, its coverage index and its bookkeeping. This is what
-- keeps vertical-region residency bounded when the horizontal column count is
-- fixed.
regionMetadataBytes ∷ Word64
regionMetadataBytes = 256

-- | One caller's interest in one region (staging).
interestRecordBytes ∷ Word64
interestRecordBytes = 64

-- | One hold's reference to one region (staging).
holdRecordBytes ∷ Word64
holdRecordBytes = 64

-- | An accepted command's record with @n@ regions (staging).
commandRecordBytes ∷ Word64 → Word64
commandRecordBytes n = 128 + 32 * n

-- | A pending latest-value camera description naming @n@ regions (staging).
descriptionBytes ∷ Word64 → Word64
descriptionBytes n = 128 + 64 * n

-- | The scratch a load of @delta@ needs (staging), for the load's whole life, in a region whose
-- loadable extent is @levels@ high: a fixed frame, a full extra copy of the cells it decodes, 'decodedCells' (the whole segment each interval merges into, not only the cells it adds), at 'cellsScratchBytes' (four bytes each, a decoded cell),
-- and the removed runs the load reads of the columns it touches ('loadRunsBytes').
scratchBytes ∷ Word64 → Coverage → Word64
scratchBytes levels delta = 256 + cellsScratchBytes (decodedCells levels delta) + loadRunsBytes levels (coverageColumns delta)

-- | 'scratchBytes' in an arena whose cells may hold exact corner contents. Beside the ordinary scratch: 4 bytes for each cell
-- decoded, since a rebuilt segment copies 8 bytes of lanes for each cell it keeps while the old one is still held, of which the
-- ordinary 4 a cell covers half; and the levels and lanes of the one segment being rebuilt, as lists, 80 bytes for each of its 32.
-- One piece is rebuilt at a time, so the lists are charged once.
exactScratchBytes ∷ Word64 → Coverage → Word64
exactScratchBytes levels delta = scratchBytes levels delta + 4 * decodedCells levels delta + 80 * fromIntegral maxSegmentLevels

-- | The most cells a load of @delta@ decodes, in a region whose loadable extent is @levels@ high: it
-- rebuilds the whole segment each interval merges into, not only the cells it adds. That is at most
-- one segment of 'maxSegmentLevels' cells per interval and at most the extent's levels in each column.
decodedCells ∷ Word64 → Coverage → Word64
decodedCells levels delta = min (coverageColumns delta * levels) (fromIntegral maxSegmentLevels * coverageSegments delta)

-- | The scratch bytes of a decoded copy of @cells@ cells: 'decodedCellBytes' each.
cellsScratchBytes ∷ Word64 → Word64
cellsScratchBytes cells = fromIntegral decodedCellBytes * cells

-- | The replacement runs a load keeps of @columns@ columns, at most, by the tagged-run figures of
-- "Hetoimasia.Terrain.Changes". A load reads EVERY COLUMN IT TOUCHES OVER THE REGION'S LOADABLE
-- EXTENT, @levels@ high, not only its cells: what it makes resident merges with the resident segments
-- of the column it touches, and those are rebuilt with it. Runs of different tags may alternate at
-- every level, so each column keeps at most 'replacementRunsMeetingLevels' (one for each level) runs of
-- 'replacementRunBytes' and a 'changeColumnBytes' entry (816 bytes at 32 levels; a whole region's
-- columns hold 208,896 bytes for 16 x 16 x 32).
loadRunsBytes ∷ Word64 → Word64 → Word64
loadRunsBytes levels columns = columns * (replacementRunsMeetingLevels levels * fromIntegral replacementRunBytes + fromIntegral changeColumnBytes)

-- | The worst-case retained growth of one cell edit, a removal or a narrowing, in the figures of
-- "Hetoimasia.Terrain.Changes": inside a run of another tag the cell splits it in three (two new
-- runs); in a column that holds no run it is one new run and one new column index entry.
removalRetainedBytes ∷ Word64
removalRetainedBytes = fromIntegral (max (2 * replacementRunBytes) (replacementRunBytes + changeColumnBytes))

-- | The staging an edit needs: the decoded segment, its rebuilt copy, the
-- staged overlay (at the tagged-run figure) and the result settlement.
removalStagingBytes ∷ Word64
removalStagingBytes = 576

-- | The same in an arena whose cells may hold exact corner contents, where the segment an edit rebuilds may hold them whatever the
-- edit writes: beside the ordinary figure, the levels and lanes of that segment as lists, 80 bytes for each of its 32 levels, as
-- 'exactScratchBytes' counts them, and in the rebuilt copy its map, its lanes and the metadata an ordinary segment has not.
exactRemovalStagingBytes ∷ Word64
exactRemovalStagingBytes = removalStagingBytes + 80 * fromIntegral maxSegmentLevels + fromIntegral (exactDetailBytes maxSegmentLevels) + exactMetadataBytes

-- | What 'reserveCost' charges for one column index entry of a job.
regionColumnReserveBytes ∷ Word64
regionColumnReserveBytes = fromIntegral columnIndexBytes

-- | What 'reserveCost' charges for one interval of a job: its segment metadata
-- (32) and the payload bound (68).
regionSegmentReserveBytes ∷ Word64
regionSegmentReserveBytes = 32 + segmentPayloadBound

-- | What one stored segment can occupy beyond its payload: its metadata. The
-- payload is at most three bytes for one cell (a corner), and 'segmentPayloadBound'
-- for a whole segment.
regionSegmentStoredBytes ∷ Word64
regionSegmentStoredBytes = 32
