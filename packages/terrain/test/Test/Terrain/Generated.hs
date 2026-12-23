{-# LANGUAGE DataKinds #-}

-- | Examples for the function source: ground a pure function makes, read through the one source interface from the packed
-- chunks a caller holds.
--
-- Each answer is compared with a value the example states beside its function ("Test.Terrain.GeneratedFixtures"), never with a
-- recipe's answer, and none asserts an order, a time or a step count. The compile-time claims run external clients through
-- the harness in "Test.Support.ExternalClient".
module Test.Terrain.Generated (spec) where

import Control.DeepSeq (NFData (..))
import Control.Exception (ErrorCall (..), evaluate)
import Control.Monad (forM_)
import Data.IORef (newIORef, readIORef)
import Data.Proxy (Proxy (..))
import GHC.TypeLits (KnownNat)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Generated
import Hetoimasia.Terrain.Palette (emptyPalette)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (Corner (..), allCorners, cornerMaskValue, keyCorner, mkCornerMask)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.Process (CreateProcess (cwd), proc)
import Test.Hspec
import Test.Support.ExternalClient (Client (..), Mode (..), clientRunBound, rejectedBecause, withPackageClient)
import Test.Support.Subprocess (runCaptured)
import Test.Terrain.GeneratedFixtures

spec ∷ Spec
spec = describe "Function source" $ do
  groundSpec
  makingSpec
  packingSpec
  demandSpec
  heldGroundSpec
  changesSpec
  editsSpec
  clientSpec

-- | A material type whose 'Enum' ignores its payload, so the position of a material forces none of it.
data Tag = Tag ()
  deriving stock (Bounded)

instance Enum Tag where
  fromEnum _ = 0
  toEnum _ = Tag ()

instance NFData Tag where
  rnf (Tag payload) = rnf payload

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

-- | Changes of each column: a removal at level 3, a solid placed far above the highest level and a removal below the lowest.
touched ∷ [(Integer, Integer)] → Changes
touched columns =
  must $
    changesFromRuns limitless $
      concat
        [ [ (col x y, rng 3 4, Tagged ReplaceAir)
          , (col x y, rng 100 101, Exact (solid "moss" 7))
          , (col x y, rng (-2) (-1), Tagged ReplaceAir)
          ]
        | (x, y) ← columns
        ]

-- | What the changes of 'touched' make of a stated cell.
touchedAt ∷ Integer → Cell → Cell
touchedAt z cell
  | z == 3 = Air
  | z == 100 = solid "moss" 7
  | z == -2 = Air
  | otherwise = cell

-- | An occupied answer as its level, its occupant's text and its corner mask.
occupantOf ∷ Maybe Occupied → Maybe (Integer, String, Int)
occupantOf = fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupantText (occupiedOccupant o), cornerMaskValue (keyCorner (occupiedShape o))))

-- | A uniform occupant's material text; exact contents show every corner.
occupantText ∷ Occupant → String
occupantText = \case
  UniformMaterial material → materialIdString material
  PerCornerMaterials contents → show (contentsCorners contents)

-- | The highest solid cell of the stated cells of @[lo, hi)@, as 'occupantOf' gives it.
highestStated ∷ (Integer → Cell) → Integer → Integer → Maybe (Integer, String, Int)
highestStated at lo hi =
  case [(z, occupantText o, cornerMaskValue (keyCorner k)) | z ← reverse [lo .. hi - 1], Just (o, k) ← [cellOccupant (at z)]] of
    found : _ → Just found
    [] → Nothing

groundSpec ∷ Spec
groundSpec = describe "answers from held chunks" $
  forM_ [flat, shaped, features] $ \gen → describe (gName gen) $ do
    let columns = [(0, 0), (5, 7), (-1, 17), (35, -20), (2, 3)]
        (lo, hi) = (-4, 101)
        levels = [lo .. hi - 1]
        -- each example reads one source, held with the chunks of every column it reads
        held ∷ ∀ r. (∀ s. HeldSource s → r) → r
        held = onHeld gen [regionOf x y z | (x, y) ← columns, z ← [-1, 0]]

    forM_ [("without changes", emptyChanges, const id), ("with changes", touched columns, touchedAt)] $ \(label, changes, effect) →
      describe label $ do
        let stated x y z = effect z (gAt gen x y z)

        it "answers each cell with the stated cell" $
          held $ \h →
            forM_ columns $ \(x, y) →
              forM_ levels $ \z →
                (z, cellAt h changes (tile x y z)) `shouldBe` (z, Right (stated x y z))

        it "answers a column range with the stated cells, coalesced" $
          held $ \h →
            forM_ columns $ \(x, y) →
              fmap (fmap runsOf) (columnRuns defaultQueryLimits h changes (col x y) (rng lo hi))
                `shouldBe` Right (Right (cellsToRuns [(z, stated x y z) | z ← levels]))

        it "answers the highest occupied cell" $
          held $ \h →
            forM_ columns $ \(x, y) →
              fmap occupantOf (highestOccupied h changes (col x y)) `shouldBe` Right (highestStated (stated x y) lo hi)

        it "materializes the stated cells" $
          held $ \h →
            forM_ columns $ \(x, y) →
              case materialize 256 h changes emptyPalette emptyResident (col x y) (rng lo hi) of
                Right (Right (palette, resident)) →
                  forM_ levels $ \z →
                    (z, residentCell palette resident (tile x y z)) `shouldBe` (z, Right (Just (stated x y z)))
                other → expectationFailure ("materialize did not answer: " <> either show (either show (const "answered")) other)

