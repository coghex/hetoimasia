-- | The stored form of one known column segment, behind "Hetoimasia.Terrain.Segment", which states its rules.
--
-- Private to the package: 'baseCells' and 'exactLanes' are the two halves of a segment that holds exact corner contents, and
-- neither alone is an answer. "Hetoimasia.Terrain.Resident" rebuilds segments from both.
--
-- State, ownership and lifetime: none. Every segment is immutable and every function pure. A segment holds its own arrays and
-- nothing of the lists, chunks or segments it was built from.
module Hetoimasia.Terrain.Internal.Segment
  ( Segment
  , Encoding (..)
  , SegmentError (..)
  , maxSegmentLevels
  , maxSegmentPayloadBytes
  , exactDetailBytes
  , maxExactSegmentPayloadBytes
  , decodedCellBytes
  , buildSegment
  , updateSegment
  , segmentStart
  , segmentLength
  , segmentEnd
  , segmentEncoding
  , segmentPayloadBytes
  , segmentMetadataBytes
  , segmentRunCount
  , segmentExactLevels

    -- * Packed reads
  , PackedRead (..)
  , DetailNeeded (..)
  , segmentRunWords
  , segmentLookup
  , segmentCells
  , segmentSlice

    -- * Whole reads
  , segmentCell
  , segmentWholeCells
  , segmentWholeSlice

    -- * Rebuilding
  , ExactLanes
  , buildExact
  , baseCells
  , exactLanes
  , trimSegment
  ) where

import Data.Array.Unboxed (UArray, bounds, elems, listArray, (!))
import Data.Bits (popCount, setBit, shiftL, shiftR, testBit, (.&.), (.|.))
import Data.Int (Int64)
import qualified Data.List.NonEmpty as NE
import Data.Word (Word32, Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell (CornerExact))
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Lanes (unpackLanes)
import Hetoimasia.Terrain.Internal.Packed (PackedCell (..))
import Hetoimasia.Terrain.Palette (Palette, PaletteError, packedBits, unpackCell)

-- | The most levels one segment covers.
maxSegmentLevels ∷ Int
maxSegmentLevels = 32

-- | The most payload bytes a segment with no exact corner contents has: a dense segment of 'maxSegmentLevels'
-- cells, two bytes each, with a tag bit for each.
maxSegmentPayloadBytes ∷ Int
maxSegmentPayloadBytes = 2 * maxSegmentLevels + (maxSegmentLevels + 7) `div` 8

-- | The payload bytes a number of levels with exact corner contents adds to its segment: none for none, and otherwise a
-- 32-bit map of those levels and eight bytes for each.
exactDetailBytes ∷ Int → Int
exactDetailBytes levels = if levels == 0 then 0 else 4 + 8 * levels

-- | The most payload bytes any segment has: 'maxSegmentPayloadBytes' and the exact contents of every level.
maxExactSegmentPayloadBytes ∷ Int
maxExactSegmentPayloadBytes = maxSegmentPayloadBytes + exactDetailBytes maxSegmentLevels

-- | The bytes one decoded ordinary cell occupies in scratch: a 'PackedCell' is a 32-bit
-- value, whatever its 17 significant bits. A level with exact corner contents takes more.
decodedCellBytes ∷ Int
decodedCellBytes = 4

-- | How a segment's values are stored.
data Encoding = Uniform | Runs | Dense
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The values are stored in exactly the bytes 'segmentPayloadBytes' charges. A
-- uniform payload is the value's two little-endian bytes of its 16-bit word and
-- a third, set to 1, for a corner. A run word holds the end offset from bit 17
-- and the 17-bit value below it. A dense payload is the @N@ 16-bit words, two
-- little-endian bytes each, and, only when some cell is a corner, @ceil (N / 8)@
-- more bytes holding one tag bit per cell, bit @i mod 8@ of byte @i div 8@.
--
-- A segment with exact corner contents holds one of those three, with each such level's shape value ('Hetoimasia.Terrain.Internal.Lanes.lanesBase')
-- in it, then the map of those levels by offset, never zero, and the lanes of each in ascending order.
data Payload
  = PUniform !(UArray Int Word8)
  | PRuns !(UArray Int Word32)
  | PDense !(UArray Int Word8)
  | PExact !Payload !Word32 !(UArray Int Word64)
  deriving stock (Eq, Show)

