{-# LANGUAGE DataKinds #-}

-- | Small labelled generator functions for the function-source examples, and the helpers that read them.
--
-- Every function here is a pure description of ground in a few lines, and every value an example asserts is stated beside the
-- function that makes it (its @…At@ function), never read back from a recipe.
module Test.Terrain.GeneratedFixtures
  ( -- * Materials
    Mat (..)
  , Wide (..)
  , matName
  , solid
  , stone15

    -- * Generators
  , Gen (..)
  , flat
  , shaped
  , features
  , tall
  , tallOpen
  , allAir
  , forbidding
  , solidRock
  , irregular
  , irregularSky
  , irregularGround

    -- * Packed chunks of the examples
  , Fixture (..)
  , onFixture
  , fixtureOf
  , manyRuns
  , packedFixtures

    -- * Ground stated cell by cell
  , Spot
  , rock
  , air
  , shapeGen
  , cellGen
  , GroundRecord
  , layered
  , layeredCell
  , layeredSky
  , shapeOfMask
  , carved
  , spotCell

    -- * Making and holding
  , specOf
  , withSource
  , made
  , onHeld
  , pack
  , holdAll
  , heldOf
  , regionOf

    -- * Checked values
  , must
  , tile
  , col
  , rng
  , runsOf
  , cellsToRuns
  ) where

import Control.DeepSeq (NFData (..))
import Data.Kind (Type)
import Data.List.NonEmpty (group)
import qualified Data.List.NonEmpty as NonEmpty
import Data.Maybe (isNothing, listToMaybe)
import Data.Proxy (Proxy (..))
import Data.Word (Word8)
import GHC.TypeLits (KnownNat, Nat, natVal)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Generated
import Hetoimasia.Terrain.Query (Run (..))
import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner, mkCornerMask)

-- | The game's own material type of the examples.
data Mat = Stone | Dirt | Grass | Moss
  deriving stock (Eq, Show, Bounded, Enum)

instance NFData Mat where
  rnf material = material `seq` ()

-- | The mapping a game supplies: one identifier per material.
matName ∷ Mat → String
matName = \case
  Stone → "stone"
  Dirt → "dirt"
  Grass → "grass"
  Moss → "moss"

-- | A material type of exactly @n@ values, for the bound on the number of materials.
newtype Wide (n ∷ Nat) = Wide Int
  deriving stock (Eq, Show)

instance KnownNat n ⇒ Bounded (Wide n) where
  minBound = Wide 0
  maxBound = Wide (fromIntegral (natVal (Proxy ∷ Proxy n)) - 1)

instance NFData (Wide n) where
  rnf (Wide i) = rnf i

instance Enum (Wide n) where
  toEnum = Wide
  fromEnum (Wide i) = i

-- | A checked value, or the failure of the example.
must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = must (tileCoord x y z)

col ∷ Integer → Integer → Column
col x y = must (mkColumn x y)

rng ∷ Integer → Integer → ZRange
rng lo hi = must (mkZRange lo hi)

-- | A solid cell of a named material and a corner mask.
solid ∷ String → Int → Cell
solid name mask = CornerSolid (must (mkMaterialId name)) (must (mkCornerMask mask))

-- | The full block of the named material below the lowest level of the examples.
stone15 ∷ Cell
stone15 = solid "stone" 15

-- | A generator of the examples: the source's stated levels, its function, and the ground it describes at a column.
data Gen = Gen
  { gName ∷ String
  , gSpec ∷ GeneratorSpec Mat
  , gAt ∷ Integer → Integer → Integer → Cell
  -- ^ The cell the function states at a world column and level.
  }

-- | The spec of the examples: the named material is 'Stone'.
specOf ∷ Integer → Integer → (Column → Integer) → (RegionCoord → Word8 → Word8 → [Stretch Mat]) → GeneratorSpec Mat
specOf lowest highest sky chunk =
  GeneratorSpec
    { genMaterialName = matName
    , genBelowMaterial = Stone
    , genLowest = lowest
    , genHighest = highest
    , genSkyLevel = sky
    , genChunk = chunk
    }

