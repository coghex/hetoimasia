{-# LANGUAGE DataKinds #-}

-- | Examples for the function source: ground a pure function makes, read through the one source interface from the packed
-- chunks a caller holds.
--
-- Each answer is compared with a value the example states beside its function ("Test.Terrain.GeneratedFixtures"), never with a
-- recipe's answer, and none asserts an order, a time or a step count. The compile-time claims run external clients through
-- the harness in "Test.Support.ExternalClient".
module Test.Terrain.Generated (spec) where

import Control.Exception (ErrorCall (..), evaluate)
import Control.Monad (forM_)
import Data.Proxy (Proxy (..))
import GHC.TypeLits (KnownNat)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Generated
import Hetoimasia.Terrain.Palette (emptyPalette)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner, mkCornerMask)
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
  changesSpec
  clientSpec

-- | A material type whose 'Enum' ignores its argument, so the position of a material does not force the material.
data Lone = Lone
  deriving stock (Bounded)

instance Enum Lone where
  fromEnum _ = 0
  toEnum _ = Lone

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

-- | An occupied answer as its level, its material's text and its corner mask.
occupantOf ∷ Maybe Occupied → Maybe (Integer, String, Int)
occupantOf = fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), cornerMaskValue (keyCorner (occupiedShape o))))

-- | The highest solid cell of the stated cells of @[lo, hi)@, as 'occupantOf' gives it.
highestStated ∷ (Integer → Cell) → Integer → Integer → Maybe (Integer, String, Int)
highestStated at lo hi =
  case [(z, materialIdString m, cornerMaskValue (keyCorner k)) | z ← reverse [lo .. hi - 1], Just (m, k) ← [cellOccupant (at z)]] of
    found : _ → Just found
    [] → Nothing

groundSpec ∷ Spec
groundSpec = describe "answers from held chunks" $
  forM_ [flat, shaped, features] $ \gen → describe (gName gen) $ do
    let g = source (gSpec gen)
        columns = [(0, 0), (5, 7), (-1, 17), (35, -20), (2, 3)]
        held = heldOf g [regionOf x y z | (x, y) ← columns, z ← [-1, 0]]
        (lo, hi) = (-4, 101)
        levels = [lo .. hi - 1]

    forM_ [("without changes", emptyChanges, const id), ("with changes", touched columns, touchedAt)] $ \(label, changes, effect) →
      describe label $ do
        let stated x y z = effect z (gAt gen x y z)

        it "answers each cell with the stated cell" $
          forM_ columns $ \(x, y) →
            forM_ levels $ \z →
              (z, cellAt held changes (tile x y z)) `shouldBe` (z, Right (stated x y z))

        it "answers a column range with the stated cells, coalesced" $
          forM_ columns $ \(x, y) →
            fmap (fmap runsOf) (columnRuns defaultQueryLimits held changes (col x y) (rng lo hi))
              `shouldBe` Right (Right (cellsToRuns [(z, stated x y z) | z ← levels]))

        it "answers the highest occupied cell" $
          forM_ columns $ \(x, y) →
            fmap occupantOf (highestOccupied held changes (col x y)) `shouldBe` Right (highestStated (stated x y) lo hi)

        it "materializes the stated cells" $
          forM_ columns $ \(x, y) →
            case materialize 256 held changes emptyPalette emptyResident (col x y) (rng lo hi) of
              Right (Right (palette, resident)) →
                forM_ levels $ \z →
                  (z, residentCell palette resident (tile x y z)) `shouldBe` (z, Right (Just (stated x y z)))
              other → expectationFailure ("materialize did not answer: " <> either show (either show (const "answered")) other)

