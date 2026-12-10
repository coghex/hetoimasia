-- | Examples for queries over function ground plus retained removals: complete column ranges and their limits, the highest
-- occupied cell at the top of the supported levels, the material identifiers and intervals a caller checks, and the
-- comparison with the independent model over random ground.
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
import Test.QuickCheck
import qualified Test.Terrain.GeneratedFixtures as F
import qualified Test.Terrain.Query.Left as Left
import Test.Terrain.GeneratedFixtures (Mat (..), cellGen, gAt, gSpec, onHeld, rng, tile, withSource)
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mustChanges ∷ [(Column, ZRange)] → Changes
mustChanges = either (error . show) id . changesFromIntervals limitless

-- | Corner 3 of stone on the four highest supported levels, air below them down to the lowest level, 32 levels under the
-- top: the top chunk of the supported levels. The sky level and the highest level are one past the highest supported level.
summit ∷ F.Gen
summit = cellGen "corner 3 on the four highest supported levels" (topEnd - 32) topEnd (\_ _ → topEnd) (\_ _ z → if z >= highest - 3 then Just (Stone, 3) else Nothing)

-- | One level of dirt in four from level 0 (corner 15 at every level divisible by 4, air between), up to the sky at
-- level 4,096. Below level 0 is stone.
quarter ∷ F.Gen
quarter = cellGen "one level of dirt in four" 0 4096 (\_ _ → 4096) (\_ _ z → if z `mod` 4 == 0 then Just (Dirt, 15) else Nothing)

-- | Ground across the whole supported width: corner 12 of dirt on the two lowest supported levels but air at the lowest
-- level of column 0, corner 15 of moss on the two highest but grass at the highest level of column 0, and air between.
extremesCell ∷ Integer → Integer → Integer → Maybe (Mat, Int)
extremesCell x _ z
  | z < lowest + 2 = if x == 0 && z == lowest then Nothing else Just (Dirt, 12)
  | z >= highest - 1 = Just (if x == 0 && z == highest then Grass else Moss, 15)
  | otherwise = Nothing

extremes ∷ F.Gen
extremes = cellGen "dirt at the bottom of the supported levels and moss at the top" lowest topEnd (\_ _ → topEnd) extremesCell

extremesStated ∷ Stated
extremesStated = Stated lowest topEnd "stone" (\_ _ → topEnd) (\x y z → fmap (\(m, k) → (F.matName m, k)) (extremesCell x y z))

-- | The chunk of 'summit' that holds the highest supported level of column (0, 0).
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

-- | Dirt on levels 0 and 1 below the sky at level 2, in every column. Below level 0 is stone.
dirtOverStone ∷ F.Gen
dirtOverStone = cellGen "dirt over stone" 0 64 (\_ _ → 2) (\_ _ _ → Just (Dirt, 15))

dirtStated ∷ Stated
dirtStated = Stated 0 64 "stone" (\_ _ → 2) (\_ _ _ → Just ("dirt", 15))

-- | Each of the 15 occupied keys at level 0 of its own column: the key of 'allShapeKeys' numbered x, in stone, in column
-- (x, 0) for x from 0 to 14. Air on level 1 below the sky at level 2, and stone below level 0.
everyKey ∷ F.Gen
everyKey = cellGen "each occupied key in its own column" 0 64 (\_ _ → 2) (\x _ z → if z == 0 && x >= 0 && x < 15 then Just (Stone, cornerMaskValue (keyCorner (allShapeKeys !! fromInteger x))) else Nothing)

