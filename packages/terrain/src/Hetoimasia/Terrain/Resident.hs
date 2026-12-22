{-# LANGUAGE TypeFamilies #-}

-- | Sparse resident detail: the known column segments, independent of the
-- source and of the retained changes.
--
-- Resident detail is a sparse map from a column to its known segments. A
-- segment covers at most 32 consecutive levels inside one vertical region
-- (see "Hetoimasia.Terrain.Segment"). Coverage is explicit:
--
-- * a level inside a segment is /known/, and holds a value (possibly air);
-- * a level in no segment is /unmaterialized/ ('Nothing'), which is not air;
-- * two segments of one column are disjoint, and two in one region are not
--   adjacent (adjacent known levels in a region are one segment).
--
-- 'materialize' makes exactly the requested levels known and nothing else: a
-- top-only request creates one one-cell segment, never a 32-cell slab; two
-- requests far apart leave their gap unmaterialized; no request licenses
-- filling buried source cells. A region is an index key and never an allocated
-- 16 x 16 x 32 array. Values are computed from the same immutable source plus
-- all retained removals ("Hetoimasia.Terrain.Changes"), so a cell removed while
-- it was not resident is absent when it is materialized later.
-- 'discardRange' and 'discardRegion' drop resident detail only; they never
-- touch changes, so reconstructing afterwards yields the same answer.
--
-- Materializing again over known levels recomputes them from the authority, so
-- a stale value cannot survive a reconstruction. It re-derives the merged
-- segment's whole interval (at most 32 values) from source plus changes and
-- chooses the new encoding once; it never expands unknown depth to do so.
--
-- Over function ground ("Hetoimasia.Terrain.Generated") a level may hold exact corner contents
-- ('Hetoimasia.Terrain.Cell.CornerExact'), over the source's air included. Its segment stores them whole, and every rebuild
-- here, by materializing, patching or discarding beside it, carries them; they go when their level is replaced or discarded,
-- and a segment with none left is an ordinary one. 'residentCell' answers any known level whole; 'residentPacked' says when a
-- level needs that ('PackedNeedsDetail'). A recipe's materialization that meets them is refused whole
-- ('Hetoimasia.Terrain.Palette.ExactCornersNotPacked').
--
-- == State, ownership and lifetime
--
-- A 'Resident' is an immutable value; the arena that keeps it owns it, and every
-- operation returns a new value and leaves the old one unchanged, so a refusal
-- preserves the previous value. This module has no thread, no resource and no
-- disposal. Residency admission, eviction eligibility, revisions and offload
-- protocols belong to later services.
module Hetoimasia.Terrain.Resident
  ( Resident
  , emptyResident
  , ResidentError (..)
  , Materializing (..)
  , removeResidentCell
  , replaceResidentCell
  , patchResidentCell
  , discardRange
  , discardRegion
  , discardColumn
  , materializeReusing
  , materializeReusingOrdinary

    -- * Queries
  , residentPacked
  , residentCell
  , residentSegments
  , residentSegmentAt
  , residentColumns

    -- * Accounting
  , ResidentStats (..)
  , residentStats
  , columnIndexBytes
  ) where

import Data.Functor.Identity (Identity (..))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (Changes)
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Internal.Cell (ZRange (..))
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Internal.Column (columnView, runsIn)
import Hetoimasia.Terrain.Internal.Generated (GroundFailure, HeldSource, groundRuns, streamList)
import Hetoimasia.Terrain.Internal.Lanes (internLanes, lanesBase)
import Hetoimasia.Terrain.Internal.Segment (ExactLanes, baseCells, buildExact, exactLanes, trimSegment)
import Hetoimasia.Terrain.Query (Answer, Ground (..))
import Hetoimasia.Terrain.Segment
import Hetoimasia.Terrain.Source (Source)

-- | Known segments per column, each column's segments keyed by start level.
newtype Resident = Resident (Map Column (Map Int64 Segment))
  deriving stock (Eq, Show)

-- | Nothing known anywhere.
emptyResident ∷ Resident
emptyResident = Resident Map.empty

-- | Why a materialization was refused. The previous 'Resident' and 'Palette'
-- are unaffected.
data ResidentError
  = -- | The requested range spans more levels than the caller allows: the levels
    -- and the limit.
    MaterializeTooLarge !Integer !Int
  | ResidentPalette !PaletteError
  | ResidentSegment !SegmentError
  | -- | A materialization of ordinary cells only met a resident segment that holds exact corner contents.
    ResidentHoldsExact
  deriving stock (Eq, Show)

regionLevelsInt ∷ Int64
regionLevelsInt = 32

-- | Split @[a, hi)@ at the vertical region boundaries.
pieces ∷ Int64 → Int64 → [(Int64, Int64)]
pieces a hi
  | a >= hi = []
  | otherwise = let stop = min hi ((a `div` regionLevelsInt + 1) * regionLevelsInt) in (a, stop) : pieces stop hi

-- | A source whose levels 'materialize' makes known. Over a recipe the answer is the value; over a function source
-- ("Hetoimasia.Terrain.Generated") it is also a failure when a level to make known needs a chunk the caller does not hold,
-- which it names, and nothing is returned then either.
class Ground g ⇒ Materializing g where
  -- | Make the requested levels of a column known, from the source plus all
  -- retained removals. @maxLevels@ bounds the range. The palette grows by the
  -- materials first met, at every raised corner; on any refusal nothing is returned. Over a recipe, exact corner contents in
  -- the levels read are a refusal.
  materialize ∷ Int → g → Changes → Palette → Resident → Column → ZRange → Answer g (Either ResidentError (Palette, Resident))

  -- | 'materialize' of each column's range in turn, as a load does its region's: a piece is taken from the list only when
  -- the one before it is resident. On a refusal nothing is returned.
  materializeColumns ∷ Int → g → Changes → Palette → Resident → [(Column, ZRange)] → Answer g (Either ResidentError (Palette, Resident))

instance Materializing Source where
  materialize maxLevels source changes palette resident column range =
    runIdentity (materializeIn RefuseExact (\lo hi → Identity (runsIn (columnView source changes column) lo hi)) maxLevels palette resident column range)
  materializeColumns maxLevels source changes palette resident requests =
    runIdentity (materializeColumnsIn RefuseExact (\column lo hi → Identity (runsIn (columnView source changes column) lo hi)) maxLevels palette resident requests)

instance Materializing (HeldSource s) where
  materialize maxLevels held changes palette resident column range =
    materializeIn KeepExact (\lo hi → streamList (groundRuns held column changes lo hi)) maxLevels palette resident column range
  materializeColumns maxLevels held changes palette resident requests =
    materializeColumnsIn KeepExact (\column lo hi → streamList (groundRuns held column changes lo hi)) maxLevels palette resident requests

-- | What a materialization does with exact corner contents: a function source's are stored, and a recipe's, or a caller's that
-- takes ordinary cells only, refused before their detail is built.
data ExactRule = KeepExact | RefuseExact

-- | 'materialize' over any way of reading the runs of a range, in the monad that read answers in.
materializeIn ∷ Monad m ⇒ ExactRule → (Int64 → Int64 → m [(Int64, Int64, Cell)]) → Int → Palette → Resident → Column → ZRange → m (Either ResidentError (Palette, Resident))
materializeIn rule cellsOf maxLevels palette0 (Resident columns) column range@(ZRange lo hi)
  | zRangeLevels range > toInteger maxLevels = pure (Left (MaterializeTooLarge (zRangeLevels range) maxLevels))
  | otherwise = go (pieces lo hi) palette0 (Map.findWithDefault Map.empty column columns)
  where
    go [] palette segments = pure (Right (palette, Resident (Map.insert column segments columns)))
    go ((a, b) : rest) palette segments = do
      let region = a `div` regionLevelsInt * regionLevelsInt
          inRegion = Map.takeWhileAntitone (< region + regionLevelsInt) (Map.dropWhileAntitone (< region) segments)
          touching = Map.filter (\s → toInteger a <= segmentEnd s && segStart s <= b) inRegion
          start = minimum (a : map segStart (Map.elems touching))
          end = maximum (b : map (fromInteger . segmentEnd) (Map.elems touching))
          place built palette' = case built of
            Left refusal → pure (Left (ResidentSegment refusal))
            Right segment → go rest palette' (Map.insert start segment (Map.difference segments touching))
      runs ← cellsOf start end
      case packRuns rule palette runs of
        Left refusal → pure (Left refusal)
        Right (OrdinaryCells cells palette') → place (buildSegment (AxisCoord start) cells) palette'
        Right (CellsWithExact cells exacts palette') → place (buildExact (AxisCoord start) cells exacts) palette'
    segStart = (\(AxisCoord z) → z) . segmentStart

-- | 'materializeColumns' over any way of reading the runs of a column's range.
materializeColumnsIn ∷ Monad m ⇒ ExactRule → (Column → Int64 → Int64 → m [(Int64, Int64, Cell)]) → Int → Palette → Resident → [(Column, ZRange)] → m (Either ResidentError (Palette, Resident))
materializeColumnsIn rule cellsOf maxLevels = go
  where
    go palette resident [] = pure (Right (palette, resident))
    go palette resident ((column, range) : rest) = do
      done ← materializeIn rule (cellsOf column) maxLevels palette resident column range
      case done of
        Left refusal → pure (Left refusal)
        Right (palette', resident') → go palette' resident' rest

-- | 'materializeColumns' over a function source that keeps the detail already resident as it is: of each piece, the source is
-- read only for the levels no segment holds, and where the piece meets or touches segments of its vertical region, their cells
-- are kept as they are and merged with what was read into one segment. So a piece asks for no ground beyond its own levels: a
-- cell made known just above resident detail reads no chunk under it. Over ground with no changes since the detail was made,
-- every kept cell is the one the source answers, and the result is 'materializeColumns''s. A level that needs a chunk the caller
-- does not hold fails the whole call with that chunk named, and nothing is returned; so does any other refusal.
materializeReusing ∷ Int → HeldSource s → Changes → Palette → Resident → [(Column, ZRange)] → Either GroundFailure (Either ResidentError (Palette, Resident))
materializeReusing = reusingColumns KeepExact

-- | 'materializeReusing' for a caller whose storage and scratch are reserved for ordinary cells only, as the service's loads are.
-- Exact corner contents refuse the whole call, in a level read ('ExactCornersNotPacked') or in a segment that would be kept and
-- merged ('ResidentHoldsExact'), and are found before any of their detail is decoded or built.
materializeReusingOrdinary ∷ Int → HeldSource s → Changes → Palette → Resident → [(Column, ZRange)] → Either GroundFailure (Either ResidentError (Palette, Resident))
materializeReusingOrdinary = reusingColumns RefuseExact

reusingColumns ∷ ExactRule → Int → HeldSource s → Changes → Palette → Resident → [(Column, ZRange)] → Either GroundFailure (Either ResidentError (Palette, Resident))
reusingColumns rule maxLevels held changes = go
  where
    go palette resident [] = Right (Right (palette, resident))
    go palette resident ((column, range) : rest) =
      reusingIn rule (\lo hi → streamList (groundRuns held column changes lo hi)) maxLevels palette resident column range >>= \case
        Left refusal → Right (Left refusal)
        Right (palette', resident') → go palette' resident' rest

-- | 'materializeIn' that keeps the cells of the segments a piece meets or touches, reading only the levels between them.
reusingIn ∷ Monad m ⇒ ExactRule → (Int64 → Int64 → m [(Int64, Int64, Cell)]) → Int → Palette → Resident → Column → ZRange → m (Either ResidentError (Palette, Resident))
reusingIn rule cellsOf maxLevels palette0 (Resident columns) column range@(ZRange lo hi)
  | zRangeLevels range > toInteger maxLevels = pure (Left (MaterializeTooLarge (zRangeLevels range) maxLevels))
  | otherwise = go (pieces lo hi) palette0 (Map.findWithDefault Map.empty column columns)
  where
    go [] palette segments = pure (Right (palette, Resident (Map.insert column segments columns)))
    go ((a, b) : rest) palette segments = do
      let region = a `div` regionLevelsInt * regionLevelsInt
          inRegion = Map.takeWhileAntitone (< region + regionLevelsInt) (Map.dropWhileAntitone (< region) segments)
          touching = Map.filter (\s → toInteger a <= segmentEnd s && segStart s <= b) inRegion
          start = minimum (a : map segStart (Map.elems touching))
          end = maximum (b : map (fromInteger . segmentEnd) (Map.elems touching))
          place built palette' = case built of
            Left refusal → pure (Left (ResidentSegment refusal))
            Right segment → go rest palette' (Map.insert start segment (Map.difference segments touching))
      merged ← cellsFrom palette start end (Map.elems touching)
      case merged of
        Left refusal → pure (Left refusal)
        Right (OrdinaryCells cells palette') → place (buildSegment (AxisCoord start) cells) palette'
        Right (CellsWithExact cells exacts palette') → place (buildExact (AxisCoord start) cells exacts) palette'
    -- the cells of @[cursor, end)@: a segment's own cells where one starts, the source's between segments
    cellsFrom palette cursor end segments
      | cursor >= end = pure (Right (OrdinaryCells [] palette))
      | s : _ ← segments, segStart s <= cursor, RefuseExact ← rule, segmentExactLevels s > 0 = pure (Left ResidentHoldsExact)
      | s : more ← segments, segStart s <= cursor = fmap (before (baseCells s) (exactLanes s)) <$> cellsFrom palette (fromInteger (segmentEnd s)) end more
      | otherwise = do
          let stop = case segments of
                s : _ → min end (segStart s)
                [] → end
          runs ← cellsOf cursor stop
          case packRuns rule palette runs of
            Left refusal → pure (Left refusal)
            Right (OrdinaryCells cells palette') → fmap (before cells []) <$> cellsFrom palette' stop end segments
            Right (CellsWithExact cells exacts palette') → fmap (before cells exacts) <$> cellsFrom palette' stop end segments
    segStart = (\(AxisCoord z) → z) . segmentStart

-- | One cell of a column made air in the detail that is resident, as a removal of a whole cell makes
-- it: see 'replaceResidentCell', which this is for the air cell.
removeResidentCell ∷ Resident → Column → Int64 → Either ResidentError Resident
removeResidentCell resident column level = replaceResidentCell resident column level packedAir

-- | One cell of a column set to a packed value in the detail that is resident, as a removal or a
-- narrowing of a whole cell makes it: the segment holding the level is rebuilt from ITS OWN cells with
-- that one cell replaced, every other cell as it was, exact corner contents included (the source and the changes are not
-- read, so nothing outside the cell is re-derived). A level no segment holds changes nothing: a later
-- 'materialize' makes it known from the source and the complete changes. The value must be packed
-- against the palette the resident detail was built with. Bounded by one segment; on a refusal
-- nothing is returned.
replaceResidentCell ∷ Resident → Column → Int64 → PackedCell → Either ResidentError Resident
replaceResidentCell resident column level value = rewriteLevel resident column level value []

-- | 'replaceResidentCell' with a whole cell, exact corner contents included: each raised corner's material is interned, and the
-- palette is returned with the detail. A level no segment holds changes neither. For the detail of function ground, the only
-- ground whose changes hold exact contents; the service patches with packed values alone.
patchResidentCell ∷ Palette → Resident → Column → Int64 → Cell → Either ResidentError (Palette, Resident)
patchResidentCell palette resident column level cell = case residentSegmentAt resident column level of
  Nothing → Right (palette, resident)
  Just _ → case cell of
    CornerExact contents → do
      (lanes, palette') ← either (Left . ResidentPalette) Right (internLanes contents palette)
      (,) palette' <$> rewriteLevel resident column level (lanesBase lanes) [(level, lanes)]
    _ → do
      (packed, palette') ← either (Left . ResidentPalette) Right (internCell cell palette)
      (,) palette' <$> rewriteLevel resident column level packed []

-- | The segment holding a level rebuilt with the level's value, and its exact corner contents if it has them.
rewriteLevel ∷ Resident → Column → Int64 → PackedCell → ExactLanes → Either ResidentError Resident
rewriteLevel resident@(Resident columns) column level value exact = case Map.lookup column columns of
  Nothing → Right resident
  Just segments → case Map.lookupLE level segments of
    Just (start, segment)
      | toInteger level < segmentEnd segment → do
          let cells = [if start + offset == level then value else cell | (offset, cell) ← zip [0 ..] (baseCells segment)]
              (below, from) = span ((< level) . fst) (exactLanes segment)
          built ← either (Left . ResidentSegment) Right (buildExact (AxisCoord start) cells (below <> exact <> dropWhile ((== level) . fst) from))
          Right (Resident (Map.insert column (Map.insert start built segments) columns))
    _ → Right resident

-- | The packed values of consecutive levels and the palette they are packed with. With exact corner contents among them, also
-- those levels' lanes, their shape values standing among the values.
data PackedLevels
  = OrdinaryCells [PackedCell] Palette
  | CellsWithExact [PackedCell] ExactLanes Palette

-- | The values and lanes of the levels just below others.
before ∷ [PackedCell] → ExactLanes → PackedLevels → PackedLevels
before cells exacts = \case
  OrdinaryCells more palette | null exacts → OrdinaryCells (cells <> more) palette
  OrdinaryCells more palette → CellsWithExact (cells <> more) exacts palette
  CellsWithExact more above palette → CellsWithExact (cells <> more) (exacts <> above) palette

packRuns ∷ ExactRule → Palette → [(Int64, Int64, Cell)] → Either ResidentError PackedLevels
packRuns rule palette0 = go palette0 [] []
  where
    go palette acc [] [] = Right (OrdinaryCells (concat (reverse acc)) palette)
    go palette acc exacts [] = Right (CellsWithExact (concat (reverse acc)) (concat (reverse exacts)) palette)
    go palette acc exacts ((a, b, cell) : rest) = case (rule, cell) of
      (KeepExact, CornerExact contents) → do
        (lanes, palette') ← either (Left . ResidentPalette) Right (internLanes contents palette)
        go palette' (replicate (fromIntegral (b - a)) (lanesBase lanes) : acc) ([(z, lanes) | z ← [a .. b - 1]] : exacts) rest
      _ → do
        (packed, palette') ← either (Left . ResidentPalette) Right (internCell cell palette)
        go palette' (replicate (fromIntegral (b - a)) packed : acc) exacts rest

-- | Forget the resident detail in @[lo, hi)@ of a column, trimming a segment
-- that straddles an end. Changes are untouched.
discardRange ∷ Column → ZRange → Resident → Resident
discardRange column (ZRange lo hi) (Resident columns) = case Map.lookup column columns of
  Nothing → Resident columns
  Just segments →
    let overlapping = Map.filter (\s → segStart s < hi && fromInteger (segmentEnd s) > lo) segments
        keep = Map.difference segments overlapping
        remnants = concatMap remnant (Map.elems overlapping)
        rebuilt = foldr (\s m → Map.insert (segStart s) s m) keep remnants
     in Resident (if Map.null rebuilt then Map.delete column columns else Map.insert column rebuilt columns)
  where
    segStart = (\(AxisCoord z) → z) . segmentStart
    remnant segment =
      [ built
      | (a, b) ← [(minBound, lo), (hi, maxBound)]
      , Just built ← [trimSegment segment a b]
      ]

-- | Forget every segment of one column.
discardColumn ∷ Column → Resident → Resident
discardColumn column (Resident columns) = Resident (Map.delete column columns)

-- | Forget everything resident in a region: the 16 x 16 columns and 32 levels it
-- names. A region key naming no supported level forgets nothing.
discardRegion ∷ RegionCoord → Resident → Resident
discardRegion (RegionCoord rx ry rz) resident@(Resident columns) =
  case mkZRange (toInteger rz * 32) (toInteger rz * 32 + 32) of
    Left _ → resident
    Right range →
      foldr (\column acc → discardRange column range acc) resident (filter inRegion (Map.keys columns))
  where
    inRegion (Column (AxisCoord x) (AxisCoord y)) = x `div` 16 == rx && y `div` 16 == ry

-- | The packed value at a tile: 'PackedAbsent' if the level is unmaterialized, and 'PackedNeedsDetail' if it holds exact
-- corner contents, which 'residentCell' answers.
residentPacked ∷ Resident → TileCoord → PackedRead
residentPacked (Resident columns) (TileCoord x y z) = case Map.lookup (Column x y) columns >>= Map.lookupLE (axisValue z) of
  Just (_, segment) → segmentLookup segment z
  Nothing → PackedAbsent

-- | The whole decoded cell at a tile, or 'Nothing' if the level is unmaterialized. An
-- unmaterialized level is never reported as air. The palette is the one the detail was built with, or a later one of its line.
residentCell ∷ Palette → Resident → TileCoord → Either PaletteError (Maybe Cell)
residentCell palette (Resident columns) (TileCoord x y z) = case Map.lookup (Column x y) columns >>= Map.lookupLE (axisValue z) of
  Just (_, segment) → segmentCell palette segment z
  Nothing → Right Nothing

-- | A column's known segments in ascending level order.
residentSegments ∷ Resident → Column → [Segment]
residentSegments (Resident columns) column = maybe [] Map.elems (Map.lookup column columns)

-- | The segment holding one level of a column, when that level is known. One lookup: the column's other segments are not visited.
residentSegmentAt ∷ Resident → Column → Int64 → Maybe Segment
residentSegmentAt (Resident columns) column level = do
  (_, segment) ← Map.lookup column columns >>= Map.lookupLE level
  if toInteger level < segmentEnd segment then Just segment else Nothing

-- | The columns with at least one known segment.
residentColumns ∷ Resident → [Column]
residentColumns (Resident columns) = Map.keys columns

-- | Counts and accounted bytes of resident detail, kept apart so each can be
-- reported on its own.
data ResidentStats = ResidentStats
  { statColumns ∷ !Int
  , statSegments ∷ !Int
  , statKnownCells ∷ !Int
  , statPayloadBytes ∷ !Int
  , statMetadataBytes ∷ !Int
  }
  deriving stock (Eq, Show)

-- | Conservative accounted bytes of one column's index entry.
columnIndexBytes ∷ Int
columnIndexBytes = 48

-- | Totals over every segment. Payload bytes are the encoded values alone, exact corner contents included;
-- metadata bytes are the segments' metadata plus the column index entries.
residentStats ∷ Resident → ResidentStats
residentStats (Resident columns) =
  ResidentStats
    { statColumns = Map.size columns
    , statSegments = length segments
    , statKnownCells = sum (map segmentLength segments)
    , statPayloadBytes = sum (map segmentPayloadBytes segments)
    , statMetadataBytes = sum (map segmentMetadataBytes segments) + columnIndexBytes * Map.size columns
    }
  where
    segments = concatMap Map.elems (Map.elems columns)
