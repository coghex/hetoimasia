-- | Examples for tagged replacements: which narrowings are valid, a mask run over a level whose ground is air, the runs
-- listed as removed, and merging.
--
-- Retained changes are built from runs and intervals with the builders that take no ground. Every expected value is a
-- literal.
module Test.Terrain.Narrowing (spec) where

import Control.Monad (forM_)
import Data.Bits (complement, (.&.))
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, axisValue)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Test.Hspec
import qualified Test.Terrain.Narrowing.Left as Left
import Test.Terrain.GeneratedFixtures (Mat (..), layered, onHeld)
import Test.Terrain.Model (mustColumn, mustMaterial, mustRange, mustTile)

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material value = CornerSolid (mustMaterial material) (mask value)

tile ∷ Integer → TileCoord
tile = mustTile 0 0

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

-- | The union of two overlays that hold no exact cell.
merge ∷ Changes → Changes → Changes
merge a b = must (mergeChanges a b)

-- | Changes of column (0, 0) from its tagged runs.
tagged ∷ [(Integer, Integer, Replacement)] → Changes
tagged runs = must (changesFromRuns limitless [(mustColumn 0 0, mustRange lo hi, Tagged tag) | (lo, hi, tag) ← runs])

runsOfTag ∷ Changes → [(Integer, Integer, Replacement)]
runsOfTag changes = [(toInteger (zRangeLo r), toInteger (zRangeHi r), p) | (r, p) ← replacementRuns changes (mustColumn 0 0)]

spec ∷ Spec
spec = describe "Tagged replacements" $ do
  narrowingSpec
  runSpec
  accountingSpec
  mergeSpec
  Left.left

narrowingSpec ∷ Spec
narrowingSpec = describe "conditional narrowing" $ do
  it "refuses an invalid pair as invalid, whatever the cell holds" $
    forM_ [(a, b) | a ← [1 .. 15], b ← [0 .. 15 ∷ Int]] $ \(a, b) →
      (narrowedCell (corner "a" a) (mask b) /= Nothing) `shouldBe` (b /= a && b .&. complement a == 0)
  it "names the cell a valid narrowing leaves" $ do
    narrowedCell (corner "a" 15) (mask 14) `shouldBe` Just (corner "a" 14)
    narrowedCell (corner "b" 15) (mask 0) `shouldBe` Just Air

-- | Levels 2, 3 and 4 (dirt, dirt, grass) narrowed to corners 12: one run.
crossRun ∷ Changes
crossRun = tagged [(2, 5, ReplaceMask (mask 12))]

runSpec ∷ Spec
runSpec = describe "runs" $ do
  it "rebuilds changes from replacement runs with a mask of zero as air, coalescing it with air beside it" $ do
    let col0 = mustColumn 0 0
        built runs = must (either (Left . show) Right (changesFromReplacements limitless [(col0, mustRange lo hi, tag) | (lo, hi, tag) ← runs]))
        tags changes = [(zRangeLo r, zRangeHi r, t) | (r, t) ← replacementRuns changes col0]
    tags (built [(0, 5, ReplaceAir), (5, 8, ReplaceMask (mask 0))]) `shouldBe` [(0, 8, ReplaceAir)]
    tags (built [(5, 8, ReplaceMask (mask 0))]) `shouldBe` [(5, 8, ReplaceAir)]
    removedIntervals (built [(5, 8, ReplaceMask (mask 0))]) col0 `shouldBe` [mustRange 5 8]
    tags (built [(0, 3, ReplaceMask (mask 12)), (3, 6, ReplaceMask (mask 0))]) `shouldBe` [(0, 3, ReplaceMask (mask 12)), (3, 6, ReplaceAir)]
  it "gives a replacement no material of its own: a level whose source cell is air reads as air" $
    -- the recipe's records: dirt on levels 0 to 3 as two touching layers, grass on levels 4 and 5, and a patch of air on
    -- levels 3 to 9 of column (0, 0): the mask run over levels 2 to 4 meets air at levels 3 and 4, read from the held chunk
    let openedAbove = layered "dirt and grass opened above level 2" [(0, 1, Just (Dirt, 15)), (1, 4, Just (Dirt, 15)), (4, 6, Just (Grass, 15))] [((0, 0), (3, 10, Nothing))]
     in onHeld openedAbove [(0, 0, 0)] $ \h → do
       map (\z → must (cellAt h crossRun (tile z))) [2, 3, 4, 5] `shouldBe` [corner "dirt" 12, Air, Air, Air]
       case must (highestOccupied h crossRun (mustColumn 0 0)) of
         Just o →
           (toInteger (axisValue (occupiedLevel o)), occupiedMaterial o, Just (occupiedShape o))
             `shouldBe` (2, mustMaterial "dirt", cellShapeKey (corner "dirt" 12))
         Nothing → expectationFailure "the column holds a solid below the opened levels"

