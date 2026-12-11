-- | The examples of "Queries and removals" that still stand on the recipe (layers and patches). They are the recipe's edit path, and
-- they assert something of retained changes or of reads over them that no example over function ground asserts
-- identically, so they stay exactly as they were until WGS-20 of #841 moves the edit path. The random agreement property stays too: one
-- case of its recipe, a column whose every solid is gone over air down to the lowest level, has no function-ground
-- equivalent. So do the empty-column example of the highest occupied cell and the extremes example of the model, which
-- this slice does not translate exactly. "Test.Terrain.Query" runs them inside its own group.
module Test.Terrain.Query.Left (left) where

import Control.Monad (foldM, forM_)
import Data.List (permutations)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner)
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.QuickCheck
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

remove ∷ Source → Changes → (Integer, Integer, Integer) → RemoveOutcome
remove source changes (x, y, z) = either (error . show) id (removeCell limitless source (mustTile x y z) changes)

removeAll ∷ Source → [(Integer, Integer, Integer)] → Changes
removeAll source = foldl (\acc t → removeResult (remove source acc t)) emptyChanges

runsOf ∷ Source → Changes → Integer → Integer → Integer → Integer → [(Integer, Integer, Maybe (String, Int))]
runsOf source changes x y lo hi =
  case columnRuns defaultQueryLimits source changes (mustColumn x y) (mustRange lo hi) of
    Left e → error (show e)
    Right runs → [(zRangeLo (runRange r), zRangeHi (runRange r), fromCell (runCell r)) | r ← runs]

highestOf ∷ Source → Changes → Integer → Integer → Maybe (Integer, (String, Int))
highestOf source changes x y = case highestOccupied source changes (mustColumn x y) of
  Nothing → Nothing
  Just o → Just (toInteger (axisValue (occupiedLevel o)), (materialIdString (occupiedMaterial o), modelValue (occupiedShape o)))
  where
    modelValue = cornerMaskValue . keyCorner

-- | The examples left on the recipe until WGS-20 of #841 moves the edit path, exactly as they were; the parent module
-- runs them inside its own group.
left ∷ Spec
left = do
  surfaceSpec
  removalSpec
  modelSpec

surfaceSpec ∷ Spec
surfaceSpec = describe "highest occupied cell" $
  it "finds the top of the soil and answers absent for an empty column" $ do
    let source = mustSource soilOverStone {specPatches = [patchAir 2 2 lowest topEnd]}
    highestOf source emptyChanges 0 0 `shouldBe` Just (0, ("soil", 15))
    highestOf source emptyChanges 2 2 `shouldBe` Nothing
    highestOccupied (mustSource (SourceSpec [] [] [])) emptyChanges (mustColumn 0 0) `shouldBe` Nothing