makingSpec ∷ Spec
makingSpec = describe "making a source" $ do
  let plain = specOf 0 64 (const 10) (\_ _ _ → [])
      refusal ∷ Either e a → Maybe e
      refusal = either Just (const Nothing)
      past = axisMaxValue + 1
      levelsOf source = made source (\g → (generatedLowest g, generatedHighest g))

  it "declares every value of the material type, in the type's order" $
    made plain generatedMaterials `shouldBe` Right (map (must . mkMaterialId) ["stone", "dirt", "grass", "moss"])

  it "calls neither the sky-level function nor the chunk function" $ do
    let calling = specOf 0 64 (error "the sky-level function was called") (error "the chunk function was called")
    refusal (made calling (const ())) `shouldBe` Nothing

  it "accepts 4,095 materials and refuses 4,096" $ do
    let wide ∷ ∀ n. KnownNat n ⇒ Proxy n → Either GeneratedError Int
        wide _ =
          withGenerated
            GeneratorSpec
              { genMaterialName = named
              , genBelow = BelowBlock (Wide 0)
              , genLowest = 0
              , genHighest = 1
              , genSkyLevel = const 0
              , genChunk = \_ _ _ → []
              }
            Left
            (Right . length . generatedMaterials)
          where
            named ∷ Wide n → String
            named (Wide i) = "material" <> show i
    wide (Proxy ∷ Proxy 4095) `shouldBe` Right 4095
    refusal (wide (Proxy ∷ Proxy 4096)) `shouldBe` Just (GeneratedTooManyMaterials 4095)

  it "refuses a mapping that yields an invalid identifier" $
    refusal (made plain {genMaterialName = \m → if m == Dirt then "" else matName m} (const ())) `shouldBe` Just (GeneratedInvalidMaterialId 1 EmptyMaterialId)

  it "refuses a mapping that yields a duplicate identifier" $
    refusal (made plain {genMaterialName = \m → if m == Moss then "dirt" else matName m} (const ())) `shouldBe` Just (GeneratedDuplicateMaterialId 3 "dirt")

  it "refuses a lowest level above the highest" $
    refusal (made plain {genLowest = 5, genHighest = 4} (const ())) `shouldBe` Just (GeneratedLowestAboveHighest 5 4)

  it "accepts a lowest level equal to the highest" $
    made plain {genLowest = 5, genHighest = 5} generatedLowest `shouldBe` Right 5

  it "refuses a level outside the supported levels, and accepts the supported extremes" $ do
    refusal (made plain {genLowest = axisMinValue - 1} (const ())) `shouldBe` Just (GeneratedLowestOutside (axisMinValue - 1))
    refusal (made plain {genLowest = 0, genHighest = past + 1} (const ())) `shouldBe` Just (GeneratedHighestOutside (past + 1))
    refusal (made plain {genLowest = past + 1, genHighest = past + 1} (const ())) `shouldBe` Just (GeneratedLowestOutside (past + 1))
    -- the lowest level is the first that may vary, so it is a supported level; the highest is an exclusive endpoint
    refusal (made plain {genLowest = past, genHighest = past} (const ())) `shouldBe` Just (GeneratedLowestOutside past)
    levelsOf plain {genLowest = axisMaxValue, genHighest = past} `shouldBe` Right (axisMaxValue, past)
    levelsOf plain {genLowest = axisMinValue, genHighest = past} `shouldBe` Right (axisMinValue, past)

  it "refuses air stated below a lowest level that leaves no whole region under it" $ do
    refusal (made plain {genBelow = BelowAir, genLowest = axisMinValue + 31} (const ())) `shouldBe` Just (GeneratedNoRoomBelow (axisMinValue + 31))
    levelsOf plain {genBelow = BelowAir, genLowest = axisMinValue + 32} `shouldBe` Right (axisMinValue + 32, genHighest plain)

-- | The failure of packing a chunk, if any.
failureOf ∷ Either ChunkFailure a → Maybe ChunkFailure
failureOf = either Just (const Nothing)

