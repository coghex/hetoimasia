-- | Examples for queries over function ground plus retained removals: complete
-- column ranges at their limits, the highest occupied cell under removals,
-- removal semantics, and the comparison with the independent model.
--
-- Every example reads a function source built from ground stated as data
-- ("Test.Terrain.StatedSource"), held with every chunk its reads and edits
-- need; a read that answers 'Left' fails the example. Every expected value is a
-- literal or the model's reading of the same stated ground
-- ("Test.Terrain.Model").
module Test.Terrain.Query (spec) where

import Control.Monad (foldM, forM, forM_)
import Data.List (permutations)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (allCorners, cornerMaskValue, keyCorner, mkCornerMask)
import Test.Hspec
import Test.QuickCheck
import Test.Terrain.Heap (Reach (..), reachBeside)
import Test.Terrain.Model
import Test.Terrain.StatedSource (Region, withStatedHeld)

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

-- | The answer of a read over held ground, or the failure of the example.
held ∷ Either GroundFailure a → a
held = either (\e → error ("a read over held ground failed: " <> show e)) id

remove ∷ HeldSource s → Changes → (Integer, Integer, Integer) → RemoveOutcome
remove ground changes (x, y, z) = either (error . show) id (held (removeCell limitless ground (mustTile x y z) changes))

mustChanges ∷ [(Column, ZRange)] → Changes
mustChanges = either (error . show) id . changesFromIntervals limitless

-- | The union of two overlays that hold no exact cell.
merge ∷ Changes → Changes → Changes
merge a b = either (error . show) id (mergeChanges a b)

removeAll ∷ HeldSource s → [(Integer, Integer, Integer)] → Changes
removeAll ground = foldl (\acc t → removeResult (remove ground acc t)) emptyChanges

cellOn ∷ HeldSource s → Changes → Integer → Integer → Integer → Cell
cellOn ground changes x y z = held (cellAt ground changes (mustTile x y z))

runsWith ∷ QueryLimits → HeldSource s → Changes → Integer → Integer → Integer → Integer → Either QueryError [Run]
runsWith limits ground changes x y lo hi = held (columnRuns limits ground changes (mustColumn x y) (mustRange lo hi))

runsOf ∷ HeldSource s → Changes → Integer → Integer → Integer → Integer → [(Integer, Integer, Maybe (String, Int))]
runsOf ground changes x y lo hi =
  case runsWith defaultQueryLimits ground changes x y lo hi of
    Left e → error (show e)
    Right runs → [(zRangeLo (runRange r), zRangeHi (runRange r), fromCell (runCell r)) | r ← runs]

highestOf ∷ HeldSource s → Changes → Integer → Integer → Maybe (Integer, (String, Int))
highestOf ground changes x y = case held (highestOccupied ground changes (mustColumn x y)) of
  Nothing → Nothing
  Just o → Just (toInteger (axisValue (occupiedLevel o)), (occupantModel (occupiedOccupant o), modelValue (occupiedShape o)))
  where
    modelValue = cornerMaskValue . keyCorner

-- ---------------------------------------------------------------------------
-- The grounds, each stated once

-- | Soil over stone: stone, the named material, a full block below level −3;
-- soil, a full block, at levels −3 to 0; the sky at level 1.
soilOverStoneGround ∷ StatedGround
soilOverStoneGround = StatedGround ["soil", "stone"] 1 [(-3, "stone", 15), (1, "soil", 15)] []

-- | Soil over stone held with the chunks of column region (0, 0) that its
-- stated levels meet, and any more listed.
withSoilOverStone ∷ [Region] → (∀ s. HeldSource s → r) → r
withSoilOverStone extra = withStatedHeld soilOverStoneGround ([(0, 0, -1), (0, 0, 0)] <> extra)

-- | The top of the levels: material a from the lowest supported level, so
-- nothing is below it; air up to level @highest − 4@; material a with corner
-- mask 3 at the four levels @highest − 3@ to @highest@; the sky at the end of
-- the supported levels.
topOfTheLevels ∷ StatedGround
topOfTheLevels = StatedGround ["a"] topEnd [(lowest, "a", 15), (highest - 3, "a", 0), (topEnd, "a", 3)] []

-- | No ground: every cell is air, and the lowest level, the highest level and
-- the sky are all the lowest supported level. A function source must name a
-- material: this ground declares one, which no cell holds.
noGround ∷ StatedGround
noGround = StatedGround ["a"] lowest [(lowest, "a", 15)] []