removalSpec ∷ Spec
removalSpec = describe "removals" $ do
  it "removes a solid and reports the change" $ do
    let source = mustSource soilOverStone
        out = remove source emptyChanges (0, 0, 0)
    removeChanged out `shouldBe` True
    cellAt source (removeResult out) (mustTile 0 0 0) `shouldBe` Air
    cellAt source (removeResult out) (mustTile 0 0 (-1)) `shouldBe` cellOf "soil" 15
    cellAt source (removeResult out) (mustTile 1 0 0) `shouldBe` cellOf "soil" 15
    cellAt source emptyChanges (mustTile 0 0 0) `shouldBe` cellOf "soil" 15
  it "removes a whole ramp, never reshaping a neighbour" $ do
    let source = mustSource (SourceSpec ["a"] [layer 0 1 "a" 3, layer 1 2 "a" 12] [])
        changes = removeResult (remove source emptyChanges (0, 0, 0))
    cellAt source changes (mustTile 0 0 0) `shouldBe` Air
    cellAt source changes (mustTile 0 0 1) `shouldBe` cellOf "a" 12
    cellAt source changes (mustTile 1 0 0) `shouldBe` cellOf "a" 3
  it "removes a cell of every one of the fifteen corner masks whole, and no other" $
    forM_ [1 .. 15 ∷ Int] $ \i → do
      let source = mustSource (SourceSpec ["a"] [layer (toInteger n) (toInteger n + 1) "a" n | n ← [1 .. 15 ∷ Int]] [])
          changes = removeResult (remove source emptyChanges (0, 0, toInteger i))
      removeChanged (remove source emptyChanges (0, 0, toInteger i)) `shouldBe` True
      cellAt source changes (mustTile 0 0 (toInteger i)) `shouldBe` Air
      [fromCell (cellAt source changes (mustTile 0 0 (toInteger j))) | j ← [1 .. 15 ∷ Int], j /= i]
        `shouldBe` [Just ("a", j) | j ← [1 .. 15 ∷ Int], j /= i]
  it "coalesces adjacent removals into one interval, in any order" $ do
    let source = mustSource soilOverStone
        order zs = removeAll source [(0, 0, z) | z ← zs]
    forM_ (permutations [-4, -3, -2, -1, 0]) $ \zs →
      order zs `shouldBe` order [-4, -3, -2, -1, 0]
    changeIntervalCount (order [-4, -3, -2, -1, 0]) `shouldBe` 1
    removedIntervals (order [-4, -3, -2, -1, 0]) (mustColumn 0 0) `shouldBe` [mustRange (-4) 1]
    removedIntervals (order [-4, -2, 0]) (mustColumn 0 0) `shouldBe` [mustRange (-4) (-3), mustRange (-2) (-1), mustRange 0 1]
    changeIntervalCount (order [-4, -2, 0, -3, -1]) `shouldBe` 1
  it "removes across the soil/stone boundary as one interval" $ do
    let source = mustSource soilOverStone
        changes = removeAll source [(0, 0, -4), (0, 0, -3)]
    removedIntervals changes (mustColumn 0 0) `shouldBe` [mustRange (-4) (-2)]
    runsOf source changes 0 0 (-6) 2
      `shouldBe` [(-6, -4, Just ("stone", 15)), (-4, -2, Nothing), (-2, 1, Just ("soil", 15)), (1, 2, Nothing)]

-- | A bounded random definition, random removals and the queries over them,
-- all compared with the naive model.
modelSpec ∷ Spec
modelSpec = describe "against the independent model" $ do
  it "agrees on every cell, range and surface of random definitions with random removals" $
    withNumTests 300 $ property $ forAll genScenario $ \(definition, cells) →
      let source = mustSource definition
       in case foldM (step definition source) (emptyChanges, []) cells of
            Left message → counterexample message False
            Right (changes, removals) → agrees definition source changes removals
  it "gives the same answers whatever order the removals were made in" $
    withNumTests 200 $ property $ forAll genScenario $ \(definition, cells) →
      let source = mustSource definition
          forward = removeAll source cells
          backward = removeAll source (reverse cells)
          removals = [(x, y, z, z + 1) | (x, y, z) ← cells]
       in forward === backward .&&. agrees definition source backward removals
  it "agrees through the extremes of the supported range" $ do
    let definition =
          SourceSpec
            ["a", "b"]
            [softLayer Nothing (Just (lowest + 2)) "a" 12, layer (highest - 1) topEnd "b" 15]
            [patchAir 0 0 lowest (lowest + 1), patchCorner 0 0 highest topEnd "a" 15]
        source = mustSource definition
        changes = removeAll source [(0, 0, highest), (0, 0, lowest + 1)]
        removals = [(0, 0, highest, topEnd), (0, 0, lowest + 1, lowest + 2)]
    forM_ [(x, z) | x ← [0, 1], z ← [lowest, lowest + 1, lowest + 2, highest - 2, highest - 1, highest]] $ \(x, z) →
      fromCell (cellAt source changes (mustTile x 0 z)) `shouldBe` modelCell definition removals (x, 0, z)
    highestOf source changes 0 0 `shouldBe` modelHighest definition removals 0 0
    highestOf source changes 1 0 `shouldBe` modelHighest definition removals 1 0
    highestOf source emptyChanges 0 0 `shouldBe` Just (highest, ("a", 15))
    highestOf source changes 0 0 `shouldBe` Just (highest - 1, ("b", 15))
  where
    step definition source (changes, removals) (x, y, z) = do
      let wasSolid = modelCell definition removals (x, y, z) /= Nothing
      case removeCell limitless source (mustTile x y z) changes of
        Left e → Left (show e)
        Right out
          | removeChanged out /= wasSolid → Left ("changed flag wrong at " <> show (x, y, z))
          | otherwise → Right (removeResult out, if wasSolid then (x, y, z, z + 1) : removals else removals)


