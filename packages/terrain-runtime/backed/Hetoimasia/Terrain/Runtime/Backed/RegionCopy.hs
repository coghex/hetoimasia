-- | A regional terrain-and-knowledge snapshot (#690): an immutable value copied out of one committed
-- version of an arena's store, for a consumer that builds view data from it alone.
--
-- It holds the identities of that version (the arena incarnation, its content and knowledge
-- revisions, and the residency generation read in the same transaction that pinned it), its ground, and, for
-- each held region, two independent parts.
--
-- THE GROUND ('regionSnapshotGround') is the incarnation's immutable recipe (shared, never copied: an incarnation's
-- source never changes, so the incarnation is its identity); or, of an arena whose ground is a function, the source with
-- the packed chunk of each region copied that has a level between the stated levels: the very chunk the arena held when
-- the region was copied, shared with it, never packed again. A read of a copy calls neither of the game's functions, and
-- a chunk the arena lets go of stays alive in the copy.
--
-- * /terrain/: the replacement runs of the region's 256 columns, clipped to its 32 levels, each air, the
--   nonzero corner mask its levels keep, or one exact cell, exact corner contents included. With the source they answer every cell (a
--   level in an air run is air, a level in a mask run is the source's cell limited to that mask, a level in an
--   exact run is that cell whatever the source holds there, every other cell is the source's), and a consumer
--   reads them as packed 'Hetoimasia.Terrain.Changes.Changes' with 'regionChanges' or
--   one cell with 'regionCell'. A pristine region holds none. An exact cell is packed by the arena's
--   palette, which the snapshot shares as it shares the source: the palette of an incarnation never changes.
-- * /knowledge/: what #661's discovery model knows of every cell ('D.queryCell'), as the compressed
--   column runs of 'D.RegionKnowledge': a region whose answer is uniform is one class of one run.
--
-- Each part is 'PartReady' or 'PartUnavailable' (a page its build needed could not be read); an
-- unavailable part is never air, fog, undiscovered or the pristine source, and other regions are
-- unaffected. A region the snapshot does not hold is 'PartNotHeld'.
--
-- Both parts are kept packed in one short byte string each, so what a snapshot holds is accounted
-- object by object ('snapshotFootprint', an upper bound of its heap) and grows with the region's
-- runs and knowledge runs, never with its 8,192 cells.
--
-- State, ownership and lifetime: none here; the value is immutable. The service owns a snapshot's
-- charge and its release (see "Hetoimasia.Terrain.Runtime").
module Hetoimasia.Terrain.Runtime.Backed.RegionCopy
  ( -- * The value
    RegionSnapshot (..)
  , RegionGround (..)
  , RegionCopy (..)
  , RegionWork (..)
  , RegionPart (..)
  , regionSnapshotIncarnation
  , regionSnapshotContentRevision
  , regionSnapshotKnowledgeRevision
  , regionSnapshotGeneration
  , regionSnapshotGround
  , regionSnapshotRegions
  , regionTerrain
  , regionKnowledge
  , regionChanges
  , regionCell
  , regionCellKnowledge

    -- * Inspection
  , regionSnapshotWork
  , workColumnsRead
  , workRunsRead
  , workClasses
  , workPieces
  , workEvaluations
  , workPerLevelEvaluations

    -- * Packing
  , packTerrain
  , PackedTerrain (..)
  , packedTerrain
  , terrainBytes
  , unpackTerrain
  , walkTerrain
  , terrainCapacities
  , terrainRunBytes
  , exactTerrainRunBytes
  , gatheredRunBytes
  , packKnowledge
  , unpackKnowledge

    -- * What it holds
  , snapshotFootprint
  , snapshotHeaderBytes
  , regionEntryBytes
  , shortBytes
  , worstRegionBytes
  , worstExactRegionBytes
  , buildScratchBytes
  , regionReservation
  , generatedHeaderBytes
  , heldChunkBytes
  , worstGeneratedRegionBytes
  , generatedReservation
  ) where

import Control.Monad (guard)
import Control.Monad.ST (runST)
import Data.Bits (shiftL, shiftR, (.&.))
import Data.ByteString.Short (ShortByteString)
import qualified Data.ByteString.Short as SBS
import Data.Int (Int64)
import Data.List (sortOn)
import Data.STRef (modifySTRef', newSTRef, readSTRef)
import Data.Either (isRight)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), ZRange, mkZRange)
import Hetoimasia.Terrain.Changes (ChangeRun (..), Changes, Replacement (..), appendChangeRun, changeColumnBytes, finishChanges, newChangesBuilder, noRunSizes, replacementRunsMeetingLevels, runCapacities, sizeRun)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisFromInteger, axisValue, decomposeTile)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Discovery (bodyRetained)
import Hetoimasia.Terrain.Generated (Chunks, GeneratedSource, HeldGround, heldChunk, heldGround, heldRegions, maxPackedChunkBytes, packedChunkBytes)
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId, Revision)
import Hetoimasia.Terrain.Palette (Palette, mkPackedBits, packCell, packedBits, unpackCell)
import Hetoimasia.Terrain.Shape (cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Backed.Gather (GatherRun)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (cellOfLanes, cornerLanes)
import Hetoimasia.Terrain.Source (Source)

-- ---------------------------------------------------------------------------
-- The value

-- | An immutable regional snapshot, of a recipe's arena or of one whose ground is a function. The constructors are private
-- to the package: a client reads it through the functions below, which are never field labels, so it cannot be rewritten.
data RegionSnapshot
  = RegionSnapshot
      { rsArena ∷ !ArenaId
      , rsContent ∷ !Revision
      , rsKnowledge ∷ !Revision
      , rsGeneration ∷ !Word64
      , rsSource ∷ !Source
      , rsPalette ∷ !Palette
      , rsRegions ∷ !(Map RegionCoord RegionCopy)
      }
  | -- | The same of a function arena: its source, and the chunks of the copied regions under the source's one brand.
    ∀ s. GeneratedSnapshot
      { rsArena ∷ !ArenaId
      , rsContent ∷ !Revision
      , rsKnowledge ∷ !Revision
      , rsGeneration ∷ !Word64
      , rsGenerator ∷ !(GeneratedSource s)
      , rsChunks ∷ !(Chunks s)
      , rsPalette ∷ !Palette
      , rsRegions ∷ !(Map RegionCoord RegionCopy)
      }

-- | The ground a snapshot's regions are read over, with their changes ('regionChanges'): what a consumer gives
-- 'Hetoimasia.Terrain.Query.cellAt', or builds a draw input's ground from.
data RegionGround
  = -- | A recipe arena's immutable source, shared.
    RegionRecipe !Source
  | -- | A function arena's ground, held by the copy's own chunks. No read of it calls a function of the game.
    RegionHeld !HeldGround

-- | One held region's copied parts ('Nothing': unavailable) and the work its build did.
data RegionCopy = RegionCopy
  { rcTerrain ∷ !(Maybe ShortByteString)
  , rcKnowledge ∷ !(Maybe ShortByteString)
  , rcWork ∷ !RegionWork
  }

-- | The structural work one region's build did: the columns and removed runs it read (its own and
-- the 64 beside it), the column classes and pieces of its knowledge plan, the 'D.queryCell'
-- evaluations it ran, and how many of those were in pieces evaluated at every level. A build that ended before the plan
-- of the whole region was made counts none of the last four. Plain counts, for verification.
data RegionWork = RegionWork !Int !Int !Int !Int !Int !Int
  deriving stock (Eq, Show)