-- | A known stretch of one column. The constructor is private.
data Segment = Segment !Int64 !Int !Payload
  deriving stock (Eq, Show)

-- | Why a segment could not be built or updated.
data SegmentError
  = -- | No cells.
    EmptySegment
  | -- | More than 'maxSegmentLevels' cells; the field is the number seen, at
    -- least 33.
    SegmentTooLong !Int
  | -- | The cells would leave the vertical region containing the first.
    SegmentCrossesRegion
  | -- | An update names a level the segment does not cover.
    LevelNotInSegment !Int64
  deriving stock (Eq, Show)

-- | Build a segment from cells in ascending level order, starting at a level.
-- The encoding is chosen once from the whole content. Only the first 33 cells
-- are examined, so an oversized list is refused without being traversed.
buildSegment ∷ AxisCoord → [PackedCell] → Either SegmentError Segment
buildSegment (AxisCoord start) cells = case take (maxSegmentLevels + 1) cells of
  [] → Left EmptySegment
  seen
    | n > maxSegmentLevels → Left (SegmentTooLong n)
    | regionOf start /= regionOf (start + fromIntegral n - 1) → Left SegmentCrossesRegion
    | otherwise → Right (Segment start n (encode (map packedBits seen)))
    where
      n = length seen

regionOf ∷ Int64 → Int64
regionOf z = z `div` fromIntegral maxSegmentLevels

-- | Choose the encoding by the stated rule and build its payload.
encode ∷ [Word32] → Payload
encode values = case runs of
  [(_, v)] → PUniform (bytesOf (uniformBytes v))
  _
    | 4 * r < denseSize n anyCorner → PRuns (listArray (0, r - 1) [fromIntegral e `shiftL` runValueBits .|. v | (e, v) ← runs])
    | otherwise → PDense (bytesOf (denseContent n anyCorner values))
  where
    n = length values
    r = length runs
    anyCorner = any (`testBit` cornerBit) values
    runs = runEnds 0 (NE.group values)
    runEnds _ [] = []
    runEnds off (g : gs) = let e = off + NE.length g in (e, NE.head g) : runEnds e gs

bytesOf ∷ [Word8] → UArray Int Word8
bytesOf bytes = listArray (0, length bytes - 1) bytes

-- | The two little-endian bytes of a 16-bit word, and a third for a corner.
uniformBytes ∷ Word32 → [Word8]
uniformBytes v = wordBytes v <> [1 | testBit v cornerBit]

wordBytes ∷ Word32 → [Word8]
wordBytes v = [fromIntegral v, fromIntegral (v `shiftR` 8)]

-- | The dense bytes of the values: every 16-bit word, then the tag bytes if some
-- cell is a corner.
denseContent ∷ Int → Bool → [Word32] → [Word8]
denseContent n anyCorner values = concatMap wordBytes values <> (if anyCorner then tagBytes else [])
  where
    tagBytes = [foldr (\(i, v) acc → if testBit v cornerBit then setBit acc i else acc) 0 (zip [0 ..] chunk) | chunk ← chunksOf8 (take n values)]
    chunksOf8 [] = []
    chunksOf8 xs = let (h, t) = splitAt 8 xs in h : chunksOf8 t

-- | The bit that tags a corner value.
cornerBit ∷ Int
cornerBit = 16

-- | The width of a value inside a run word; the end offset sits above it.
runValueBits ∷ Int
runValueBits = 17

-- | The dense payload bytes of @n@ cells, with the tag bits when some cell is a
-- corner.
denseSize ∷ Int → Bool → Int
denseSize n anyCorner = 2 * n + (if anyCorner then (n + 7) `div` 8 else 0)

-- | The first level covered.
segmentStart ∷ Segment → AxisCoord
segmentStart (Segment start _ _) = AxisCoord start

