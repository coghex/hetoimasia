{-# LANGUAGE RoleAnnotations #-}

-- | The function source behind "Hetoimasia.Terrain.Generated": the made source, a packed chunk, and
-- every answer read from packed chunks the caller holds.
--
-- A 'GeneratedSource' is the game's chunk function and sky-level function with the stated levels
-- and the declared materials. Making one calls neither function. 'packChunk' is the only place the
-- chunk function runs: it walks each of a chunk's 256 columns once, checks what depends on the
-- computed answer as it goes, and returns every column as the runs of a 'PackedChunk', or the
-- first failure, naming its column. It forces the whole answer for the chunk before it returns, so
-- an exception the function throws surfaces there and never out of a packed chunk.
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
  , GeneratorSpec (..)
  , GeneratedError (..)
  , GeneratedSource
  , mkGenerated
  , withGenerated
  , generatedMaterialList
  , generatedLowest
  , generatedHighest

    -- * Packed chunks
  , PackedChunk
  , chunkRegion
  , ChunkFailure (..)
  , packChunk
  , Chunks
  , noChunks
  , holdChunk
  , heldRegions

    -- * Reading
  , GroundFailure (..)
  , HeldSource (..)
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
import Data.Array (Array, bounds, listArray, (!))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word8)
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

-- | What a caller supplies to make a function source over its own material type @m@.
data GeneratorSpec m = GeneratorSpec
  { genMaterialName ∷ m → String
  -- ^ One total mapping from the material type to material identifiers, which the identifier rules of a recipe's materials govern.
  , genBelowMaterial ∷ m
  -- ^ The one material every cell below 'genLowest' is, as a full block.
  , genLowest ∷ Integer
  -- ^ The lowest level where anything varies: below it every cell is 'genBelowMaterial'.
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
  | -- | The below-lowest material is not one of the type's values: its @Enum@ position is outside the declared list.
    GeneratedBelowMaterialUnlisted
  | -- | A lowest level outside the supported levels.
    GeneratedLowestOutside !Integer
  | -- | A highest level outside the supported levels.
    GeneratedHighestOutside !Integer
  | -- | A lowest level above the highest: both.
    GeneratedLowestAboveHighest !Integer !Integer
  deriving stock (Eq, Show)

-- | A chunk's stretch as the packing reads it: a material by its position in the declared list.
data RawStretch = RawAir !Word | RawSolid !Word !Int !ShapeKey

-- | A made function source. It holds the caller's two functions unevaluated.
data GeneratedSource s = GeneratedSource
  { gsMaterials ∷ ![MaterialId]
  , gsTable ∷ !(Array Int MaterialId)
  , gsBelow ∷ !Cell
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
  if listed (position (genBelowMaterial spec)) then pure () else Left GeneratedBelowMaterialUnlisted
  lowest ← level axisMaxValue GeneratedLowestOutside (genLowest spec)
  -- the highest level is an exclusive endpoint: one past the top supported level leaves the top level free to hold a solid
  highest ← level (axisMaxValue + 1) GeneratedHighestOutside (genHighest spec)
  if lowest > highest then Left (GeneratedLowestAboveHighest (genLowest spec) (genHighest spec)) else pure ()
  pure
    GeneratedSource
      { gsMaterials = identifiers
      , gsTable = table
      , gsBelow = CornerSolid (table ! position (genBelowMaterial spec)) (keyCorner (generatedShapeKey FullBlock))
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

-- | A column of a chunk as runs from its bottom: each run's exclusive end, as an offset from the chunk's bottom, and its
-- cell. The runs cover all 32 levels; adjacent runs hold different cells.
data Runs = NoRuns | Runs !Int !Cell !Runs

-- | One chunk's 256 columns as the runs of their stretches, with the chunk's region. The runs are the chunk function's answer
-- after the checks of 'packChunk'; air above a column's last stretch is a run of air.
data PackedChunk s = PackedChunk
  { chunkRegion ∷ !RegionCoord
  , chunkColumns ∷ !(Array Int Runs)
  }

type role PackedChunk nominal

-- | The packed chunks a caller holds, by region.
newtype Chunks s = Chunks (Map RegionCoord (PackedChunk s))

type role Chunks nominal

-- | No chunk held.
noChunks ∷ Chunks s
noChunks = Chunks Map.empty

-- | Hold a packed chunk; a chunk already held for its region is replaced.
holdChunk ∷ PackedChunk s → Chunks s → Chunks s
holdChunk chunk (Chunks held) = Chunks (Map.insert (chunkRegion chunk) chunk held)

-- | The regions held, ascending.
heldRegions ∷ Chunks s → [RegionCoord]
heldRegions (Chunks held) = Map.keys held

-- | Why a chunk was not packed. Every failure but the first two names the column of the chunk, as a world column; a chunk that fails yields no cells.
data ChunkFailure
  = -- | The region lies outside the supported levels or columns.
    ChunkOutsideSupported !RegionCoord
  | -- | The column's stretches pass the top of the chunk.
    StretchesPastTop !Column
  | -- | The column holds a solid at or above its sky level.
    SolidAboveSky !Column
  | -- | The column's answer contradicts the stated levels: anything but the named material as a full block below the lowest, or
    -- a solid at or above the highest.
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
-- when it holds anything but the named full block below the lowest level (the air above its last stretch included) or a solid
-- at or above the highest, and when it holds a solid at or above its sky level. The first failure is returned and no cell of the
-- chunk exists. The whole answer of the function for the chunk is forced before a result returns, so an exception it throws
-- surfaces at this call.
packChunk ∷ GeneratedSource s → RegionCoord → Either ChunkFailure (PackedChunk s)
packChunk g region@(RegionCoord rx ry rz)
  | not (regionSupported region) = Left (ChunkOutsideSupported region)
  | otherwise = columns 0 []
  where
    base = toInteger rz * 32
    -- the caller's function for this region, applied once: a generator may build what its columns share when it is applied
    chunkColumn = gsChunk g region
    columns ∷ Int → [Runs] → Either ChunkFailure (PackedChunk s)
    columns !index acc
      | index == 256 = Right $! PackedChunk region (listArray (0, 255) (reverse acc))
      | otherwise = do
          let (lx, ly) = index `divMod` 16
              column = Column (AxisCoord (rx * 16 + fromIntegral lx)) (AxisCoord (ry * 16 + fromIntegral ly))
          runs ← packColumn g base chunkColumn column (fromIntegral lx) (fromIntegral ly)
          columns (index + 1) (runs : acc)

packColumn ∷ GeneratedSource s → Integer → (Word8 → Word8 → [RawStretch]) → Column → Word8 → Word8 → Either ChunkFailure Runs
packColumn g base chunkColumn column lx ly
  | sky < lowest || sky > highest = Left (SkyOutsideLevels column)
  | otherwise = walk 0 0 [] (chunkColumn lx ly)
  where
    !sky = gsSky g column
    lowest = toInteger (gsLowest g)
    highest = toInteger (gsHighest g)
    table = gsTable g
    below = gsBelow g
    top = 32 ∷ Int
    -- @offset@ is the number of levels already covered, @solidTop@ the end of the last solid stretch (0 for none), which is the
    -- highest solid of the column; @acc@ the runs so far, newest first
    walk ∷ Int → Int → [(Int, Cell)] → [RawStretch] → Either ChunkFailure Runs
    walk !offset !solidTop acc [] = do
      -- Air above the last stretch is implied; it is a stretch too, as far as the levels below the lowest are concerned.
      if offset < top && base + toInteger offset < lowest then Left (ContradictsLevels column) else pure ()
      -- the one comparison with the sky level: no solid of the column ends above it if the highest does not
      if solidTop > 0 && base + toInteger solidTop > sky then Left (SolidAboveSky column) else pure ()
      pure $! finish (if offset < top then push top Air acc else acc)
    walk !offset !solidTop acc (stretch : rest) = case stretch of
      RawAir thickness
        | thickness > fromIntegral (top - offset) → Left (StretchesPastTop column)
        | thickness == 0 → walk offset solidTop acc rest
        | otherwise → do
            let end = offset + fromIntegral thickness
            if base + toInteger offset < lowest then Left (ContradictsLevels column) else pure ()
            walk end solidTop (push end Air acc) rest
      RawSolid thickness position key
        | thickness > fromIntegral (top - offset) → Left (StretchesPastTop column)
        | thickness == 0 → walk offset solidTop acc rest
        | position < 0 || position > snd (bounds table) → Left (MaterialUnlisted column)
        | otherwise → do
            let end = offset + fromIntegral thickness
                cell = CornerSolid (table ! position) (keyCorner key)
            if base + toInteger offset < lowest && cell /= below then Left (ContradictsLevels column) else pure ()
            if base + toInteger end > highest then Left (ContradictsLevels column) else pure ()
            walk end end (push end cell acc) rest
    -- Equal neighbours are one run.
    push end cell acc = case acc of
      (_, previous) : older | previous == cell → (end, cell) : older
      _ → (end, cell) : acc
    finish = foldl (\later (end, cell) → Runs end cell later) NoRuns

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
      Just chunk → runAt chunkBase (chunkColumns chunk ! viewIndex v)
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
    runAt chunkBottom = go 0
      where
        go start NoRuns = (chunkBottom + fromIntegral start, chunkBottom + 32, Got Air)
        go start (Runs end cell later)
          | local < end = (chunkBottom + fromIntegral start, chunkBottom + fromIntegral end, Got cell)
          | otherwise = go end later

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

-- | The highest solid cell of a column whose retained runs are a list (as 'Hetoimasia.Terrain.Query.highestOccupiedOf' takes
-- them), under an optional ceiling: levels at or above @Just ceiling@ that no run covers are air. A part that cannot be read
-- (its ground is not held) fails the answer only when no higher part holds a solid cell: a solid cell above it decides first, and
-- the ground below such a cell is not read. That keeps one small record per run passed, which the caller's own list already is.
groundHighestOf ∷ HeldSource s → Column → Maybe Int64 → [(Int64, Int64, ChangeRun)] → Either GroundFailure (Maybe (Int64, Cell))
groundHighestOf held column ceilingMay = go bottomLevel (Right Nothing)
  where
    ceiling' = maybe topExclusive (min topExclusive) ceilingMay
    v = view held column
    plain = stepWith v (const (Span bottomLevel topExclusive Nothing))
    between = highestWith plain
    -- the answer of a higher part, or of the lower ones when it holds nothing
    above higher lower = case higher of
      Right Nothing → lower
      _ → higher
    -- @found@ is the answer of everything below @from@, which no run reaches, and stays unread until a higher part leaves it
    -- needed: the ground of a part is read only if no part above it holds a solid cell, so a function is called only for a level
    -- the answer needs. What is kept of each run passed is one small record.
    HeldSource generated _ = held
    -- levels at and above the declared highest are air, whatever is read
    airFrom = gsHighest generated
    go !from found [] = above (between from (min ceiling' airFrom)) found
    go !from found ((lo, hi, run) : rest) =
      let start = max from lo
          next = max from hi
          top = min (min start ceiling') airFrom
          -- the ground between the last run and this one, read only if the answer comes to need it
          gapCanHoldGround = from < top
          inside = if hi > start then within start hi run else Right Nothing
       in case independent run of
            -- a run that fixes its own cells is read as it is passed: a solid in it settles all below, which is dropped unread
            Just _ → case inside of
              Right Nothing
                | gapCanHoldGround → go next (above (between from top) found) rest
                -- nothing here or below the run can add to the answer: it is passed on as it is
                | otherwise → go next found rest
              decided → go next decided rest
            Nothing
              | gapCanHoldGround → go next (above inside (above (between from top) found)) rest
              | otherwise → go next (above inside found) rest
    within lo hi = \case
      Tagged ReplaceAir → Right Nothing
      Tagged (ReplaceMask mask)
        | cornerMaskValue mask == 0 → Right Nothing
        | otherwise → do
            found ← between lo hi
            pure $ do
              (level, under) ← found
              (material, _) ← cellOccupant under
              Just (level, cornerCell material mask)
      Exact exact → Right $ case exact of
        Air → Nothing
        CornerSolid _ mask | cornerMaskValue mask == 0 → Nothing
        _ → Just (hi - 1, exact)