-- | What a snapshot says of one part of a region.
data RegionPart a
  = -- | The snapshot does not hold the region.
    PartNotHeld
  | -- | The part could not be read: never air, fog, undiscovered or the pristine source.
    PartUnavailable
  | PartReady !a
  deriving stock (Eq, Show, Functor)

regionSnapshotIncarnation ∷ RegionSnapshot → ArenaId
regionSnapshotIncarnation = rsArena

-- | The content revision of the one committed version the snapshot was read from.
regionSnapshotContentRevision ∷ RegionSnapshot → Revision
regionSnapshotContentRevision = rsContent

-- | The knowledge revision of that version.
regionSnapshotKnowledgeRevision ∷ RegionSnapshot → Revision
regionSnapshotKnowledgeRevision = rsKnowledge

-- | The arena's residency generation, read in the transaction that pinned that version.
regionSnapshotGeneration ∷ RegionSnapshot → Word64
regionSnapshotGeneration = rsGeneration

-- | The ground of the snapshot's regions: the incarnation's immutable recipe (shared, not copied; the incarnation is its
-- identity), or a function arena's ground held with the chunks of the copied regions.
regionSnapshotGround ∷ RegionSnapshot → RegionGround
regionSnapshotGround = \case
  RegionSnapshot {rsSource = source} → RegionRecipe source
  GeneratedSnapshot {rsGenerator = source, rsChunks = chunks} → RegionHeld (heldGround source chunks)

