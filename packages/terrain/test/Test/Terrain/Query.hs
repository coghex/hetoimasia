-- | Examples for queries over function ground plus retained removals: complete column ranges and their limits, the highest
-- occupied cell at the top of the supported levels, the material identifiers and intervals a caller checks, and the
-- comparison with the independent model across the whole supported width.
--
-- Every expected value is a literal, a cell a function states beside it ("Test.Terrain.GeneratedFixtures"), or the
-- independent model reading that ground as plain data ("Test.Terrain.Model").
module Test.Terrain.Query (spec) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.List (nub, permutations)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Generated
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (ShapeKey, allShapeKeys, cornerMaskValue, keyCorner, mkCornerMask, resolveCorner)
import System.Mem.StableName (StableName, makeStableName)
import Test.Hspec
import qualified Test.Terrain.GeneratedFixtures as F
import qualified Test.Terrain.Query.Left as Left
import Test.Terrain.GeneratedFixtures (Mat (..), cellGen, gSpec, layered, onHeld, rng, tile, withSource)
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mustChanges ∷ [(Column, ZRange)] → Changes
mustChanges = either (error . show) id . changesFromIntervals limitless

-- | The recipe's one layer: corner 3 of stone on the four highest supported levels; air everywhere below them.
summit ∷ F.Gen
summit = layered "corner 3 on the four highest supported levels" [(highest - 3, topEnd, Just (Stone, 3))] []

-- | The recipe's 513 layers: corner 15 of dirt at each level 4i for i from 0 to 512, one level each, and air everywhere
-- else.
quarter ∷ F.Gen
quarter = layered "one level of dirt in four" [(4 * i, 4 * i + 1, Just (Dirt, 15)) | i ← [0 .. 512]] []

-- | The recipe's records across the whole supported width: corner 12 of dirt on the two lowest supported levels and corner
-- 15 of moss on the two highest, and in column (0, 0) a patch of air at the lowest level and one of corner 15 of dirt at the
-- highest; air between.
extremesLayers ∷ [F.GroundRecord]
extremesLayers = [(lowest, lowest + 2, Just (Dirt, 12)), (highest - 1, topEnd, Just (Moss, 15))]

extremesPatches ∷ [((Integer, Integer), F.GroundRecord)]
extremesPatches = [((0, 0), (lowest, lowest + 1, Nothing)), ((0, 0), (highest, topEnd, Just (Dirt, 15)))]

extremes ∷ F.Gen
extremes = layered "dirt at the bottom of the supported levels and moss at the top" extremesLayers extremesPatches

extremesStated ∷ Stated
extremesStated =
  Stated lowest topEnd "stone" (F.layeredSky extremesLayers extremesPatches) (\x y z → fmap (\(m, k) → (F.matName m, k)) (F.layeredCell extremesLayers extremesPatches x y z))

-- | The recipe 'soilOverStone' as records: corner 15 of stone from the lowest supported level up to level -3 and of dirt on
-- levels -3 to 0, in every column.
soilLayers ∷ [F.GroundRecord]
soilLayers = [(lowest, -3, Just (Stone, 15)), (-3, 1, Just (Dirt, 15))]

-- | The chunk that holds the highest supported level of column (0, 0).
summitChunk ∷ (Integer, Integer, Integer)
summitChunk = F.regionOf 0 0 highest

spec ∷ Spec
spec = describe "Queries and removals" $ do
  cellSpec
  rangeSpec
  surfaceSpec
  removalSpec
  modelSpec
  identifierSpec
  intervalSpec
  heldSpec
  Left.left

-- | The recipe of each of the 15 occupied keys, one recipe a column: the key of 'allShapeKeys' numbered x, in stone, at level
-- 0 of column (x, 0) for x from 0 to 14, its one record; air everywhere else.
everyKey ∷ F.Gen
everyKey = layered "each occupied key in its own column" [] [((x, 0), (0, 1, Just (Stone, maskOf key))) | (x, key) ← zip [0 ..] allShapeKeys]

