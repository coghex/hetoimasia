-- | Examples for exact replacement cells in retained changes: an overlay holding one refuses to merge, an exact run is
-- counted and charged as a payload run, an overlay is rebuilt from the runs it reports, an exact air cell is retained as
-- air, and the highest-occupied read of a run list answers as the overlay those runs make over function ground.
--
-- Retained changes are built from runs with the builders that take no ground.
module Test.Terrain.Replacement (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (axisMaxValue, axisMinValue, axisValue)
import Hetoimasia.Terrain.Generated (HeldSource)
import Hetoimasia.Terrain.Palette (emptyPalette)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Test.Hspec
import Test.QuickCheck
import qualified Test.Terrain.GeneratedFixtures as F
import qualified Test.Terrain.Replacement.Left as Left
import Test.Terrain.GeneratedFixtures (Mat (..), cellGen, gAt, onHeld)
import Test.Terrain.Model (mustColumn, mustMaterial, mustRange, mustTile)

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material value = CornerSolid (mustMaterial material) (mask value)

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

-- | Levels 0 to 63 and the sky at level 41: corner 15 of dirt on levels 0 to 3 and of grass at level 40, and air at every
-- other level from level 0 up, so levels 4 to 39 are a long air span. Below level 0 is stone.
ground ∷ F.Gen
ground = cellGen "dirt and a grass cell above an air span" 0 64 (\_ _ → 41) at
  where
    at _ _ z
      | z <= 3 = Just (Dirt, 15)
      | z == 40 = Just (Grass, 15)
      | otherwise = Nothing

-- | The chunks of column (0, 0) between its lowest level and its sky level, and the one below.
chunks ∷ [(Integer, Integer, Integer)]
chunks = [(0, 0, -1), (0, 0, 0), (0, 0, 1)]

-- | Changes of column (0, 0) from its runs.
runsAt ∷ [(Integer, Integer, ChangeRun)] → Changes
runsAt runs = must (changesFromRuns limitless [(mustColumn 0 0, mustRange lo hi, run) | (lo, hi, run) ← runs])

-- | Every read of column (0, 0) over levels 0 to 63 answers the ground's cells with the given levels replaced: the cell
-- query, the column runs, the highest occupied cell and the resident detail of levels that were resident before the
-- changes, materialized again with them.
readsAgree ∷ HeldSource s → Changes → [(Integer, Cell)] → Expectation
readsAgree h changes edits = do
  [must (cellAt h changes (mustTile 0 0 z)) | z ← levels] `shouldBe` expected
  runCells `shouldBe` expected
  and (zipWith (/=) (map runCell runs) (drop 1 (map runCell runs))) `shouldBe` True
  highestRead `shouldBe` lastOccupied
  residentAfter `shouldBe` map Just expected
  where
    levels = [0 .. 63]
    range = mustRange 0 64
    expected = [fromMaybe (gAt ground 0 0 z) (lookup z edits) | z ← levels]
    runs = must (must (columnRuns defaultQueryLimits h changes (mustColumn 0 0) range))
    runCells = concat [replicate (fromInteger (toInteger (zRangeHi (runRange r)) - toInteger (zRangeLo (runRange r)))) (runCell r) | r ← runs]
    highestRead = fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupiedMaterial o, occupiedShape o)) (must (highestOccupied h changes (mustColumn 0 0)))
    lastOccupied = case [(z, m, k) | (z, c) ← zip levels expected, Just (m, k) ← [cellOccupant c]] of
      [] → Nothing
      found → Just (last found)
    resident0 = must (must (materialize 8192 h emptyChanges emptyPalette emptyResident (mustColumn 0 0) range))
    residentAfter =
      let (pal, res) = must (must (uncurry (\p r → materialize 8192 h changes p r (mustColumn 0 0) range) resident0))
       in [must (residentCell pal res (mustTile 0 0 z)) | z ← levels]

spec ∷ Spec
spec = describe "Exact replacement cells" $ do
  placementSpec
  restorationSpec
  runsSpec
  contractsSpec
  accountingSpec
  Left.left

placementSpec ∷ Spec
placementSpec = describe "placement" $
  it "reads a source solid replaced by another material or corner mask as the replacement, resident detail included" $
    onHeld ground chunks $ \h → do
      readsAgree h (runsAt [(0, 1, Exact (corner "b" 15))]) [(0, corner "b" 15)]
      -- a corner mask over the source's own material is a mask run, read with the level's own material
      readsAgree h (runsAt [(0, 1, Tagged (ReplaceMask (mask 5)))]) [(0, corner "dirt" 5)]
      readsAgree h (runsAt [(40, 41, Tagged (ReplaceMask (mask 9)))]) [(40, corner "grass" 9)]