-- | Both ends of the levels: materials a and b from the lowest supported level;
-- material a with corner mask 12 at the two lowest levels; air from
-- @lowest + 2@ to @highest − 2@; material b, a full block, at @highest − 1@
-- and @highest@. In column (0, 0): air at @lowest@, and material a, a full
-- block, at @highest@. The sky at the end of the supported levels.
bothEnds ∷ StatedGround
bothEnds =
  StatedGround
    ["a", "b"]
    topEnd
    [(lowest, "a", 15), (lowest + 2, "a", 12), (highest - 1, "a", 0), (topEnd, "b", 15)]
    [((0, 0, lowest), Nothing), ((0, 0, highest), Just ("a", 15))]

-- | 513 layers: material a from the lowest supported level; material a, a
-- full block, at each level 4i for i from 0 to 512 (levels 0, 4 and so on to
-- 2,048); air at every other level; the sky at level 2,049.
layers513 ∷ StatedGround
layers513 =
  StatedGround
    ["a"]
    2049
    ([(lowest, "a", 15), (0, "a", 0)] <> concat [[(4 * i + 1, "a", 15), (4 * i + 4, "a", 0)] | i ← [0 .. 511]] <> [(2049, "a", 15)])
    []

-- | The fifteen masks: material a from the lowest supported level; air below
-- level 1; at each level n from 1 to 15, material a with corner mask n; the sky
-- at level 16.
fifteenMasks ∷ StatedGround
fifteenMasks = StatedGround ["a"] 16 ([(lowest, "a", 15), (1, "a", 0)] <> [(toInteger n + 1, "a", n) | n ← [1 .. 15]]) []

-- | The region of the chunk that holds a level of column (0, 0).
originChunk ∷ Integer → Region
originChunk z = (0, 0, z `div` 32)

spec ∷ Spec
spec = describe "Queries and removals" $ do
  rangeSpec
  surfaceSpec
  removalSpec
  modelSpec

rangeSpec ∷ Spec
rangeSpec = describe "column ranges" $ do
  it "answers the whole supported width a range may reach, exactly at the top" $
    withStatedHeld topOfTheLevels [originChunk highest] $ \ground → do
      runsOf ground emptyChanges 0 0 (highest - 5) topEnd
        `shouldBe` [(highest - 5, highest - 3, Nothing), (highest - 3, topEnd, Just ("a", 3))]
      runsOf ground emptyChanges 0 0 highest topEnd `shouldBe` [(highest, topEnd, Just ("a", 3))]
  it "holds a returned run within its bound beside the shared names, one of four distinct partial corners and an ordinary one alike, and nothing of the overlay or the list" $
    withSoilOverStone [] $ \ground → do
      let names = map mustMaterial ["m1", "m2", "m3", "m4"]
          four = either (error . show) id (mkCornerCell (zip3 allCorners names (map PartialCorner [1 .. 4])))
          solid = CornerSolid (mustMaterial "m1") (either (error . show) id (mkCornerMask 5))
          column = mustColumn 0 0
          runsHolding cell = (mustRange 5 6, Exact cell) : [(mustRange z (z + 1), Exact (if even z then cell else solid)) | z ← [8, 10 .. 200]]
          answersOf cell =
            [ held (columnRuns defaultQueryLimits ground (either (error . show) id (changesFromRuns limitless [(column, range, run) | (range, run) ← runsHolding cell])) column (mustRange 5 6))
            , held (columnRunsOf defaultQueryLimits ground column (mustRange 5 6) (runsHolding cell))
            ]
          measured cell = forM (answersOf cell) $ \case
            Left e → fail (show e)
            Right runs → do
              reach ← reachBeside names runs
              map runCell runs `shouldBe` [cell]
              pure reach
      exact ← measured four
      ordinary ← measured solid
      -- the measured layout is the documented bound itself: nothing is shared between the four corners, and nothing else is held
      map reachBytes exact `shouldBe` replicate 2 returnedExactRunBytes
      map reachUnevaluated (exact <> ordinary) `shouldBe` replicate 4 0
      map reachBytes ordinary `shouldSatisfy` all (<= returnedRunBytes)
  it "crosses a deep stone interval without visiting its levels" $
    withSoilOverStone [] $ \ground →
      runsOf ground emptyChanges 0 0 lowest (lowest + 8192) `shouldBe` [(lowest, lowest + 8192, Just ("stone", 15))]
  it "accepts a range of exactly 8,192 levels and refuses 8,193, without truncating" $
    withSoilOverStone [] $ \ground → do
      let ask n = runsWith defaultQueryLimits ground emptyChanges 0 0 0 n
      ask 8192 `shouldSatisfy` either (const False) (const True)
      ask 8193 `shouldBe` Left (RangeTooLarge 8193 8192)
      runsWith defaultQueryLimits ground emptyChanges 0 0 lowest topEnd
        `shouldBe` Left (RangeTooLarge 9223372036854775808 8192)
  it "returns exactly 1,024 runs and refuses 1,025" $
    -- 513 one-level solids at 0, 4, 8, ...: the first 2,048 levels hold 512 solid
    -- and 512 air runs; level 2,048 adds a 513th solid run and so a 1,025th.
    withStatedHeld layers513 (map originChunk [0, 32 .. 2048]) $ \ground → do
      let ask hi = runsWith defaultQueryLimits ground emptyChanges 0 0 0 hi
      fmap length (ask 2048) `shouldBe` Right 1024
      ask 2049 `shouldBe` Left (TooManyRuns 1024)
      fmap length (runsWith QueryLimits {limitReturnedRuns = 1023, limitRangeLevels = 8192} ground emptyChanges 0 0 0 2048)
        `shouldBe` Left (TooManyRuns 1023)
  it "does not wrap a returned-run limit of maxBound into an empty answer" $
    withStatedHeld noGround [] $ \ground → do
      let ask limits lo hi = runsWith limits ground emptyChanges 0 0 lo hi
          wide = QueryLimits {limitReturnedRuns = maxBound, limitRangeLevels = 8192}
      fmap (map (fromCell . runCell)) (ask wide 0 1) `shouldBe` Right [Nothing]
      fmap (map (\r → (zRangeLo (runRange r), zRangeHi (runRange r)))) (ask wide (-5) 5) `shouldBe` Right [(-5, 5)]
      ask wide {limitReturnedRuns = 0} 0 1 `shouldBe` Left (TooManyRuns 0)
      ask wide {limitReturnedRuns = 1} 0 1 `shouldSatisfy` either (const False) (const True)