-- | Dirt on levels -3 to 0 below the sky at level 1, in every column. Below level -3 is stone.
soilStone ∷ F.Gen
soilStone = cellGen "dirt on levels -3 to 0 over stone" (-3) 64 (\_ _ → 1) (\_ _ _ → Just (Dirt, 15))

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
    -- column 0: corner 15 on levels 0 and 1 under corner 12 on levels 2 and 3; column 1: corner 15 on levels 0 to 3;
    -- column 2: corner 12 on levels 0 to 3; all stone, with the sky at level 4
    onHeld (cellGen "corner 15 and corner 12 of stone" 0 64 (\_ _ → 4) (\x _ z → Just (Stone, if x == 1 || (x == 0 && z < 2) then 15 else 12))) (regionsAt [(0, 0), (1, 0), (2, 0)] [0]) $ \h → do
      fmap cellShapeKey (cellAt h emptyChanges (tile 1 0 0)) `shouldBe` Right (Just (keyOf 15))
      fmap cellShapeKey (cellAt h emptyChanges (tile 2 0 0)) `shouldBe` Right (Just (keyOf 12))
      keyOf 12 `shouldSatisfy` (/= keyOf 15)
      fmap (fmap occupiedShape) (highestOccupied h emptyChanges (F.col 1 0)) `shouldBe` Right (Just (keyOf 15))
      fmap (fmap occupiedShape) (highestOccupied h emptyChanges (F.col 2 0)) `shouldBe` Right (Just (keyOf 12))
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng 0 4))
        `shouldBe` Right (Right [(0, 2, F.solid "stone" 15), (2, 4, F.solid "stone" 12)])
  it "equals the geometry table's key for each of the 15 occupied keys, and air has none" $
    onHeld everyKey (foldr (\r rs → if r `elem` rs then rs else r : rs) [] [F.regionOf x 0 z | x ← [0 .. 14], z ← [0, 1]]) $ \h → do
      length allShapeKeys `shouldBe` 15
      forM_ (zip [0 ..] allShapeKeys) $ \(x, key) → do
        fmap cellShapeKey (cellAt h emptyChanges (tile x 0 0)) `shouldBe` Right (Just key)
        fmap (fmap snd . cellOccupant) (cellAt h emptyChanges (tile x 0 0)) `shouldBe` Right (Just key)
        fmap (fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o))) (highestOccupied h emptyChanges (F.col x 0))
          `shouldBe` Right (Just (0, "stone", key))
        fmap cellShapeKey (cellAt h emptyChanges (tile x 0 1)) `shouldBe` Right Nothing
      cellShapeKey Air `shouldBe` Nothing
  it "answers the same for any request order" $
    onHeld dirtOverStone [(0, 0, 0)] $ \h → do
      let zs = [5, -4, 0, lowest, highest, -3, -2, 1, -1000000]
          at z = fmap fromCell (cellAt h emptyChanges (tile 1 2 z))
          expected z = Right (statedCell dirtStated [] (1, 2, z))
      forM_ (take 24 (permutations zs)) $ \order →
        map at order `shouldBe` map expected order

rangeSpec ∷ Spec
rangeSpec = describe "column ranges" $ do
  it "returns the complete range as coalesced runs, air included" $
    onHeld soilStone (regionsAt [(0, 0)] [-6 .. 0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng (-6) 4))
        `shouldBe` Right (Right [(-6, -3, F.solid "stone" 15), (-3, 1, F.solid "dirt" 15), (1, 4, Air)])
  it "coalesces adjacent equal values and keeps adjacent different ones" $
    -- corner 15 of dirt on levels 0 to 5, corner 12 of dirt on levels 6 and 7, corner 12 of grass at level 8, the sky at 9
    onHeld (cellGen "dirt 15, dirt 12 and grass 12" 0 64 (\_ _ → 9) (\_ _ z → Just (if z < 6 then (Dirt, 15) else if z < 8 then (Dirt, 12) else (Grass, 12)))) (regionsAt [(0, 0)] [0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng 0 9))
        `shouldBe` Right (Right [(0, 6, F.solid "dirt" 15), (6, 8, F.solid "dirt" 12), (8, 9, F.solid "grass" 12)])
  it "covers the requested interval contiguously from end to end" $
    -- 'soilStone' with air on levels -2 and -1 and corner 9 of dirt on levels 3 and 4, below the sky at level 5
    onHeld (cellGen "dirt over stone with a pocket and a ledge" (-3) 64 (\_ _ → 5) (\_ _ z → if z == -2 || z == -1 then Nothing else if z <= 0 then Just (Dirt, 15) else if z == 3 || z == 4 then Just (Dirt, 9) else Nothing)) (regionsAt [(0, 0)] [-3 .. 4]) $ \h → do
      let runs = either (error . show) (either (error . show) F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng (-10) 20))
      fmap (\(lo, _, _) → lo) (take 1 runs) `shouldBe` [-10]
      fmap (\(_, hi, _) → hi) (take 1 (reverse runs)) `shouldBe` [20]
      and (zipWith (\(_, e, _) (s, _, _) → e == s) runs (drop 1 runs)) `shouldBe` True
      and (zipWith (\(_, _, v) (_, _, w) → v /= w) runs (drop 1 runs)) `shouldBe` True
  it "never coalesce into one run: differing masks stay apart in a column read" $
    -- corner 15 of stone on levels 0 to 5 but corner 12 at level 3, below the sky at level 6
    onHeld (cellGen "stone with one corner-12 level" 0 64 (\_ _ → 6) (\_ _ z → Just (Stone, if z == 3 then 12 else 15))) (regionsAt [(0, 0)] [0]) $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng 0 6))
        `shouldBe` Right (Right [(0, 3, F.solid "stone" 15), (3, 4, F.solid "stone" 12), (4, 6, F.solid "stone" 15)])
  it "answers the whole supported width a range may reach, exactly at the top" $
    onHeld summit [summitChunk] $ \h → do
      let runsOver lo hi = fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng lo hi))
      runsOver (highest - 5) topEnd `shouldBe` Right (Right [(highest - 5, highest - 3, Air), (highest - 3, topEnd, F.solid "stone" 3)])
      runsOver highest topEnd `shouldBe` Right (Right [(highest, topEnd, F.solid "stone" 3)])
  it "crosses a deep stone interval without visiting its levels" $
    onHeld dirtOverStone [] $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (F.col 0 0) (rng lowest (lowest + 8192)))
        `shouldBe` Right (Right [(lowest, lowest + 8192, F.solid "stone" 15)])
  it "accepts a range of exactly 8,192 levels and refuses 8,193, without truncating" $
    onHeld F.tall [(0, 0, 0), (0, 0, 1)] $ \h → do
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
    -- levels 15 to 25 are above the flat function's sky level, 11: air, read from no chunk
    onHeld F.flat [] $ \h → do
      let ask limits lo hi = columnRuns limits h emptyChanges (F.col 0 0) (rng lo hi)
          wide = QueryLimits {limitReturnedRuns = maxBound, limitRangeLevels = 8192}
      fmap (fmap (map runCell)) (ask wide 20 21) `shouldBe` Right (Right [gAt F.flat 0 0 20])
      fmap (fmap (map (\r → (zRangeLo (runRange r), zRangeHi (runRange r))))) (ask wide 15 25) `shouldBe` Right (Right [(15, 25)])
      ask wide {limitReturnedRuns = 0} 20 21 `shouldBe` Right (Left (TooManyRuns 0))
      ask wide {limitReturnedRuns = 1} 20 21 `shouldSatisfy` either (const False) (either (const False) (const True))