-- | The regions the snapshot holds, ascending.
regionSnapshotRegions ∷ RegionSnapshot → [RegionCoord]
regionSnapshotRegions = Map.keys . rsRegions

-- | A held region's replacement runs, @[lo, hi)@ in absolute levels, clipped to its 32 levels: each is air, a nonzero
-- corner mask of the source's own cell, or one exact cell, exact corner contents included ('ChangeRun'), as the arena's store holds them. A client that
-- inspects runs handles every kind, or reads a cell with 'regionCell'; a run of the air tag alone is what a removal-only
-- history holds.
regionTerrain ∷ RegionSnapshot → RegionCoord → RegionPart [(Column, ZRange, ChangeRun)]
regionTerrain snapshot region = case Map.lookup region (rsRegions snapshot) of
  Nothing → PartNotHeld
  Just copy → case rcTerrain copy of
    Nothing → PartUnavailable
    Just packed → maybe PartUnavailable PartReady (unpackTerrain (rsPalette snapshot) region packed)

-- | A held region's knowledge.
regionKnowledge ∷ RegionSnapshot → RegionCoord → RegionPart D.RegionKnowledge
regionKnowledge snapshot region = case Map.lookup region (rsRegions snapshot) of
  Nothing → PartNotHeld
  Just copy → case rcKnowledge copy of
    Nothing → PartUnavailable
    Just packed → maybe PartUnavailable PartReady (unpackKnowledge region packed)

-- | A held region's replacement runs as changes in their packed form: what a consumer of many of its cells reads them
-- from, with 'Hetoimasia.Terrain.Query.cellAt' and the snapshot's ground: 16 bytes an air run, 24 another and 32 a
-- column, and no node for either. They are written straight from the snapshot's packed bytes, one run decoded at a
-- time.
regionChanges ∷ RegionSnapshot → RegionCoord → RegionPart Changes
regionChanges snapshot region = terrainChanges snapshot region (const True)

