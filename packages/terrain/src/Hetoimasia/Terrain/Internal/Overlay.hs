{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnboxedTuples #-}

-- | The packed form of a retained-replacement overlay: the form a reader holds.
--
-- Two byte arrays hold it. The directory has one entry of four words for each
-- column that has a run, ascending by column: its two coordinates, and the
-- start and count of its air runs and of its mask and exact runs. The runs
-- array holds every air run as two words (its ends), then every other run as
-- three (its ends and a payload word). So an air run takes 16 bytes, a mask or
-- exact run 24 and a column 32, and no run or column is a heap object of its
-- own. An exact cell is its packed value in the palette the overlay was built
-- with, which it shares, and exact corner contents are the four lanes of their
-- payload word: each corner's palette index and fill.
--
-- A 'Builder' writes the two arrays in place. They are allocated once, at the
-- capacities it is given (32 bytes a column, 16 an air run and 24 another), air
-- runs filling the runs array from the front and the others from the back, and
-- finishing closes the gap. A large array keeps the memory it was allocated
-- with when it is shortened, so 'finishBuilder' copies an array left partly
-- unused into one of exactly its words: its value holds its runs and columns
-- and no spare capacity, and the copy and the array are both held until it
-- returns. 'finishBuilderAtCapacity' only shortens: it never holds more than
-- the arrays at their capacities, and its value holds up to those, for a caller
-- whose reservation is of the capacities.
--
-- State, ownership and lifetime: an 'Overlay' is an immutable value. A
-- 'Builder' is its creator's alone, on one thread. Finishing it, successfully
-- or not, ends it: every later append or finish is refused and writes nothing,
-- so the arrays an overlay took are never written again.
module Hetoimasia.Terrain.Internal.Overlay
  ( Replacement (..)
  , ChangeRun (..)
  , canonicalRun

    -- * The value
  , Overlay
  , overlayColumnCount
  , overlayRunCount
  , overlayPayloadCount
  , overlayExactCount
  , overlayColumns
  , overlayFind
  , overlayAirColumns
  , overlayColumnRuns
  , overlaySpan

    -- * Building
  , Builder
  , PackError (..)
  , newBuilder
  , appendRun
  , finishBuilder
  , finishBuilderAtCapacity
  ) where

import Control.Monad (when)
import Data.Array.Byte (ByteArray (..), MutableByteArray (..))
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Int (Int64)
import Data.Word (Word64)
import GHC.Exts
  ( Int (..)
  , indexIntArray#
  , newByteArray#
  , readIntArray#
  , copyMutableByteArray#
  , shrinkMutableByteArray#
  , unsafeFreezeByteArray#
  , writeIntArray#
  )
import GHC.ST (ST (..))
import Hetoimasia.Terrain.Internal.Cell
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Interval (Span (..))
import Hetoimasia.Terrain.Internal.Packed (PackedCell (..))
import Hetoimasia.Terrain.Internal.Shape (CornerMask, cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Palette (Palette, packCell, packedBits, paletteIndex, paletteMaterial, unpackCell)

-- | What a source-relative run does to the levels it covers: makes them air, or
-- limits each solid level to a corner mask. A mask is never zero, since zero is
-- air, and a tag never creates material: a level whose source cell is air stays
-- air under it.
data Replacement
  = ReplaceAir
  | ReplaceMask !CornerMask
  deriving stock (Eq, Show)

-- | What one retained run holds: a source-relative tag, or the exact final cell
-- of every level it covers whatever the source holds there. An exact cell is a
-- solid, never air: a corner solid with a nonzero corner mask, or exact corner
-- contents.
data ChangeRun
  = Tagged !Replacement
  | Exact !Cell
  deriving stock (Eq, Show)

-- | The one form of a run's value. A mask of zero limits every corner away, and an exact cell with none is no solid:
-- both are air, as an edit retains them.
canonicalRun ∷ ChangeRun → ChangeRun
canonicalRun = \case
  Tagged (ReplaceMask mask) | cornerMaskValue mask == 0 → Tagged ReplaceAir
  Exact Air → Tagged ReplaceAir
  Exact (CornerSolid _ mask) | cornerMaskValue mask == 0 → Tagged ReplaceAir
  run → run

-- | A packed overlay: its palette, its column, air-run, other-run and exact-run
-- counts, the directory and the runs.
data Overlay = Overlay !Palette !Int !Int !Int !Int !ByteArray !ByteArray

overlayColumnCount, overlayRunCount, overlayPayloadCount, overlayExactCount ∷ Overlay → Int
overlayColumnCount (Overlay _ columns _ _ _ _ _) = columns
overlayRunCount (Overlay _ _ air payload _ _ _) = air + payload
overlayPayloadCount (Overlay _ _ _ payload _ _ _) = payload
overlayExactCount (Overlay _ _ _ _ exact _ _) = exact

-- | The columns that hold a run, ascending.
overlayColumns ∷ Overlay → [Column]
overlayColumns overlay@(Overlay _ columns _ _ _ _ _) = map (overlayColumn overlay) [0 .. columns - 1]

overlayColumn ∷ Overlay → Int → Column
overlayColumn (Overlay _ _ _ _ _ directory _) i =
  Column (AxisCoord (fromIntegral (word directory (4 * i)))) (AxisCoord (fromIntegral (word directory (4 * i + 1))))

-- | The columns that hold an air run, ascending.
overlayAirColumns ∷ Overlay → [Column]
overlayAirColumns overlay@(Overlay _ columns _ _ _ _ _) =
  [overlayColumn overlay i | i ← [0 .. columns - 1], let (_, air, _, _) = sections overlay i, air > 0]

-- | The directory entry of a column, or 'Nothing' for a column with no run.
overlayFind ∷ Overlay → Column → Maybe Int
overlayFind (Overlay _ columns _ _ _ directory _) (Column (AxisCoord x) (AxisCoord y)) = go 0 columns
  where
    wanted = (fromIntegral x, fromIntegral y)
    go lo hi
      | lo >= hi = Nothing
      | otherwise =
          let mid = lo + (hi - lo) `div` 2
           in case compare (word directory (4 * mid), word directory (4 * mid + 1)) wanted of
                LT → go (mid + 1) hi
                GT → go lo mid
                EQ → Just mid

-- | One column's air runs and its other runs, each as a start and a count.
sections ∷ Overlay → Int → (Int, Int, Int, Int)
sections (Overlay _ _ _ _ _ directory _) i =
  let air = word directory (4 * i + 2)
      payload = word directory (4 * i + 3)
   in (air `shiftR` 32, air .&. 0xffffffff, payload `shiftR` 32, payload .&. 0xffffffff)

-- | The word an air run begins at.
airAt ∷ Int → Int
airAt k = 2 * k

-- | The word the @p@th other run begins at: their block follows the air runs, last appended first.
payloadAt ∷ Overlay → Int → Int
payloadAt (Overlay _ _ air payload _ _ _) p = 2 * air + 3 * (payload - 1 - p)

-- | The run whose words begin at @at@, with the value its section gives it.
runAt ∷ Overlay → Bool → Int → (Int64, Int64, ChangeRun)
runAt (Overlay palette _ _ _ _ _ runs) tagged at =
  (fromIntegral (word runs at), fromIntegral (word runs (at + 1)), value)
  where
    value
      | not tagged = Tagged ReplaceAir
      | otherwise = decode palette (word runs (at + 2))

-- | A column's runs, ascending.
overlayColumnRuns ∷ Overlay → Int → [(Int64, Int64, ChangeRun)]
overlayColumnRuns overlay i = merge airRuns otherRuns
  where
    (a0, an, p0, pn) = sections overlay i
    airRuns = [runAt overlay False (airAt k) | k ← [a0 .. a0 + an - 1]]
    otherRuns = [runAt overlay True (payloadAt overlay p) | p ← [p0 .. p0 + pn - 1]]
    merge as [] = as
    merge [] bs = bs
    merge (a@(alo, _, _) : as) (b@(blo, _, _) : bs)
      | alo < blo = a : merge as (b : bs)
      | otherwise = b : merge (a : as) bs

-- | The run or gap around level @z@ in the column at a directory entry, as
-- 'Hetoimasia.Terrain.Internal.Interval.spanAt' answers it from a map, by a
-- binary search of each section.
overlaySpan ∷ Overlay → Int → Int64 → Span ChangeRun
overlaySpan overlay@(Overlay _ _ _ _ _ _ runs) i z = case below of
  Just (_, hi, value, lo)
    | z < hi → Span lo hi (Just value)
    | otherwise → Span hi nextLo Nothing
  Nothing → Span bottomLevel nextLo Nothing
  where
    (a0, an, p0, pn) = sections overlay i
    lowerOf at = fromIntegral (word runs at) ∷ Int64
    -- how many of a section's runs start at or below @z@
    startingBelow at count = go 0 count
      where
        go lo hi
          | lo >= hi = lo
          | otherwise =
              let mid = lo + (hi - lo) `div` 2
               in if lowerOf (at mid) <= z then go (mid + 1) hi else go lo mid
    airFrom k = airAt (a0 + k)
    otherFrom k = payloadAt overlay (p0 + k)
    airBelow = startingBelow airFrom an
    otherBelow = startingBelow otherFrom pn
    candidate tagged at = let (lo, hi, value) = runAt overlay tagged at in (lo, hi, value, lo)
    -- the run with the greatest start at or below @z@, over both sections
    below = case (airBelow > 0, otherBelow > 0) of
      (False, False) → Nothing
      (True, False) → Just (candidate False (airFrom (airBelow - 1)))
      (False, True) → Just (candidate True (otherFrom (otherBelow - 1)))
      (True, True)
        | lowerOf (airFrom (airBelow - 1)) > lowerOf (otherFrom (otherBelow - 1)) → Just (candidate False (airFrom (airBelow - 1)))
        | otherwise → Just (candidate True (otherFrom (otherBelow - 1)))
    nextLo =
      minimum
        ( topExclusive
            : [lowerOf (airFrom airBelow) | airBelow < an]
              <> [lowerOf (otherFrom otherBelow) | otherBelow < pn]
        )

word ∷ ByteArray → Int → Int
word (ByteArray bytes) (I# i) = I# (indexIntArray# bytes i)

-- ---------------------------------------------------------------------------
-- The payload word

-- A payload word is four lanes of 16 bits, north-west in the lowest, then north-east, south-east and south-west. Exact corner
-- contents fill them: an unraised corner is zero, and a raised one has its palette index in the low 12 bits and its fill above
-- them, zero for a full corner. An index is never zero, so no corner makes a lane with a zero index and a nonzero fill: such a
-- north-west lane tags the two other kinds, whose value lies above it. No content is the zero word, which is air's.

maskKind, exactKind ∷ Word64
maskKind = 0x1000
exactKind = 0x2000

-- | The lane of a word a corner fills, by its place.
laneOf ∷ Word64 → Int → Word64
laneOf w at = (w `shiftR` (16 * at)) .&. 0xFFFF

-- | Whether a payload word holds an exact cell, a corner solid or exact contents.
exactWord ∷ Int → Bool
exactWord w = w /= 0 && laneOf (fromIntegral w) 0 /= maskKind

-- | The value of a payload word this module wrote.
decode ∷ Palette → Int → ChangeRun
decode palette payload
  | kind == maskKind, Right mask ← mkCornerMask (fromIntegral value) = Tagged (ReplaceMask mask)
  | kind == maskKind = unread
  | kind == exactKind = either (const unread) Exact (unpackCell palette (PackedCell (fromIntegral value)))
  | otherwise = Exact (CornerExact (CornerContents (lane 0) (lane 1) (lane 2) (lane 3)))
  where
    w = fromIntegral payload ∷ Word64
    kind = laneOf w 0
    value = w `shiftR` 16
    lane at = case laneOf w at of
      0 → Unraised
      bits → case paletteMaterial palette (fromIntegral (bits .&. 0xFFF)) of
        Just material → Raised material (if bits `shiftR` 12 == 0 then FullCorner else PartialCorner (fromIntegral (bits `shiftR` 12)))
        Nothing → unread
    unread ∷ a
    unread = error "a packed overlay run does not decode: it was written by this module"

-- | A run's payload word, 0 for air, or 'Nothing' for a cell that names a material the palette does not hold.
encode ∷ Palette → ChangeRun → Maybe Int
encode palette run = case canonicalRun run of
  Tagged ReplaceAir → Just 0
  Tagged (ReplaceMask mask) → Just (tagged maskKind (fromIntegral (cornerMaskValue mask)))
  Exact (CornerExact (CornerContents nw ne se sw)) → do
    lanes ← traverse lane [nw, ne, se, sw]
    pure (fromIntegral (foldr (\bits w → (w `shiftL` 16) .|. bits) 0 lanes))
  Exact cell → case packCell palette cell of
    Right packed → Just (tagged exactKind (fromIntegral (packedBits packed)))
    Left _ → Nothing
  where
    tagged ∷ Word64 → Word64 → Int
    tagged kind value = fromIntegral ((value `shiftL` 16) .|. kind)
    lane ∷ Lane → Maybe Word64
    lane = \case
      Unraised → Just 0
      Raised material fill → (\index → fromIntegral index .|. (code fill `shiftL` 12)) <$> paletteIndex palette material
    code ∷ CornerFill → Word64
    code = \case
      FullCorner → 0
      PartialCorner n → fromIntegral n

-- ---------------------------------------------------------------------------
-- Building

-- | The arrays being written: the palette, the capacity in columns and in words of the runs array, the directory, the runs and the counters.
data Builder s = Builder !Palette !Int !Int !(MutableByteArray s) !(MutableByteArray s) !(MutableByteArray s)

-- | Why runs could not be packed.
data PackError
  = -- | More columns or runs than the capacity given.
    PackOverCapacity
  | -- | A column's runs came apart, or a run began below the end of the one before it in its column.
    PackUnordered
  | -- | An exact cell naming, at any corner, a material the palette does not hold.
    PackUnpackable
  | -- | The builder has been finished.
    PackFinished
  deriving stock (Eq, Show)

-- The counters' places.
columnsAt, airCountAt, payloadCountAt, exactCountAt, lastHiAt, lastWordAt, finishedAt, counterCount ∷ Int
columnsAt = 0
airCountAt = 1
payloadCountAt = 2
exactCountAt = 3
lastHiAt = 4
lastWordAt = 5
finishedAt = 6
counterCount = 7

-- | The most columns, air runs or other runs a builder takes: a directory entry's starts and counts are 32-bit fields,
-- and no array length computed from three capacities this size overflows.
maxCapacity ∷ Int
maxCapacity = 1 `shiftL` 30

-- | A builder for at most @columns@ columns, with room for @airRuns@ air runs and @otherRuns@ others. Air runs take two
-- words and the others three, from one array, so any mix of runs that takes no more words fits. A capacity above
-- 2^30, or runs of 2^32 words or more between them, is refused ('PackOverCapacity') before anything is allocated; a
-- negative capacity is none. Under that bound no mix starts a section past what a directory's field holds.
newBuilder ∷ Palette → Int → Int → Int → ST s (Either PackError (Builder s))
newBuilder palette columns airRuns otherRuns
  | any (> maxCapacity) [columns, airRuns, otherRuns] || 2 * max 0 airRuns + 3 * max 0 otherRuns >= 1 `shiftL` 32 = pure (Left PackOverCapacity)
  | otherwise = do
      let columnCap = max 0 columns
          wordCap = 2 * max 0 airRuns + 3 * max 0 otherRuns
      directory ← newWords (4 * columnCap)
      body ← newWords wordCap
      counters ← newWords counterCount
      mapM_ (\at → writeWord counters at 0) [0 .. counterCount - 1]
      pure (Right (Builder palette columnCap wordCap directory body counters))

-- | Add the run @[lo, hi)@ of a column. A column's runs are given together, ascending and disjoint; a run that touches
-- the one before it with the same value extends it.
appendRun ∷ Builder s → Column → Int64 → Int64 → ChangeRun → ST s (Either PackError ())
appendRun (Builder palette columnCap wordCap directory body counters) (Column (AxisCoord x) (AxisCoord y)) lo hi run = do
  finished ← readWord counters finishedAt
  case encode palette run of
    _ | finished /= 0 → pure (Left PackFinished)
    Nothing → pure (Left PackUnpackable)
    Just payload → do
      columns ← readWord counters columnsAt
      same ←
        if columns == 0
          then pure False
          else do
            cx ← readWord directory (4 * (columns - 1))
            cy ← readWord directory (4 * (columns - 1) + 1)
            pure (cx == fromIntegral x && cy == fromIntegral y)
      lastHi ← readWord counters lastHiAt
      lastWord ← readWord counters lastWordAt
      air ← readWord counters airCountAt
      others ← readWord counters payloadCountAt
      if same && fromIntegral lo < lastHi
        then pure (Left PackUnordered)
        else
          if same && fromIntegral lo == lastHi && payload == lastWord
            then do
              -- the run before is the newest of its section: it grows
              let at = if payload == 0 then 2 * (air - 1) else wordCap - 3 * others
              writeWord body (at + 1) (fromIntegral hi)
              writeWord counters lastHiAt (fromIntegral hi)
              pure (Right ())
            else
              if 2 * air + 3 * others + (if payload == 0 then 2 else 3) > wordCap || (not same && columns >= columnCap)
                then pure (Left PackOverCapacity)
                else do
                  when (not same) $ do
                    writeWord directory (4 * columns) (fromIntegral x)
                    writeWord directory (4 * columns + 1) (fromIntegral y)
                    writeWord directory (4 * columns + 2) (air `shiftL` 32)
                    writeWord directory (4 * columns + 3) (others `shiftL` 32)
                    writeWord counters columnsAt (columns + 1)
                  let entry = if same then columns - 1 else columns
                      -- air runs fill the front (two words each), the others the back (three each)
                      at = if payload == 0 then 2 * air else wordCap - 3 * (others + 1)
                      section = if payload == 0 then 4 * entry + 2 else 4 * entry + 3
                  writeWord body at (fromIntegral lo)
                  writeWord body (at + 1) (fromIntegral hi)
                  count ← readWord directory section
                  writeWord directory section (count + 1)
                  if payload == 0
                    then writeWord counters airCountAt (air + 1)
                    else do
                      writeWord body (at + 2) payload
                      writeWord counters payloadCountAt (others + 1)
                      when (exactWord payload) $ readWord counters exactCountAt >>= writeWord counters exactCountAt . (+ 1)
                  writeWord counters lastHiAt (fromIntegral hi)
                  writeWord counters lastWordAt payload
                  pure (Right ())

-- | The overlay of the runs added: the directory is sorted by column, the other runs are moved down to follow the air
-- runs, and each array that is not full is copied into one of exactly its words. A column given twice, apart, is
-- refused.
finishBuilder ∷ Builder s → ST s (Either PackError Overlay)
finishBuilder = finishWith exactWords

-- | 'finishBuilder' with no copy: each array gives back its unused tail where it is, which a large one does not free.
finishBuilderAtCapacity ∷ Builder s → ST s (Either PackError Overlay)
finishBuilderAtCapacity = finishWith (\array _ count → freezeWords array count)

-- | Finish a builder, freezing each array as told, from the array, the words it was allocated for and the words in use.
finishWith ∷ (MutableByteArray s → Int → Int → ST s ByteArray) → Builder s → ST s (Either PackError Overlay)
finishWith freeze (Builder palette columnCap wordCap directory body counters) = do
  finished ← readWord counters finishedAt
  if finished /= 0
    then pure (Left PackFinished)
    else do
      writeWord counters finishedAt 1
      columns ← readWord counters columnsAt
      air ← readWord counters airCountAt
      others ← readWord counters payloadCountAt
      exact ← readWord counters exactCountAt
      duplicated ← sortDirectory directory columns
      if duplicated
        then pure (Left PackUnordered)
        else do
          -- the block moves down (or stays), so an ascending word-by-word copy never overwrites a word it has yet to read
          let from = wordCap - 3 * others
              to = 2 * air
          mapM_ (\k → readWord body (from + k) >>= writeWord body (to + k)) [0 .. 3 * others - 1]
          Right <$> (Overlay palette columns air others exact <$> freeze directory (4 * columnCap) (4 * columns) <*> freeze body wordCap (2 * air + 3 * others))

-- | Insertion sort of the directory's entries by column: the entries are few for a read and already ascending for a load
-- given its columns in order. True when two entries name one column. The words are moved where they are and what the
-- scan has found is forced at each entry, so it builds nothing that grows with the columns.
sortDirectory ∷ MutableByteArray s → Int → ST s Bool
sortDirectory directory columns = go 1 False
  where
    go !i !duplicated
      | i >= columns = pure duplicated
      | otherwise = do
          x ← readWord directory (4 * i)
          y ← readWord directory (4 * i + 1)
          a ← readWord directory (4 * i + 2)
          p ← readWord directory (4 * i + 3)
          sink i x y a p i duplicated
    -- move greater entries up one place, put the entry in the place left free and go on
    sink !i !x !y !a !p !at !duplicated
      | at == 0 = place duplicated
      | otherwise = do
          px ← readWord directory (4 * (at - 1))
          py ← readWord directory (4 * (at - 1) + 1)
          if px > x || (px == x && py > y)
            then do
              writeWord directory (4 * at) px
              writeWord directory (4 * at + 1) py
              readWord directory (4 * (at - 1) + 2) >>= writeWord directory (4 * at + 2)
              readWord directory (4 * (at - 1) + 3) >>= writeWord directory (4 * at + 3)
              sink i x y a p (at - 1) duplicated
            else place (duplicated || (px == x && py == y))
      where
        place found = do
          writeWord directory (4 * at) x
          writeWord directory (4 * at + 1) y
          writeWord directory (4 * at + 2) a
          writeWord directory (4 * at + 3) p
          go (i + 1) found

newWords ∷ Int → ST s (MutableByteArray s)
newWords count = case count * 8 of
  I# bytes → ST $ \s → case newByteArray# bytes s of (# s', array #) → (# s', MutableByteArray array #)

readWord ∷ MutableByteArray s → Int → ST s Int
readWord (MutableByteArray array) (I# i) = ST $ \s → case readIntArray# array i s of (# s', v #) → (# s', I# v #)

writeWord ∷ MutableByteArray s → Int → Int → ST s ()
writeWord (MutableByteArray array) (I# i) (I# v) = ST $ \s → case writeIntArray# array i v s of s' → (# s', () #)

-- | The first @count@ words in an array of exactly that many: the array itself when it was allocated for no more,
-- and otherwise a copy.
exactWords ∷ MutableByteArray s → Int → Int → ST s ByteArray
exactWords array capacity count
  | count == capacity = freezeWords array count
  | otherwise = do
      exact ← newWords count
      copyWords array exact count
      freezeWords exact count

copyWords ∷ MutableByteArray s → MutableByteArray s → Int → ST s ()
copyWords (MutableByteArray from) (MutableByteArray to) count = case count * 8 of
  I# bytes → ST $ \s → case copyMutableByteArray# from 0# to 0# bytes s of s' → (# s', () #)

-- | Keep the first @count@ words and freeze the array.
freezeWords ∷ MutableByteArray s → Int → ST s ByteArray
freezeWords (MutableByteArray array) count = case count * 8 of
  I# bytes → ST $ \s → case shrinkMutableByteArray# array bytes s of
    s1 → case unsafeFreezeByteArray# array s1 of (# s2, frozen #) → (# s2, ByteArray frozen #)