-- | The number of levels covered, @1 .. 32@.
segmentLength ∷ Segment → Int
segmentLength (Segment _ n _) = n

-- | One past the last level covered, as an exact integer.
segmentEnd ∷ Segment → Integer
segmentEnd (Segment start n _) = toInteger start + toInteger n

-- | The selected value encoding. For a segment with exact corner contents, that of the ordinary values beside them.
segmentEncoding ∷ Segment → Encoding
segmentEncoding (Segment _ _ payload) = encodingOf payload
  where
    encodingOf = \case
      PUniform _ → Uniform
      PRuns _ → Runs
      PDense _ → Dense
      PExact base _ _ → encodingOf base

-- | The number of runs a runs encoding stores, and 'Nothing' for the other two.
segmentRunCount ∷ Segment → Maybe Int
segmentRunCount (Segment _ _ payload) = countOf payload
  where
    countOf = \case
      PRuns runs → Just (arrayCount (bounds runs))
      PExact base _ _ → countOf base
      _ → Nothing

arrayCount ∷ (Int, Int) → Int
arrayCount (lo, hi) = hi - lo + 1

-- | The number of levels that hold exact corner contents: zero for an ordinary segment, which is told by its form alone.
segmentExactLevels ∷ Segment → Int
segmentExactLevels (Segment _ _ payload) = case payload of
  PExact _ levels _ → popCount levels
  _ → 0

-- | The bytes of the encoded values alone: 2 for uniform (3 for a corner), 4 per
-- run, and for dense 2 per cell plus one tag bit per cell when some cell is a
-- corner; and 'exactDetailBytes' of the levels with exact corner contents. Start, length and the encoding tag are not included.
segmentPayloadBytes ∷ Segment → Int
segmentPayloadBytes (Segment _ _ payload) = bytesIn payload
  where
    bytesIn = \case
      PUniform bytes → arrayCount (bounds bytes)
      PRuns runs → 4 * arrayCount (bounds runs)
      PDense bytes → arrayCount (bounds bytes)
      PExact base _ lanes → bytesIn base + exactDetailBytes (arrayCount (bounds lanes))

-- | The conservative accounted bytes of a segment's own metadata: its start, its
-- length, its encoding tag and the reference to its payload, 32; and for one with exact corner contents a second tag and
-- reference, 48. An accounting figure for admission, not a heap measurement.
segmentMetadataBytes ∷ Segment → Int
segmentMetadataBytes (Segment _ _ payload) = case payload of
  PExact {} → 48
  _ → 32

-- | What a packed value alone can say of a level.
data PackedRead
  = -- | The level is not known here: outside the segment, or unmaterialized.
    PackedAbsent
  | -- | The level is known and holds exact corner contents, which no packed value states: read the whole cell.
    PackedNeedsDetail
  | -- | The level's whole cell, air included.
    PackedValue !PackedCell
  deriving stock (Eq, Show)

-- | A packed-only read of several levels met one that holds exact corner contents: read the whole cells.
data DetailNeeded = DetailNeeded
  deriving stock (Eq, Show)