-- | A key's corner mask.
maskOf ∷ ShapeKey → Int
maskOf = cornerMaskValue . keyCorner

-- | The recipe 'soilOverStone': corner 15 of stone from the lowest supported level up to level -3, the full block below the
-- function's lowest level, -3, and corner 15 of dirt on levels -3 to 0, in every column; air from the sky at level 1 up.
soilStone ∷ F.Gen
soilStone = cellGen "dirt on levels -3 to 0 over stone" (-3) 64 (\_ _ → 1) (\_ _ _ → Just (Dirt, 15))

-- | The same ground as plain data.
soilStated ∷ Stated
soilStated = Stated (-3) 64 "stone" (\_ _ → 1) (\_ _ _ → Just ("dirt", 15))

-- | The chunks holding the given levels of the given columns.
regionsAt ∷ [(Integer, Integer)] → [Integer] → [(Integer, Integer, Integer)]
regionsAt columns levels = nub [F.regionOf x y z | (x, y) ← columns, z ← levels]

-- | The geometry table's key of a nonzero corner mask.
keyOf ∷ Int → ShapeKey
keyOf = fromMaybe (error "corner zero") . resolveCorner . either (error . show) id . mkCornerMask

cellSpec ∷ Spec
cellSpec = describe "cell queries" $ do
  it "answers air or a material with a shape, in a soil-over-stone source" $
    onHeld soilStone (regionsAt [(0, 0)] [-3 .. 0]) $ \h → do
      cellAt h emptyChanges (tile 0 0 1) `shouldBe` Right Air
      cellAt h emptyChanges (tile 0 0 (-1)) `shouldBe` Right (F.solid "dirt" 15)
      cellAt h emptyChanges (tile 0 0 (-3)) `shouldBe` Right (F.solid "dirt" 15)
      cellAt h emptyChanges (tile 0 0 (-4)) `shouldBe` Right (F.solid "stone" 15)
  it "read as distinct keys in a cell, in the highest occupied cell and in a layer pair" $
    -- the five recipes, one a column, all stone: a cell of corner 15 at level 0 of column 0 and of corner 12 in column 1;
    -- corner 15 from the lowest supported level up to level 4 in column 2 and corner 12 in column 3; and in column 4 the
    -- layer pair, corner 15 from the lowest supported level up to level 2 under corner 12 on levels 2 and 3
    let corners =
          layered "corner 15 and corner 12 of stone" [] $
            [((0, 0), (0, 1, Just (Stone, 15))), ((1, 0), (0, 1, Just (Stone, 12))), ((2, 0), (lowest, 4, Just (Stone, 15))), ((3, 0), (lowest, 4, Just (Stone, 12)))]
              <> [((4, 0), (lowest, 2, Just (Stone, 15))), ((4, 0), (2, 4, Just (Stone, 12)))]
     in onHeld corners (regionsAt [(x, 0) | x ← [0 .. 4]] [0]) $ \h → do
          fmap cellShapeKey (cellAt h emptyChanges (tile 0 0 0)) `shouldBe` Right (Just (keyOf 15))
          fmap cellShapeKey (cellAt h emptyChanges (tile 1 0 0)) `shouldBe` Right (Just (keyOf 12))
          keyOf 12 `shouldSatisfy` (/= keyOf 15)
          fmap (fmap occupiedShape) (highestOccupied h emptyChanges (F.col 2 0)) `shouldBe` Right (Just (keyOf 15))
          fmap (fmap occupiedShape) (highestOccupied h emptyChanges (F.col 3 0)) `shouldBe` Right (Just (keyOf 12))
          fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 4 0) (rng 0 4))
            `shouldBe` Right (Right [(0, 2, F.solid "stone" 15), (2, 4, F.solid "stone" 12)])
  it "equals the geometry table's key for each of the 15 occupied keys, and air has none" $ do
    onHeld everyKey (foldr (\r rs → if r `elem` rs then rs else r : rs) [] [F.regionOf x 0 z | x ← [0 .. 14], z ← [0, 1]]) $ \h → do
      length allShapeKeys `shouldBe` 15
      forM_ (zip [0 ..] allShapeKeys) $ \(x, key) → do
        fmap cellShapeKey (cellAt h emptyChanges (tile x 0 0)) `shouldBe` Right (Just key)
        fmap (fmap snd . cellOccupant) (cellAt h emptyChanges (tile x 0 0)) `shouldBe` Right (Just key)
        fmap (fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o))) (highestOccupied h emptyChanges (F.col x 0))
          `shouldBe` Right (Just (0, "stone", key))
      cellShapeKey Air `shouldBe` Nothing
    -- the recipe of one column holding a record of air at level 0, read from its held chunk; then the recipe with no records
    onHeld (layered "a record of air at level 0" [] [((0, 0), (0, 1, Nothing))]) [F.regionOf 0 0 0] $ \h →
      fmap cellShapeKey (cellAt h emptyChanges (tile 0 0 0)) `shouldBe` Right Nothing
    onHeld (layered "nothing at all" [] []) [] $ \h →
      fmap cellShapeKey (cellAt h emptyChanges (tile 0 0 5)) `shouldBe` Right Nothing
  it "answers the same for any request order" $
    onHeld soilStone (regionsAt [(1, 2)] [-3 .. 0]) $ \h → do
      let zs = [5, -4, 0, lowest, highest, -3, -2, 1, -1000000]
          at z = fmap fromCell (cellAt h emptyChanges (tile 1 2 z))
          expected z = Right (statedCell soilStated [] (1, 2, z))
      forM_ (take 24 (permutations zs)) $ \order →
        map at order `shouldBe` map expected order