-- | What the continuation makes of the source of a spec, or the failure of the example.
withSource ∷ ∀ r. GeneratorSpec Mat → (∀ s. GeneratedSource s → r) → r
withSource spec = withGenerated spec (error . ("the source was refused: " <>) . show)

-- | What the continuation makes of the source of a spec, or why the source was refused.
made ∷ ∀ r. GeneratorSpec Mat → (∀ s. GeneratedSource s → r) → Either GeneratedError r
made spec k = withGenerated spec Left (Right . k)

-- | What the continuation makes of the source of a generator, held with the chunks of these regions.
onHeld ∷ ∀ r. Gen → [(Integer, Integer, Integer)] → (∀ s. HeldSource s → r) → r
onHeld gen regions k = withSource (gSpec gen) (\g → k (heldOf g regions))

-- | Pack one chunk, or the failure of the example.
pack ∷ GeneratedSource s → (Integer, Integer, Integer) → PackedChunk s
pack g (rx, ry, rz) = must (packChunk g (RegionCoord (fromInteger rx) (fromInteger ry) (fromInteger rz)))

-- | The region of a world column and level.
regionOf ∷ Integer → Integer → Integer → (Integer, Integer, Integer)
regionOf x y z = (x `div` 16, y `div` 16, z `div` 32)

-- | The chunks of these regions, packed and held.
holdAll ∷ GeneratedSource s → [(Integer, Integer, Integer)] → Chunks s
holdAll g = foldr (holdChunk . pack g) noChunks

-- | A source with the chunks of these regions held.
heldOf ∷ GeneratedSource s → [(Integer, Integer, Integer)] → HeldSource s
heldOf g regions = holding g (holdAll g regions)

-- | The chunk of a level below the lowest level 0: 32 levels of the named full block.
belowZero ∷ Integer → [Stretch Mat] → [Stretch Mat]
belowZero rz above
  | rz < 0 = [SolidStretch 32 Stone FullBlock]
  | rz == 0 = above
  | otherwise = []

world ∷ RegionCoord → Word8 → Word8 → (Integer, Integer)
world (RegionCoord rx ry _) lx ly = (toInteger rx * 16 + toInteger lx, toInteger ry * 16 + toInteger ly)

levelOf ∷ RegionCoord → Integer
levelOf (RegionCoord _ _ rz) = toInteger rz

-- | Levels 0 to 63; dirt up to level 9, grass at level 10, air from level 11, every column alike.
flat ∷ Gen
flat = Gen "a flat function" (specOf 0 64 (const 11) chunk) at
  where
    chunk r _ _ = belowZero (levelOf r) [SolidStretch 10 Dirt FullBlock, SolidStretch 1 Grass FullBlock]
    at _ _ z
      | z < 0 = stone15
      | z < 10 = solid "dirt" 15
      | z == 10 = solid "grass" 15
      | otherwise = Air

-- | Columns with their own shaped surface cell at level 10: a full block, a ramp rising north or a corner that dips, by
-- the column's x plus y modulo 3.
shaped ∷ Gen
shaped = Gen "a function with shaped columns" (specOf 0 64 (const 12) chunk) at
  where
    shapeFor n = case n `mod` 3 of
      0 → FullBlock
      1 → RampN
      _ → DipSE
    maskFor n = case n `mod` 3 of
      0 → 15
      1 → 3
      _ → 11
    chunk r lx ly = let (x, y) = world r lx ly in belowZero (levelOf r) [SolidStretch 10 Dirt FullBlock, SolidStretch 1 Grass (shapeFor (x + y))]
    at x y z
      | z < 0 = stone15
      | z < 10 = solid "dirt" 15
      | z == 10 = solid "grass" (maskFor (x + y))
      | otherwise = Air