-- | The stored run words of a runs encoding, in order: the run's exclusive end
-- offset (@1 .. 32@, from the segment's start) from bit 17 up and its 17-bit
-- value, tag included, in the low 17 bits. Empty for the other two encodings.
-- Refused for a segment that holds exact corner contents anywhere.
segmentRunWords ∷ Segment → Either DetailNeeded [Word32]
segmentRunWords (Segment _ _ payload) = case payload of
  PRuns runs → Right (elems runs)
  PExact {} → Left DetailNeeded
  _ → Right []

-- | The packed value at a level. Uniform and dense are direct; runs use binary search.
-- An ordinary level answers whatever the levels beside it hold.
segmentLookup ∷ Segment → AxisCoord → PackedRead
segmentLookup (Segment start n payload) (AxisCoord z)
  | offset < 0 || offset >= fromIntegral n = PackedAbsent
  | otherwise = case payload of
      PExact base levels _
        | testBit levels at → PackedNeedsDetail
        | otherwise → PackedValue (valueAt n base at)
      _ → PackedValue (valueAt n payload at)
  where
    offset = z - start
    at = fromIntegral offset

-- | The ordinary value stored at an offset of @n@ levels: for a level with exact corner contents its shape value.
valueAt ∷ Int → Payload → Int → PackedCell
valueAt n payload i = case payload of
  PUniform bytes → PackedCell (wordAt bytes 0 .|. (if snd (bounds bytes) >= 2 then 1 `shiftL` cornerBit else 0))
  PDense bytes → PackedCell (wordAt bytes i .|. (if snd (bounds bytes) >= 2 * n && testBit (bytes ! (2 * n + i `div` 8)) (i `mod` 8) then 1 `shiftL` cornerBit else 0))
  PRuns runs → PackedCell (runs ! search runs .&. runValueMask)
  PExact base _ _ → valueAt n base i
  where
    wordAt bytes k = fromIntegral (bytes ! (2 * k)) .|. (fromIntegral (bytes ! (2 * k + 1)) `shiftL` 8)
    runValueMask = (1 `shiftL` runValueBits) - 1
    -- The first run whose exclusive end is above the offset.
    search runs = uncurry go (bounds runs)
      where
        go lo hi
          | lo >= hi = lo
          | otherwise =
              let mid = (lo + hi) `div` 2
               in if fromIntegral (runs ! mid `shiftR` runValueBits) > i then go lo mid else go (mid + 1) hi

-- | Every packed value in level order, decoded into at most 32 elements. Refused if any level holds exact corner contents.
segmentCells ∷ Segment → Either DetailNeeded [PackedCell]
segmentCells segment
  | segmentExactLevels segment == 0 = Right (baseCells segment)
  | otherwise = Left DetailNeeded

-- | The packed values in @[lo, hi)@ clipped to the segment, with the first level
-- covered; 'Nothing' if the interval misses the segment. Refused if a level in the interval holds exact corner contents;
-- one outside it does not matter.
segmentSlice ∷ Segment → Int64 → Int64 → Either DetailNeeded (Maybe (AxisCoord, [PackedCell]))
segmentSlice segment lo hi = case clipped segment lo hi of
  Nothing → Right Nothing
  Just (a, b)
    | any (within a b) (exactLanes segment) → Left DetailNeeded
    | otherwise → Right (Just (AxisCoord a, baseBetween segment a b))

-- | The interval's part inside the segment, if any.
clipped ∷ Segment → Int64 → Int64 → Maybe (Int64, Int64)
clipped (Segment start n _) lo hi
  | a >= b = Nothing
  | otherwise = Just (a, b)
  where
    a = max lo start
    b = min hi (start + fromIntegral n)

within ∷ Int64 → Int64 → (Int64, Word64) → Bool
within a b (z, _) = a <= z && z < b

-- | The whole cell at a level, decoded with the palette the segment was built with, or 'Nothing' if the level is outside the
-- segment. An index the palette has not assigned, at any corner, is refused.
segmentCell ∷ Palette → Segment → AxisCoord → Either PaletteError (Maybe Cell)
segmentCell palette segment@(Segment start _ payload) level@(AxisCoord z) = case segmentLookup segment level of
  PackedAbsent → Right Nothing
  PackedValue packed → Just <$> unpackCell palette packed
  PackedNeedsDetail → case payload of
    PExact _ levels lanes → Just . CornerExact <$> unpackLanes palette (lanes ! rankBelow levels (fromIntegral (z - start)))
    _ → Right Nothing

-- | How many of the map's levels are below an offset.
rankBelow ∷ Word32 → Int → Int
rankBelow levels at = popCount (levels .&. ((1 `shiftL` at) - 1))

-- | Every whole cell in level order. See 'segmentCell'.
segmentWholeCells ∷ Palette → Segment → Either PaletteError [Cell]
segmentWholeCells palette segment@(Segment start n _) = wholeBetween palette segment start (start + fromIntegral n)

-- | The whole cells in @[lo, hi)@ clipped to the segment, with the first level covered; 'Nothing' if the interval misses the
-- segment. See 'segmentCell'.
segmentWholeSlice ∷ Palette → Segment → Int64 → Int64 → Either PaletteError (Maybe (AxisCoord, [Cell]))
segmentWholeSlice palette segment lo hi = case clipped segment lo hi of
  Nothing → Right Nothing
  Just (a, b) → Just . (,) (AxisCoord a) <$> wholeBetween palette segment a b

wholeBetween ∷ Palette → Segment → Int64 → Int64 → Either PaletteError [Cell]
wholeBetween palette segment a b = go (zip [a ..] (baseBetween segment a b)) (filter (within a b) (exactLanes segment))
  where
    go [] _ = Right []
    go ((z, _) : cells) ((at, lanes) : more) | z == at = (:) . CornerExact <$> unpackLanes palette lanes <*> go cells more
    go ((_, packed) : cells) exacts = (:) <$> unpackCell palette packed <*> go cells exacts

-- | Levels with exact corner contents and the lanes of each ("Hetoimasia.Terrain.Internal.Lanes"), ascending.
type ExactLanes = [(Int64, Word64)]

-- | The ordinary value of every level in order, a level with exact corner contents giving its shape value: with 'exactLanes', what
-- the segment is rebuilt from.
baseCells ∷ Segment → [PackedCell]
baseCells (Segment _ n payload) = [valueAt n payload i | i ← [0 .. n - 1]]

-- | 'baseCells' of @[a, b)@, which lies inside the segment.
baseBetween ∷ Segment → Int64 → Int64 → [PackedCell]
baseBetween (Segment start n payload) a b = [valueAt n payload i | i ← [fromIntegral (a - start) .. fromIntegral (b - start) - 1]]

-- | The levels with exact corner contents; none for an ordinary segment.
exactLanes ∷ Segment → ExactLanes
exactLanes (Segment start n payload) = case payload of
  PExact _ levels lanes → zip [start + fromIntegral i | i ← [0 .. n - 1], testBit levels i] (elems lanes)
  _ → []

-- | 'buildSegment' of values some of whose levels hold exact corner contents: each listed level is one of the values', with its
-- shape value among them. With none listed the segment is the ordinary one.
buildExact ∷ AxisCoord → [PackedCell] → ExactLanes → Either SegmentError Segment
buildExact start cells [] = buildSegment start cells
buildExact at@(AxisCoord start) cells exacts = do
  Segment _ n base ← buildSegment at cells
  let levels = foldl' (\acc (z, _) → setBit acc (fromIntegral (z - start))) 0 exacts
  Right $! Segment start n (PExact base levels (listArray (0, length exacts - 1) (map snd exacts)))

-- | The part of a segment inside @[lo, hi)@ as a segment of its own, with the exact corner contents of its levels, or
-- 'Nothing' if the interval misses the segment.
trimSegment ∷ Segment → Int64 → Int64 → Maybe Segment
trimSegment segment lo hi = do
  (a, b) ← clipped segment lo hi
  either (const Nothing) Just (buildExact (AxisCoord a) (baseBetween segment a b) (filter (within a b) (exactLanes segment)))

-- | Replace the values at some levels and build a new segment, choosing its
-- encoding once. A level outside the segment is refused and nothing is built. A replaced level holds its packed value and no
-- exact corner contents; every other level keeps what it holds.
updateSegment ∷ Segment → [(AxisCoord, PackedCell)] → Either SegmentError Segment
updateSegment segment@(Segment start n _) changes = do
  mapM_ (check . fst) changes
  buildExact (AxisCoord start) (apply (baseCells segment)) [e | e@(z, _) ← exactLanes segment, AxisCoord z `notElem` map fst changes]
  where
    check (AxisCoord z)
      | z < start || z >= start + fromIntegral n = Left (LevelNotInSegment z)
      | otherwise = Right ()
    apply cells = [lastWins (start + fromIntegral i) c | (i, c) ← zip [0 ∷ Int ..] cells]
    lastWins z c = case [v | (AxisCoord w, v) ← changes, w == z] of
      [] → c
      vs → last vs