rangeSpec ∷ Spec
rangeSpec = describe "column ranges" $ do
  it "returns the complete range as coalesced runs, air included" $
    onHeld soilStone (regionsAt [(0, 0)] [-6 .. 0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng (-6) 4))
        `shouldBe` Right (Right [(-6, -3, F.solid "stone" 15), (-3, 1, F.solid "dirt" 15), (1, 4, Air)])
  it "coalesces adjacent equal values and keeps adjacent different ones" $
    -- the recipe's four layers, one stretch each: corner 15 of dirt on levels 0 to 2 and again on levels 3 to 5, which meet at
    -- level 3, corner 12 of dirt on levels 6 and 7 and corner 12 of grass at level 8; air everywhere else
    onHeld (layered "dirt 15 twice, dirt 12 and grass 12" [(0, 3, Just (Dirt, 15)), (3, 6, Just (Dirt, 15)), (6, 8, Just (Dirt, 12)), (8, 9, Just (Grass, 12))] []) (regionsAt [(0, 0)] [0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng 0 9))
        `shouldBe` Right (Right [(0, 6, F.solid "dirt" 15), (6, 8, F.solid "dirt" 12), (8, 9, F.solid "grass" 12)])
  it "covers the requested interval contiguously from end to end" $
    -- the recipe 'soilOverStone' with two patches of column (0, 0): air on levels -2 and -1 and corner 9 of dirt on levels 3
    -- and 4
    onHeld (layered "dirt over stone with a pocket and a ledge" soilLayers [((0, 0), (-2, 0, Nothing)), ((0, 0), (3, 5, Just (Dirt, 9)))]) (regionsAt [(0, 0)] [-10 .. 4]) $ \h → do
      let runs = either (error . show) (either (error . show) F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng (-10) 20))
      fmap (\(lo, _, _) → lo) (take 1 runs) `shouldBe` [-10]
      fmap (\(_, hi, _) → hi) (take 1 (reverse runs)) `shouldBe` [20]
      and (zipWith (\(_, e, _) (s, _, _) → e == s) runs (drop 1 runs)) `shouldBe` True
      and (zipWith (\(_, _, v) (_, _, w) → v /= w) runs (drop 1 runs)) `shouldBe` True
  it "never coalesce into one run: differing masks stay apart in a column read" $
    -- the recipe's six one-level records of column (0, 0), one stretch each: corner 15 of stone on levels 0 to 5 but corner 12
    -- at level 3; air everywhere else
    onHeld (layered "stone with one corner-12 level" [] [((0, 0), (z, z + 1, Just (Stone, m))) | (z, m) ← zip [0 ..] [15, 15, 15, 12, 15, 15]]) (regionsAt [(0, 0)] [0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng 0 6))
        `shouldBe` Right (Right [(0, 3, F.solid "stone" 15), (3, 4, F.solid "stone" 12), (4, 6, F.solid "stone" 15)])
  it "answers the whole supported width a range may reach, exactly at the top" $
    onHeld summit [summitChunk] $ \h → do
      let runsOver lo hi = fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng lo hi))
      runsOver (highest - 5) topEnd `shouldBe` Right (Right [(highest - 5, highest - 3, Air), (highest - 3, topEnd, F.solid "stone" 3)])
      runsOver highest topEnd `shouldBe` Right (Right [(highest, topEnd, F.solid "stone" 3)])
  it "crosses a deep stone interval without visiting its levels" $
    onHeld soilStone [] $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng lowest (lowest + 8192)))
        `shouldBe` Right (Right [(lowest, lowest + 8192, F.solid "stone" 15)])
  it "accepts a range of exactly 8,192 levels and refuses 8,193, without truncating" $
    onHeld soilStone (regionsAt [(0, 0)] [-3 .. 0]) $ \h → do
      let ask lo hi = columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng lo hi)
      ask 0 8192 `shouldSatisfy` either (const False) (either (const False) (const True))
      ask 0 8193 `shouldBe` Right (Left (RangeTooLarge 8193 8192))
      ask lowest topEnd `shouldBe` Right (Left (RangeTooLarge 9223372036854775808 8192))
  it "returns exactly 1,024 runs and refuses 1,025" $
    -- the first 2,048 levels hold 512 solid and 512 air runs; level 2,048 adds a 513th solid run and so a 1,025th
    onHeld quarter [(0, 0, rz) | rz ← [0 .. 64]] $ \h → do
      let ask limits hi = columnRuns limits h emptyChanges (F.col 0 0) (rng 0 hi)
      fmap (fmap length) (ask defaultQueryLimits 2048) `shouldBe` Right (Right 1024)
      ask defaultQueryLimits 2049 `shouldBe` Right (Left (TooManyRuns 1024))
      ask QueryLimits {limitReturnedRuns = 1023, limitRangeLevels = 8192} 2048 `shouldBe` Right (Left (TooManyRuns 1023))
  it "does not wrap a returned-run limit of maxBound into an empty answer" $
    -- the recipe with no records: air at every level, its sky at the lowest supported level, read from no chunk
    onHeld (layered "nothing at all" [] []) [] $ \h → do
      let ask limits lo hi = columnRuns limits h emptyChanges (F.col 0 0) (rng lo hi)
          wide = QueryLimits {limitReturnedRuns = maxBound, limitRangeLevels = 8192}
      fmap (fmap (map runCell)) (ask wide 0 1) `shouldBe` Right (Right [Air])
      fmap (fmap (map (\r → (zRangeLo (runRange r), zRangeHi (runRange r))))) (ask wide (-5) 5) `shouldBe` Right (Right [(-5, 5)])
      ask wide {limitReturnedRuns = 0} 0 1 `shouldBe` Right (Left (TooManyRuns 0))
      ask wide {limitReturnedRuns = 1} 0 1 `shouldSatisfy` either (const False) (either (const False) (const True))