surfaceSpec ∷ Spec
surfaceSpec = describe "highest occupied cell" $ do
  it "falls through a removed run to the cell below it" $
    withSoilOverStone [] $ \ground → do
      let changes = removeAll ground [(0, 0, 0), (0, 0, -1)]
      highestOf ground changes 0 0 `shouldBe` Just (-2, ("soil", 15))
  it "crosses a removed stretch of unbounded width" $
    withSoilOverStone [] $ \ground → do
      let longRemoval = mustChanges [(mustColumn 0 0, mustRange (-(2 ^ (61 ∷ Int))) 1)]
      highestOf ground longRemoval 0 0 `shouldBe` Just (-(2 ^ (61 ∷ Int)) - 1, ("stone", 15))

removalSpec ∷ Spec
removalSpec = describe "removals" $ do
  it "removes a solid and reports the change" $
    withSoilOverStone [(highest `div` 16, lowest `div` 16, 0)] $ \ground → do
      let out = remove ground emptyChanges (0, 0, 0)
      removeChanged out `shouldBe` True
      cellOn ground (removeResult out) 0 0 0 `shouldBe` Air
      cellOn ground (removeResult out) 0 0 (-1) `shouldBe` cellOf "soil" 15
      cellOn ground (removeResult out) 1 0 0 `shouldBe` cellOf "soil" 15
      cellOn ground emptyChanges 0 0 0 `shouldBe` cellOf "soil" 15
      -- carried from the recipe's "does not instantiate columns": a read at the extreme columns
      fromCell (cellOn ground emptyChanges highest lowest 0) `shouldBe` Just ("soil", 15)
  it "removes a cell of every one of the fifteen corner masks whole, and no other" $
    withStatedHeld fifteenMasks [originChunk 0] $ \ground →
      forM_ [1 .. 15 ∷ Int] $ \i → do
        let changes = removeResult (remove ground emptyChanges (0, 0, toInteger i))
        removeChanged (remove ground emptyChanges (0, 0, toInteger i)) `shouldBe` True
        cellOn ground changes 0 0 (toInteger i) `shouldBe` Air
        [fromCell (cellOn ground changes 0 0 (toInteger j)) | j ← [1 .. 15 ∷ Int], j /= i]
          `shouldBe` [Just ("a", j) | j ← [1 .. 15 ∷ Int], j /= i]
  it "coalesces adjacent removals into one interval, in any order" $
    withSoilOverStone [] $ \ground → do
      let order zs = removeAll ground [(0, 0, z) | z ← zs]
      forM_ (permutations [-4, -3, -2, -1, 0]) $ \zs →
        order zs `shouldBe` order [-4, -3, -2, -1, 0]
      changeIntervalCount (order [-4, -3, -2, -1, 0]) `shouldBe` 1
      removedIntervals (order [-4, -3, -2, -1, 0]) (mustColumn 0 0) `shouldBe` [mustRange (-4) 1]
      removedIntervals (order [-4, -2, 0]) (mustColumn 0 0) `shouldBe` [mustRange (-4) (-3), mustRange (-2) (-1), mustRange 0 1]
      changeIntervalCount (order [-4, -2, 0, -3, -1]) `shouldBe` 1
  it "removes across the soil/stone boundary as one interval" $
    withSoilOverStone [] $ \ground → do
      let changes = removeAll ground [(0, 0, -4), (0, 0, -3)]
      removedIntervals changes (mustColumn 0 0) `shouldBe` [mustRange (-4) (-2)]
      runsOf ground changes 0 0 (-6) 2
        `shouldBe` [(-6, -4, Just ("stone", 15)), (-4, -2, Nothing), (-2, 1, Just ("soil", 15)), (1, 2, Nothing)]
  it "starts a fresh session empty and merges retained changes in any grouping" $
    withSoilOverStone [] $ \ground → do
      let a = removeAll ground [(0, 0, 0), (0, 0, -1), (3, 3, 0)]
          b = removeAll ground [(0, 0, -2), (4, 4, -9)]
          c = removeAll ground [(0, 0, -3), (3, 3, 0)]
      merge emptyChanges a `shouldBe` a
      merge a b `shouldBe` merge b a
      merge (merge a b) c `shouldBe` merge a (merge b c)
      merge a b `shouldBe` removeAll ground [(0, 0, 0), (0, 0, -1), (3, 3, 0), (0, 0, -2), (4, 4, -9)]
      removedIntervals (merge a b) (mustColumn 0 0) `shouldBe` [mustRange (-2) 1]
  it "restores canonical changes from overlapping, touching and unordered intervals" $ do
    let col = mustColumn 1 1
        restored = mustChanges [(col, mustRange 10 20), (col, mustRange 0 5), (col, mustRange 5 12), (col, mustRange 30 31)]
    removedIntervals restored col `shouldBe` [mustRange 0 20, mustRange 30 31]
    changeIntervalCount restored `shouldBe` 2
    changesFromIntervals (ChangeLimits 1) [(col, mustRange 0 1), (col, mustRange 5 6)] `shouldBe` Left (TooManyRemovedIntervals 1)
  it "accounts retained changes conservatively and separately" $
    withSoilOverStone [] $ \ground → do
      let c = removeAll ground [(0, 0, 0), (0, 0, -2), (1, 1, 0)]
      (changeColumnCount c, changeIntervalCount c) `shouldBe` (2, 3)
      changesBytes c `shouldBe` 2 * changeColumnBytes + 3 * changeIntervalBytes
      changesBytes emptyChanges `shouldBe` 0