-- | Four kinds of column by x modulo 4: plain stone; an arch (air under rock); a buried pocket (air inside rock); floating
-- rock (moss above air).
features ∷ Gen
features = Gen "a function with an arch, a buried pocket and floating rock" (specOf 0 64 sky chunk) at
  where
    kind x = x `mod` 4
    sky (Column x _) = case kind (toInteger (axisValue x)) of
      0 → 6
      1 → 9
      2 → 10
      _ → 14
    chunk r lx ly = belowZero (levelOf r) $ case kind (fst (world r lx ly)) of
      0 → [SolidStretch 6 Stone FullBlock]
      1 → [SolidStretch 4 Stone FullBlock, AirStretch 3, SolidStretch 2 Stone FullBlock]
      2 → [SolidStretch 3 Stone FullBlock, AirStretch 2, SolidStretch 5 Stone FullBlock]
      _ → [AirStretch 12, SolidStretch 2 Moss FullBlock]
    at x _ z
      | z < 0 = stone15
      | otherwise = case kind x of
          0 → if z < 6 then stone15 else Air
          1 → if z < 4 || (z >= 7 && z < 9) then stone15 else Air
          2 → if z < 3 || (z >= 5 && z < 10) then stone15 else Air
          _ → if z >= 12 && z < 14 then solid "moss" 15 else Air

-- | Levels 0 to 127, the sky at level 64: full stone at levels 0 to 63, air above, every column alike. Its levels span two
-- chunks and the sky is at a chunk boundary.
tall ∷ Gen
tall = Gen "a tall function with the sky at a chunk boundary" (specOf 0 128 (const 64) chunk) at
  where
    chunk r _ _ = if levelOf r <= 1 then [SolidStretch 32 Stone FullBlock] else []
    at _ _ z = if z < 64 then stone15 else Air

-- | 'tall' with chunk 1 empty: the sky is still at level 64, but the stone stops at level 31.
tallOpen ∷ Gen
tallOpen = Gen "a function whose upper chunk is empty" (specOf 0 128 (const 64) chunk) at
  where
    chunk r _ _ = if levelOf r <= 0 then [SolidStretch 32 Stone FullBlock] else []
    at _ _ z = if z < 32 then stone15 else Air

-- | Nothing above the lowest level: the sky is at it.
allAir ∷ Gen
allAir = Gen "a function with no ground above its lowest level" (specOf 0 64 (const 0) chunk) at
  where
    chunk r _ _ = belowZero (levelOf r) []
    at _ _ z = if z < 0 then stone15 else Air

-- | The same ground as a generator, but a chunk function that fails for every chunk except those listed: a read that wrongly
-- called it for any other chunk would not answer.
forbidding ∷ [(Integer, Integer, Integer)] → Gen → Gen
forbidding listed gen =
  gen
    { gName = gName gen <> ", failing for every chunk but " <> show listed
    , gSpec = (gSpec gen) {genChunk = guarded}
    }
  where
    guarded r@(RegionCoord rx ry rz) lx ly
      | (toInteger rx, toInteger ry, toInteger rz) `elem` listed = genChunk (gSpec gen) r lx ly
      | otherwise = error ("the chunk function was called for the chunk " <> show r)

-- | Stone through the whole of chunk 0, the sky level at its top.
solidRock ∷ Gen
solidRock = Gen "solid rock" (specOf 0 64 (const 32) chunk) at
  where
    chunk r _ _ = belowZero (levelOf r) [SolidStretch 32 Stone FullBlock]
    at _ _ z = if z < 32 then stone15 else Air

-- | A pseudo-random number of three coordinates and a salt, fixed.
hash ∷ Integer → Integer → Integer → Integer → Integer
hash salt x y z = scramble (scramble (salt * 9176 + x * 73856093 + y * 19349663 + z * 83492791))
  where
    scramble n = (n * 1103515245 + 12345) `mod` 2147483648

-- | The sky level of a column of the irregular chunk and of the columns that border it, 8 to 48.
irregularSky ∷ Integer → Integer → Integer
irregularSky x y = 8 + hash 1 x y 0 `mod` 41