agrees ∷ SourceSpec → Source → Changes → [Removal] → Property
agrees definition source changes removals =
  conjoin
    [ conjoin
        [ counterexample ("cell " <> show (x, y, z)) $
            fromCell (cellAt source changes (mustTile x y z)) === modelCell definition removals (x, y, z)
        | x ← [0, 1, 5]
        , y ← [0, 1]
        , z ← [-30 .. 29]
        ]
    , conjoin
        [ counterexample ("runs " <> show (x, y, lo, hi)) $
            runsOf source changes x y lo hi === modelRuns definition removals x y lo hi
        | x ← [0, 1, 5]
        , y ← [0, 1]
        , (lo, hi) ← [(-30, 30), (-3, 4), (7, 8), (-26, -25), (-12, 12)]
        ]
    , conjoin
        [ counterexample ("highest " <> show (x, y)) $
            highestOf source changes x y === modelHighest definition removals x y
        | x ← [0, 1, 5]
        , y ← [0, 1]
        ]
    ]

genScenario ∷ Gen (SourceSpec, [(Integer, Integer, Integer)])
genScenario = do
  definition ← genDefinition
  count ← choose (0, 25)
  cells ← vectorOf count ((,,) <$> choose (0, 1) <*> choose (0, 1) <*> choose (-26, 25))
  pure (definition, cells)

genDefinition ∷ Gen SourceSpec
genDefinition = do
  layerCount ← choose (0, 4)
  layers ← genLayers layerCount
  patches ← genPatches
  pure SourceSpec {specMaterials = ["a", "b", "c"], specLayers = layers, specPatches = patches}

genLayers ∷ Int → Gen [LayerSpec]
genLayers n = genLayersFrom n (-20) >>= openEnds

genLayersFrom ∷ Int → Integer → Gen [LayerSpec]
genLayersFrom 0 _ = pure []
genLayersFrom n start = do
  gap ← choose (0, 5)
  width ← choose (1, 8)
  let lo = start + gap
      hi = lo + width
  material ← elements ["a", "b", "c"]
  shape ← choose (0, 15)
  rest ← genLayersFrom (n - 1) hi
  pure (softLayer (Just lo) (Just hi) material shape : rest)

-- | Sometimes open the first lower end and the last upper end to the extremes.
openEnds ∷ [LayerSpec] → Gen [LayerSpec]
openEnds [] = pure []
openEnds ls = do
  openLow ← arbitrary
  openHigh ← arbitrary
  let firstOpened = if openLow then (\l → l {layerMin = Nothing}) else id
      lastOpened = if openHigh then (\l → l {layerMax = Nothing}) else id
  pure (mapFirst firstOpened (mapLast lastOpened ls))
  where
    mapFirst f (x : xs) = f x : xs
    mapFirst _ [] = []
    mapLast f xs = case reverse xs of
      [] → []
      (y : ys) → reverse (f y : ys)

genPatches ∷ Gen [PatchSpec]
genPatches = do
  attempts ← choose (0, 6)
  candidates ← vectorOf attempts $ do
    x ← choose (0, 1)
    y ← choose (0, 1)
    lo ← choose (-25, 20)
    width ← choose (1, 10)
    value ← oneof [pure SpecAir, SpecCorner <$> elements ["a", "b", "c"] <*> choose (0, 15)]
    pure (PatchSpec x y lo (lo + width) value)
  pure (foldl keep [] candidates)
  where
    keep kept p
      | any (clashes p) kept = kept
      | otherwise = kept <> [p]
    clashes p q = patchX p == patchX q && patchY p == patchY q && patchMin p < patchMax q && patchMin q < patchMax p