surfaceSpec ∷ Spec
surfaceSpec = describe "highest occupied cell" $ do
  it "finds the top of the soil and answers absent for an empty column" $ do
    -- the recipe 'soilOverStone' with a patch of air over every level of column (2, 2), whose sky is the lowest supported
    -- level; then the recipe with no records
    let emptyAt = layered "dirt over stone, column (2, 2) empty" soilLayers [((2, 2), (lowest, topEnd, Nothing))]
    onHeld emptyAt (regionsAt [(0, 0)] [0]) $ \h → do
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (0, ("dirt", 15)))
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 2 2)) `shouldBe` Right Nothing
    onHeld (layered "nothing at all" [] []) [] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right Nothing
  it "sees a roof over a cavity and a separate solid span above" $
    -- the recipe's layer of stone on levels -10 to -1 and two patches of column (3, 3): air on levels -6 to -3 and corner 5 of
    -- grass on levels 20 and 21; air everywhere else
    let roofed = layered "a roofed cavity and a grass ledge" [(-10, 0, Just (Stone, 15))] [((3, 3), (-6, -2, Nothing)), ((3, 3), (20, 22, Just (Grass, 5)))]
     in onHeld roofed (regionsAt [(3, 3), (4, 3)] [-10, -1, 0, 21]) $ \h → do
          fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 3 3)) `shouldBe` Right (Just (21, ("grass", 5)))
          fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 4 3)) `shouldBe` Right (Just (-1, ("stone", 15)))
          let opened = mustChanges [(mustColumn 3 3, mustRange 20 22)]
          fmap (fmap occupant) (highestOccupied h opened (F.col 3 3)) `shouldBe` Right (Just (-1, ("stone", 15)))
  it "falls through a removed run to the cell below it" $
    onHeld soilStone (regionsAt [(0, 0)] [-3 .. 0]) $ \h →
      fmap (fmap occupant) (highestOccupied h (mustChanges [(mustColumn 0 0, mustRange (-1) 1)]) (F.col 0 0)) `shouldBe` Right (Just (-2, ("dirt", 15)))
  it "is what the highest occupied cell reports with its material" $
    -- the recipe of each key, one a column: in column (x, 0) a record of air at level 0, the key of 'allShapeKeys' numbered x
    -- in stone at level 1 and air at level 2; air everywhere else
    onHeld (layered "each occupied key at level 1" [] (concat [[((x, 0), (0, 1, Nothing)), ((x, 0), (1, 2, Just (Stone, maskOf key))), ((x, 0), (2, 3, Nothing))] | (x, key) ← zip [0 ..] allShapeKeys])) (regionsAt [(x, 0) | x ← [0 .. 14]] [0]) $ \h →
      forM_ (zip [0 ..] allShapeKeys) $ \(x, key) →
        fmap (fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o))) (highestOccupied h emptyChanges (F.col x 0))
          `shouldBe` Right (Just (1, "stone", key))
  it "answers the solid under a removed stretch of unbounded width" $ do
    -- the recipe 'soilOverStone' with two patches of column (1, 1): air from level -10^12 up to level 0, and corner 9 of dirt
    -- at level 2^60
    let far = 2 ^ (60 ∷ Int)
        ledge = layered "a far ledge over a deep air gap" soilLayers [((1, 1), (-1000000000000, 1, Nothing)), ((1, 1), (far, far + 1, Just (Dirt, 9)))]
    onHeld ledge [F.regionOf 1 1 far] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 1 1)) `shouldBe` Right (Just (far, ("dirt", 9)))
    -- the recipe 'soilOverStone' with every level from 2^61 below zero up to level 0 removed
    onHeld soilStone (regionsAt [(0, 0)] [-3 .. 0]) $ \h →
      fmap (fmap occupant) (highestOccupied h (mustChanges [(mustColumn 0 0, mustRange (-(2 ^ (61 ∷ Int))) 1)]) (F.col 0 0))
        `shouldBe` Right (Just (-(2 ^ (61 ∷ Int)) - 1, ("stone", 15)))
  it "reports the highest cell even when it is the last supported level" $
    -- the recipe's one layer: corner 15 of dirt from level 0 up to the top; air below level 0
    onHeld (layered "dirt from level 0 to the top" [(0, topEnd, Just (Dirt, 15))] []) [summitChunk] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (highest, ("dirt", 15)))