-- | What a cell holds as of the snapshot: the ground's cell with the replacement run its level lies in
-- applied (air for an air run, the cell limited to its mask for a mask run, the run's own cell for an exact run), as
-- 'cellAt' answers at the copy's content revision. Only the cell's column is decoded to answer it. A copy of a function arena
-- holds every chunk its ready terrain parts need, so the read lacks none.
regionCell ∷ RegionSnapshot → TileCoord → RegionPart Cell
regionCell snapshot tile@(TileCoord x y _) =
  case terrainChanges snapshot (fst (decomposeTile tile)) (\(Column cx cy) → cx == x && cy == y) of
    PartReady changes → case regionSnapshotGround snapshot of
      RegionRecipe source → PartReady (cellAt source changes tile)
      RegionHeld held → either (const PartUnavailable) PartReady (cellAt held changes tile)
    PartUnavailable → PartUnavailable
    PartNotHeld → PartNotHeld

-- | The packed changes of the wanted columns of a held region's terrain part.
terrainChanges ∷ RegionSnapshot → RegionCoord → (Column → Bool) → RegionPart Changes
terrainChanges snapshot region wanted = case Map.lookup region (rsRegions snapshot) of
  Nothing → PartNotHeld
  Just copy → maybe PartUnavailable PartReady (rcTerrain copy >>= packTerrainChanges (rsPalette snapshot) region wanted)

-- | The capacities a conversion of a packed terrain part's wanted columns asks its builder for, columns, air runs and
-- other runs: one walk of its bytes counts what the arrays must hold, with records that touch under one value joined as
-- the writer joins them. 'Nothing' for bytes that are no terrain part.
terrainCapacities ∷ Palette → RegionCoord → (Column → Bool) → ShortByteString → Maybe (Int, Int, Int)
terrainCapacities palette region wanted packed = runST $ do
  sizes ← newSTRef noRunSizes
  sized ← walkTerrain palette region wanted (\column range run → True <$ modifySTRef' sizes (\held → sizeRun held column range run)) packed
  if sized then Just . runCapacities <$> readSTRef sizes else pure Nothing

-- | The wanted columns of a packed terrain part as packed changes, written by a second walk into arrays of
-- 'terrainCapacities'. 'Nothing' for bytes that are no terrain part.
packTerrainChanges ∷ Palette → RegionCoord → (Column → Bool) → ShortByteString → Maybe Changes
packTerrainChanges palette region wanted packed = do
  (columns, air, others) ← terrainCapacities palette region wanted packed
  runST $
    newChangesBuilder palette columns air others >>= \case
      Left _ → pure Nothing
      Right builder → do
        walked ← walkTerrain palette region wanted (\column range run → isRight <$> appendChangeRun builder column range run) packed
        if walked then either (const Nothing) Just <$> finishChanges builder else pure Nothing

-- | What is known of a cell as of the snapshot.
regionCellKnowledge ∷ RegionSnapshot → TileCoord → RegionPart D.CellKnowledge
regionCellKnowledge snapshot tile = case regionKnowledge snapshot (fst (decomposeTile tile)) of
  PartNotHeld → PartNotHeld
  PartUnavailable → PartUnavailable
  PartReady rk → maybe PartUnavailable PartReady (D.regionKnowledgeAt rk tile)

-- ---------------------------------------------------------------------------
-- Inspection

-- | The structural work a held region's build did.
regionSnapshotWork ∷ RegionSnapshot → RegionCoord → Maybe RegionWork
regionSnapshotWork snapshot region = rcWork <$> Map.lookup region (rsRegions snapshot)

workColumnsRead, workRunsRead, workClasses, workPieces, workEvaluations, workPerLevelEvaluations ∷ RegionWork → Int
workColumnsRead (RegionWork n _ _ _ _ _) = n
workRunsRead (RegionWork _ n _ _ _ _) = n
workClasses (RegionWork _ _ n _ _ _) = n
workPieces (RegionWork _ _ _ n _ _) = n
workEvaluations (RegionWork _ _ _ _ n _) = n
workPerLevelEvaluations (RegionWork _ _ _ _ _ n) = n

-- ---------------------------------------------------------------------------
-- Packing

-- | Pack a region's replacement runs (the runs of its own columns, @[lo, hi)@, as read over its levels
-- and one beyond) clipped to its 32 levels: for each column with a run, ascending by its local index
-- @y * 16 + x@, the index, the count and each run's ends relative to the region's floor and its tag (0
-- for air, a corner mask 1 to 15, 16 for an exact cell, followed by that cell's three palette bytes, or 17 for exact corner
-- contents, followed by their four lanes in eight big-endian bytes, the word the store writes for them). A run that
-- only names a void changes no cell and is not packed. A column holds at most 32 runs, one for each level, so at most
-- 'terrainRunBytes' each, or 'exactTerrainRunBytes' where cells may hold exact corner contents. A run that names a material the palette does not assign has no packed form and is left out
-- of the copy's bytes as 'Nothing'.
packTerrain ∷ Palette → RegionCoord → [GatherRun] → Maybe ShortByteString
packTerrain palette region runs = do
  entries ← traverse (\(index, column) → (,) index <$> traverse entryOf column) (Map.toAscList byColumn)
  Just (SBS.pack (concat [fromIntegral index : fromIntegral (length column) : concat column | (index, column) ← entries, not (null column)]))
  where
    (x0, y0, z0) = origin region
    byColumn =
      Map.map (sortOn (\(lo, _, _) → lo)) . Map.fromListWith (<>) $
        [ (localIndex, [(max z0 lo, min (z0 + 32) hi, kept)])
        | (Column x y, lo, hi, body) ← runs
        , Just kept ← [bodyRetained body]
        , let cx = axisValue x - x0
              cy = axisValue y - y0
              localIndex = cy * 16 + cx
        , cx >= 0 && cx < 16 && cy >= 0 && cy < 16
        , hi > z0 && lo < z0 + 32
        ]
    entryOf (lo, hi, kept) = (\payload → [fromIntegral (lo - z0), fromIntegral (hi - z0)] <> payload) <$> payloadOf kept
    payloadOf = \case
      Tagged ReplaceAir → Just [0]
      Tagged (ReplaceMask mask) → Just [fromIntegral (cornerMaskValue mask)]
      Exact (CornerExact contents) → (\lanes → lanesTag : [fromIntegral (lanes `shiftR` at) | at ← [56, 48 .. 0]]) <$> cornerLanes palette contents
      Exact cell → case packCell palette cell of
        Right packed | cell /= Air → let w = packedBits packed in Just [exactTag, fromIntegral (w `shiftR` 16), fromIntegral (w `shiftR` 8), fromIntegral w]
        _ → Nothing

-- | A region's terrain part as a build holds it between its reads: strict by type. 'TerrainPacked' holds the bytes as a strict field, so a value of
-- this type exists only with its bytes evaluated, and no encoding list or suspended computation hangs behind it.
data PackedTerrain = TerrainUnavailable | TerrainPacked !ShortByteString

-- | 'packTerrain' as the strict type: the bytes are evaluated when the constructor is.
packedTerrain ∷ Palette → RegionCoord → [GatherRun] → PackedTerrain
packedTerrain palette region runs = case packTerrain palette region runs of
  Nothing → TerrainUnavailable
  Just bytes → TerrainPacked bytes

-- | The part a copy holds.
terrainBytes ∷ PackedTerrain → Maybe ShortByteString
terrainBytes = \case
  TerrainUnavailable → Nothing
  TerrainPacked bytes → Just bytes

-- | The tag byte of an exact run in a packed terrain part: past every mask.
exactTag ∷ Word8
exactTag = 16

-- | The tag byte of a run of exact corner contents in a packed terrain part.
lanesTag ∷ Word8
lanesTag = 17

-- | The bytes one packed run takes, by its tag.
runBytesOf ∷ Word8 → Int
runBytesOf tag
  | tag == exactTag = terrainRunBytes
  | tag == lanesTag = exactTerrainRunBytes
  | otherwise = 3

-- | The most bytes one packed run of an ordinary cell takes: its two ends, the tag and the three bytes of an exact cell.
terrainRunBytes ∷ Int
terrainRunBytes = 6

-- | The most bytes one packed run takes at all: its two ends, the tag and the eight bytes of exact corner contents.
exactTerrainRunBytes ∷ Int
exactTerrainRunBytes = 11

-- | The replacement runs a packed terrain part holds, in absolute levels; 'Nothing' for bytes that do not
-- describe a region's runs (a truncated column or run, a tag that is neither a mask, air, an exact cell nor exact
-- corner contents, an exact cell that is not a canonical solid of a material the palette assigns, lanes that name one it does not or
-- are of a cell with another form, or a run that is empty or ends outside the region's 32 levels).
unpackTerrain ∷ Palette → RegionCoord → ShortByteString → Maybe [(Column, ZRange, ChangeRun)]
unpackTerrain palette region packed = runST $ do
  found ← newSTRef []
  walked ← walkTerrain palette region (const True) (\column range run → True <$ modifySTRef' found ((column, range, run) :)) packed
  if walked then Just . reverse <$> readSTRef found else pure Nothing

-- | Visit the runs of the wanted columns of a terrain part in order, decoding one at a time, until the visitor answers
-- 'False'. 'False' when it did, or for bytes that are no terrain part.
walkTerrain ∷ Monad m ⇒ Palette → RegionCoord → (Column → Bool) → (Column → ZRange → ChangeRun → m Bool) → ShortByteString → m Bool
walkTerrain palette region wanted visit packed = columnAt 0
  where
    len = SBS.length packed
    (_, _, z0) = origin region
    columnAt off
      | off == len = pure True
      | off + 2 > len = pure False
      | otherwise = case columnIndexed region (SBS.index packed off) of
          Nothing → pure False
          Just column → runAt column (wanted column) (fromIntegral (SBS.index packed (off + 1))) (off + 2)
    runAt _ _ 0 off = columnAt off
    runAt column keep n off
      | off + 3 > len || next > len = pure False
      | otherwise =
          let rest = runAt column keep (n - 1 ∷ Int) next
           in if not keep
                then rest
                else case decodeRun off of
                  Nothing → pure False
                  Just (range, run) → visit column range run >>= \more → if more then rest else pure False
      where
        next = off + runBytesOf (SBS.index packed (off + 2))
    decodeRun off = do
      let lo = SBS.index packed off
          hi = SBS.index packed (off + 1)
          byte k = fromIntegral (SBS.index packed (off + k))
      guard (lo < hi && hi <= 32)
      range ← either (const Nothing) Just (mkZRange (toInteger (z0 + fromIntegral lo)) (toInteger (z0 + fromIntegral hi)))
      retained ← case SBS.index packed (off + 2) of
        0 → Just (Tagged ReplaceAir)
        t
          | t == exactTag → do
              bits ← either (const Nothing) Just (mkPackedBits ((byte 3 `shiftL` 16) + (byte 4 `shiftL` 8) + byte 5))
              cell ← either (const Nothing) Just (unpackCell palette bits)
              if cell == Air then Nothing else Just (Exact cell)
          | t == lanesTag → Exact <$> cellOfLanes palette (foldl' (\acc k → (acc `shiftL` 8) + fromIntegral (SBS.index packed (off + k))) 0 [3 .. 10])
          | otherwise → Tagged . ReplaceMask <$> either (const Nothing) Just (mkCornerMask (fromIntegral t))
      pure (range, retained)

-- | The column a part's index byte names: @16 * y + x@ within its region.
columnIndexed ∷ RegionCoord → Word8 → Maybe Column
columnIndexed region index = columnOf (x0 + cx) (y0 + cy)
  where
    (x0, y0, _) = origin region
    (cy, cx) = fromIntegral index `divMod` 16

-- | Pack a region's knowledge: the number of classes (two bytes), then each class's run count and each
-- run's first level relative to the region's floor and its knowledge's code, then (only when there is
-- more than one class) the class of each of the 256 columns.
packKnowledge ∷ D.RegionKnowledge → ShortByteString
packKnowledge rk =
  SBS.pack $
    [fromIntegral (count `shiftR` 8), fromIntegral (count .&. 0xff)]
      <> concat [fromIntegral (length runs) : concat [[fromIntegral (lo - z0), code k] | (lo, _, k) ← runs] | runs ← classes]
      <> map fromIntegral (D.regionKnowledgeColumns rk)
  where
    classes = D.regionKnowledgeClasses rk
    count = length classes
    (_, _, z0) = origin (D.regionKnowledgeRegion rk)

-- | The knowledge a packed part holds; 'Nothing' for bytes that do not describe a region's knowledge.
unpackKnowledge ∷ RegionCoord → ShortByteString → Maybe D.RegionKnowledge
unpackKnowledge region packed = case SBS.unpack packed of
  hi : lo : rest → do
    let count = (fromIntegral hi `shiftL` 8) + fromIntegral lo ∷ Int
    (classes, columns) ← classesOf count rest
    D.mkRegionKnowledge region classes (map fromIntegral columns)
  _ → Nothing
  where
    (_, _, z0) = origin region
    classesOf 0 rest = Just ([], rest)
    classesOf n (runCount : rest) = do
      let (body, more) = splitAt (2 * fromIntegral runCount) rest
      starts ← traverse (\(a, c) → (,) (z0 + fromIntegral a) <$> decode c) (pairs body)
      let ends = drop 1 (map fst starts) <> [z0 + 32]
          runs = [(a, b, k) | ((a, k), b) ← zip starts ends]
      (others, final) ← classesOf (n - 1 ∷ Int) more
      pure (runs : others, final)
    classesOf _ [] = Nothing
    pairs (a : b : rest) = (a, b) : pairs rest
    pairs _ = []

-- | A cell's knowledge as one byte: its solid's code times three plus its void's.
code ∷ D.CellKnowledge → Word8
code (D.CellKnowledge solid void) =
  3 * (case solid of D.NoSolid → 0; D.SolidKnown → 1; D.SolidUnknown → 2)
    + (case void of D.NoVoidHere → 0; D.VoidKnown → 1; D.VoidUnknown → 2)

decode ∷ Word8 → Maybe D.CellKnowledge
decode c
  | c > 8 = Nothing
  | otherwise =
      D.CellKnowledge
        <$> lookup (c `div` 3) [(0, D.NoSolid), (1, D.SolidKnown), (2, D.SolidUnknown)]
        <*> lookup (c `mod` 3) [(0, D.NoVoidHere), (1, D.VoidKnown), (2, D.VoidUnknown)]

-- ---------------------------------------------------------------------------
-- What it holds

-- | The accounted bytes a snapshot holds: its record and, for each held region, its entry and its
-- packed parts; and, of a function arena, the accounted bytes of each chunk it holds ('packedChunkBytes') and the bytes that
-- hold it ('heldChunkBytes'). The source (a recipe, or the generator's own value) is the incarnation's, shared, and not counted.
--
-- The figure names every heap object of the copied value as GHC 9.14.1 lays it out on a 64-bit
-- machine, optimised as every local package is built (strict fields of one word unpacked): an object
-- is a one-word header and its payload, a word for each pointer or unpacked word, and a byte array's
-- payload is rounded up to a word. It is an upper bound of what a walk of the evaluated value's heap
-- measures, the source left out: a part that is unavailable is charged as a ready one's box, and the
-- identity fields are charged as boxes of their own as well as the record's words.
snapshotFootprint ∷ RegionSnapshot → Word64
snapshotFootprint snapshot =
  groundBytes
    + sum [regionEntryBytes + maybe 0 (shortBytes . SBS.length) (rcTerrain c) + maybe 0 (shortBytes . SBS.length) (rcKnowledge c) | c ← Map.elems (rsRegions snapshot)]
  where
    groundBytes = case snapshot of
      RegionSnapshot {} → snapshotHeaderBytes
      GeneratedSnapshot {rsChunks = chunks} →
        generatedHeaderBytes + sum [heldChunkBytes + maybe 0 (fromIntegral . packedChunkBytes) (heldChunk region chunks) | region ← heldRegions chunks]

-- | One word.
wordBytes ∷ Word64
wordBytes = 8

-- | A heap object: its header word and its payload of @n@ words.
objectBytes ∷ Word64 → Word64
objectBytes n = wordBytes * (1 + n)

-- | The snapshot's own objects: its record (the arena, the two revisions and the generation as a word
-- each, the source and the region map as pointers: 56), each of the four identities as a box of its
-- own (16 each: 64) and the map's empty leaf, a static object of a header alone (8).
snapshotHeaderBytes ∷ Word64
snapshotHeaderBytes = objectBytes 6 + 4 * objectBytes 1 + objectBytes 0

-- | The same of a function arena's: its record (the generator and the chunks' map as pointers in the source's place: 8 more) and
-- the empty leaf of the chunks' map, a static object (8). The map itself has no object of its own: its name is a type's alone.
generatedHeaderBytes ∷ Word64
generatedHeaderBytes = snapshotHeaderBytes + wordBytes + objectBytes 0

-- | What holds one chunk in a copy, the chunk apart: its node in the chunks' map (the size as a word, the key, the chunk and the two
-- subtrees: 48) and its key (three coordinates as a word each: 32). The chunk's own record and array are in its accounted bytes.
heldChunkBytes ∷ Word64
heldChunkBytes = objectBytes 5 + objectBytes 3

-- | One held region's entry, its parts' contents apart: its node in the map (the size as a word, the
-- key, the value and the two subtrees: 48), its key (three coordinates as a word each: 32), its copy
-- record (two parts and the work record as pointers: 32), the 'Just' box of each part (16 each: 32)
-- and its work record (six counts as a word each: 56).
regionEntryBytes ∷ Word64
regionEntryBytes = objectBytes 5 + objectBytes 3 + objectBytes 3 + 2 * objectBytes 1 + objectBytes 6

-- | A packed part of @n@ bytes: the short byte string's boxed array (a pointer: 16) and the array
-- itself, a header and its size (16) and the payload rounded up to a word.
shortBytes ∷ Int → Word64
shortBytes n = objectBytes 1 + objectBytes 1 + wordBytes * ((fromIntegral n + 7) `div` 8)

-- | The most one held region of ordinary cells can hold: its entry, a terrain part of 256 columns each with the most runs
-- 32 levels can hold (32: runs of different values may alternate at every level), 'terrainRunBytes' each, and a
-- knowledge part of 256 distinct classes each of 32 runs with the column map.
worstRegionBytes ∷ Word64
worstRegionBytes = worstRegionOf terrainRunBytes

-- | The same where cells may hold exact corner contents: every one of the 8,192 runs at 'exactTerrainRunBytes'.
worstExactRegionBytes ∷ Word64
worstExactRegionBytes = worstRegionOf exactTerrainRunBytes

worstRegionOf ∷ Int → Word64
worstRegionOf runBytes = regionEntryBytes + shortBytes (256 * (2 + runBytes * 32)) + shortBytes (2 + 256 * (1 + 2 * 32) + 256)

-- | What the build keeps of one gathered run while it runs, at the package's accounted figures: the run packed in what its read keeps (24 bytes) and the
-- same run decoded in the map of its plan (a cons cell of 24, a triple of 32, the run value of 24 and an exact body of 40, or 64 with exact corner
-- contents, the materials the palette's own and shared): 168, held to 256.
gatheredRunBytes ∷ Word64
gatheredRunBytes = 256

-- | What one region's build keeps while it runs, at the package's accounted figures: the runs its two reads keep and
-- the same runs indexed for its plan (320 columns over 34 levels each, a run a level at the most, 'gatheredRunBytes' each
-- and a column's entry), its plan's pieces (256 classes of at most 34) and its tiles and their answers (8,192 of each at
-- most).
buildScratchBytes ∷ Word64
buildScratchBytes = runsBytes + pieceBytes + tileBytes
  where
    columns = 320
    runsBytes = columns * fromIntegral (replacementRunsMeetingLevels (34 ∷ Int)) * gatheredRunBytes + columns * fromIntegral changeColumnBytes
    pieceBytes = 256 * 34 * 16
    tileBytes = 8192 * (32 + 16)

-- | What admission reserves for a snapshot of @n@ regions: its record, the most each region can hold
-- and one region's build scratch. At settlement the charge becomes the snapshot's exact footprint.
regionReservation ∷ Int → Word64
regionReservation n = snapshotHeaderBytes + fromIntegral n * worstRegionBytes + buildScratchBytes

-- | The most one copied region of a function arena can hold: 'worstRegionBytes', or 'worstExactRegionBytes' of an arena that accepts exact
-- corner contents, the largest chunk and what holds it.
worstGeneratedRegionBytes ∷ ExactCorners → Word64
worstGeneratedRegionBytes exact = region + fromIntegral maxPackedChunkBytes + heldChunkBytes
  where
    region = case exact of
      RefuseExactCorners → worstRegionBytes
      AcceptExactCorners → worstExactRegionBytes

-- | 'regionReservation' for a snapshot of @n@ regions of a function arena: its record, the most each region can hold with its chunk, and
-- one region's build scratch, which is the same whichever cells the arena accepts ('gatheredRunBytes').
generatedReservation ∷ ExactCorners → Int → Word64
generatedReservation exact n = generatedHeaderBytes + fromIntegral n * worstGeneratedRegionBytes exact + buildScratchBytes

-- ---------------------------------------------------------------------------
-- Helpers

origin ∷ RegionCoord → (Int64, Int64, Int64)
origin (RegionCoord rx ry rz) = (rx * 16, ry * 16, rz * 32)

columnOf ∷ Int64 → Int64 → Maybe Column
columnOf x y = case (axisFromInteger (toInteger x), axisFromInteger (toInteger y)) of
  (Right ax, Right ay) → Just (Column ax ay)
  _ → Nothing