-- | Random stated ground, random removals and the queries over them, all
-- compared with the naive model's reading of the same stated ground.
modelSpec ∷ Spec
modelSpec = describe "against the independent model" $ do
  it "agrees on every cell, range and surface of random definitions with random removals" $
    withNumTests 300 $ property $ forAll genScenario $ \(stated, cells) →
      withStatedHeld stated drawnChunks $ \ground →
        case foldM (step stated ground) (emptyChanges, []) cells of
          Left message → counterexample message False
          Right (changes, removals) →
            -- carried from "gives the same answers whatever order the removals were made in"
            counterexample "the removals in the reverse order give other changes" (removeAll ground (reverse cells) === changes)
              .&&. agrees stated ground changes removals
  it "agrees through the extremes of the supported range" $
    withStatedHeld bothEnds [originChunk lowest, originChunk highest] $ \ground → do
      let changes = removeAll ground [(0, 0, highest), (0, 0, lowest + 1)]
          removals = [(0, 0, highest, topEnd), (0, 0, lowest + 1, lowest + 2)]
      forM_ [(x, z) | x ← [0, 1], z ← [lowest, lowest + 1, lowest + 2, highest - 2, highest - 1, highest]] $ \(x, z) →
        fromCell (cellOn ground changes x 0 z) `shouldBe` statedCell bothEnds removals (x, 0, z)
      highestOf ground changes 0 0 `shouldBe` statedHighest bothEnds removals 0 0
      highestOf ground changes 1 0 `shouldBe` statedHighest bothEnds removals 1 0
      highestOf ground emptyChanges 0 0 `shouldBe` Just (highest, ("a", 15))
      highestOf ground changes 0 0 `shouldBe` Just (highest - 1, ("b", 15))
  where
    step stated ground (changes, removals) (x, y, z) = do
      let wasSolid = statedCell stated removals (x, y, z) /= Nothing
      case held (removeCell limitless ground (mustTile x y z) changes) of
        Left e → Left (show e)
        Right out
          | removeChanged out /= wasSolid → Left ("changed flag wrong at " <> show (x, y, z))
          | otherwise → Right (removeResult out, if wasSolid then (x, y, z, z + 1) : removals else removals)