makingSpec ∷ Spec
makingSpec = describe "making a source" $ do
  let plain = specOf 0 64 (const 10) (\_ _ _ → [])
      refusal = either Just (const Nothing)
      past = axisMaxValue + 1

  it "declares every value of the material type, in the type's order" $
    fmap generatedMaterials (mkGenerated plain) `shouldBe` Right (map (must . mkMaterialId) ["stone", "dirt", "grass", "moss"])

  it "calls neither the sky-level function nor the chunk function" $ do
    let calling = specOf 0 64 (error "the sky-level function was called") (error "the chunk function was called")
    refusal (mkGenerated calling) `shouldBe` Nothing

  it "accepts 4,095 materials and refuses 4,096" $ do
    let wide ∷ ∀ n. KnownNat n ⇒ Proxy n → Either GeneratedError GeneratedSource
        wide _ =
          mkGenerated
            GeneratorSpec
              { genMaterialName = named
              , genBelowMaterial = Wide 0
              , genLowest = 0
              , genHighest = 1
              , genSkyLevel = const 0
              , genChunk = \_ _ _ → []
              }
          where
            named ∷ Wide n → String
            named (Wide i) = "material" <> show i
    fmap (length . generatedMaterials) (wide (Proxy ∷ Proxy 4095)) `shouldBe` Right 4095
    refusal (wide (Proxy ∷ Proxy 4096)) `shouldBe` Just (GeneratedTooManyMaterials 4095)

  it "refuses a mapping that yields an invalid identifier" $
    refusal (mkGenerated plain {genMaterialName = \m → if m == Dirt then "" else matName m}) `shouldBe` Just (GeneratedInvalidMaterialId 1 EmptyMaterialId)

  it "refuses a mapping that yields a duplicate identifier" $
    refusal (mkGenerated plain {genMaterialName = \m → if m == Moss then "dirt" else matName m}) `shouldBe` Just (GeneratedDuplicateMaterialId 3 "dirt")

  it "refuses a lowest level above the highest" $
    refusal (mkGenerated plain {genLowest = 5, genHighest = 4}) `shouldBe` Just (GeneratedLowestAboveHighest 5 4)

  it "accepts a lowest level equal to the highest" $
    fmap generatedLowest (mkGenerated plain {genLowest = 5, genHighest = 5}) `shouldBe` Right 5

  it "refuses a level outside the supported levels, and accepts the supported extremes" $ do
    refusal (mkGenerated plain {genLowest = axisMinValue - 1}) `shouldBe` Just (GeneratedLowestOutside (axisMinValue - 1))
    refusal (mkGenerated plain {genLowest = 0, genHighest = past + 1}) `shouldBe` Just (GeneratedHighestOutside (past + 1))
    refusal (mkGenerated plain {genLowest = past + 1, genHighest = past + 1}) `shouldBe` Just (GeneratedLowestOutside (past + 1))
    -- the lowest level is the first that may vary, so it is a supported level; the highest is an exclusive endpoint
    refusal (mkGenerated plain {genLowest = past, genHighest = past}) `shouldBe` Just (GeneratedLowestOutside past)
    fmap (\g → (generatedLowest g, generatedHighest g)) (mkGenerated plain {genLowest = axisMaxValue, genHighest = past})
      `shouldBe` Right (axisMaxValue, past)
    fmap (\g → (generatedLowest g, generatedHighest g)) (mkGenerated plain {genLowest = axisMinValue, genHighest = past})
      `shouldBe` Right (axisMinValue, past)

-- | The failure of packing a chunk, if any.
failureOf ∷ Either ChunkFailure a → Maybe ChunkFailure
failureOf = either Just (const Nothing)