-- | Air, rock and the 14 slopes of the irregular ground.
irregularGround ∷ Integer → Integer → Integer → Spot
irregularGround x y z
  | r < 45 = air
  | r < 60 = rock
  | otherwise = Just ([shape | shape ← [minBound .. maxBound], shape /= FullBlock] !! fromIntegral (r `mod` 14))
  where
    r = hash 2 x y z `mod` 100

-- | Air, rock and the 14 slopes, irregular in every cell below an irregular sky level.
irregular ∷ Gen
irregular = shapeGen "an irregular chunk" 0 64 irregularSky irregularGround

-- | One chunk of a source, the region it is packed for, and the cell its function states at a world column and level.
data Fixture = Fixture
  { fxName ∷ String
  , fxRegion ∷ (Integer, Integer, Integer)
  , fxWith ∷ ∀ r. (∀ (s ∷ Type). GeneratedSource s → r) → r
  -- ^ What the continuation makes of the fixture's source.
  , fxAt ∷ Integer → Integer → Integer → Cell
  }

-- | What the continuation makes of a fixture's source.
onFixture ∷ Fixture → (∀ (s ∷ Type). GeneratedSource s → r) → r
onFixture Fixture {fxWith = with} k = with k

-- | The chunk of a generator at a region.
fixtureOf ∷ Gen → (Integer, Integer, Integer) → Fixture
fixtureOf gen region = Fixture (gName gen) region (\k → withSource (gSpec gen) k) (gAt gen)

-- | Chunk 0 of a source declaring 4,095 materials, every column 32 different solid runs of one level each: the column at local
-- index @c = x * 16 + y@ holds, at level @l@, material @(c * 32 + l) mod 4095@ with shape @(c + l) mod 15@ of 'GeneratedShape'.
-- Material 0, the first declared, is at (0, 0, 0) and material 4,094, the last, at (7, 15, 30).
manyRuns ∷ Fixture
manyRuns = Fixture "a chunk of 32 runs a column over 4,095 materials" (0, 0, 0) (\k → withGenerated spec (error . ("the source was refused: " <>) . show) k) at
  where
    spec ∷ GeneratorSpec (Wide 4095)
    spec =
      GeneratorSpec
        { genMaterialName = \(Wide i) → "material" <> show i
        , genBelowMaterial = Wide 0
        , genLowest = 0
        , genHighest = 32
        , genSkyLevel = const 32
        , genChunk = \r lx ly → case compare (levelOf r) 0 of
            LT → [SolidStretch 32 (Wide 0) FullBlock]
            EQ → [SolidStretch 1 (Wide material) shape | l ← [0 .. 31], let (material, shape) = spot (fromIntegral lx * 16 + fromIntegral ly) l]
            GT → []
        }
    spot ∷ Int → Int → (Int, GeneratedShape)
    spot c l = ((c * 32 + l) `mod` 4095, toEnum ((c + l) `mod` 15))
    at x y z
      | z < 0 = solid "material0" 15
      | z >= 32 = Air
      | otherwise =
          let (material, shape) = spot (fromInteger (x * 16 + y)) (fromInteger z)
           in solid ("material" <> show material) (cornerMaskValue (keyCorner (generatedShapeKey shape)))

-- | The packed chunks the size and round-trip examples read: solid rock, a flat surface, the arch, pocket and floating rock,
-- the irregular chunk and the chunk of 32 runs a column.
packedFixtures ∷ [Fixture]
packedFixtures = [fixtureOf solidRock (0, 0, 0), fixtureOf flat (0, 0, 0), fixtureOf features (0, 0, 0), fixtureOf irregular (0, 0, 0), manyRuns]

-- | The coalesced runs of a column's stated cells over @[lo, hi)@.
cellsToRuns ∷ [(Integer, Cell)] → [(Integer, Integer, Cell)]
cellsToRuns = foldr add []
  where
    add (z, cell) ((a, b, c) : rest) | z + 1 == a && cell == c = (z, b, c) : rest
    add (z, cell) rest = (z, z + 1, cell) : rest