surfaceSpec ∷ Spec
surfaceSpec = describe "highest occupied cell" $ do
  it "finds the top of the soil and answers absent for an empty column" $ do
    -- dirt from level -3 to 0 over stone with nothing below the lowest supported level, the sky at level 1, but column
    -- (2, 2) is air at every level: its sky is the lowest supported level
    let emptyAt = cellGen "dirt over stone, column (2, 2) empty" lowest 64 (\x y → if (x, y) == (2, 2) then lowest else 1) (\_ _ z → Just (if z >= -3 then Dirt else Stone, 15))
    onHeld emptyAt (regionsAt [(0, 0)] [0]) $ \h → do
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (0, ("dirt", 15)))
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 2 2)) `shouldBe` Right Nothing
    onHeld (cellGen "nothing at all" lowest 64 (\_ _ → lowest) (\_ _ _ → Nothing)) [] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right Nothing
  it "sees a roof over a cavity and a separate solid span above" $
    -- stone from level -10 to -1; column (3, 3) has air on levels -6 to -3 and corner 5 of grass on levels 20 and 21
    let roofed = cellGen "a roofed cavity and a grass ledge" (-10) 64 (\x y → if (x, y) == (3, 3) then 22 else 0) at
        at x y z
          | (x, y) == (3, 3) && z >= -6 && z <= -3 = Nothing
          | (x, y) == (3, 3) && (z == 20 || z == 21) = Just (Grass, 5)
          | z < 0 = Just (Stone, 15)
          | otherwise = Nothing
     in onHeld roofed (regionsAt [(3, 3), (4, 3)] [-10, -1, 0, 21]) $ \h → do
          fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 3 3)) `shouldBe` Right (Just (21, ("grass", 5)))
          fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 4 3)) `shouldBe` Right (Just (-1, ("stone", 15)))
          let opened = mustChanges [(mustColumn 3 3, mustRange 20 22)]
          fmap (fmap occupant) (highestOccupied h opened (F.col 3 3)) `shouldBe` Right (Just (-1, ("stone", 15)))
  it "falls through a removed run to the cell below it" $
    onHeld soilStone (regionsAt [(0, 0)] [-3 .. 0]) $ \h →
      fmap (fmap occupant) (highestOccupied h (mustChanges [(mustColumn 0 0, mustRange (-1) 1)]) (F.col 0 0)) `shouldBe` Right (Just (-2, ("dirt", 15)))
  it "is what the highest occupied cell reports with its material" $
    -- the key of 'allShapeKeys' numbered x in stone at level 1 of column (x, 0), air on levels 0 and 2, the sky at level 3
    onHeld (cellGen "each occupied key at level 1" 0 64 (\_ _ → 3) (\x _ z → if z == 1 && x >= 0 && x < 15 then Just (Stone, cornerMaskValue (keyCorner (allShapeKeys !! fromInteger x))) else Nothing)) (regionsAt [(x, 0) | x ← [0 .. 14]] [0]) $ \h →
      forM_ (zip [0 ..] allShapeKeys) $ \(x, key) →
        fmap (fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o))) (highestOccupied h emptyChanges (F.col x 0))
          `shouldBe` Right (Just (1, "stone", key))
  it "answers the solid under a removed stretch of unbounded width" $ do
    -- column (1, 1): corner 9 of dirt at level 2^60 under its sky at 2^60 + 1, and air from level -10^12 up to it
    let far = 2 ^ (60 ∷ Int)
        ledge = cellGen "a far ledge over a deep air gap" (-3) topEnd (\x y → if (x, y) == (1, 1) then far + 1 else 1) $ \x y z →
          if (x, y) == (1, 1) && z >= -1000000000000 then (if z == far then Just (Dirt, 9) else Nothing) else Just (Dirt, 15)
    onHeld ledge [F.regionOf 1 1 far] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 1 1)) `shouldBe` Right (Just (far, ("dirt", 9)))
    -- every level from 0 up is above the sky: no chunk is read
    onHeld (cellGen "stone below level 0" 0 64 (\_ _ → 0) (\_ _ _ → Nothing)) [] $ \h →
      fmap (fmap occupant) (highestOccupied h (mustChanges [(mustColumn 0 0, mustRange (-(2 ^ (61 ∷ Int))) 1)]) (F.col 0 0))
        `shouldBe` Right (Just (-(2 ^ (61 ∷ Int)) - 1, ("stone", 15)))
  it "reports the highest cell even when it is the last supported level" $
    onHeld summit [summitChunk] $ \h →
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (highest, ("stone", 3)))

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