restorationSpec ∷ Spec
restorationSpec = describe "restoration" $
  it "reads an exact run across a source solid, and the source solid between two exact runs" $
    onHeld ground chunks $ \h → do
      readsAgree h (runsAt [(39, 42, Exact (corner "c" 13))]) [(39, corner "c" 13), (40, corner "c" 13), (41, corner "c" 13)]
      let apart = runsAt [(39, 40, Exact (corner "c" 13)), (41, 42, Exact (corner "c" 13))]
      exactRuns apart (mustColumn 0 0) `shouldBe` [(mustRange 39 40, corner "c" 13), (mustRange 41 42, corner "c" 13)]
      readsAgree h apart [(39, corner "c" 13), (41, corner "c" 13)]

runsSpec ∷ Spec
runsSpec = describe "runs" $ do
  it "reads adjacent exact runs of different cells each as its own cell" $
    onHeld ground chunks $ \h → do
      let split = runsAt [(20, 22, Exact (corner "c" 13)), (22, 23, Exact (corner "c" 3)), (23, 25, Exact (corner "c" 13))]
      exactRuns split (mustColumn 0 0) `shouldBe` [(mustRange 20 22, corner "c" 13), (mustRange 22 23, corner "c" 3), (mustRange 23 25, corner "c" 13)]
      readsAgree h split ([(z, corner "c" 13) | z ← [20, 21, 23, 24]] ++ [(22, corner "c" 3)])
  it "reads a mask run and an exact run side by side in one column" $ do
    let mixed = runsAt [(2, 4, Tagged (ReplaceMask (mask 12))), (4, 6, Exact (corner "c" 13))]
    replacementRuns mixed (mustColumn 0 0) `shouldBe` [(mustRange 2 4, ReplaceMask (mask 12))]
    exactRuns mixed (mustColumn 0 0) `shouldBe` [(mustRange 4 6, corner "c" 13)]
    onHeld ground chunks $ \h → readsAgree h mixed [(2, corner "dirt" 12), (3, corner "dirt" 12), (4, corner "c" 13), (5, corner "c" 13)]

contractsSpec ∷ Spec
contractsSpec = describe "removal, narrowing and merging over exact cells" $ do
  it "lists as removed only the levels that read air, never a level that reads solid" $ do
    let mixed = runsAt [(0, 1, Tagged ReplaceAir), (1, 2, Exact (corner "c" 13)), (20, 21, Exact (corner "c" 13))]
        inGap = runsAt [(20, 21, Exact (corner "c" 13))]
    removedIntervals mixed (mustColumn 0 0) `shouldBe` [mustRange 0 1]
    removedColumns mixed `shouldBe` [mustColumn 0 0]
    removedIntervals inGap (mustColumn 0 0) `shouldBe` []
    removedColumns inGap `shouldBe` []
    replacedColumns inGap `shouldBe` [mustColumn 0 0]
  it "refuses to merge an overlay that holds an exact cell, and merges the others as before" $ do
    let inGap = runsAt [(20, 21, Exact (corner "b" 15))]
        tagged = runsAt [(2, 3, Tagged (ReplaceMask (mask 12)))]
    mergeChanges inGap tagged `shouldBe` Left MergeHoldsExactCells
    mergeChanges tagged inGap `shouldBe` Left MergeHoldsExactCells
    mergeChanges inGap inGap `shouldBe` Left MergeHoldsExactCells
    mergeChanges inGap emptyChanges `shouldBe` Left MergeHoldsExactCells
    mergeChanges tagged tagged `shouldBe` Right tagged
    mergeChanges emptyChanges tagged `shouldBe` Right tagged