-- | A column answer as plain triples.
runsOf ∷ [Run] → [(Integer, Integer, Cell)]
runsOf runs = [(zRangeLo (runRange r), zRangeHi (runRange r), runCell r) | r ← runs]

-- | What ground states at one cell: air, or a shape of the examples' one solid material.
type Spot = Maybe GeneratedShape

-- | A full block.
rock ∷ Spot
rock = Just FullBlock

-- | Air.
air ∷ Spot
air = Nothing

-- | The cell a spot is.
spotCell ∷ Spot → Cell
spotCell = maybe Air (\shape → solid "stone" (cornerMaskValue (keyCorner (generatedShapeKey shape))))

-- | A function made of stated cells: the lowest and highest levels, the sky level of a column, and what the ground holds at a
-- cell below the sky level. Below the lowest level every cell is the named full block, and at and above the sky level every
-- cell is air, whatever the ground says, so an example states only the cells in between. The chunk function it makes gives
-- each column's stretches from the stated cells of the chunk's levels.
shapeGen ∷ String → Integer → Integer → (Integer → Integer → Integer) → (Integer → Integer → Integer → Spot) → Gen
shapeGen name lowest highest sky ground = Gen name (specOf lowest highest (\(Column x y) → sky (toInteger (axisValue x)) (toInteger (axisValue y))) chunk) at
  where
    stated x y z
      | z < lowest = rock
      | z >= sky x y || z >= highest = air
      | otherwise = ground x y z
    at x y z = spotCell (stated x y z)
    chunk r lx ly =
      let (x, y) = world r lx ly
          base = levelOf r * 32
       in [ case NonEmpty.head cells of
              Nothing → AirStretch (fromIntegral (NonEmpty.length cells))
              Just shape → SolidStretch (fromIntegral (NonEmpty.length cells)) Stone shape
          | cells ← group [stated x y z | z ← [base .. base + 31]]
          ]

-- | A function made of stated cells of any of the examples' materials: as 'shapeGen', but the ground names a material and a
-- corner mask, @1..15@, at a cell below the sky level, or 'Nothing' for air.
cellGen ∷ String → Integer → Integer → (Integer → Integer → Integer) → (Integer → Integer → Integer → Maybe (Mat, Int)) → Gen
cellGen name lowest highest sky ground = Gen name (specOf lowest highest (\(Column x y) → sky (toInteger (axisValue x)) (toInteger (axisValue y))) chunk) at
  where
    stated x y z
      | z < lowest = Just (Stone, 15)
      | z >= sky x y || z >= highest = Nothing
      | otherwise = ground x y z
    at x y z = maybe Air (\(material, mask) → solid (matName material) mask) (stated x y z)
    chunk r lx ly =
      let (x, y) = world r lx ly
          base = levelOf r * 32
       in [ case NonEmpty.head cells of
              Nothing → AirStretch (fromIntegral (NonEmpty.length cells))
              Just (material, mask) → SolidStretch (fromIntegral (NonEmpty.length cells)) material (shapeOfMask mask)
          | cells ← group [stated x y z | z ← [base .. base + 31]]
          ]

-- | One record of ground stated record by record: a level range @[lo, hi)@ and what it holds, a material with a corner
-- mask @0..15@ (corner zero is air) or 'Nothing' for air.
type GroundRecord = (Integer, Integer, Maybe (Mat, Int))