packingSpec ∷ Spec
packingSpec = describe "packing a chunk" $ do
  let region rz = RegionCoord 1 (-1) (fromInteger rz)
      columnOf = col 19 (-11)
      -- The chunk of region (1, -1, rz) with its column at local (3, 5) given by the example; every other column holds
      -- only what the stated levels require.
      withColumn lowest highest sky stretches rz =
        packChunk
          ( source
              ( specOf
                  lowest
                  highest
                  (\c → if c == columnOf then sky else lowest)
                  (\_ lx ly → if (lx, ly) == (3, 5) then stretches else required lowest rz)
              )
          )
          (region rz)
      required lowest rz = case max 0 (min 32 (lowest - rz * 32)) of
        0 → []
        n → [SolidStretch (fromInteger n) Stone FullBlock]
      belowGround = [SolidStretch 32 Stone FullBlock]

  it "accepts a column whose stretches fill the chunk exactly" $
    failureOf (withColumn 0 64 32 [SolidStretch 20 Dirt FullBlock, SolidStretch 12 Stone FullBlock] 0) `shouldBe` Nothing

  it "fails a column whose stretches pass the top of the chunk, naming the column" $ do
    failureOf (withColumn 0 64 40 [SolidStretch 20 Dirt FullBlock, AirStretch 13] 0) `shouldBe` Just (StretchesPastTop columnOf)
    failureOf (withColumn 0 64 40 [AirStretch maxBound, AirStretch 1] 0) `shouldBe` Just (StretchesPastTop columnOf)

  it "accepts a solid that ends at the sky level and fails one above it" $ do
    failureOf (withColumn 0 64 10 [SolidStretch 10 Dirt FullBlock] 0) `shouldBe` Nothing
    failureOf (withColumn 0 64 10 [SolidStretch 11 Dirt FullBlock] 0) `shouldBe` Just (SolidAboveSky columnOf)
    failureOf (withColumn 0 64 5 [AirStretch 5, SolidStretch 1 Dirt FullBlock] 0) `shouldBe` Just (SolidAboveSky columnOf)

  it "accepts the sky level at the stated levels and fails one outside them" $ do
    failureOf (withColumn 0 64 0 [] 0) `shouldBe` Nothing
    failureOf (withColumn 0 64 64 [] 0) `shouldBe` Nothing
    failureOf (withColumn 0 64 (-1) [] 0) `shouldBe` Just (SkyOutsideLevels columnOf)
    failureOf (withColumn 0 64 65 [] 0) `shouldBe` Just (SkyOutsideLevels columnOf)

  it "accepts the named material as a full block below the lowest level" $
    failureOf (withColumn 0 64 0 belowGround (-1)) `shouldBe` Nothing

  it "fails anything else below the lowest level, naming the column" $ do
    failureOf (withColumn 0 64 0 [SolidStretch 31 Stone FullBlock] (-1)) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 0 64 0 [SolidStretch 32 Dirt FullBlock] (-1)) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 0 64 0 [SolidStretch 32 Stone RampN] (-1)) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 0 64 0 [AirStretch 32] (-1)) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 0 64 0 [] (-1)) `shouldBe` Just (ContradictsLevels columnOf)

  it "checks the promise below the lowest level in a chunk that straddles it, the implied air included" $ do
    failureOf (withColumn 10 64 20 [SolidStretch 10 Stone FullBlock, SolidStretch 5 Dirt FullBlock] 0) `shouldBe` Nothing
    failureOf (withColumn 10 64 20 [SolidStretch 8 Stone FullBlock] 0) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 10 64 20 [AirStretch 3, SolidStretch 10 Stone FullBlock] 0) `shouldBe` Just (ContradictsLevels columnOf)

  it "fails a solid at or above the highest level, naming the column" $ do
    failureOf (withColumn 0 10 10 [SolidStretch 10 Dirt FullBlock] 0) `shouldBe` Nothing
    failureOf (withColumn 0 10 10 [SolidStretch 11 Dirt FullBlock] 0) `shouldBe` Just (ContradictsLevels columnOf)
    failureOf (withColumn 0 10 10 [AirStretch 10, SolidStretch 1 Dirt FullBlock] 0) `shouldBe` Just (ContradictsLevels columnOf)

  it "fails a chunk outside the supported levels" $ do
    let outside = RegionCoord 0 0 (2 ^ (57 ∷ Int))
    failureOf (packChunk (source (specOf 0 64 (const 0) (\_ _ _ → []))) outside) `shouldBe` Just (ChunkOutsideSupported outside)

  it "yields no cell of a chunk that failed: a read names the chunk it lacks" $ do
    let g = source (specOf 0 64 (const 5) (\_ lx ly → if (lx, ly) == (3, 5) then [SolidStretch 10 Dirt FullBlock] else []))
        failed = packChunk g (region 0)
        chunks = either (const noChunks) (`holdChunk` noChunks) failed
    failureOf failed `shouldBe` Just (SolidAboveSky columnOf)
    cellAt (holding g chunks) emptyChanges (tile 19 (-11) 2) `shouldBe` Left (ChunkNeeded (region 0))
    cellAt (holding g chunks) emptyChanges (tile 20 (-11) 2) `shouldBe` Left (ChunkNeeded (region 0))

  it "raises at the packing when the function throws for one column" $ do
    let g = source (specOf 0 64 (const 0) (\_ lx ly → if (lx, ly) == (7, 9) then error "no ground here" else []))
    evaluate (packChunk g (RegionCoord 0 0 1)) `shouldThrow` (\(ErrorCall message) → message == "no ground here")

  it "raises at the packing when a stretch names its material by a failing value" $ do
    let g = source (specOf 0 64 (const 0) (\_ lx _ → if lx == 2 then [SolidStretch 1 (error "no material here") FullBlock] else []))
    evaluate (packChunk g (RegionCoord 0 0 1)) `shouldThrow` (\(ErrorCall message) → message == "no material here")

  it "forces a stretch's material even where the type's Enum ignores its argument" $ do
    let lone =
          must . mkGenerated $
            GeneratorSpec
              { genMaterialName = const "lone"
              , genBelowMaterial = Lone
              , genLowest = 0
              , genHighest = 64
              , genSkyLevel = const 64
              , genChunk = \_ _ _ → [SolidStretch 1 (error "material unavailable") FullBlock]
              }
    evaluate (packChunk lone (RegionCoord 0 0 0)) `shouldThrow` (\(ErrorCall message) → message == "material unavailable")

  it "does not raise out of a packed chunk" $ do
    -- packing forced every column, so reading the chunk cannot meet the function, which fails for every other chunk
    let g = source (specOf 0 64 (const 11) (\r _ _ → if r == RegionCoord 0 0 0 then [SolidStretch 10 Dirt FullBlock] else error "the chunk function was called again"))
        chunk = must (packChunk g (RegionCoord 0 0 0))
    cellAt (holding g (holdChunk chunk noChunks)) emptyChanges (tile 15 15 9) `shouldBe` Right (solid "dirt" 15)
    cellAt (holding g (holdChunk chunk noChunks)) emptyChanges (tile 15 15 10) `shouldBe` Right Air