-- | An occupied answer as its level, its material's text and its corner mask.
occupant ∷ Occupied → (Integer, (String, Int))
occupant o = (toInteger (axisValue (occupiedLevel o)), (materialIdString (occupiedMaterial o), cornerMaskValue (keyCorner (occupiedShape o))))

removalSpec ∷ Spec
removalSpec = describe "removals" $ do
  it "starts a fresh session empty and merges retained changes in any grouping" $ do
    let removed cells = mustChanges [(mustColumn x y, mustRange z (z + 1)) | (x, y, z) ← cells]
        merge l r = either (error . show) id (mergeChanges l r)
        a = removed [(0, 0, 0), (0, 0, -1), (3, 3, 0)]
        b = removed [(0, 0, -2), (4, 4, -9)]
        c = removed [(0, 0, -3), (3, 3, 0)]
    merge emptyChanges a `shouldBe` a
    merge a b `shouldBe` merge b a
    merge (merge a b) c `shouldBe` merge a (merge b c)
    merge a b `shouldBe` removed [(0, 0, 0), (0, 0, -1), (3, 3, 0), (0, 0, -2), (4, 4, -9)]
    removedIntervals (merge a b) (mustColumn 0 0) `shouldBe` [mustRange (-2) 1]
  it "accounts retained changes conservatively and separately" $ do
    let c = mustChanges [(mustColumn x y, mustRange z (z + 1)) | (x, y, z) ← [(0, 0, 0), (0, 0, -2), (1, 1, 0)]]
    (changeColumnCount c, changeIntervalCount c) `shouldBe` (2, 3)
    changesBytes c `shouldBe` 2 * changeColumnBytes + 3 * changeIntervalBytes
    changesBytes emptyChanges `shouldBe` 0
  it "restores canonical changes from overlapping, touching and unordered intervals" $ do
    let col = mustColumn 1 1
        restored = mustChanges [(col, mustRange 10 20), (col, mustRange 0 5), (col, mustRange 5 12), (col, mustRange 30 31)]
    removedIntervals restored col `shouldBe` [mustRange 0 20, mustRange 30 31]
    changeIntervalCount restored `shouldBe` 2
    changesFromIntervals (ChangeLimits 1) [(col, mustRange 0 1), (col, mustRange 5 6)] `shouldBe` Left (TooManyRemovedIntervals 1)