agrees ∷ StatedGround → HeldSource s → Changes → [Removal] → Property
agrees stated ground changes removals =
  conjoin
    [ conjoin
        [ counterexample ("cell " <> show (x, y, z)) $
            fromCell (cellOn ground changes x y z) === statedCell stated removals (x, y, z)
        | x ← [0, 1, 5]
        , y ← [0, 1]
        , z ← [-30 .. 29]
        ]
    , conjoin
        [ counterexample ("runs " <> show (x, y, lo, hi)) $
            runsOf ground changes x y lo hi === statedRuns stated removals x y lo hi
        | x ← [0, 1, 5]
        , y ← [0, 1]
        , (lo, hi) ← [(-30, 30), (-3, 4), (7, 8), (-26, -25), (-12, 12)]
        ]
    , conjoin
        [ counterexample ("highest " <> show (x, y)) $
            highestOf ground changes x y === statedHighest stated removals x y
        | x ← [0, 1, 5]
        , y ← [0, 1]
        ]
    ]

-- | The two chunks drawn ground lies in: levels −32 to 31 of column region (0, 0).
drawnChunks ∷ [Region]
drawnChunks = [(0, 0, -1), (0, 0, 0)]

genScenario ∷ Gen (StatedGround, [(Integer, Integer, Integer)])
genScenario = do
  stated ← genGround
  count ← choose (0, 25)
  cells ← vectorOf count ((,,) <$> choose (0, 1) <*> choose (0, 1) <*> choose (-26, 25))
  pure (stated, cells)

-- | Drawn ground over the materials a, b and c: the named material's full block
-- below a drawn level; above that, up to four bands, each of a drawn thickness
-- and either air or a drawn material with a drawn corner mask of 1 to 15; up to
-- six drawn runs of stated cells in the columns where x and y are 0 or 1, each
-- run air or a drawn material with a drawn mask, no cell stated twice; and its
-- sky above its highest solid and above every stated cell, so that no stated
-- cell is hidden by the sky. Everything it states lies at levels −32 to 31.
genGround ∷ Gen StatedGround
genGround = do
  named ← elements materials
  floorLevel ← choose (-28, 0)
  bandCount ← choose (0, 4)
  bands ← genBands bandCount floorLevel
  cells ← genCells
  -- every cell is stated below the sky: it is above the highest solid and above every stated cell, air included
  let highestStated =
        maximum
          ( (floorLevel - 1)
              : [top - 1 | (top, _, mask) ← bands, mask /= 0]
              <> [z | ((_, _, z), _) ← cells]
          )
  sky ← choose (highestStated + 1, 31)
  pure
    StatedGround
      { statedMaterials = materials
      , statedSky = sky
      , statedBands = (floorLevel, named, 15) : bands
      , statedCells = cells
      }
  where
    materials = ["a", "b", "c"]
    value = oneof [pure Nothing, curry Just <$> elements materials <*> choose (1, 15)]
    genBands ∷ Int → Integer → Gen [(Integer, String, Int)]
    genBands 0 _ = pure []
    genBands n bottom = do
      thickness ← choose (1, 7)
      band ← value
      let top = bottom + thickness
      rest ← genBands (n - 1) top
      pure (maybe (top, "a", 0) (\(material, mask) → (top, material, mask)) band : rest)
    genCells = do
      attempts ← choose (0, 6 ∷ Int)
      runs ← vectorOf attempts $ do
        x ← choose (0, 1)
        y ← choose (0, 1)
        lo ← choose (-30, 24)
        width ← choose (1, 6)
        v ← value
        pure ((x, y, lo, lo + width), v)
      pure [((x, y, z), v) | ((x, y, lo, hi), v) ← foldl keep [] runs, z ← [lo .. hi - 1]]
    keep kept run
      | any (clashes run) kept = kept
      | otherwise = kept <> [run]
    clashes ((x, y, lo, hi), _) ((x', y', lo', hi'), _) = x == x' && y == y' && lo < hi' && lo' < hi