demandSpec ∷ Spec
demandSpec = describe "what a read asks the caller for" $ do
  let gTall = source (gSpec tall)
      key x y z = (x, y, z)
      origin = RegionCoord 0 0
      -- the same ground, with a chunk function that fails for any chunk but those listed
      guarded gen listed = source (gSpec (forbidding listed gen))

  it "names exactly the chunk a cell needs" $ do
    cellAt (heldOf gTall [key 0 0 0]) emptyChanges (tile 3 4 40) `shouldBe` Left (ChunkNeeded (origin 1))
    cellAt (heldOf gTall [key 0 0 0]) emptyChanges (tile 3 4 30) `shouldBe` Right stone15
    cellAt (heldOf gTall [key 1 0 0]) emptyChanges (tile 3 4 30) `shouldBe` Left (ChunkNeeded (origin 0))
    cellAt (heldOf gTall []) emptyChanges (tile (-1) 40 10) `shouldBe` Left (ChunkNeeded (RegionCoord (-1) 2 0))

  it "answers cells below the lowest level, at or above the highest and at or above the sky with no chunk" $ do
    let held = heldOf (guarded tall []) []
    forM_ [(-40, stone15), (-1, stone15), (64, Air), (100, Air), (127, Air), (128, Air), (5000, Air)] $ \(z, cell) →
      (z, cellAt held emptyChanges (tile 9 9 z)) `shouldBe` (z, Right cell)

  it "asks for a column read only the chunks its range meets below the sky level and inside the stated levels" $ do
    let g = guarded tall [key 0 0 0, key 0 0 1]
        runsOver held lo hi = fmap (fmap runsOf) (columnRuns defaultQueryLimits held emptyChanges (col 3 4) (rng lo hi))
    runsOver (heldOf g [key 0 0 0, key 0 0 1]) (-10) 100 `shouldBe` Right (Right [(-10, 64, stone15), (64, 100, Air)])
    runsOver (heldOf g [key 0 0 0, key 0 0 1]) 40 50 `shouldBe` Right (Right [(40, 50, stone15)])
    -- a range that meets a chunk the caller does not hold names it: the first one missing, going up
    runsOver (heldOf g [key 0 0 0]) (-10) 100 `shouldBe` Left (ChunkNeeded (origin 1))
    runsOver (heldOf g [key 0 0 1]) (-10) 100 `shouldBe` Left (ChunkNeeded (origin 0))
    runsOver (heldOf g [key 0 0 0]) 0 32 `shouldBe` Right (Right [(0, 32, stone15)])

  it "joins equal runs across a chunk boundary before it applies the run limit" $ do
    let held = heldOf gTall [key 0 0 0, key 0 0 1]
        limit1 = defaultQueryLimits {limitReturnedRuns = 1}
    fmap (fmap runsOf) (columnRuns limit1 held emptyChanges (col 3 4) (rng 0 64)) `shouldBe` Right (Right [(0, 64, stone15)])
    fmap (fmap runsOf) (columnRuns limit1 held emptyChanges (col 3 4) (rng 0 70)) `shouldBe` Right (Left (TooManyRuns 1))

  it "refuses an oversized range with no chunk held" $
    columnRuns defaultQueryLimits (heldOf gTall []) emptyChanges (col 0 0) (rng 0 8193) `shouldBe` Right (Left (RangeTooLarge 8193 8192))

  it "starts a highest-occupied read at the sky level and asks for one chunk at a time" $ do
    -- the sky is at level 64, the first level of chunk 2: the chunk holding level 63 is chunk 1
    highestOccupied (heldOf gTall []) emptyChanges (col 3 4) `shouldBe` Left (ChunkNeeded (origin 1))
    occupantOf <$> highestOccupied (heldOf (guarded tall [key 0 0 1]) [key 0 0 1]) emptyChanges (col 3 4) `shouldBe` Right (Just (63, "stone", 15))
    let open = source (gSpec tallOpen)
    highestOccupied (heldOf open [key 0 0 1]) emptyChanges (col 3 4) `shouldBe` Left (ChunkNeeded (origin 0))
    occupantOf <$> highestOccupied (heldOf open [key 0 0 0, key 0 0 1]) emptyChanges (col 3 4) `shouldBe` Right (Just (31, "stone", 15))

  it "ends a highest-occupied read at the lowest level, where the named material answers" $ do
    let held = heldOf (guarded allAir []) []
        removeAt z = must (changesFromRuns limitless [(col 3 4, rng z (z + 1), Tagged ReplaceAir)])
    occupantOf <$> highestOccupied held emptyChanges (col 3 4) `shouldBe` Right (Just (-1, "stone", 15))
    occupantOf <$> highestOccupied held (removeAt (-1)) (col 3 4) `shouldBe` Right (Just (-2, "stone", 15))

  it "finds no occupied cell in a column that has nothing below its lowest level to fall back on" $ do
    let bottom = axisMinValue
        bare = source (specOf bottom 64 (const bottom) (\_ _ _ → error "no chunk is needed"))
    highestOccupied (heldOf bare []) emptyChanges (col 3 4) `shouldBe` Right Nothing

  it "uses a sky level outside the stated levels for no level that does not depend on it" $ do
    let held = heldOf (source ((gSpec flat) {genSkyLevel = const 100})) []
        column = col 6 6
    cellAt held emptyChanges (tile 6 6 (-1)) `shouldBe` Right stone15
    cellAt held emptyChanges (tile 6 6 64) `shouldBe` Right Air
    cellAt held emptyChanges (tile 6 6 10) `shouldBe` Left (SkyLevelOutside column)
    highestOccupied held emptyChanges column `shouldBe` Left (SkyLevelOutside column)

  it "does not read a chunk another source packed" $ do
    let ours = source (gSpec tall)
        renamed = source ((gSpec tall) {genMaterialName = \m → "other-" <> matName m})
        relevelled = source ((gSpec tall) {genHighest = 129})
    forM_ [(renamed, "other-stone"), (relevelled, "stone")] $ \(other, name) → do
      let theirs = holdAll other [key 0 0 0]
      cellAt (holding ours theirs) emptyChanges (tile 3 4 30) `shouldBe` Left (ChunkNeeded (origin 0))
      cellAt (holding other theirs) emptyChanges (tile 3 4 30) `shouldBe` Right (solid name 15)

  it "lets a retained solid above the sky level decide, before the ground under it is asked for" $ do
    let retained = [(rng 100 101, Exact (solid "moss" 7))]
        changes = must (changesFromRuns limitless [(col 3 4, rng 100 101, Exact (solid "moss" 7))])
    fmap occupantOf (highestOccupiedOf (heldOf gTall []) (col 3 4) Nothing retained) `shouldBe` Right (Just (100, "moss", 7))
    fmap occupantOf (highestOccupiedOf (heldOf gTall []) (col 3 4) (Just 64) retained) `shouldBe` Right (Just (100, "moss", 7))
    fmap occupantOf (highestOccupied (heldOf gTall []) changes (col 3 4)) `shouldBe` Right (Just (100, "moss", 7))
    -- below it the ground is still asked for, and the solid does not hide a lower chunk's absence from a read that needs it
    cellAt (heldOf gTall []) changes (tile 3 4 40) `shouldBe` Left (ChunkNeeded (origin 1))

  it "takes a retained run that fixes its cells for the whole of its span, whatever the ground under it" $ do
    let g = source (specOf 0 64 (error "the sky-level function was called") (\_ _ _ → error "the chunk function was called"))
        held = heldOf g []
        exact = must (changesFromRuns limitless [(col 3 4, rng 3 4, Exact (solid "moss" 7))])
        cleared = [(rng 0 64, Tagged ReplaceAir)]
    fmap (fmap runsOf) (columnRuns defaultQueryLimits held exact (col 3 4) (rng 3 4)) `shouldBe` Right (Right [(3, 4, solid "moss" 7)])
    fmap (fmap runsOf) (columnRunsOf defaultQueryLimits held (col 3 4) (rng 0 64) cleared) `shouldBe` Right (Right [(0, 64, Air)])
    -- a removal over 64 levels is not walked chunk by chunk: the highest cell under it is the named material
    fmap occupantOf (highestOccupiedOf held (col 3 4) (Just 64) cleared) `shouldBe` Right (Just (-1, "stone", 15))

  it "materializes sparsely: a column that needs an absent chunk names it and returns nothing" $ do
    let requests = [(col 3 4, rng 0 10), (col 3 4, rng 40 50)]
        materializeWith held = materializeColumns 256 held emptyChanges emptyPalette emptyResident requests
    case materializeWith (heldOf gTall [key 0 0 0]) of
      Left failure → failure `shouldBe` ChunkNeeded (origin 1)
      Right _ → expectationFailure "the second column needed a chunk that is not held"
    case materializeWith (heldOf gTall [key 0 0 0, key 0 0 1]) of
      Right (Right (palette, resident)) → do
        forM_ ([0 .. 9] <> [40 .. 49]) $ \z → residentCell palette resident (tile 3 4 z) `shouldBe` Right (Just stone15)
        -- only the requested levels became resident
        forM_ [-1, 10, 39, 50] $ \z → residentCell palette resident (tile 3 4 z) `shouldBe` Right Nothing
      other → expectationFailure ("the materialization did not answer: " <> either show (either show (const "answered")) other)

  it "answers the list forms of a column read and of the surface as the overlay forms" $ do
    let held = heldOf (source (gSpec flat)) [key 0 0 (-1), key 0 0 0]
        retained = [(rng 3 5, Tagged ReplaceAir), (rng 20 22, Exact (solid "moss" 3))]
        changes = must (changesFromRuns limitless [(col 3 4, r, c) | (r, c) ← retained])
    columnRunsOf defaultQueryLimits held (col 3 4) (rng (-2) 30) retained `shouldBe` columnRuns defaultQueryLimits held changes (col 3 4) (rng (-2) 30)
    fmap occupantOf (highestOccupiedOf held (col 3 4) Nothing retained) `shouldBe` Right (Just (21, "moss", 3))
    fmap occupantOf (highestOccupiedOf held (col 3 4) (Just 8) []) `shouldBe` Right (Just (7, "dirt", 15))
    fmap occupantOf (highestOccupiedOf held (col 3 4) (Just 8) [(rng 6 8, Tagged ReplaceAir)]) `shouldBe` Right (Just (5, "dirt", 15))

