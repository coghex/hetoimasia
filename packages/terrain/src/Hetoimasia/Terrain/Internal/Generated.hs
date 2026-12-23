{-# LANGUAGE MagicHash #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE UnboxedTuples #-}

-- | The function source behind "Hetoimasia.Terrain.Generated": the made source, a packed chunk, and
-- every answer read from packed chunks the caller holds.
--
-- A 'GeneratedSource' is the game's chunk function and sky-level function with the stated levels
-- and the declared materials. Making one calls neither function. 'packChunk' is the only place the
-- chunk function runs: it walks the chunk's 256 columns in order, checks what depends on the
-- computed answer as it goes, and returns every column as the runs of a 'PackedChunk', or the
-- first failure, naming its column. It forces every value it visits before it returns, so an
-- exception the function throws among them surfaces there, and a packed chunk is unboxed bytes that
-- hold nothing of the function.
--
-- A read never calls a function that makes chunks. 'groundStep' answers one level of one column
-- from the stated levels, the sky level and the chunks the caller holds, and names the chunk it
-- lacks otherwise ('Blocked'); a retained run that fixes its own cell ('Exact', 'ReplaceAir') needs
-- no base chunk, so it answers even over a chunk that is not held. Each read below is that step
-- repeated, ascending or descending, and stops at the first level it cannot answer.
--
-- A source, its chunks and the chunks it holds carry one type parameter @s@, the source's own brand: 'withGenerated' gives the
-- caller a source whose @s@ is fresh and unnameable, so a chunk packed by one source cannot be held by another, and a read
-- needs no check that a chunk is the source's.
--
-- State, ownership and lifetime: none. A 'GeneratedSource' and a 'PackedChunk' are immutable and
-- pure; 'Chunks' is the caller's own value, and a read keeps nothing of it.
module Hetoimasia.Terrain.Internal.Generated
  ( -- * Names the caller writes
    GeneratedShape (..)
  , generatedShapeKey
  , Stretch (..)

    -- * The made source
  , Below (..)
  , GeneratorSpec (..)
  , GeneratedError (..)
  , GeneratedSource
  , mkGenerated
  , withGenerated
  , generatedMaterialList
  , generatedLowest
  , generatedHighest
  , generatedSky
  , statesAir
  , whollyBelow

    -- * Packed chunks
  , PackedChunk
  , chunkRegion
  , packedRuns
  , packedChunkBytes
  , maxPackedChunkBytes
  , ChunkFailure (..)
  , regionSupported
  , packChunk
  , Chunks
  , noChunks
  , holdChunk
  , dropChunk
  , heldChunk
  , heldRegions

    -- * Reading
  , GroundFailure (..)
  , HeldSource (..)
  , withSkyLevel
  , withColumnSkies
  , chunkGround
  , HeldGround (..)
  , heldGround
  , statedSky
  , heldGroundLevels
  , readsSky
  , askedChunks
  , GroundCell (..)
  , groundStep
  , Retained
  , groundCellAt
  , groundRuns
  , groundRunsUnder
  , Stream (..)
  , streamList
  , groundHighest
  , groundHighestOf
  ) where

import Control.DeepSeq (NFData, deepseq)
import Control.Monad.ST (runST)
import Data.Array (Array, bounds, listArray, (!))
import Data.Array.Byte (ByteArray (..), MutableByteArray (..))
import Data.Bits (clearBit, complement, countLeadingZeros, countTrailingZeros, popCount, setBit, shiftL, shiftR, (.&.), (.|.))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import Data.Word (Word16, Word32, Word8)
import GHC.Exts (ByteArray#, Int (..), Int64#, copyMutableByteArray#, indexWord16Array#, indexWord32Array#, newByteArray#, sizeofByteArray#, unsafeFreezeByteArray#, writeWord16Array#, writeWord32Array#)
import GHC.Int (Int64 (..))
import GHC.ST (ST (..))
import GHC.Word (Word16 (..), Word32 (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Internal.Cell
import Hetoimasia.Terrain.Internal.Changes (ChangeRun (..), Changes, Replacement (..), replacedIn, replacedSpan)
import Hetoimasia.Terrain.Internal.Column (replacedCell)
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..), axisMaxValue, axisMinValue, splitAxis)
import Hetoimasia.Terrain.Internal.Interval (Span (..))
import Hetoimasia.Terrain.Internal.Shape (CornerMask (..), ShapeKey (..), cornerMaskValue, keyCorner)

-- ---------------------------------------------------------------------------
-- What a caller names

-- | The 15 occupied corner shapes, each exactly once: the full block and the 14 slopes. A corner is
-- raised when it reaches the next level, in the order of "Hetoimasia.Terrain.Shape": north-west,
-- north-east, south-east, south-west.
data GeneratedShape
  = -- | All four corners raised.
    FullBlock
  | -- | One corner raised.
    PeakNW
  | PeakNE
  | PeakSE
  | PeakSW
  | -- | The two corners of one side raised: the ramp rises toward that side.
    RampN
  | RampE
  | RampS
  | RampW
  | -- | The two opposite corners raised.
    SaddleNWSE
  | SaddleNESW
  | -- | All but one corner raised: that corner dips.
    DipNW
  | DipNE
  | DipSE
  | DipSW
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The key of a shape in the engine's shape catalog.
generatedShapeKey ∷ GeneratedShape → ShapeKey
generatedShapeKey shape = CornerKey (CornerMask mask)
  where
    mask = case shape of
      FullBlock → 15
      PeakNW → 1
      PeakNE → 2
      PeakSE → 4
      PeakSW → 8
      RampN → 3
      RampE → 6
      RampS → 12
      RampW → 9
      SaddleNWSE → 5
      SaddleNESW → 10
      DipNW → 14
      DipNE → 13
      DipSE → 11
      DipSW → 7

-- | One stretch of a column of a chunk, from the chunk's bottom up: a thickness in levels and either air or a
-- material with a shape. The thickness is a number that cannot be negative; a column whose stretches add up to
-- more than the chunk's 32 levels fails when the chunk is packed.
data Stretch m
  = AirStretch !Word
  | SolidStretch !Word m !GeneratedShape

-- ---------------------------------------------------------------------------
-- The made source

-- | What every untouched cell below a source's lowest level is.
data Below m
  = -- | This material, as a full block.
    BelowBlock m
  | -- | Air. It is one space, hidden until something known reaches it ("Hetoimasia.Terrain.Discovery").
    BelowAir
  deriving stock (Eq, Functor, Show)

-- | What a caller supplies to make a function source over its own material type @m@.
data GeneratorSpec m = GeneratorSpec
  { genMaterialName ∷ m → String
  -- ^ One total mapping from the material type to material identifiers, which the identifier rules of a recipe's materials govern.
  , genBelow ∷ Below m
  -- ^ What every cell below 'genLowest' is: one material as a full block, or air.
  , genLowest ∷ Integer
  -- ^ The lowest level where anything varies: below it every cell is what 'genBelow' states. Where that is air, it is at least 32
  -- levels above the lowest supported level, so a whole region lies below it.
  , genHighest ∷ Integer
  -- ^ The level at and above which every cell is air.
  , genSkyLevel ∷ Column → Integer
  -- ^ For a column, the level at and above which that column is air.
  , genChunk ∷ RegionCoord → Word8 → Word8 → [Stretch m]
  -- ^ For a chunk and one of its columns, given by its local x and y (0 to 15), the column's stretches from the chunk's bottom up.
  -- Packing applies it to the region once, and its 256 columns share the function that gives, so what they have in common can be
  -- built when it is applied to the region.
  }

-- | Why a function source was refused when made. Nothing partial is returned.
data GeneratedError
  = -- | More materials than 'maxAuthoredMaterials'; the field is that bound.
    GeneratedTooManyMaterials !Int
  | -- | The material at this position of the type's values has an invalid identifier.
    GeneratedInvalidMaterialId !Int !MaterialIdError
  | -- | The material at this position yields an identifier an earlier one yields.
    GeneratedDuplicateMaterialId !Int String
  | -- | The material of 'BelowBlock' is not one of the type's values: its @Enum@ position is outside the declared list.
    GeneratedBelowMaterialUnlisted
  | -- | A lowest level outside the supported levels.
    GeneratedLowestOutside !Integer
  | -- | A highest level outside the supported levels.
    GeneratedHighestOutside !Integer
  | -- | A lowest level above the highest: both.
    GeneratedLowestAboveHighest !Integer !Integer
  | -- | Air stated below a lowest level that is less than 32 levels above the lowest supported level.
    GeneratedNoRoomBelow !Integer
  deriving stock (Eq, Show)

-- | A chunk's stretch as the packing reads it: a material by its position in the declared list.
data RawStretch = RawAir !Word | RawSolid !Word !Int !ShapeKey

-- | A made function source. It holds the caller's two functions unevaluated.
data GeneratedSource s = GeneratedSource
  { gsMaterials ∷ ![MaterialId]
  , gsTable ∷ !(Array Int MaterialId)
  , gsBelow ∷ !Cell
  , gsBelowCode ∷ !Word16
  -- ^ What 'gsBelow' is as a packed chunk holds it: the below material's full block ('cellCode'), or 0 for air.
  , gsLowest ∷ !Int64
  , gsHighest ∷ !Int64
  , gsSky ∷ Column → Integer
  , gsChunk ∷ RegionCoord → Word8 → Word8 → [RawStretch]
  -- ^ Applied to a region once per packed chunk: the function it gives is that chunk's, shared by its 256 columns.
  }

type role GeneratedSource nominal

instance Show (GeneratedSource s) where
  show g = "GeneratedSource {materials = " <> show (length (gsMaterials g)) <> ", lowest = " <> show (gsLowest g) <> ", highest = " <> show (gsHighest g) <> "}"

-- | The declared materials: every value of the type, in the type's order.
generatedMaterialList ∷ GeneratedSource s → [MaterialId]
generatedMaterialList = gsMaterials

-- | The lowest level where anything varies.
generatedLowest ∷ GeneratedSource s → Integer
generatedLowest = toInteger . gsLowest

-- | The level at and above which every cell is air.
generatedHighest ∷ GeneratedSource s → Integer
generatedHighest = toInteger . gsHighest

-- | The function's own sky level of a column, as the function states it, whether or not it is inside the stated levels.
generatedSky ∷ GeneratedSource s → Column → Integer
generatedSky = gsSky

-- | Whether the source states air below its lowest level.
statesAir ∷ GeneratedSource s → Bool
statesAir g = gsBelowCode g == 0

-- | Whether a region lies wholly in the air stated below the lowest level: its top is not above that level. No chunk of such a
-- region is ever packed or asked for. Never so for a source that states a full block below.
whollyBelow ∷ GeneratedSource s → RegionCoord → Bool
whollyBelow g (RegionCoord _ _ rz) = statesAir g && toInteger rz * 32 + 32 <= generatedLowest g

-- | Make a function source, or the first refusal, and give it to the continuation under a brand of its own: a type @s@ that
-- the continuation cannot name, so what it makes with the source ('packChunk', 'holdChunk', 'holding') cannot be mixed with another
-- source's. See 'mkGenerated' for the refusals.
withGenerated ∷ (Bounded m, Enum m, NFData m) ⇒ GeneratorSpec m → (GeneratedError → r) → (∀ s. GeneratedSource s → r) → r
withGenerated spec refused made = either refused made (mkGenerated spec)

-- | Make a function source, or the first refusal. The materials are every value of @m@ from 'minBound' to 'maxBound', counted
-- before any is named, so a type with more than 4,095 values is refused without mapping them. The type's @Enum@ must number
-- its values consecutively. Neither the sky-level function nor the chunk function is called. The brand @s@ is the caller's to
-- choose here; "Hetoimasia.Terrain.Generated" offers only 'withGenerated', which chooses it fresh.
mkGenerated ∷ ∀ m s. (Bounded m, Enum m, NFData m) ⇒ GeneratorSpec m → Either GeneratedError (GeneratedSource s)
mkGenerated spec = do
  let values = take (maxAuthoredMaterials + 1) [minBound .. maxBound ∷ m]
  if length values > maxAuthoredMaterials then Left (GeneratedTooManyMaterials maxAuthoredMaterials) else pure ()
  identifiers ← identify (zip [0 ..] values)
  let count = length identifiers
      table = listArray (0, count - 1) identifiers
      position material = fromEnum material - fromEnum (minBound ∷ m)
      listed index = index >= 0 && index < count
  (below, belowCode) ← case genBelow spec of
    BelowAir → pure (Air, 0)
    BelowBlock material
      | listed (position material) → pure (CornerSolid (table ! position material) (keyCorner (generatedShapeKey FullBlock)), cellCode (position material) (generatedShapeKey FullBlock))
      | otherwise → Left GeneratedBelowMaterialUnlisted
  lowest ← level axisMaxValue GeneratedLowestOutside (genLowest spec)
  -- the highest level is an exclusive endpoint: one past the top supported level leaves the top level free to hold a solid
  highest ← level (axisMaxValue + 1) GeneratedHighestOutside (genHighest spec)
  if lowest > highest then Left (GeneratedLowestAboveHighest (genLowest spec) (genHighest spec)) else pure ()
  if belowCode == 0 && genLowest spec < axisMinValue + 32 then Left (GeneratedNoRoomBelow (genLowest spec)) else pure ()
  pure
    GeneratedSource
      { gsMaterials = identifiers
      , gsTable = table
      , gsBelow = below
      , gsBelowCode = belowCode
      , gsLowest = lowest
      , gsHighest = highest
      , gsSky = genSkyLevel spec
      , gsChunk = \region → let column = genChunk spec region in \x y → map (raw position) (column x y)
      }
  where
    identify = go Set.empty []
      where
        go _ acc [] = Right (reverse acc)
        go seen acc ((index, value) : rest) = do
          let text = genMaterialName spec value
          identifier ← either (Left . GeneratedInvalidMaterialId index) Right (mkMaterialId text)
          if Set.member identifier seen
            then Left (GeneratedDuplicateMaterialId index text)
            else go (Set.insert identifier seen) (identifier : acc) rest
    level top refuse value
      | value < axisMinValue || value > top = Left (refuse value)
      | otherwise = Right (fromInteger value ∷ Int64)
    raw position = \case
      AirStretch thickness → RawAir thickness
      SolidStretch thickness material shape → material `deepseq` RawSolid thickness (position material) (generatedShapeKey shape)

-- ---------------------------------------------------------------------------
-- Packed chunks

-- | One chunk's 256 columns as the runs of their stretches, with the chunk's region. The runs are the chunk function's answer
-- after the checks of 'packChunk'; air above a column's last stretch is a run of air. They cover all 32 levels of each column,
-- and adjacent runs hold different cells.
--
-- The runs are one unboxed byte array, every number little-endian, in three parts:
--
-- * bytes 0 to 1,023: for each column, by its index @localX * 16 + localY@, a 32-bit word whose bit @i@ is set when a run starts
--   at level @i@ of the chunk (bit 0 is always set);
-- * bytes 1,024 to 1,535: for each column, a 16-bit count of the runs of the columns before it, where its codes start;
-- * from byte 1,536: a 16-bit code for each run, column after column, each column's from its bottom up.
--
-- A code is 0 for air, and for a solid the material's position in the source's declared list times 16 plus its corner mask
-- (1 to 15): 4,095 materials fit 12 bits. A chunk holds no material identifier; a read decodes a code through the source's own
-- table, which every chunk of the source shares.
--
-- Its fields are unlifted, so its layout does not depend on optimization: the region's three coordinates are held in the
-- record itself, and the array is the record's one pointer, to the array's own heap object.
data PackedChunk s = PackedChunk Int64# Int64# Int64# ByteArray#

type role PackedChunk nominal

-- | A packed chunk of a region and its array.
packedChunk ∷ RegionCoord → ByteArray → PackedChunk s
packedChunk (RegionCoord (I64# x) (I64# y) (I64# z)) (ByteArray bytes) = PackedChunk x y z bytes

-- | The region a packed chunk is for.
chunkRegion ∷ PackedChunk s → RegionCoord
chunkRegion (PackedChunk x y z _) = RegionCoord (I64# x) (I64# y) (I64# z)

-- | A packed chunk's array.
chunkArray ∷ PackedChunk s → ByteArray
chunkArray (PackedChunk _ _ _ bytes) = ByteArray bytes

-- | The bytes of a chunk's array before its codes: the run starts and the code offsets of its 256 columns.
indexBytes ∷ Int
indexBytes = 256 * 4 + 256 * 2

-- | The bytes a chunk is charged beside its array's contents, eight bytes a word: the chunk record (a header, the array's pointer
-- and the region's three coordinates) and the array's own header and length, with the two words a profiling runtime adds to
-- each of the two headers, so the charge covers what a chunk keeps alive in either runtime.
chunkHeaderBytes ∷ Int
chunkHeaderBytes = 8 * (5 + 2 + 2 * 2)

-- | The bytes a packed chunk is accounted at: 'chunkHeaderBytes' and its array, whose @1,536 + 2 * runs@ bytes are held in whole
-- 8-byte words. It reads only the array's length. Everything the chunk alone keeps alive is inside it; the source's material
-- table, which its reads share, is not.
packedChunkBytes ∷ PackedChunk s → Int
packedChunkBytes (PackedChunk _ _ _ bytes) = chunkHeaderBytes + inWords (I# (sizeofByteArray# bytes))

-- | The largest charge of any chunk 'packChunk' accepts: one whose every column holds 32 runs.
maxPackedChunkBytes ∷ Int
maxPackedChunkBytes = chunkHeaderBytes + inWords (indexBytes + 2 * 256 * 32)

inWords ∷ Int → Int
inWords n = 8 * ((n + 7) `div` 8)

-- | The code of a solid cell: its material's position in the declared list and its shape.
cellCode ∷ Int → ShapeKey → Word16
cellCode position key = fromIntegral position `shiftL` 4 .|. fromIntegral (cornerMaskValue (keyCorner key))

-- | The cell of a code, through the source's table.
codeCell ∷ GeneratedSource s → Word16 → Cell
codeCell g code
  | code == 0 = Air
  | otherwise = CornerSolid (gsTable g ! fromIntegral (code `shiftR` 4)) (CornerMask (fromIntegral (code .&. 15)))

startsOf ∷ ByteArray → Int → Word32
startsOf (ByteArray bytes) (I# index) = W32# (indexWord32Array# bytes index)

word16At ∷ ByteArray → Int → Word16
word16At (ByteArray bytes) (I# index) = W16# (indexWord16Array# bytes index)

-- | Where a column's codes start, in 16-bit words from the start of the array.
codesOf ∷ ByteArray → Int → Int
codesOf bytes index = indexBytes `div` 2 + fromIntegral (word16At bytes (512 + index))

-- | The run of a column holding a level of the chunk (0 to 31): its first level, its exclusive end and its code. It reads the
-- column's run starts and one code.
runAt ∷ PackedChunk s → Int → Int → (Int, Int, Word16)
runAt chunk index local = (start, end, word16At bytes (codesOf bytes index + popCount upTo - 1))
  where
    bytes = chunkArray chunk
    starts = startsOf bytes index
    through = maxBound `shiftR` (31 - local) ∷ Word32
    upTo = starts .&. through
    later = starts .&. complement through
    start = 31 - countLeadingZeros upTo
    end = if later == 0 then 32 else countTrailingZeros later

-- | One column of a chunk, by its index @localX * 16 + localY@, as its runs from the bottom: each run's exclusive end, as an
-- offset from the chunk's bottom, and its cell. They cover all 32 levels, and adjacent runs hold different cells.
packedRuns ∷ GeneratedSource s → PackedChunk s → Int → [(Int, Cell)]
packedRuns g chunk index = go (clearBit (startsOf bytes index) 0) (codesOf bytes index)
  where
    bytes = chunkArray chunk
    -- one step a run: the lowest start left is where the run in hand ends
    go later at
      | later == 0 = [(32, codeAt at)]
      | otherwise = (countTrailingZeros later, codeAt at) : go (later .&. (later - 1)) (at + 1)
    codeAt at = codeCell g (word16At bytes at)

-- | The bytes of the largest array a chunk can have, every column holding 32 runs: the length of the work buffer 'packChunk'
-- writes a chunk into.
bufferBytes ∷ Int
bufferBytes = indexBytes + 2 * 256 * 32

-- | Finish a chunk: a new array of exactly the buffer's first @used@ bytes, copied from it. The buffer and the new array are
-- both live until the copy is done, and the buffer is garbage once this returns. The chunk is never the buffer shortened in
-- place: a large array keeps the memory it was allocated with when it is shortened, and 'packedChunkBytes', which reads the
-- array's length, would then cover less than the chunk keeps alive.
finishChunk ∷ MutableByteArray t → Int → ST t ByteArray
finishChunk (MutableByteArray buffer) (I# used) = ST $ \s → case newByteArray# used s of
  (# s1, array #) → case copyMutableByteArray# buffer 0# array 0# used s1 of
    s2 → case unsafeFreezeByteArray# array s2 of (# s3, frozen #) → (# s3, ByteArray frozen #)

newBytes ∷ Int → ST t (MutableByteArray t)
newBytes (I# n) = ST $ \s → case newByteArray# n s of (# s', array #) → (# s', MutableByteArray array #)

writeWord32 ∷ MutableByteArray t → Int → Word32 → ST t ()
writeWord32 (MutableByteArray array) (I# index) (W32# value) = ST $ \s → (# writeWord32Array# array index value s, () #)

writeWord16 ∷ MutableByteArray t → Int → Word16 → ST t ()
writeWord16 (MutableByteArray array) (I# index) (W16# value) = ST $ \s → (# writeWord16Array# array index value s, () #)

-- | The packed chunks a caller holds, by region.
newtype Chunks s = Chunks (Map RegionCoord (PackedChunk s))

type role Chunks nominal

-- | No chunk held.
noChunks ∷ Chunks s
noChunks = Chunks Map.empty

-- | Hold a packed chunk; a chunk already held for its region is replaced.
holdChunk ∷ PackedChunk s → Chunks s → Chunks s
holdChunk chunk (Chunks held) = Chunks (Map.insert (chunkRegion chunk) chunk held)

-- | The chunk held for a region, if one is.
heldChunk ∷ RegionCoord → Chunks s → Maybe (PackedChunk s)
heldChunk region (Chunks held) = Map.lookup region held

-- | Stop holding a region's chunk; nothing changes when none is held for it.
dropChunk ∷ RegionCoord → Chunks s → Chunks s
dropChunk region (Chunks held) = Chunks (Map.delete region held)

-- | The regions held, ascending.
heldRegions ∷ Chunks s → [RegionCoord]
heldRegions (Chunks held) = Map.keys held

-- | Why a chunk was not packed. Every failure but the first two names the column of the chunk, as a world column; a chunk that fails yields no cells.
data ChunkFailure
  = -- | The region lies outside the supported levels or columns.
    ChunkOutsideSupported !RegionCoord
  | -- | The region lies wholly below the lowest level, where the source states air: it has no chunk.
    ChunkWhollyBelow !RegionCoord
  | -- | The column's stretches pass the top of the chunk.
    StretchesPastTop !Column
  | -- | The column holds a solid at or above its sky level.
    SolidAboveSky !Column
  | -- | The column's answer contradicts the stated levels: anything below the lowest but what the source states there (the
    -- named material as a full block, or air), or a solid at or above the highest.
    ContradictsLevels !Column
  | -- | The column's sky level is outside the stated levels: below the lowest or above the highest.
    SkyOutsideLevels !Column
  | -- | A stretch names a material whose @Enum@ position is outside the declared list.
    MaterialUnlisted !Column
  deriving stock (Eq, Show)

-- | Whether a region names a chunk inside the supported levels and columns.
regionSupported ∷ RegionCoord → Bool
regionSupported (RegionCoord rx ry rz) = inside 16 rx && inside 16 ry && inside 32 rz
  where
    inside ∷ Integer → Int64 → Bool
    inside size r = toInteger r * size >= axisMinValue && toInteger r * size + size - 1 <= axisMaxValue

-- | Pack one chunk of a function source: call the chunk function for each of its 256 columns, in turn, and check each answer as
-- it is read. A column fails when its sky level is outside the stated levels, when its stretches pass the top of the chunk,
-- when it holds anything below the lowest level but what the source states there (the air above its last stretch included) or a
-- solid at or above the highest, and when it holds a solid at or above its sky level. The first failure is returned and no cell
-- of the chunk exists. Every value of the function's answer it visits is forced before a result returns, so an exception among
-- them surfaces at this call; it visits nothing after a failure, in the failing column or a later one.
--
-- A region outside the supported levels or columns is refused first, and then one 'whollyBelow' the lowest level, before either
-- of the game's functions is demanded. The
-- chunk function is applied to the region once, lazily: that one application is shared by the columns, and is first demanded
-- when packing reaches a column whose sky-level check passes, so a chunk that fails at its first column's sky level never
-- applies it.
--
-- Memory beside the game's own answer: packing writes the chunk into one work buffer as long as the largest array a chunk can
-- have ('bufferBytes', 17,920 bytes), driven by the walk of 'packColumn', whose state is a fixed number of words. Nothing else
-- is kept while the columns are walked: no column, run or stretch outlives its own step. When the last column is written the walk
-- is over, and 'finishChunk' copies the buffer's used part into a new array of exactly that length, the returned chunk's; the
-- buffer and that array are both live until the copy is done, and the buffer is garbage after it. Each of the two arrays is
-- at most 'maxPackedChunkBytes'. What the game's function allocates to give its answer is the game's.
packChunk ∷ GeneratedSource s → RegionCoord → Either ChunkFailure (PackedChunk s)
packChunk g region
  | not (regionSupported region) = Left (ChunkOutsideSupported region)
  | whollyBelow g region = Left (ChunkWhollyBelow region)
  | otherwise = runST $ do
      buffer ← newBytes bufferBytes
      walked ← packColumn g region chunkColumn buffer 0 0
      -- the walk is over here, and none of its state is live: the copy holds only the buffer and the new array
      case walked of
        Left failure → pure (Left failure)
        Right codes → do
          array ← finishChunk buffer (indexBytes + 2 * codes)
          let !chunk = packedChunk region array
          pure (Right chunk)
  where
    -- the caller's function for this region, applied once and lazily: a generator may build what its columns share when it is
    -- applied, and it is demanded only by the first column whose sky-level check passes
    chunkColumn = gsChunk g region

-- | The walk of 'packChunk' from the column of an index on, given how many codes the columns before it wrote: each column's sky
-- level is checked before its chunk answer is demanded, and each stretch is read, checked and written into the buffer before
-- the next is demanded. A column's codes are written as its runs start, then its run starts and where its codes start. It
-- returns the number of codes of the whole chunk, or the first failure, and visits nothing after a failure.
--
-- Its state is a fixed number of words, whatever the number of columns or of stretches a column holds: nine it carries from step
-- to step (the column's index, the codes before the column and the codes written, the column's levels covered, the end of its
-- last solid, its run starts, the code of its last run, its sky level, and the stretches still to read) and ten it reads (the
-- buffer, the source, the region's function, the region's two columns, the chunk's base level, the stated levels, the last
-- material and the code of what lies below). Those nineteen values of a word each are well within the 32 words (256 bytes) of a
-- load job's scratch frame, and are dead once the walk returns, before 'packChunk' finishes the chunk. A stretch is matched,
-- written and dropped in its own step, the value the source's adapter makes of it included, so a stretch of no thickness adds
-- nothing, however many a column holds. No list of columns, and no list, pair or boxed number for a run, is kept from one step
-- to the next. The levels are compared as 'Int64': a supported region's levels and the stated levels fit it.
packColumn ∷ ∀ s t. GeneratedSource s → RegionCoord → (Word8 → Word8 → [RawStretch]) → MutableByteArray t → Int → Int → ST t (Either ChunkFailure Int)
packColumn g (RegionCoord rx ry rz) chunkColumn buffer = column
  where
    !base = rz * 32
    !lowest = gsLowest g
    !highest = gsHighest g
    !lastMaterial = snd (bounds (gsTable g))
    !below = gsBelowCode g
    top = 32 ∷ Int
    level ∷ Int → Int64
    level offset = base + fromIntegral offset
    columnAt index = let (lx, ly) = index `divMod` 16 in Column (AxisCoord (rx * 16 + fromIntegral lx)) (AxisCoord (ry * 16 + fromIntegral ly))
    -- a column, by its index, whose codes start at code @first@: its sky level is checked before its stretches are demanded
    column ∷ Int → Int → ST t (Either ChunkFailure Int)
    column !index !first
      | index == 256 = pure (Right first)
      | otherwise = case gsSky g (columnAt index) of
          sky
            | sky < toInteger lowest || sky > toInteger highest → pure (Left (SkyOutsideLevels (columnAt index)))
            | otherwise →
                let (lx, ly) = index `divMod` 16
                 in stretches index first first 0 0 0 0 (fromInteger sky) (chunkColumn (fromIntegral lx) (fromIntegral ly))
    -- @at@ is the number of codes written; @offset@ the levels of the column covered; @solidTop@ the end of its last solid
    -- stretch (0 for none), which is its highest solid; @starts@ its run starts so far; @previous@ the code of its last run,
    -- which it has when @at > first@
    stretches ∷ Int → Int → Int → Int → Int → Word32 → Word16 → Int64 → [RawStretch] → ST t (Either ChunkFailure Int)
    stretches !index !first !at !offset !solidTop !starts !previous !sky = \case
      []
        -- Air above the last stretch is implied; it is a stretch too, as far as the levels below the lowest are concerned.
        | below /= 0 && offset < top && level offset < lowest → failed ContradictsLevels
        -- the one comparison with the sky level: no solid of the column ends above it if the highest does not
        | solidTop > 0 && level solidTop > sky → failed SolidAboveSky
        | offset == top || (at > first && previous == 0) → close at starts
        | otherwise → do
            writeCode 0
            close (at + 1) (setBit starts offset)
      stretch : rest → case stretch of
        RawAir thickness
          | thickness > fromIntegral (top - offset) → failed StretchesPastTop
          | thickness == 0 → stretches index first at offset solidTop starts previous sky rest
          | below /= 0 && level offset < lowest → failed ContradictsLevels
          | otherwise → run 0 (offset + fromIntegral thickness) solidTop rest
        RawSolid thickness position key
          | thickness > fromIntegral (top - offset) → failed StretchesPastTop
          | thickness == 0 → stretches index first at offset solidTop starts previous sky rest
          | position < 0 || position > lastMaterial → failed MaterialUnlisted
          | level offset < lowest && cellCode position key /= below → failed ContradictsLevels
          | level (offset + fromIntegral thickness) > highest → failed ContradictsLevels
          | otherwise → let end = offset + fromIntegral thickness in run (cellCode position key) end end rest
      where
        failed reason = pure (Left (reason (columnAt index)))
        writeCode = writeWord16 buffer (indexBytes `div` 2 + at)
        -- a stretch of a cell from @offset@ up to @end@: equal neighbours are one run, so it extends the run below when that
        -- holds the same cell, and otherwise starts a run, its code written at once
        run cell end solidTop' more
          | at > first && previous == cell = stretches index first at end solidTop' starts previous sky more
          | otherwise = do
              writeCode cell
              stretches index first (at + 1) end solidTop' (setBit starts offset) cell sky more
        -- the column's run starts and where its codes start; then the next column
        close codes starts' = do
          writeWord32 buffer index starts'
          writeWord16 buffer (512 + index) (fromIntegral first)
          column (index + 1) codes

-- ---------------------------------------------------------------------------
-- Reading

-- | Why a read over a function source cannot answer.
data GroundFailure
  = -- | The read needs this chunk and the caller does not hold it.
    ChunkNeeded !RegionCoord
  | -- | The read reached a level that depends on this column's sky level, and that sky level is outside the stated levels.
    SkyLevelOutside !Column
  deriving stock (Eq, Show)

-- | A function source together with the chunks its caller holds: what a read takes in place of a recipe's 'Source'.
data HeldSource s = HeldSource !(GeneratedSource s) !(Chunks s)

type role HeldSource nominal

-- | A held source whose reads take this sky level for every column, and never call the sky-level function. A read of one
-- column answers what it answers when the function gives that level for the column: the level is the caller's to have asked
-- once, for the one column it reads.
withSkyLevel ∷ Integer → HeldSource s → HeldSource s
withSkyLevel sky (HeldSource g chunks) = HeldSource g {gsSky = const sky} chunks

-- | A source whose sky-level function is replaced by the levels given for these columns: the function is never called. Any other
-- column answers a level below the lowest stated one, outside the stated levels, so a reader that comes to need it is stopped as at a
-- column no chunk can be packed for, and never given a level the caller did not ask.
withColumnSkies ∷ [(Column, Integer)] → GeneratedSource s → GeneratedSource s
withColumnSkies levels g = g {gsSky = \column → fromMaybe (toInteger (gsLowest g) - 1) (lookup column levels)}

-- | A held source whose reads take every column's ground between the stated levels from its held chunk, and never call the
-- sky-level function: a level below the lowest is what the source states there, one at or above the highest is air, and every
-- other level is the chunk's. For a column whose chunk is held that is the kernel's answer, because 'packChunk' refuses a chunk
-- with solid above a column's sky level or a sky level outside the stated levels, so a packed chunk holds air at and above
-- every column's sky level. It is 'withSkyLevel' at the stated highest, for a reader with no sky level of its own, such as a
-- load of many columns.
chunkGround ∷ HeldSource s → HeldSource s
chunkGround held@(HeldSource g _) = withSkyLevel (toInteger (gsHighest g)) held

-- | Held ground whose type does not name its source: a function source with the chunks its caller holds, for a value kept outside
-- the continuation of 'withGenerated'. The brand is hidden, not dropped: the chunks inside are still the source's own. Every one
-- is made by 'heldGround', so no read through it calls the sky-level function.
data HeldGround = ∀ s. HeldGround !(HeldSource s)

-- | The ground of a function source and the chunks its caller holds, read as 'chunkGround' reads: every column from its held chunk
-- and the stated levels alone.
heldGround ∷ GeneratedSource s → Chunks s → HeldGround
heldGround g chunks = HeldGround (chunkGround (HeldSource g chunks))

-- | The same ground read with this sky level for every column, as 'withSkyLevel' reads: a level at or above it is air and needs no
-- chunk. The level is the caller's promise. One outside the stated levels answers as a function that gives it would
-- ('SkyLevelOutside').
statedSky ∷ Integer → HeldGround → HeldGround
statedSky sky (HeldGround held) = HeldGround (withSkyLevel sky held)

-- | The lowest and the highest stated level of the ground: below the first every cell is what the source states there, and at and
-- above the second every cell is air.
heldGroundLevels ∷ HeldGround → (Integer, Integer)
heldGroundLevels (HeldGround (HeldSource g _)) = (generatedLowest g, generatedHighest g)

-- | Whether a read of the levels @[lo, hi)@ of a column shares a level with the stated levels, @[lowest, highest)@: only such a
-- read can reach a level whose answer depends on the column's sky level. Every other read, one wholly below the lowest level
-- or at and above the highest, or any read where the lowest level is the highest, is answered from the stated levels alone.
readsSky ∷ GeneratedSource s → Integer → Integer → Bool
readsSky g lo hi = max lo (toInteger (gsLowest g)) < min hi (toInteger (gsHighest g))

-- | The chunks a read of the levels @[lo, hi)@ of a column asks for, given that column's sky level inside the stated levels:
-- the regions of the levels it reads that are inside the stated levels and below the sky level, ascending. Below the lowest
-- level, at or above the highest and at or above the sky level a read is answered with no chunk.
askedChunks ∷ GeneratedSource s → Column → Integer → Integer → Integer → [RegionCoord]
askedChunks g (Column x y) sky lo hi
  | from >= to = []
  | otherwise = [RegionCoord rx ry (fromInteger rz) | rz ← [from `div` 32 .. (to - 1) `div` 32]]
  where
    from = max lo (toInteger (gsLowest g))
    to = minimum [hi, sky, toInteger (gsHighest g)]
    (rx, _) = splitAxis 16 x
    (ry, _) = splitAxis 16 y

-- | What one level of ground holds: a cell, or the failure that keeps it from being known.
data GroundCell = Got !Cell | Blocked !GroundFailure

-- | One column of a held source: where its chunks are and its sky level, which is the function's own answer and is read
-- only by a level between the stated levels.
data View s = View
  { viewGenerated ∷ !(GeneratedSource s)
  , viewChunks ∷ !(Chunks s)
  , viewColumn ∷ !Column
  , viewRegionX ∷ !Int64
  , viewRegionY ∷ !Int64
  , viewIndex ∷ !Int
  , viewSky ∷ Integer
  }

view ∷ HeldSource s → Column → View s
view (HeldSource g chunks) column@(Column (AxisCoord x) (AxisCoord y)) =
  View
    { viewGenerated = g
    , viewChunks = chunks
    , viewColumn = column
    , viewRegionX = rx
    , viewRegionY = ry
    , viewIndex = fromIntegral lx * 16 + fromIntegral ly
    , viewSky = gsSky g column
    }
  where
    (rx, lx) = splitAxis 16 (AxisCoord x)
    (ry, ly) = splitAxis 16 (AxisCoord y)

-- | The untouched ground around level @z@: @(lo, hi, ground)@ with @lo <= z < hi@, and the cells of that run all equal. Below the
-- lowest level, at or above the highest and at or above the sky level the run is answered without a chunk.
baseStep ∷ View s → Int64 → (Int64, Int64, GroundCell)
baseStep v z
  | z < lowest = (bottomLevel, lowest, Got (gsBelow g))
  | z >= highest = (highest, topExclusive, Got Air)
  | sky < toInteger lowest || sky > toInteger highest = (lowest, highest, Blocked (SkyLevelOutside (viewColumn v)))
  | z >= skyLevel = (skyLevel, topExclusive, Got Air)
  | otherwise = case Map.lookup region held of
      Nothing → (chunkBase, chunkBase + 32, Blocked (ChunkNeeded region))
      Just chunk →
        let (start, end, code) = runAt chunk (viewIndex v) local
         in (chunkBase + fromIntegral start, chunkBase + fromIntegral end, Got (codeCell g code))
  where
    g = viewGenerated v
    Chunks held = viewChunks v
    lowest = gsLowest g
    highest = gsHighest g
    sky = viewSky v
    skyLevel = fromInteger sky ∷ Int64
    regionZ = z `div` 32
    chunkBase = regionZ * 32
    region = RegionCoord (viewRegionX v) (viewRegionY v) regionZ
    local = fromIntegral (z - chunkBase) ∷ Int

-- | What a retained run makes of ground: it needs no base for air or an exact cell, nor for a mask that clears every corner.
resolve ∷ GroundCell → ChangeRun → GroundCell
resolve source = \case
  Tagged ReplaceAir → Got Air
  Tagged (ReplaceMask mask)
    | cornerMaskValue mask == 0 → Got Air
    | otherwise → case source of
        Got cell → Got (replacedCell cell (Tagged (ReplaceMask mask)))
        Blocked failure → Blocked failure
  Exact exact → Got exact

-- | One level of a column under the retained runs of a 'Replaced': the run of constant content around it, ending at the nearest
-- boundary of the ground and of the retained runs.
groundStep ∷ HeldSource s → Column → Changes → Int64 → (Int64, Int64, GroundCell)
groundStep held column changes = stepWith (view held column) (replacedSpan (replacedIn changes column))

stepWith ∷ View s → (Int64 → Span ChangeRun) → Int64 → (Int64, Int64, GroundCell)
stepWith v retained z = case spanValue r >>= independent of
  -- a retained run that fixes its own cell ends where it ends, whatever the ground under it
  Just cell → (spanLo r, spanHi r, Got cell)
  Nothing → (max blo (spanLo r), min bhi (spanHi r), maybe source (resolve source) (spanValue r))
  where
    (blo, bhi, source) = baseStep v z
    r = retained z

-- | The cell a retained run gives whatever the ground under it holds, if it is one that does not read the ground.
independent ∷ ChangeRun → Maybe Cell
independent = \case
  Tagged ReplaceAir → Just Air
  Tagged (ReplaceMask mask) | cornerMaskValue mask == 0 → Just Air
  Tagged (ReplaceMask _) → Nothing
  Exact exact → Just exact

answer ∷ GroundCell → Either GroundFailure Cell
answer = \case
  Got cell → Right cell
  Blocked failure → Left failure

-- | The cell at a tile's level.
groundCellAt ∷ HeldSource s → Changes → Column → Int64 → Either GroundFailure Cell
groundCellAt held changes column z = let (_, _, ground) = groundStep held column changes z in answer ground

-- | A run answer so far: ascending runs, ended by 'Done' or by the level that cannot be answered. Runs are produced one at a time.
-- The end of a run is not forced until it is read: a consumer that refuses a run at its first level, as one past the run limit,
-- never evaluates the levels after it.
data Stream = Done | Emit !Int64 Int64 !Cell Stream | Halt !GroundFailure

-- | Adjacent runs of one cell, joined. A run's head is known as soon as its first level is; where it ends is found only when it
-- is asked for.
coalesceStream ∷ Stream → Stream
coalesceStream = \case
  Emit a b c later → let (end, rest) = extend b c later in Emit a end c (coalesceStream rest)
  other → other
  where
    extend b c later = case later of
      Emit b' e c' rest | b == b' && c == c' → extend e c rest
      _ → (b, later)

-- | The coalesced runs covering @[lo, hi)@ of a column under a 'Changes', ascending.
groundRuns ∷ HeldSource s → Column → Changes → Int64 → Int64 → Stream
groundRuns held column changes lo hi = coalesceStream (go lo)
  where
    step = groundStep held column changes
    go z
      | z >= hi = Done
      | otherwise = case step z of
          (_, stop, Got cell) → let end = min stop hi in Emit z end cell (go end)
          (_, _, Blocked failure) → Halt failure

-- | A column's retained runs given as a list: ascending, disjoint, each used once.
type Retained = [(Int64, Int64, ChangeRun)]

-- | 'groundRuns' under retained runs given as a list instead of a 'Changes'.
groundRunsUnder ∷ HeldSource s → Column → Int64 → Int64 → Retained → Stream
groundRunsUnder held column lo hi = coalesceStream . go lo
  where
    v = view held column
    go z runs
      | z >= hi = Done
      | otherwise =
          let (_, stop, source) = baseStep v z
           in case dropWhile (\(_, end, _) → end <= z) runs of
                remaining@((from, to, run) : _)
                  | from <= z, Just cell ← independent run → emit z (min to hi) (Got cell) remaining
                  | from <= z → emit z (minimum [stop, to, hi]) (resolve source run) remaining
                  | otherwise → emit z (minimum [stop, from, hi]) source remaining
                [] → emit z (min stop hi) source []
    emit z end ground remaining = case ground of
      Got cell → Emit z end cell (go end remaining)
      Blocked failure → Halt failure

-- | The runs of a stream, or the failure that ended it.
streamList ∷ Stream → Either GroundFailure [(Int64, Int64, Cell)]
streamList = \case
  Done → Right []
  Halt failure → Left failure
  Emit a b c rest → ((a, b, c) :) <$> streamList rest

-- | The highest level holding a solid cell of @[bottom, ceiling)@, searched downward one run at a time from the ceiling.
highestWith ∷ (Int64 → (Int64, Int64, GroundCell)) → Int64 → Int64 → Either GroundFailure (Maybe (Int64, Cell))
highestWith step bottom = go
  where
    go top
      | top <= bottom = Right Nothing
      | otherwise =
          let z = top - 1
              (lo, _, ground) = step z
           in case ground of
                Blocked failure → Left failure
                Got Air → go lo
                Got cell → Right (Just (z, cell))

-- | The highest solid cell of a column under a 'Changes'.
groundHighest ∷ HeldSource s → Column → Changes → Either GroundFailure (Maybe (Int64, Cell))
groundHighest held column changes = highestWith (groundStep held column changes) bottomLevel topExclusive

-- | The highest solid cell of a column whose retained runs are a list, highest first (as
-- 'Hetoimasia.Terrain.Query.highestOccupiedOf' takes them), under an optional ceiling: levels at or above @Just ceiling@ that no
-- run covers are air. The walk starts at the ceiling and goes down, and answers at the first solid cell: it holds the run in
-- hand and the level it is at, reads the list no further than the run that settles the answer, and asks for the ground of a
-- part only when no part above it holds a solid cell, so a part that cannot be read (its chunk is not held) fails the answer only
-- when nothing higher settles it. Levels at and above the declared highest are air, and are not asked for.
groundHighestOf ∷ HeldSource s → Column → Maybe Int64 → [(Int64, Int64, ChangeRun)] → Either GroundFailure (Maybe (Int64, Cell))
groundHighestOf held column ceilingMay = go ceiling'
  where
    ceiling' = maybe topExclusive (min topExclusive) ceilingMay
    HeldSource generated _ = held
    plain = stepWith (view held column) (const (Span bottomLevel topExclusive Nothing))
    -- the ground of @[lo, top)@, none of it at or above the declared highest, which is air whatever is read
    between lo top = highestWith plain lo (min top (gsHighest generated))
    go !top = \case
      [] → between bottomLevel top
      (lo, hi, run) : rest → case between hi top of
        Right Nothing → case if hi > lo then within lo hi run else Right Nothing of
          -- a run that reaches the bottom level has nothing below it, so no run after it is looked at
          Right Nothing | lo <= bottomLevel → Right Nothing
          Right Nothing → go (min top lo) rest
          settled → settled
        settled → settled
    within lo hi = \case
      Tagged ReplaceAir → Right Nothing
      Tagged (ReplaceMask mask)
        | cornerMaskValue mask == 0 → Right Nothing
        | otherwise → do
            found ← between lo hi
            pure $ do
              (level, under) ← found
              -- generated ground decodes to air and corner solids only, so a nonzero tag keeps the level solid
              case maskedCell mask under of
                Air → Nothing
                cell → Just (level, cell)
      Exact exact → Right $ case exact of
        Air → Nothing
        CornerSolid _ mask | cornerMaskValue mask == 0 → Nothing
        _ → Just (hi - 1, exact)