-- | Ground across the whole supported width with removals at both ends, compared with the naive model reading the ground as
-- plain data.
modelSpec ∷ Spec
modelSpec = describe "against the independent model" $ do
  it "agrees through the extremes of the supported range" $
    onHeld extremes [F.regionOf 0 0 lowest, F.regionOf 0 0 highest] $ \h → do
      let removals = [(0, 0, highest, topEnd), (0, 0, lowest + 1, lowest + 2)]
          changes = mustChanges [(mustColumn x y, mustRange lo hi) | (x, y, lo, hi) ← removals]
      forM_ [(x, z) | x ← [0, 1], z ← [lowest, lowest + 1, lowest + 2, highest - 2, highest - 1, highest]] $ \(x, z) →
        fmap fromCell (cellAt h changes (tile x 0 z)) `shouldBe` Right (statedCell extremesStated removals (x, 0, z))
      forM_ [0, 1] $ \x →
        fmap (fmap occupant) (highestOccupied h changes (F.col x 0)) `shouldBe` Right (statedTop extremesStated removals x 0)
      fmap (fmap occupant) (highestOccupied h changes (F.col 0 0)) `shouldBe` Right (Just (highest - 1, ("moss", 15)))
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (highest, ("dirt", 15)))

identifierSpec ∷ Spec
identifierSpec = describe "material identifiers" $ do
  it "refuses a control character and a surrogate code point" $ do
    mkMaterialId "a\nb" `shouldBe` Left (InvalidMaterialChar '\n')
    mkMaterialId "a\0" `shouldBe` Left (InvalidMaterialChar '\0')
    mkMaterialId "a\xD800" `shouldBe` Left (InvalidMaterialChar '\xD800')
  it "accepts an identifier of exactly 64 UTF-8 bytes and refuses 65" $ do
    mkMaterialId (replicate 64 'x') `shouldSatisfy` isRight
    mkMaterialId (replicate 65 'x') `shouldBe` Left (MaterialIdTooLong 64)
  it "counts UTF-8 bytes, not characters" $ do
    mkMaterialId (replicate 32 '\xE9') `shouldSatisfy` isRight
    mkMaterialId (replicate 33 '\xE9') `shouldBe` Left (MaterialIdTooLong 64)
    fmap materialIdBytes (mkMaterialId (replicate 21 '\x20AC')) `shouldBe` Right 63
    mkMaterialId (replicate 22 '\x20AC') `shouldBe` Left (MaterialIdTooLong 64)
    fmap materialIdBytes (mkMaterialId "\x1F600") `shouldBe` Right 4
  where
    isRight = either (const False) (const True)