changesSpec ∷ Spec
changesSpec = describe "changes outside the stated levels" $ do
  let g = source (gSpec tall)
      noGround = heldOf (source (gSpec (forbidding [] tall))) []
      column = col 3 4

  it "reads back a solid placed at or above the highest level, and above the sky level" $ do
    let changes = must (changesFromRuns limitless [(column, rng 128 130, Exact (solid "moss" 7)), (column, rng 100 101, Exact (solid "grass" 3))])
    cellAt noGround changes (tile 3 4 128) `shouldBe` Right (solid "moss" 7)
    cellAt noGround changes (tile 3 4 100) `shouldBe` Right (solid "grass" 3)
    cellAt noGround changes (tile 3 4 130) `shouldBe` Right Air
    occupantOf <$> highestOccupied noGround changes column `shouldBe` Right (Just (129, "moss", 7))
    fmap (fmap runsOf) (columnRuns defaultQueryLimits noGround changes column (rng 99 131))
      `shouldBe` Right (Right [(99, 100, Air), (100, 101, solid "grass" 3), (101, 128, Air), (128, 130, solid "moss" 7), (130, 131, Air)])

  it "reads back a cell removed below the lowest level" $ do
    let changes = must (changesFromRuns limitless [(column, rng (-3) 0, Tagged ReplaceAir)])
    cellAt noGround changes (tile 3 4 (-1)) `shouldBe` Right Air
    cellAt noGround changes (tile 3 4 (-4)) `shouldBe` Right stone15
    fmap (fmap runsOf) (columnRuns defaultQueryLimits noGround changes column (rng (-5) 0)) `shouldBe` Right (Right [(-5, -3, stone15), (-3, 0, Air)])

  it "needs no chunk where a retained run fixes its own cell, and names the chunk where it needs the ground under it" $ do
    let exact = must (changesFromRuns limitless [(column, rng 3 4, Exact (solid "moss" 7))])
        cleared = must (changesFromRuns limitless [(column, rng 3 4, Tagged ReplaceAir)])
        narrowed = must (changesFromRuns limitless [(column, rng 3 4, Tagged (ReplaceMask (must (mkCornerMask 7))))])
    cellAt (heldOf g []) exact (tile 3 4 3) `shouldBe` Right (solid "moss" 7)
    cellAt (heldOf g []) cleared (tile 3 4 3) `shouldBe` Right Air
    cellAt (heldOf g []) narrowed (tile 3 4 3) `shouldBe` Left (ChunkNeeded (RegionCoord 0 0 0))
    cellAt (heldOf g [(0, 0, 0)]) narrowed (tile 3 4 3) `shouldBe` Right (solid "stone" 7)