-- | Random function ground, random removals and the queries over them, all compared with the naive model reading the
-- ground as plain data.
modelSpec ∷ Spec
modelSpec = describe "against the independent model" $ do
  it "agrees on every cell, range and surface of random function ground with random removals" $
    withNumTests 300 $ property $ forAll genScenario $ \(drawn, cells) →
      let changes = mustChanges [(mustColumn x y, mustRange z (z + 1)) | (x, y, z) ← cells]
          removals = [(x, y, z, z + 1) | (x, y, z) ← cells]
       in onHeld (drawnGen drawn) [(0, 0, -1), (0, 0, 0)] $ \h → agrees h (drawnStated drawn) changes removals
  it "agrees through the extremes of the supported range" $
    onHeld extremes [F.regionOf 0 0 lowest, F.regionOf 0 0 highest] $ \h → do
      let removals = [(0, 0, highest, topEnd), (0, 0, lowest + 1, lowest + 2)]
          changes = mustChanges [(mustColumn x y, mustRange lo hi) | (x, y, lo, hi) ← removals]
      forM_ [(x, z) | x ← [0, 1], z ← [lowest, lowest + 1, lowest + 2, highest - 2, highest - 1, highest]] $ \(x, z) →
        fmap fromCell (cellAt h changes (tile x 0 z)) `shouldBe` Right (statedCell extremesStated removals (x, 0, z))
      forM_ [0, 1] $ \x →
        fmap (fmap occupant) (highestOccupied h changes (F.col x 0)) `shouldBe` Right (statedTop extremesStated removals x 0)
      fmap (fmap occupant) (highestOccupied h changes (F.col 0 0)) `shouldBe` Right (Just (highest - 1, ("moss", 15)))
      fmap (fmap occupant) (highestOccupied h emptyChanges (F.col 0 0)) `shouldBe` Right (Just (highest, ("grass", 15)))

-- | The columns of the random ground.
drawnColumns ∷ [(Integer, Integer)]
drawnColumns = [(x, y) | x ← [0, 1, 5], y ← [0, 1]]