intervalSpec ∷ Spec
intervalSpec = describe "intervals" $ do
  it "refuses empty and inverted intervals" $ do
    mkZRange 3 3 `shouldBe` Left (EmptyInterval 3 3)
    mkZRange 4 3 `shouldBe` Left (EmptyInterval 4 3)
  it "tests each endpoint at the exact boundary, one past it and at the lower limit" $ do
    mkZRange lowest (lowest + 1) `shouldSatisfy` ok
    mkZRange highest topEnd `shouldSatisfy` ok
    mkZRange (lowest - 1) 0 `shouldBe` Left (LowerOutOfRange (lowest - 1))
    mkZRange topEnd (topEnd + 1) `shouldBe` Left (LowerOutOfRange topEnd)
    mkZRange 0 (topEnd + 1) `shouldBe` Left (UpperOutOfRange (topEnd + 1))
    mkZRange topEnd topEnd `shouldBe` Left (LowerOutOfRange topEnd)
    mkZRange highest highest `shouldBe` Left (EmptyInterval highest highest)
    mkZRange lowest lowest `shouldBe` Left (EmptyInterval lowest lowest)
  where
    ok = either (const False) (const True)

-- | A copy of a string, allocated apart for each use: the tag, which it uses, keeps the compiler from making two uses one.
apart ∷ Int → String → String
apart tag text = copy (drop tag (replicate tag ' ' <> text))
  where
    copy = \case
      [] → []
      x : xs → x : copy xs
{-# NOINLINE apart #-}

-- | Which heap object a string is, once evaluated: two equal strings allocated apart are two.
identity ∷ String → IO (StableName String)
identity text = evaluate text >>= makeStableName

heldSpec ∷ Spec
heldSpec = describe "reads of a held chunk" $ do
  it "resolves a read's material to the declared identifier itself, however its name was allocated" $ do
    -- the recipe's records, every material's name a copy allocated apart: a layer of stone from the lowest supported level up
    -- to level 0, a layer of dirt on levels 0 to 3 and a patch of stone at level 2 of column (0, 0)
    let named = layered "stone, dirt and a stone patch" [(lowest, 0, Just (Stone, 15)), (0, 4, Just (Dirt, 15))] [((0, 0), (2, 3, Just (Stone, 15)))]
    withSource (gSpec named) {genMaterialName = \m → apart (fromEnum m + 1) (F.matName m)} $ \g → do
      let h = F.heldOf g [(0, 0, -1), (0, 0, 0)]
          declared m = identity (materialIdString (generatedMaterials g !! fromEnum m))
          found z = case cellAt h emptyChanges (tile 0 0 z) of
            Right (CornerSolid material _) → identity (materialIdString material)
            other → expectationFailure ("not a solid: " <> show other) >> fail "unreachable"
      -- the layer's, the layer's and the patch's: each the very name the source declared
      resolved ← mapM found [-1, 1, 2]
      expected ← mapM declared [Stone, Dirt, Stone]
      zipWith (==) resolved expected `shouldBe` [True, True, True]
  it "answers the cell its function states at the highest supported column one way and the lowest the other" $
    onHeld soilStone [F.regionOf highest lowest 0] $ \h →
      cellAt h emptyChanges (tile highest lowest 0) `shouldBe` Right (F.solid "dirt" 15)