accountingSpec ∷ Spec
accountingSpec = describe "accounting" $ do
  it "bounds the runs that meet a range of levels, one per level for any tags, and keeps the air-only figures" $ do
    map replacementRunsMeetingLevels [0, 1, 2, 7 ∷ Int] `shouldBe` [0, 1, 2, 7]
    (changeIntervalBytes, changeColumnBytes) `shouldBe` (16, 48)
    map runsMeetingLevels [0, 1, 2, 34 ∷ Int] `shouldBe` [1, 1, 2, 18]
  it "lists only the air runs as removed intervals, and a column of masks alone as not removed" $ do
    removedIntervals crossRun (mustColumn 0 0) `shouldBe` []
    removedColumns crossRun `shouldBe` []
    replacedColumns crossRun `shouldBe` [mustColumn 0 0]
    let withAir = tagged [(2, 3, ReplaceMask (mask 12)), (3, 4, ReplaceAir), (4, 5, ReplaceMask (mask 12))]
    removedIntervals withAir (mustColumn 0 0) `shouldBe` [mustRange 3 4]
    removedColumns withAir `shouldBe` [mustColumn 0 0]

mergeSpec ∷ Spec
mergeSpec = describe "merging" $ do
  let a = tagged [(1, 2, ReplaceMask (mask 12))]
      b = tagged [(1, 2, ReplaceMask (mask 10))]
      c = tagged [(1, 2, ReplaceAir)]
      d = tagged [(2, 3, ReplaceMask (mask 14)), (3, 4, ReplaceMask (mask 3))]
  it "keeps the corners both overlays leave set, air winning, so two removal sets unite" $ do
    runsOfTag (merge a b) `shouldBe` [(1, 2, ReplaceMask (mask 8))]
    runsOfTag (merge a (tagged [(1, 2, ReplaceMask (mask 3))])) `shouldBe` [(1, 2, ReplaceAir)]
    runsOfTag (merge a c) `shouldBe` [(1, 2, ReplaceAir)]
    runsOfTag (merge a d) `shouldBe` [(1, 2, ReplaceMask (mask 12)), (2, 3, ReplaceMask (mask 14)), (3, 4, ReplaceMask (mask 3))]
    merge (tagged [(4, 5, ReplaceAir)]) (tagged [(5, 6, ReplaceAir)]) `shouldBe` tagged [(4, 6, ReplaceAir)]
  it "is symmetric, associative, idempotent and has the empty value as identity" $ do
    forM_ [(x, y, z) | x ← [a, b, c, d], y ← [a, b, c, d], z ← [a, b, c, d]] $ \(x, y, z) → do
      merge x y `shouldBe` merge y x
      merge (merge x y) z `shouldBe` merge x (merge y z)
    forM_ [a, b, c, d] $ \x → do
      merge x x `shouldBe` x
      merge emptyChanges x `shouldBe` x
      merge x emptyChanges `shouldBe` x