clientSpec ∷ Spec
clientSpec = describe "a client outside the package" $ do
  let withClient = withPackageClient ["base", "hetoimasia-terrain"]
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

-- | A supported client: it makes a source over its own material type, packs a chunk and reads cells from it.
definedClient ∷ String
definedClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Cell"
    , "import Hetoimasia.Terrain.Changes (emptyChanges)"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Generated"
    , "import Hetoimasia.Terrain.Query"
    , "import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner)"
    , ""
    , "data Rock = Granite | Clay deriving (Bounded, Enum)"
    , ""
    , "name :: Rock -> String"
    , "name Granite = \"granite\""
    , "name Clay = \"clay\""
    , ""
    , "chunk :: RegionCoord -> a -> b -> [Stretch Rock]"
    , "chunk _ _ _ = [SolidStretch 8 Granite FullBlock, SolidStretch 1 Clay RampN]"
    , ""
    , "main :: IO ()"
    , "main = case mkGenerated (GeneratorSpec name Granite 0 64 (const 10) chunk) of"
    , "  Left e -> print e"
    , "  Right g -> do"
    , "    print (map materialIdString (generatedMaterials g))"
    , "    case packChunk g (RegionCoord 0 0 0) of"
    , "      Left e -> print e"
    , "      Right packed -> do"
    , "        let held = holding g (holdChunk packed noChunks)"
    , "        mapM_ (print . cellKey held) [5, 8, 20]"
    , ""
    , "cellKey :: HeldSource -> Integer -> Either GroundFailure (Maybe (String, Int))"
    , "cellKey held z = case tileCoord 1 2 z of"
    , "  Left _ -> Right Nothing"
    , "  Right t -> fmap (fmap (\\(m, k) -> (materialIdString m, cornerMaskValue (keyCorner k))) . cellOccupant) (cellAt held emptyChanges t)"
    ]