accountingSpec ∷ Spec
accountingSpec = describe "accounting" $ do
  it "answers a highest-occupied read at the run that settles it, forcing the list no further" $
    onHeld ground chunks $ \h → do
      let column = mustColumn 0 0
          beyond = error "the list was forced past the run that settles the answer"
      -- the highest run is an exact solid; nothing after it is looked at
      fmap (fmap (axisValue . occupiedLevel)) (highestOccupiedOf h column (Just 30) [(mustRange 20 22, Exact (corner "c" 13)), beyond]) `shouldBe` Right (Just 21)
      -- the ground in a gap above a run is the answer, and the run under the gap is the last the list is forced to
      fmap (fmap (axisValue . occupiedLevel)) (highestOccupiedOf h column (Just 30) [(mustRange 20 22, Tagged ReplaceAir), (mustRange 0 1, Tagged ReplaceAir), beyond]) `shouldBe` Right (Just 3)
  it "answers an empty column at a removal that reaches the bottom level, forcing the list no further" $
    onHeld ground chunks $ \h → do
      let column = mustColumn 0 0
          beyond = error "the list was forced past the run that settles the answer"
          everything = (mustRange axisMinValue (axisMaxValue + 1), Tagged ReplaceAir)
      fmap (fmap occupiedLevel) (highestOccupiedOf h column Nothing [everything, beyond]) `shouldBe` Right Nothing
      -- under a low ceiling a retained placement above it still counts, and the removal still ends the read
      fmap (fmap (axisValue . occupiedLevel)) (highestOccupiedOf h column (Just 3) [(mustRange 20 22, Exact (corner "c" 13)), everything, beyond]) `shouldBe` Right (Just 21)
      fmap (fmap occupiedLevel) (highestOccupiedOf h column (Just 3) [everything, beyond]) `shouldBe` Right Nothing
  it "bounds the runs of an overlay of alternating exact cells by one per level" $ do
    let alternating = runsAt [(z, z + 1, Exact (if even z then corner "c" 13 else corner "c" 3)) | z ← [10 .. 17]]
    changeIntervalCount alternating `shouldBe` 8
    changeIntervalCount alternating `shouldSatisfy` (<= replacementRunsMeetingLevels (8 ∷ Int))
    changesBytes alternating `shouldBe` changeColumnBytes + 8 * replacementRunBytes
  it "answers the same material and shape from a run list as from its overlay for a mask across two source materials, and over alternating runs at every level" $ do
    let column = mustColumn 0 0
        -- dirt on levels 0 and 1 meets grass on levels 2 and 3, so a run across the boundary reads each level with its own
        stacked = cellGen "dirt under grass" 0 64 (\_ _ → 64) (\_ _ z → if z < 2 then Just (Dirt, 15) else if z < 4 then Just (Grass, 15) else Nothing)
        overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
        agree h runs = (must (highestOccupiedOf h column Nothing (reverse [(r, run) | (_, r, run) ← runs])), must (highestOccupied h (overlayOf runs) column))
        both h runs = let (fromList, fromOverlay) = agree h runs in (fromList, fromList == fromOverlay)
        occupant = fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupiedMaterial o, occupiedShape o))
        key m = fromMaybe (error "air") (cellShapeKey (corner "x" m))
        across top = [(column, mustRange 1 top, Tagged (ReplaceMask (mask 5)))]
        alternating = [(column, mustRange z (z + 1), if even z then Exact (corner "c" 13) else Tagged (ReplaceMask (mask 9))) | z ← [-2 .. 7]]
    onHeld stacked chunks $ \h → do
      -- the mask's highest level is in grass when it reaches level 3 and in grass or dirt below it: the whole answer
      forM_ [2 .. 6] $ \top → snd (both h (across top)) `shouldBe` True
      -- an air run exposes the masked cell on each side of the boundary
      occupant (fst (both h [(column, mustRange 1 4, Tagged (ReplaceMask (mask 5))), (column, mustRange 4 6, Tagged ReplaceAir)]))
        `shouldBe` Just (3, mustMaterial "grass", key 5)
      occupant (fst (both h [(column, mustRange 0 2, Tagged (ReplaceMask (mask 5))), (column, mustRange 2 6, Tagged ReplaceAir)]))
        `shouldBe` Just (1, mustMaterial "dirt", key 5)
      -- every level of a window holds its own run, ending on each kind in turn
      forM_ [1 .. length alternating] $ \n → snd (both h (take n alternating)) `shouldBe` True
    onHeld ground chunks $ \h →
      forM_ [1 .. length alternating] $ \n → snd (both h (take n alternating)) `shouldBe` True
  it "counts and charges an exact run as a payload run, like a mask run" $ do
    let gap = runsAt [(20, 21, Exact (corner "c" 13))]
        masked = runsAt [(2, 3, Tagged (ReplaceMask (mask 12)))]
        removed = runsAt [(0, 1, Tagged ReplaceAir)]
    changesBytes gap `shouldBe` changeColumnBytes + replacementRunBytes
    changesBytes gap `shouldBe` changesBytes masked
    let all3 = runsAt [(0, 1, Tagged ReplaceAir), (2, 3, Tagged (ReplaceMask (mask 12))), (20, 21, Exact (corner "c" 13))]
    (changeIntervalCount all3, changeColumnCount all3) `shouldBe` (3, 1)
    changesBytes all3 `shouldBe` changeColumnBytes + changeIntervalBytes + 2 * replacementRunBytes
    changesBytes removed `shouldBe` changeColumnBytes + changeIntervalBytes
    hasExactCells removed `shouldBe` False
    (replacementRunBytes, replacementRunsMeetingLevels (7 ∷ Int)) `shouldBe` (24, 7)
  it "rebuilds the same overlay from the runs it reports, tagged and exact together, in any order, and refuses more runs than a limit allows" $ do
    let built = runsAt ([(0, 1, Tagged ReplaceAir), (2, 4, Tagged (ReplaceMask (mask 12)))] <> [(z, z + 1, Exact (if even z then corner "c" 13 else corner "c" 3)) | z ← [10 .. 17]])
        column = mustColumn 0 0
        runsOf changes = [(column, range, Tagged tag) | (range, tag) ← replacementRuns changes column] <> [(column, range, Exact cell) | (range, cell) ← exactRuns changes column]
        limitFor n = ChangeLimits n
    replacementRuns built column `shouldBe` [(mustRange 0 1, ReplaceAir), (mustRange 2 4, ReplaceMask (mask 12))]
    exactRuns built column `shouldBe` [(mustRange z (z + 1), if even z then corner "c" 13 else corner "c" 3) | z ← [10 .. 17]]
    changesFromRuns limitless (runsOf built) `shouldBe` Right built
    changesFromRuns limitless (reverse (runsOf built)) `shouldBe` Right built
    -- a mask of zero is air, touching runs of one value coalesce, a later run replaces an earlier one at the same levels
    fmap (\c → replacementRuns c column) (changesFromRuns limitless [(column, mustRange 4 6, Tagged (ReplaceMask (mask 0)))]) `shouldBe` Right [(mustRange 4 6, ReplaceAir)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 22, Exact (corner "c" 13)), (column, mustRange 22 24, Exact (corner "c" 13))]) `shouldBe` Right [(mustRange 20 24, corner "c" 13)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 24, Exact (corner "c" 13)), (column, mustRange 22 23, Exact (corner "c" 3))])
      `shouldBe` Right [(mustRange 20 22, corner "c" 13), (mustRange 22 23, corner "c" 3), (mustRange 23 24, corner "c" 13)]
    -- two tagged runs and eight exact runs: ten
    changesFromRuns (limitFor 9) (runsOf built) `shouldBe` Left (TooManyRemovedIntervals 9)
    fmap changeIntervalCount (changesFromRuns (limitFor 10) (runsOf built)) `shouldBe` Right 10
  it "retains an exact air cell and an exact corner solid of mask zero as air, so no run holds a cell the public contract excludes, and an overlay of them merges" $ do
    let column = mustColumn 0 0
        zero = CornerSolid (mustMaterial "c") (mask 0)
        airOnly = changesFromRuns limitless [(column, mustRange 4 6, Exact Air), (column, mustRange 8 9, Exact zero)]
    fmap (\c → (replacementRuns c column, exactRuns c column, hasExactCells c)) airOnly `shouldBe` Right ([(mustRange 4 6, ReplaceAir), (mustRange 8 9, ReplaceAir)], [], False)
    onHeld ground chunks $ \h → fmap (\c → cellAt h c (mustTile 0 0 8)) airOnly `shouldBe` Right (Right Air)
    either (const False) (\c → either (const False) (const True) (mergeChanges c emptyChanges)) airOnly `shouldBe` True
  it "answers the highest solid cell from a list of runs, highest first, exactly as from the overlay those runs make, over the source and under a ceiling of known air" $
    property $ forAll runSet $ \runs → forAll (chooseInteger (-3, 45)) $ \top →
      let column = mustColumn 0 0
          overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
          listed = reverse [(r, run) | (_, r, run) ← runs]
          -- under a ceiling, the levels at or above it that no run covers are air: the overlay says so with air runs added first
          airAbove = [(column, mustRange top 60, Tagged ReplaceAir)]
       in onHeld ground chunks $ \h →
            (must (highestOccupiedOf h column Nothing listed), must (highestOccupiedOf h column (Just (fromInteger top)) listed))
              === (must (highestOccupied h (overlayOf runs) column), must (highestOccupied h (overlayOf (airAbove <> runs)) column))

-- | Ascending, disjoint runs of one column around the ground's levels: any run a store may hold (air, a corner mask of the
-- ground's cell, an exact cell), with gaps between some.
runSet ∷ Gen [(Column, ZRange, ChangeRun)]
runSet = go (-4)
  where
    go from
      | from >= 44 = pure []
      | otherwise = do
          gap ← chooseInteger (0, 7)
          len ← chooseInteger (1, 6)
          run ← elements [Tagged ReplaceAir, Tagged (ReplaceMask (mask 0)), Tagged (ReplaceMask (mask 5)), Tagged (ReplaceMask (mask 15)), Exact (corner "c" 13), Exact (corner "c" 9), Exact Air]
          let lo = from + gap
          stop ← frequency [(1, pure True), (6, pure False)]
          if stop then pure [] else ((mustColumn 0 0, mustRange lo (lo + len), run) :) <$> go (lo + len)