packingSpec ∷ Spec
packingSpec = describe "packing a chunk" $ do
  let region rz = RegionCoord 1 (-1) (fromInteger rz)
      columnOf = col 19 (-11)
      -- The failure of packing the chunk of region (1, -1, rz), with its column at local (3, 5) given by the example; every
      -- other column holds only what the stated levels require.
      withColumn ∷ Integer → Integer → Integer → [Stretch Mat] → Integer → Maybe ChunkFailure
      withColumn lowest highest sky stretches rz =
        withSource
          (specOf lowest highest (\c → if c == columnOf then sky else lowest) (\_ lx ly → if (lx, ly) == (3, 5) then stretches else required lowest rz))
          (\g → failureOf (packChunk g (region rz)))
      required lowest rz = case max 0 (min 32 (lowest - rz * 32)) of
        0 → []
        n → [SolidStretch (fromInteger n) Stone FullBlock]
      belowGround = [SolidStretch 32 Stone FullBlock]

  it "accepts a column whose stretches fill the chunk exactly" $
    withColumn 0 64 32 [SolidStretch 20 Dirt FullBlock, SolidStretch 12 Stone FullBlock] 0 `shouldBe` Nothing

  it "fails a column whose stretches pass the top of the chunk, naming the column" $ do
    withColumn 0 64 40 [SolidStretch 20 Dirt FullBlock, AirStretch 13] 0 `shouldBe` Just (StretchesPastTop columnOf)
    withColumn 0 64 40 [AirStretch maxBound, AirStretch 1] 0 `shouldBe` Just (StretchesPastTop columnOf)

  it "accepts a solid that ends at the sky level and fails one above it" $ do
    withColumn 0 64 10 [SolidStretch 10 Dirt FullBlock] 0 `shouldBe` Nothing
    withColumn 0 64 10 [SolidStretch 11 Dirt FullBlock] 0 `shouldBe` Just (SolidAboveSky columnOf)
    withColumn 0 64 5 [AirStretch 5, SolidStretch 1 Dirt FullBlock] 0 `shouldBe` Just (SolidAboveSky columnOf)
    -- the highest solid decides, however many stretches the column is made of
    withColumn 0 64 32 (replicate 32 (SolidStretch 1 Dirt FullBlock)) 0 `shouldBe` Nothing
    withColumn 0 64 12 (replicate 13 (SolidStretch 1 Dirt FullBlock)) 0 `shouldBe` Just (SolidAboveSky columnOf)
    withColumn 0 64 12 (replicate 12 (SolidStretch 1 Dirt FullBlock) <> [AirStretch 5, SolidStretch 1 Stone FullBlock]) 0 `shouldBe` Just (SolidAboveSky columnOf)

  it "accepts the sky level at the stated levels and fails one outside them" $ do
    withColumn 0 64 0 [] 0 `shouldBe` Nothing
    withColumn 0 64 64 [] 0 `shouldBe` Nothing
    withColumn 0 64 (-1) [] 0 `shouldBe` Just (SkyOutsideLevels columnOf)
    withColumn 0 64 65 [] 0 `shouldBe` Just (SkyOutsideLevels columnOf)

  it "accepts the named material as a full block below the lowest level" $
    withColumn 0 64 0 belowGround (-1) `shouldBe` Nothing

  it "fails anything else below the lowest level, naming the column" $ do
    withColumn 0 64 0 [SolidStretch 31 Stone FullBlock] (-1) `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 0 64 0 [SolidStretch 32 Dirt FullBlock] (-1) `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 0 64 0 [SolidStretch 32 Stone RampN] (-1) `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 0 64 0 [AirStretch 32] (-1) `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 0 64 0 [] (-1) `shouldBe` Just (ContradictsLevels columnOf)

  it "checks the promise below the lowest level in a chunk that straddles it, the implied air included" $ do
    withColumn 10 64 20 [SolidStretch 10 Stone FullBlock, SolidStretch 5 Dirt FullBlock] 0 `shouldBe` Nothing
    withColumn 10 64 20 [SolidStretch 8 Stone FullBlock] 0 `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 10 64 20 [AirStretch 3, SolidStretch 10 Stone FullBlock] 0 `shouldBe` Just (ContradictsLevels columnOf)

  it "takes nothing but air below the lowest level where air is stated, and has no chunk wholly below it, whatever the function does" $ do
    let packed stretches rz = withSource (specOf 10 64 (const 20) (\_ _ _ → stretches)) {genBelow = BelowAir} (\g → failureOf (packChunk g (region rz)))
    packed [AirStretch 10, SolidStretch 5 Dirt FullBlock] 0 `shouldBe` Nothing
    packed [] 0 `shouldBe` Nothing
    packed [AirStretch 9, SolidStretch 5 Stone FullBlock] 0 `shouldBe` Just (ContradictsLevels (col 16 (-16)))
    packed (error "the chunk function was called") (-1) `shouldBe` Just (ChunkWhollyBelow (region (-1)))

  it "fails a solid at or above the highest level, naming the column" $ do
    withColumn 0 10 10 [SolidStretch 10 Dirt FullBlock] 0 `shouldBe` Nothing
    withColumn 0 10 10 [SolidStretch 11 Dirt FullBlock] 0 `shouldBe` Just (ContradictsLevels columnOf)
    withColumn 0 10 10 [AirStretch 10, SolidStretch 1 Dirt FullBlock] 0 `shouldBe` Just (ContradictsLevels columnOf)

  it "fails a chunk outside the supported levels" $ do
    let outside = RegionCoord 0 0 (2 ^ (57 ∷ Int))
    withSource (specOf 0 64 (const 0) (\_ _ _ → [])) (\g → failureOf (packChunk g outside)) `shouldBe` Just (ChunkOutsideSupported outside)

  it "yields no cell of a chunk that failed: a read names the chunk it lacks" $
    withSource (specOf 0 64 (const 5) (\_ lx ly → if (lx, ly) == (3, 5) then [SolidStretch 10 Dirt FullBlock] else [])) $ \g → do
      let failed = packChunk g (region 0)
          chunks = either (const noChunks) (`holdChunk` noChunks) failed
      failureOf failed `shouldBe` Just (SolidAboveSky columnOf)
      cellAt (holding g chunks) emptyChanges (tile 19 (-11) 2) `shouldBe` Left (ChunkNeeded (region 0))
      cellAt (holding g chunks) emptyChanges (tile 20 (-11) 2) `shouldBe` Left (ChunkNeeded (region 0))

  it "raises at the packing when the function throws for one column" $ do
    let packing = withSource (specOf 0 64 (const 0) (\_ lx ly → if (lx, ly) == (7, 9) then error "no ground here" else [])) (\g → failureOf (packChunk g (RegionCoord 0 0 1)))
    evaluate packing `shouldThrow` (\(ErrorCall message) → message == "no ground here")

  it "answers an earlier column's failure and raises nothing when a later column would throw" $
    withSource
      (specOf 0 64 (const 0) (\_ lx ly → if (lx, ly) == (3, 5) then [AirStretch 40] else if (lx, ly) == (7, 9) then error "no ground here" else []))
      (\g → failureOf (packChunk g (region 1)))
      `shouldBe` Just (StretchesPastTop columnOf)

  it "answers a column's failure and raises nothing when a later stretch of it would throw" $
    withColumn 0 64 40 (AirStretch 40 : error "the rest of the column") 1 `shouldBe` Just (StretchesPastTop columnOf)

  it "raises at the packing when a solid stretch of no thickness names a failing material" $ do
    let packing = withColumn 0 64 40 [SolidStretch 0 (error "no material here") FullBlock] 1
    evaluate packing `shouldThrow` (\(ErrorCall message) → message == "no material here")

  it "raises at the packing when a stretch names its material by a failing value" $ do
    let packing = withSource (specOf 0 64 (const 0) (\_ lx _ → if lx == 2 then [SolidStretch 1 (error "no material here") FullBlock] else [])) (\g → failureOf (packChunk g (RegionCoord 0 0 1)))
    evaluate packing `shouldThrow` (\(ErrorCall message) → message == "no material here")

  it "forces a stretch's whole material, though the type's Enum ignores all of it" $ do
    let tagged material =
          GeneratorSpec
            { genMaterialName = const "tag"
            , genBelow = BelowBlock (Tag ())
            , genLowest = 0
            , genHighest = 64
            , genSkyLevel = const 64
            , genChunk = \_ _ _ → [SolidStretch 1 material FullBlock]
            }
        packing material = withGenerated (tagged material) (error . show) (\g → failureOf (packChunk g (RegionCoord 0 0 0)))
    evaluate (packing (error "outer material")) `shouldThrow` (\(ErrorCall message) → message == "outer material")
    evaluate (packing (Tag (error "nested material"))) `shouldThrow` (\(ErrorCall message) → message == "nested material")

  it "packs the cells of a region-specific table at distinct regions and local coordinates" $ do
    -- the height of a column depends on its region and on its place in it; the function builds that per region
    let height ∷ Integer → Integer → Integer → Integer → Integer
        height rx ry lx ly = 1 + (rx * 3 + ry * 5 + lx + 2 * ly) `mod` 8
        table (RegionCoord rx ry _) = \lx ly → [SolidStretch (fromInteger (height (toInteger rx) (toInteger ry) (toInteger lx) (toInteger ly))) Dirt FullBlock]
        places = [(0, 0), (1, 0), (-1, 2)]
    withSource (specOf 0 64 (const 64) table) $ \g → do
      let held = heldOf g [(rx, ry, 0) | (rx, ry) ← places]
      forM_ places $ \(rx, ry) →
        forM_ [(0, 0), (3, 5), (15, 9)] $ \(lx, ly) → do
          let (x, y, top) = (rx * 16 + lx, ry * 16 + ly, height rx ry lx ly)
          cellAt held emptyChanges (tile x y (top - 1)) `shouldBe` Right (solid "dirt" 15)
          cellAt held emptyChanges (tile x y top) `shouldBe` Right Air

  it "does not raise out of a packed chunk" $
    -- packing forced every column, so reading the chunk cannot meet the function, which fails for every other chunk
    withSource (specOf 0 64 (const 11) (\r _ _ → if r == RegionCoord 0 0 0 then [SolidStretch 10 Dirt FullBlock] else error "the chunk function was called again")) $ \g → do
      let chunk = must (packChunk g (RegionCoord 0 0 0))
      cellAt (holding g (holdChunk chunk noChunks)) emptyChanges (tile 15 15 9) `shouldBe` Right (solid "dirt" 15)
      cellAt (holding g (holdChunk chunk noChunks)) emptyChanges (tile 15 15 10) `shouldBe` Right Air

  describe "a packed chunk read back" $ do
    forM_ packedFixtures $ \fx → describe (fxName fx) $
      forM_ [("without changes", const emptyChanges, const id), ("with changes", touched, touchedAt)] $ \(label, changesOf, effect) →
        it ("answers every cell, and the runs and the highest occupied cell of each column, as stated " <> label) $
          onFixture fx $ \g → do
            let (rx, ry, rz) = fxRegion fx
                columns = [(rx * 16 + lx, ry * 16 + ly) | lx ← [0 .. 15], ly ← [0 .. 15]]
                changes = changesOf columns
                -- the chunk above too, where a highest-occupied read starts above the chunk
                held = heldOf g [(rx, ry, rz), (rx, ry, rz + 1)]
                levels = [rz * 32 .. rz * 32 + 31]
                stated x y z = effect z (fxAt fx x y z)
            forM_ columns $ \(x, y) → do
              forM_ levels $ \z → (x, y, z, cellAt held changes (tile x y z)) `shouldBe` (x, y, z, Right (stated x y z))
              fmap (fmap runsOf) (columnRuns defaultQueryLimits held changes (col x y) (rng (rz * 32) (rz * 32 + 32)))
                `shouldBe` Right (Right (cellsToRuns [(z, stated x y z) | z ← levels]))
              fmap occupantOf (highestOccupied held changes (col x y)) `shouldBe` Right (highestStated (stated x y) (-4) 101)

    it "answers the first and the last of 4,095 declared materials with the shapes the fixture states" $
      onFixture manyRuns $ \g → do
        let held = heldOf g [fxRegion manyRuns]
        cellAt held emptyChanges (tile 0 0 0) `shouldBe` Right (solid "material0" 15)
        cellAt held emptyChanges (tile 7 15 30) `shouldBe` Right (solid "material4094" 12)

demandSpec ∷ Spec
demandSpec = describe "what a read asks the caller for" $ do
  let key x y z = (x, y, z)
      origin = RegionCoord 0 0
      limit1 = defaultQueryLimits {limitReturnedRuns = 1}

  it "names exactly the chunk a cell needs" $ do
    onHeld tall [key 0 0 0] $ \h → do
      cellAt h emptyChanges (tile 3 4 40) `shouldBe` Left (ChunkNeeded (origin 1))
      cellAt h emptyChanges (tile 3 4 30) `shouldBe` Right stone15
    onHeld tall [key 1 0 0] $ \h → cellAt h emptyChanges (tile 3 4 30) `shouldBe` Left (ChunkNeeded (origin 0))
    onHeld tall [] $ \h → cellAt h emptyChanges (tile (-1) 40 10) `shouldBe` Left (ChunkNeeded (RegionCoord (-1) 2 0))

  it "answers cells below the lowest level, at or above the highest and at or above the sky with no chunk" $
    onHeld (forbidding [] tall) [] $ \h →
      forM_ [(-40, stone15), (-1, stone15), (64, Air), (100, Air), (127, Air), (128, Air), (5000, Air)] $ \(z, cell) →
        (z, cellAt h emptyChanges (tile 9 9 z)) `shouldBe` (z, Right cell)

  it "asks for a column read only the chunks its range meets below the sky level and inside the stated levels" $ do
    let guarded = forbidding [key 0 0 0, key 0 0 1] tall
        runsOver regions lo hi = onHeld guarded regions (\h → fmap (fmap runsOf) (columnRuns defaultQueryLimits h emptyChanges (col 3 4) (rng lo hi)))
    runsOver [key 0 0 0, key 0 0 1] (-10) 100 `shouldBe` Right (Right [(-10, 64, stone15), (64, 100, Air)])
    runsOver [key 0 0 0, key 0 0 1] 40 50 `shouldBe` Right (Right [(40, 50, stone15)])
    -- a range that meets a chunk the caller does not hold names it: the first one missing, going up
    runsOver [key 0 0 0] (-10) 100 `shouldBe` Left (ChunkNeeded (origin 1))
    runsOver [key 0 0 1] (-10) 100 `shouldBe` Left (ChunkNeeded (origin 0))
    runsOver [key 0 0 0] 0 32 `shouldBe` Right (Right [(0, 32, stone15)])

  it "joins equal runs across a chunk boundary before it applies the run limit" $
    onHeld tall [key 0 0 0, key 0 0 1] $ \h → do
      fmap (fmap runsOf) (columnRuns limit1 h emptyChanges (col 3 4) (rng 0 64)) `shouldBe` Right (Right [(0, 64, stone15)])
      fmap (fmap runsOf) (columnRuns limit1 h emptyChanges (col 3 4) (rng 0 70)) `shouldBe` Right (Left (TooManyRuns 1))

  it "refuses a run past the run limit where it begins, without reading the levels after it" $ do
    -- the levels 0 and 1 are fixed by retained cells; level 2 would read the sky level, which fails
    let unread = flat {gSpec = specOf 0 64 (error "the sky-level function was called") (\_ _ _ → error "the chunk function was called")}
        retained = [(rng 0 1, Exact (solid "moss" 7)), (rng 1 2, Exact (solid "grass" 3))]
        changes = must (changesFromRuns limitless [(col 3 4, r, c) | (r, c) ← retained])
    onHeld unread [] $ \h → do
      fmap (fmap runsOf) (columnRuns limit1 h changes (col 3 4) (rng 0 3)) `shouldBe` Right (Left (TooManyRuns 1))
      fmap (fmap runsOf) (columnRunsOf limit1 h (col 3 4) (rng 0 3) retained) `shouldBe` Right (Left (TooManyRuns 1))

  it "refuses an oversized range with no chunk held" $
    onHeld tall [] $ \h → columnRuns defaultQueryLimits h emptyChanges (col 0 0) (rng 0 8193) `shouldBe` Right (Left (RangeTooLarge 8193 8192))

  it "starts a highest-occupied read at the sky level and asks for one chunk at a time" $ do
    -- the sky is at level 64, the first level of chunk 2: the chunk holding level 63 is chunk 1
    onHeld tall [] $ \h → highestOccupied h emptyChanges (col 3 4) `shouldBe` Left (ChunkNeeded (origin 1))
    onHeld (forbidding [key 0 0 1] tall) [key 0 0 1] $ \h →
      occupantOf <$> highestOccupied h emptyChanges (col 3 4) `shouldBe` Right (Just (63, "stone", 15))
    onHeld tallOpen [key 0 0 1] $ \h → highestOccupied h emptyChanges (col 3 4) `shouldBe` Left (ChunkNeeded (origin 0))
    onHeld tallOpen [key 0 0 0, key 0 0 1] $ \h →
      occupantOf <$> highestOccupied h emptyChanges (col 3 4) `shouldBe` Right (Just (31, "stone", 15))

  it "ends a highest-occupied read at the lowest level, where the named material answers" $ do
    let removeAt z = must (changesFromRuns limitless [(col 3 4, rng z (z + 1), Tagged ReplaceAir)])
    onHeld (forbidding [] allAir) [] $ \h → do
      occupantOf <$> highestOccupied h emptyChanges (col 3 4) `shouldBe` Right (Just (-1, "stone", 15))
      occupantOf <$> highestOccupied h (removeAt (-1)) (col 3 4) `shouldBe` Right (Just (-2, "stone", 15))

  it "answers air below the lowest level where air is stated, with no chunk, and a block placed far below as the highest cell until it is removed" $ do
    let empty = airGen "nothing over air" 0 64 (\_ _ → 0) (\_ _ _ → air)
        far = tile 3 4 (-5000)
    onHeld (forbidding [] empty) [] $ \h → do
      let placed = replaceResult (must (must (replaceCells limitless h [CellReplacement far Air stone15] emptyChanges)))
          removed = removeResult (must (must (removeCell limitless h far placed)))
      [cellAt h emptyChanges (tile 3 4 z) | z ← [-1, -5000, axisMinValue]] `shouldBe` replicate 3 (Right Air)
      occupantOf <$> highestOccupied h emptyChanges (col 3 4) `shouldBe` Right Nothing
      occupantOf <$> highestOccupied h placed (col 3 4) `shouldBe` Right (Just (-5000, "stone", 15))
      removed `shouldBe` emptyChanges

  it "finds no occupied cell in a column that has nothing below its lowest level to fall back on" $ do
    let bottom = axisMinValue
        bare = flat {gSpec = specOf bottom 64 (const bottom) (\_ _ _ → error "no chunk is needed")}
    onHeld bare [] $ \h → highestOccupied h emptyChanges (col 3 4) `shouldBe` Right Nothing

  it "uses a sky level outside the stated levels for no level that does not depend on it" $ do
    let high = flat {gSpec = (gSpec flat) {genSkyLevel = const 100}}
        column = col 6 6
    onHeld high [] $ \h → do
      cellAt h emptyChanges (tile 6 6 (-1)) `shouldBe` Right stone15
      cellAt h emptyChanges (tile 6 6 64) `shouldBe` Right Air
      cellAt h emptyChanges (tile 6 6 10) `shouldBe` Left (SkyLevelOutside column)
      highestOccupied h emptyChanges column `shouldBe` Left (SkyLevelOutside column)

  it "lets a retained solid above the sky level decide, before the ground under it is asked for" $ do
    let retained = [(rng 100 101, Exact (solid "moss" 7))]
        changes = must (changesFromRuns limitless [(col 3 4, rng 100 101, Exact (solid "moss" 7))])
    onHeld tall [] $ \h → do
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing retained) `shouldBe` Right (Right (Just (100, "moss", 7)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) (Just 64) retained) `shouldBe` Right (Right (Just (100, "moss", 7)))
      fmap occupantOf (highestOccupied h changes (col 3 4)) `shouldBe` Right (Just (100, "moss", 7))
      -- below it the ground is still asked for
      cellAt h changes (tile 3 4 40) `shouldBe` Left (ChunkNeeded (origin 1))

  it "lets a higher retained run decide among many, and names the missing ground only when none above holds a solid" $ do
    -- disjoint removals, one exact solid below them, over ground that is not held; the runs are given highest first
    let removals = reverse [(rng (2 * i) (2 * i + 1), Tagged ReplaceAir) | i ← [50 .. 59]]
        solidAt = (rng 90 91, Exact (solid "moss" 7))
    onHeld tall [] $ \h → do
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (removals <> [solidAt])) `shouldBe` Right (Right (Just (90, "moss", 7)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing [solidAt]) `shouldBe` Right (Right (Just (90, "moss", 7)))
      highestOccupiedOf h (col 3 4) Nothing removals `shouldBe` Left (ChunkNeeded (origin 1))

  it "does not read the ground under a higher retained solid: the list form answers as the overlay form" $ do
    -- the sky level of the column fails, so any read of ground between the stated levels would raise
    let unread = flat {gSpec = specOf 0 64 (error "the sky-level function was called") (\_ _ _ → error "the chunk function was called")}
        removal a = (rng a (a + 1), Tagged ReplaceAir)
        stone = (rng 100 101, Exact stone15)
        -- many runs above the declared highest, each a removal or a solid, with a last solid after them all
        above' = concat [[(rng (200 + 4 * i) (201 + 4 * i), Tagged ReplaceAir), (rng (202 + 4 * i) (203 + 4 * i), Exact (solid "moss" 7))] | i ← [0 .. 4999]]
        last' = (rng 100000 100001, Exact (solid "grass" 3))
    onHeld unread [] $ \h → do
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (last' : reverse above' <> [stone, removal 4])) `shouldBe` Right (Right (Just (100000, "grass", 3)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (reverse above' <> [stone, removal 4])) `shouldBe` Right (Right (Just (200 + 4 * 4999 + 2, "moss", 7)))
    forM_ [[removal 4, stone], [removal 4, removal 10, removal 20, stone], [stone]] $ \retained → do
      let changes = must (changesFromRuns limitless [(col 3 4, r, c) | (r, c) ← retained])
      onHeld unread [] $ \h → do
        fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (reverse retained)) `shouldBe` Right (Right (Just (100, "stone", 15)))
        fmap occupantOf (highestOccupied h changes (col 3 4)) `shouldBe` Right (Just (100, "stone", 15))

  it "answers at the run or the ground that settles it, and does not force the list or ask for ground below" $ do
    let beyond = error "the list was forced past the run that settles the answer"
        removal a b = (rng a b, Tagged ReplaceAir)
        solidRun = (rng 90 91, Exact (solid "moss" 7))
    -- a solid run settles it: nothing after it is looked at, and no ground is asked for
    onHeld (forbidding [] tall) [] $ \h → do
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (solidRun : beyond)) `shouldBe` Right (Right (Just (90, "moss", 7)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) (Just 64) (removal 120 125 : solidRun : beyond)) `shouldBe` Right (Right (Just (90, "moss", 7)))
    -- ground settles it: no chunk below the answer is asked for, and the list is forced no further than the run under the gap
    onHeld (forbidding [key 0 0 1] tall) [key 0 0 1] $ \h →
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (removal 100 110 : removal 10 12 : beyond)) `shouldBe` Right (Right (Just (63, "stone", 15)))
    -- a removal of every supported level leaves nothing, and nothing after it is looked at
    onHeld (forbidding [] tall) [] $ \h → do
      let everything = (rng axisMinValue (axisMaxValue + 1), Tagged ReplaceAir)
      highestOccupiedOf h (col 3 4) Nothing [everything, beyond] `shouldBe` Right (Right Nothing)
      highestOccupiedOf h (col 3 4) (Just 3) [everything, beyond] `shouldBe` Right (Right Nothing)
    -- a run at or above the highest level that is an exact solid answers without the sky level
    let noSky = flat {gSpec = specOf 0 64 (error "the sky-level function was called") (\_ _ _ → error "the chunk function was called")}
    onHeld noSky [] $ \h → do
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing [(rng 64 66, Exact (solid "moss" 7)), (rng 10 12, Tagged ReplaceAir)]) `shouldBe` Right (Right (Just (65, "moss", 7)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (solidRun : beyond)) `shouldBe` Right (Right (Just (90, "moss", 7)))

  it "takes a retained run that fixes its cells for the whole of its span, whatever the ground under it" $ do
    let unread = flat {gSpec = specOf 0 64 (error "the sky-level function was called") (\_ _ _ → error "the chunk function was called")}
        exact = must (changesFromRuns limitless [(col 3 4, rng 3 4, Exact (solid "moss" 7))])
        cleared = [(rng 0 64, Tagged ReplaceAir)]
    onHeld unread [] $ \h → do
      fmap (fmap runsOf) (columnRuns defaultQueryLimits h exact (col 3 4) (rng 3 4)) `shouldBe` Right (Right [(3, 4, solid "moss" 7)])
      fmap (fmap runsOf) (columnRunsOf defaultQueryLimits h (col 3 4) (rng 0 64) cleared) `shouldBe` Right (Right [(0, 64, Air)])
      -- a removal over 64 levels is not walked chunk by chunk: the highest cell under it is the named material
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) (Just 64) cleared) `shouldBe` Right (Right (Just (-1, "stone", 15)))

  it "materializes sparsely: the column that needs an absent chunk names it, and nothing is returned" $ do
    -- the two columns are in different horizontal regions and have different ground
    let requests = [(col 3 4, rng 0 10), (col 16 4, rng 0 10)]
        materializeWith h = materializeColumns 256 h emptyChanges emptyPalette emptyResident requests
    onHeld features [key 0 0 0] $ \h → case materializeWith h of
      Left failure → failure `shouldBe` ChunkNeeded (RegionCoord 1 0 0)
      Right _ → expectationFailure "the second column needed a chunk that is not held"
    onHeld features [key 0 0 0, key 1 0 0] $ \h → case materializeWith h of
      Right (Right (palette, resident)) →
        forM_ [(3, 4), (16, 4)] $ \(x, y) → do
          forM_ [0 .. 9] $ \z → residentCell palette resident (tile x y z) `shouldBe` Right (Just (gAt features x y z))
          -- only the requested levels became resident
          forM_ [-1, 10] $ \z → residentCell palette resident (tile x y z) `shouldBe` Right Nothing
      other → expectationFailure ("the materialization did not answer: " <> either show (either show (const "answered")) other)

  it "answers the list forms of a column read and of the surface as the overlay forms" $ do
    let retained = [(rng 3 5, Tagged ReplaceAir), (rng 20 22, Exact (solid "moss" 3))]
        changes = must (changesFromRuns limitless [(col 3 4, r, c) | (r, c) ← retained])
    onHeld flat [key 0 0 (-1), key 0 0 0] $ \h → do
      columnRunsOf defaultQueryLimits h (col 3 4) (rng (-2) 30) retained `shouldBe` columnRuns defaultQueryLimits h changes (col 3 4) (rng (-2) 30)
      -- the list form of the highest-occupied read takes its runs highest first
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) Nothing (reverse retained)) `shouldBe` Right (Right (Just (21, "moss", 3)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) (Just 8) []) `shouldBe` Right (Right (Just (7, "dirt", 15)))
      fmap (fmap occupantOf) (highestOccupiedOf h (col 3 4) (Just 8) [(rng 6 8, Tagged ReplaceAir)]) `shouldBe` Right (Right (Just (5, "dirt", 15)))

heldGroundSpec ∷ Spec
heldGroundSpec = describe "ground held with no type parameter" $
  it "answers from its held chunks and a stated sky level, and calls neither function" $ do
    calls ← newIORef 0
    let first = (0, 0, 0)
        second = (0, 0, 1)
        third = (0, 0, 2)
    (whole, partial) ← withGenerated (recordedSpec calls) (fail . show) $ \g → do
      whole ← evaluate (holdAll g [first, second, third])
      partial ← evaluate (holdAll g [first, second])
      pure (heldGround g whole, heldGround g partial)
    packed ← readIORef calls
    packed `shouldSatisfy` (> 0)
    cellAt whole emptyChanges (tile 0 0 39) `shouldBe` Right (solid "loam" 15)
    cellAt whole emptyChanges (tile 0 0 40) `shouldBe` Right Air
    cellAt whole emptyChanges (tile 5 5 70) `shouldBe` Right stone15
    cellAt partial emptyChanges (tile 0 0 70) `shouldBe` Left (ChunkNeeded (RegionCoord 0 0 2))
    cellAt (statedSky 40 partial) emptyChanges (tile 0 0 70) `shouldBe` Right Air
    readIORef calls `shouldReturn` packed

changesSpec ∷ Spec
changesSpec = describe "changes outside the stated levels" $ do
  let noGround = onHeld (forbidding [] tall) []
      column = col 3 4

  it "reads back a solid placed at or above the highest level, and above the sky level" $ do
    let changes = must (changesFromRuns limitless [(column, rng 128 130, Exact (solid "moss" 7)), (column, rng 100 101, Exact (solid "grass" 3))])
    noGround $ \h → do
      cellAt h changes (tile 3 4 128) `shouldBe` Right (solid "moss" 7)
      cellAt h changes (tile 3 4 100) `shouldBe` Right (solid "grass" 3)
      cellAt h changes (tile 3 4 130) `shouldBe` Right Air
      occupantOf <$> highestOccupied h changes column `shouldBe` Right (Just (129, "moss", 7))
      fmap (fmap runsOf) (columnRuns defaultQueryLimits h changes column (rng 99 131))
        `shouldBe` Right (Right [(99, 100, Air), (100, 101, solid "grass" 3), (101, 128, Air), (128, 130, solid "moss" 7), (130, 131, Air)])

  it "reads back a cell removed below the lowest level" $ do
    let changes = must (changesFromRuns limitless [(column, rng (-3) 0, Tagged ReplaceAir)])
    noGround $ \h → do
      cellAt h changes (tile 3 4 (-1)) `shouldBe` Right Air
      cellAt h changes (tile 3 4 (-4)) `shouldBe` Right stone15
      fmap (fmap runsOf) (columnRuns defaultQueryLimits h changes column (rng (-5) 0)) `shouldBe` Right (Right [(-5, -3, stone15), (-3, 0, Air)])

  it "needs no chunk where a retained run fixes its own cell, and names the chunk where it needs the ground under it" $ do
    let exact = must (changesFromRuns limitless [(column, rng 3 4, Exact (solid "moss" 7))])
        cleared = must (changesFromRuns limitless [(column, rng 3 4, Tagged ReplaceAir)])
        narrowed = must (changesFromRuns limitless [(column, rng 3 4, Tagged (ReplaceMask (must (mkCornerMask 7))))])
    onHeld tall [] $ \h → do
      cellAt h exact (tile 3 4 3) `shouldBe` Right (solid "moss" 7)
      cellAt h cleared (tile 3 4 3) `shouldBe` Right Air
      cellAt h narrowed (tile 3 4 3) `shouldBe` Left (ChunkNeeded (RegionCoord 0 0 0))
    onHeld tall [(0, 0, 0)] $ \h → cellAt h narrowed (tile 3 4 3) `shouldBe` Right (solid "stone" 7)

-- | The edits of retained changes over held chunks of 'shaped': every column holds dirt at levels 0 to 9 and grass at level 10,
-- a full block where x plus y is 0 modulo 3 and a ramp of mask 3 where it is 1, and its sky is at level 12. The columns at x 0
-- and 1 are in chunk (0, 0, 0) and the column at x 16 is in chunk (1, 0, 0).
editsSpec ∷ Spec
editsSpec = describe "edits of held ground" $ describe (gName shaped) $ do
  let dirt = solid "dirt" 15
      moss = solid "moss" 15
      grass = solid "grass"
      mask = must . mkCornerMask
      applied ∷ (Show e) ⇒ Either GroundFailure (Either e a) → a
      applied = must . must
      near = RegionCoord 0 0 0
      far = RegionCoord 1 0 0

  it "makes each kind of edit with the chunks held and reads it back" $
    onHeld shaped [(0, 0, 0), (1, 0, 0)] $ \h → do
      -- a removal of the dirt at level 5
      let removed = removeResult (applied (removeCell limitless h (tile 0 0 5) emptyChanges))
      cellAt h removed (tile 0 0 5) `shouldBe` Right Air
      removedIntervals removed (col 0 0) `shouldBe` [rng 5 6]
      cellAt h removed (tile 0 0 4) `shouldBe` Right dirt
      cellAt h removed (tile 0 0 6) `shouldBe` Right dirt
      -- a narrowing of the full grass block to three corners
      let narrowed = applied (narrowCell limitless h (tile 0 0 10) (grass 15) (mask 7) emptyChanges)
      cellAt h narrowed (tile 0 0 10) `shouldBe` Right (grass 7)
      replacementRuns narrowed (col 0 0) `shouldBe` [(rng 10 11, ReplaceMask (mask 7))]
      -- the ramp of mask 3 replaced by mask 7 of its own grass, then narrowed back to its own mask: a mask run both times
      let widened = replaceResult (applied (replaceCells limitless h [CellReplacement (tile 1 0 10) (grass 3) (grass 7)] emptyChanges))
      cellAt h widened (tile 1 0 10) `shouldBe` Right (grass 7)
      replacementRuns widened (col 1 0) `shouldBe` [(rng 10 11, ReplaceMask (mask 7))]
      let restored = applied (narrowCell limitless h (tile 1 0 10) (grass 7) (mask 3) widened)
      cellAt h restored (tile 1 0 10) `shouldBe` Right (grass 3)
      replacementRuns restored (col 1 0) `shouldBe` [(rng 10 11, ReplaceMask (mask 3))]
      -- the dirt at level 3 replaced by moss, an exact run, then given its own dirt again: no run is left
      let mossy = replaceResult (applied (replaceCells limitless h [CellReplacement (tile 0 0 3) dirt moss] emptyChanges))
      cellAt h mossy (tile 0 0 3) `shouldBe` Right moss
      exactRuns mossy (col 0 0) `shouldBe` [(rng 3 4, moss)]
      replaceResult (applied (replaceCells limitless h [CellReplacement (tile 0 0 3) moss dirt] mossy)) `shouldBe` emptyChanges
      -- two cells in two chunks, replaced together
      let pair = replaceResult (applied (replaceCells limitless h [CellReplacement (tile 0 0 4) dirt moss, CellReplacement (tile 16 0 4) dirt Air] emptyChanges))
      cellAt h pair (tile 0 0 4) `shouldBe` Right moss
      cellAt h pair (tile 16 0 4) `shouldBe` Right Air
      exactRuns pair (col 0 0) `shouldBe` [(rng 4 5, moss)]
      removedIntervals pair (col 16 0) `shouldBe` [rng 4 5]
      -- exact corner contents of the ground's own shape in both, then the ground's own cells again: no run is left
      let bank = must (mkCornerCell [(corner, must (mkMaterialId name), fill) | (corner, name, fill) ← zip3 allCorners ["dirt", "moss", "dirt", "grass"] [FullCorner, FullCorner, PartialCorner 15, PartialCorner 1]])
          banked = replaceResult (applied (replaceCells limitless h [CellReplacement (tile 0 0 4) dirt bank, CellReplacement (tile 16 0 4) dirt bank] emptyChanges))
      [cellAt h banked (tile x 0 4) | x ← [0, 16]] `shouldBe` [Right bank, Right bank]
      [exactRuns banked (col x 0) | x ← [0, 16]] `shouldBe` replicate 2 [(rng 4 5, bank)]
      replaceResult (applied (replaceCells limitless h [CellReplacement (tile 16 0 4) bank dirt, CellReplacement (tile 0 0 4) bank dirt] banked)) `shouldBe` emptyChanges

  it "edits outside the stated levels and refuses a malformed request with no chunk held" $
    onHeld (forbidding [] shaped) [] $ \h → do
      -- above the sky level, at level 20
      let placed = replaceResult (applied (replaceCells limitless h [CellReplacement (tile 3 4 20) Air (solid "moss" 7)] emptyChanges))
      cellAt h placed (tile 3 4 20) `shouldBe` Right (solid "moss" 7)
      exactRuns placed (col 3 4) `shouldBe` [(rng 20 21, solid "moss" 7)]
      -- below the lowest level, at level -1
      let dug = removeResult (applied (removeCell limitless h (tile 3 4 (-1)) emptyChanges))
      cellAt h dug (tile 3 4 (-1)) `shouldBe` Right Air
      removedIntervals dug (col 3 4) `shouldBe` [rng (-1) 0]
      -- inside the stated levels, where a read would need the chunk
      narrowCell limitless h (tile 3 4 5) Air (mask 0) emptyChanges `shouldBe` Right (Left InvalidNarrowing)
      forM_ [solid "lava" 15, must (mkCornerCell [(NorthWest, must (mkMaterialId "dirt"), FullCorner), (SouthWest, must (mkMaterialId "lava"), FullCorner)])] $ \final →
        replaceCells limitless h [CellReplacement (tile 3 4 5) dirt final] emptyChanges `shouldBe` Right (Left InvalidReplacement)

  it "names the chunk of a tile it edits that is not held, and answers once it is held" $ do
    let removal h = fmap (\o → removedIntervals (removeResult o) (col 0 0)) <$> removeCell limitless h (tile 0 0 5) emptyChanges
        narrowing h = fmap (`replacementRuns` col 0 0) <$> narrowCell limitless h (tile 0 0 10) (grass 15) (mask 7) emptyChanges
        replacing entries h = fmap (\o → (exactRuns (replaceResult o) (col 0 0), removedIntervals (replaceResult o) (col 16 0))) <$> replaceCells limitless h entries emptyChanges
        pairEntries = [CellReplacement (tile 0 0 4) dirt moss, CellReplacement (tile 16 0 4) dirt Air]
        one h = replacing [CellReplacement (tile 0 0 3) dirt moss] h
        two h = replacing pairEntries h
    onHeld shaped [] $ \h → do
      removal h `shouldBe` Left (ChunkNeeded near)
      narrowing h `shouldBe` Left (ChunkNeeded near)
      one h `shouldBe` Left (ChunkNeeded near)
      -- the pair names the same chunk in either order
      (two h, replacing (reverse pairEntries) h) `shouldBe` (Left (ChunkNeeded near), Left (ChunkNeeded near))
      -- exact runs fix the cells now, but each edit still reads the ground's own cell, and names its chunk: the pair, given
      -- in reverse, names the first tile's
      let seeded = must (changesFromRuns limitless [(col 0 0, rng 4 6, Exact moss), (col 16 0, rng 4 5, Exact moss)])
          mossPair = [CellReplacement (tile 16 0 4) moss dirt, CellReplacement (tile 0 0 4) moss dirt]
      cellAt h seeded (tile 0 0 5) `shouldBe` Right moss
      removeCell limitless h (tile 0 0 5) seeded `shouldBe` Left (ChunkNeeded near)
      narrowCell limitless h (tile 0 0 5) moss (mask 7) seeded `shouldBe` Left (ChunkNeeded near)
      replaceCells limitless h mossPair seeded `shouldBe` Left (ChunkNeeded near)
    onHeld shaped [(0, 0, 0)] $ \h → do
      removal h `shouldBe` Right (Right [rng 5 6])
      narrowing h `shouldBe` Right (Right [(rng 10 11, ReplaceMask (mask 7))])
      one h `shouldBe` Right (Right ([(rng 3 4, moss)], []))
      two h `shouldBe` Left (ChunkNeeded far)

clientSpec ∷ Spec
clientSpec = describe "a client outside the package" $ do
  let withClient = withPackageClient ["base", "deepseq", "hetoimasia-terrain"]
      header =
        [ "module Client () where"
        , ""
        , "import Hetoimasia.Terrain.Generated"
        , ""
        , "data Rock = Granite | Clay deriving (Bounded, Enum)"
        , ""
        , "chunk :: a -> b -> c -> [Stretch Rock]"
        ]

  it "compiles and runs a generator that names only the materials its type defines and the shapes the engine's type has" $
    withClient "Main.hs" definedClient $ \compile → do
      outcome ← compile Link
      case clientStatus outcome of
        ExitSuccess → pure ()
        status → expectationFailure ("the client must compile, but the compiler exited with " <> show status <> ":\n" <> clientOutput outcome)
      (status, out, err) ← runCaptured clientRunBound (proc (clientDirectory outcome </> "client") []) {cwd = Just (clientDirectory outcome)} ""
      status `shouldBe` ExitSuccess
      err `shouldBe` ""
      lines out `shouldBe` ["[\"granite\",\"clay\"]", "Right (Just (\"granite\",15))", "Right (Just (\"clay\",3))", "Right Nothing"]

  it "rejects a generator that names a material its type lacks" $
    withClient "Client.hs" (unlines (header <> ["chunk _ _ _ = [SolidStretch 4 Basalt FullBlock]"])) $ \compile → do
      outcome ← compile Typecheck
      rejectedBecause outcome "GHC-88464"
      clientOutput outcome `shouldContain` "Data constructor not in scope: Basalt"

  it "rejects a generator that names a shape the engine's type lacks" $
    withClient "Client.hs" (unlines (header <> ["chunk _ _ _ = [SolidStretch 4 Granite SteepRamp]"])) $ \compile → do
      outcome ← compile Typecheck
      rejectedBecause outcome "GHC-88464"
      clientOutput outcome `shouldContain` "Data constructor not in scope: SteepRamp"

  it "rejects a generator whose stretch names its material by a value of another type" $
    withClient "Client.hs" (unlines (header <> ["chunk _ _ _ = [SolidStretch 4 'g' FullBlock]"])) $ \compile → do
      outcome ← compile Typecheck
      rejectedBecause outcome "GHC-83865"

  it "rejects giving the chunk one source packed to the reads of another" $
    withClient "Client.hs" (mixingClient "b") $ \compile → do
      outcome ← compile Typecheck
      clientStatus outcome `shouldNotBe` ExitSuccess
      clientOutput outcome `shouldContain` "rigid type variable"

  it "accepts the same chunk in the reads of the source that packed it" $
    withClient "Client.hs" (mixingClient "a") $ \compile → do
      outcome ← compile Typecheck
      case clientStatus outcome of
        ExitSuccess → pure ()
        status → expectationFailure ("the client must compile, but the compiler exited with " <> show status <> ":\n" <> clientOutput outcome)

-- | A client that packs a chunk with source @a@ and holds it for the reads of the named source: @a@ itself, or @b@ made apart.
mixingClient ∷ String → String
mixingClient holder =
  unlines
    [ "module Client () where"
    , ""
    , "import Control.DeepSeq (NFData (..))"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Generated"
    , ""
    , "data Rock = Granite deriving (Bounded, Enum)"
    , ""
    , "instance NFData Rock where"
    , "  rnf Granite = ()"
    , ""
    , "generator :: GeneratorSpec Rock"
    , "generator = GeneratorSpec (const \"granite\") (BelowBlock Granite) 0 64 (const 10) (\\_ _ _ -> [])"
    , ""
    , "mixed :: Either GeneratedError ()"
    , "mixed = withGenerated generator Left $ \\a -> withGenerated generator Left $ \\b ->"
    , "  case packChunk a (RegionCoord 0 0 0) of"
    , "    Left _ -> Right ()"
    , "    Right chunk -> Right (const () (holding " <> holder <> " (holdChunk chunk noChunks)))"
    ]

-- | A supported client: it makes a source over its own material type, packs a chunk and reads cells from it.
definedClient ∷ String
definedClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Control.DeepSeq (NFData (..))"
    , "import Hetoimasia.Terrain.Cell"
    , "import Hetoimasia.Terrain.Changes (emptyChanges)"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Generated"
    , "import Hetoimasia.Terrain.Query"
    , "import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner)"
    , ""
    , "data Rock = Granite | Clay deriving (Bounded, Enum)"
    , ""
    , "instance NFData Rock where"
    , "  rnf Granite = ()"
    , "  rnf Clay = ()"
    , ""
    , "name :: Rock -> String"
    , "name Granite = \"granite\""
    , "name Clay = \"clay\""
    , ""
    , "chunk :: RegionCoord -> a -> b -> [Stretch Rock]"
    , "chunk _ _ _ = [SolidStretch 8 Granite FullBlock, SolidStretch 1 Clay RampN]"
    , ""
    , "main :: IO ()"
    , "main = withGenerated (GeneratorSpec name (BelowBlock Granite) 0 64 (const 10) chunk) print $ \\g -> do"
    , "  print (map materialIdString (generatedMaterials g))"
    , "  case packChunk g (RegionCoord 0 0 0) of"
    , "    Left e -> print e"
    , "    Right packed -> do"
    , "      let held = holding g (holdChunk packed noChunks)"
    , "      mapM_ (print . cellKey held) [5, 8, 20]"
    , ""
    , "cellKey :: HeldSource s -> Integer -> Either GroundFailure (Maybe (String, Int))"
    , "cellKey held z = case tileCoord 1 2 z of"
    , "  Left _ -> Right Nothing"
    , "  Right t -> fmap (fmap (\\(o, k) -> (occupantName o, cornerMaskValue (keyCorner k))) . cellOccupant) (cellAt held emptyChanges t)"
    , ""
    , "occupantName :: Occupant -> String"
    , "occupantName (UniformMaterial m) = materialIdString m"
    , "occupantName (PerCornerMaterials c) = show (contentsCorners c)"
    ]