-- | Ground stated record by record, as a recipe of layers and patches states it: layers every column holds and patches, each
-- one column's record that holds instead of the layers wherever it reaches. Air wherever no record reaches, from the lowest
-- supported level up to the top: there is no full block below and nothing the records do not state. A column's sky level is
-- one above its highest record, air records included, so every level a record states is read from a chunk; a record of
-- air that reaches the top states what a sky does, air from its low end up, so there the sky is its low end. Each record
-- is its own stretch of every chunk
-- it reaches, so two equal records that touch are two stretches, which the chunk's packing joins.
layered ∷ String → [GroundRecord] → [((Integer, Integer), GroundRecord)] → Gen
layered name layers patches = Gen name (specOf bottom top (\(Column x y) → skyAt (toInteger (axisValue x)) (toInteger (axisValue y))) chunk) at
  where
    -- the sky of a column without patches is the layers' own, found once
    layersSky = layeredSky layers [] 0 0
    skyAt x y = if any ((== (x, y)) . fst) patches then layeredSky layers patches x y else layersSky
    bottom = toInteger axisMinValue
    top = toInteger axisMaxValue + 1
    at x y z = maybe Air (\(material, mask) → solid (matName material) mask) (layeredCell layers patches x y z)
    chunk r lx ly =
      let (x, y) = world r lx ly
          base = levelOf r * 32
          near = [(i, record) | (i, record@(lo, hi, _)) ← zip [0 ∷ Int ..] (recordsOf layers patches x y), lo < base + 32, hi > base]
          coverAt z = case [(i, solidOf v) | (i, (lo, hi, v)) ← near, lo <= z, z < hi] of
            found : _ → (Just found)
            [] → Nothing
       in [ case NonEmpty.head cells of
              Just (_, Just (material, mask)) → SolidStretch (fromIntegral (NonEmpty.length cells)) material (shapeOfMask mask)
              _ → AirStretch (fromIntegral (NonEmpty.length cells))
          | cells ← group [coverAt z | z ← [base .. base + 31]]
          ]

-- | A column's records, its patches first: the first that reaches a level holds it.
recordsOf ∷ [GroundRecord] → [((Integer, Integer), GroundRecord)] → Integer → Integer → [GroundRecord]
recordsOf layers patches x y = [record | (at', record) ← patches, at' == (x, y)] <> layers

solidOf ∷ Maybe (Mat, Int) → Maybe (Mat, Int)
solidOf = \case
  Just (material, mask) | mask /= 0 → Just (material, mask)
  _ → Nothing

-- | The cell 'layered' states at a world column and level: 'Nothing' for air.
layeredCell ∷ [GroundRecord] → [((Integer, Integer), GroundRecord)] → Integer → Integer → Integer → Maybe (Mat, Int)
layeredCell layers patches x y z = case [v | (lo, hi, v) ← recordsOf layers patches x y, lo <= z, z < hi] of
  v : _ → solidOf v
  [] → Nothing

-- | The sky level 'layered' states for a column: one above the highest level a record holds, air records included, but
-- for a record of air that reaches the top, which is the sky itself; the lowest supported level when no other record
-- holds a level. A record holds a level when it is the first that reaches it, and the highest level it holds is one below
-- its own end or one below another record's start.
layeredSky ∷ [GroundRecord] → [((Integer, Integer), GroundRecord)] → Integer → Integer → Integer
layeredSky layers patches x y = case [z | (lo, hi, _) ← records, z ← [lo - 1, hi - 1], Just (_, hi', v) ← [holder z], not (isNothing (solidOf v) && hi' == top)] of
  [] → toInteger axisMinValue
  found → maximum found + 1
  where
    records = recordsOf layers patches x y
    top = toInteger axisMaxValue + 1
    holder z = listToMaybe [record | record@(lo, hi, _) ← records, lo <= z, z < hi]

-- | The shape of the engine's type whose corner mask is the given one, @1..15@.
shapeOfMask ∷ Int → GeneratedShape
shapeOfMask mask = case [shape | shape ← [minBound .. maxBound], cornerMaskValue (keyCorner (generatedShapeKey shape)) == mask] of
  shape : _ → shape
  [] → error ("no shape has the corner mask " <> show mask)

-- | Ground that is full rock below the sky level, but for the listed cells, which it states instead.
carved ∷ [((Integer, Integer, Integer), Spot)] → Integer → Integer → Integer → Spot
carved cells x y z = maybe rock id (lookup (x, y, z) cells)