-- | Random function ground: levels -20 to 19, and for each column of 'drawnColumns' a sky level and the stretches it
-- states from the lowest level up, each a number of levels of air or of a material and corner mask. A level of a column
-- above its last stretch and below its sky level is air; every other column is air from the lowest level.
data Drawn = Drawn [((Integer, Integer), (Integer, [(Int, Maybe (Mat, Int))]))]
  deriving stock (Show)

drawnLowest, drawnHighest ∷ Integer
drawnLowest = -20
drawnHighest = 20

drawnSky ∷ Drawn → Integer → Integer → Integer
drawnSky (Drawn columns) x y = maybe drawnLowest fst (lookup (x, y) columns)

drawnCell ∷ Drawn → Integer → Integer → Integer → Maybe (Mat, Int)
drawnCell (Drawn columns) x y z = case lookup (x, y) columns of
  Just (_, stretches) → case drop (fromInteger (z - drawnLowest)) (concat [replicate n value | (n, value) ← stretches]) of
    value : _ → value
    [] → Nothing
  Nothing → Nothing

drawnGen ∷ Drawn → F.Gen
drawnGen drawn = cellGen "random ground" drawnLowest drawnHighest (drawnSky drawn) (drawnCell drawn)

drawnStated ∷ Drawn → Stated
drawnStated drawn = Stated drawnLowest drawnHighest "stone" (drawnSky drawn) (\x y z → fmap (\(m, k) → (F.matName m, k)) (drawnCell drawn x y z))

agrees ∷ HeldSource s → Stated → Changes → [Removal] → Property
agrees h stated changes removals =
  conjoin
    [ conjoin
        [ counterexample ("cell " <> show (x, y, z)) $
            fmap fromCell (cellAt h changes (tile x y z)) === Right (statedCell stated removals (x, y, z))
        | (x, y) ← drawnColumns
        , z ← [-30 .. 29]
        ]
    , conjoin
        [ counterexample ("runs " <> show (x, y, lo, hi)) $
            fmap (fmap (map (\r → (zRangeLo (runRange r), zRangeHi (runRange r), fromCell (runCell r))))) (columnRuns defaultQueryLimits h changes (F.col x y) (rng lo hi))
              === Right (Right (statedRuns stated removals x y lo hi))
        | (x, y) ← drawnColumns
        , (lo, hi) ← [(-30, 30), (-3, 4), (7, 8), (-26, -25), (-12, 12)]
        ]
    , conjoin
        [ counterexample ("highest " <> show (x, y)) $
            fmap (fmap occupant) (highestOccupied h changes (F.col x y)) === Right (statedTop stated removals x y)
        | (x, y) ← drawnColumns
        ]
    ]

genScenario ∷ Gen (Drawn, [(Integer, Integer, Integer)])
genScenario = do
  drawn ← genDrawn
  count ← choose (0, 25)
  cells ← vectorOf count ((,,) <$> choose (0, 1) <*> choose (0, 1) <*> choose (-26, 25))
  pure (drawn, cells)

genDrawn ∷ Gen Drawn
genDrawn = Drawn <$> mapM (\c → (,) c <$> genColumn) drawnColumns
  where
    genColumn = do
      sky ← choose (drawnLowest, drawnHighest)
      count ← choose (0, 6)
      stretches ← vectorOf count ((,) <$> choose (1, 8) <*> oneof [pure Nothing, curry Just <$> elements [Dirt, Grass, Moss] <*> choose (1, 15)])
      pure (sky, stretches)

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
  it "resolves a read's material to the declared identifier itself, however its name was allocated" $
    -- the flat function's ground, its every name a copy allocated apart: stone below level 0, dirt up to level 9, grass at 10
    withSource (gSpec F.flat) {genMaterialName = \m → apart (fromEnum m + 1) (F.matName m)} $ \g → do
      let h = F.heldOf g [(0, 0, -1), (0, 0, 0)]
          declared m = identity (materialIdString (generatedMaterials g !! fromEnum m))
          found z = case cellAt h emptyChanges (tile 0 0 z) of
            Right (CornerSolid material _) → identity (materialIdString material)
            other → expectationFailure ("not a solid: " <> show other) >> fail "unreachable"
      resolved ← mapM found [-1, 5, 10]
      expected ← mapM declared [Stone, Dirt, Grass]
      zipWith (==) resolved expected `shouldBe` [True, True, True]
  it "answers the cell its function states at the highest supported column one way and the lowest the other" $
    onHeld F.flat [F.regionOf highest lowest 0] $ \h →
      cellAt h emptyChanges (tile highest lowest 0) `shouldBe` Right (gAt F.flat highest lowest 0)
