-- | The region-level knowledge query (#690) over function ground: a region's compressed knowledge, built
-- from a plan by runs of the cells whose 'queryCell' answers it evaluates, equals 'queryCell' at every one of the
-- region's 8,192 cells, on scenes whose knowledge the suite's independent oracle also checks; the
-- assembly refuses answers and parts that do not fit the region; and a region outside the supported
-- coordinates, which needs no ground to ask about, has no plan.
module Test.Terrain.DiscoveryRegion (spec) where

import Control.Monad (forM_)
import Data.Int (Int64)
import Data.List (nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Column (..), zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Discovery
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Window (..))
import Test.Terrain.DiscoveryHarness
import Test.Terrain.Model (StatedGround (..), mustTile)

spec ∷ Spec
spec = describe "Discovery regions" $ do
  describe "a region's knowledge equals queryCell at every cell" $
    mapM_ fixture fixtures

  it "summarises a pristine buried region and a pristine sky region each as one uniform answer" $ do
    let above = RegionCoord 5 5 1
        below = RegionCoord 5 5 (-1)
        rig = settleHolding [(5, 5, 1), (5, 5, -1)] cavity
    fmap regionKnowledgeUniform (regionOf rig above) `shouldBe` Right (Just (CellKnowledge NoSolid VoidKnown))
    fmap regionKnowledgeUniform (regionOf rig below) `shouldBe` Right (Just (CellKnowledge SolidUnknown NoVoidHere))
    fmap (length . regionKnowledgeClasses) (regionOf rig above) `shouldBe` Right 1
    fmap regionKnowledgeColumns (regionOf rig below) `shouldBe` Right []

  it "answers a covered stack of ramps, each level its own space, as queryCell does at every cell" $ do
    let rig = settle rampStack
    regionMismatches rig (RegionCoord 0 0 0) `shouldBe` []
    -- the eight levels of the stack in its own column and in each of the four beside it
    planPerLevelTiles (planOf rig (RegionCoord 0 0 0)) `shouldBe` 40

  it "evaluates three cells a column of covered air far below any ground, and fewer than every cell where a cave was opened" $ do
    let deep = RegionCoord 5 5 (-3)
        rig = settleHolding [(5, 5, -3)] coveredAir
        opened = settle cavity
    regionMismatches rig deep `shouldBe` []
    fmap regionKnowledgeUniform (regionOf rig deep) `shouldBe` Right (Just (CellKnowledge NoSolid VoidUnknown))
    length (planTiles (planOf rig deep)) `shouldBe` 3 * 256
    length (planTiles (planOf opened (RegionCoord 0 0 0))) `shouldSatisfy` (< 8192)

  it "refuses answers that do not match the plan's tiles" $ do
    let rig = settle cavity
        plan = planOf rig (RegionCoord 0 0 0)
    assembleRegionKnowledge plan [] `shouldBe` Nothing
    assembleRegionKnowledge plan (replicate (length (planTiles plan) + 1) (CellKnowledge NoSolid VoidKnown)) `shouldBe` Nothing

  it "rebuilds a region's knowledge from its parts and refuses parts that do not cover the region" $ do
    let rig = settle twoOpenings
        region = RegionCoord 0 0 0
    case regionOf rig region of
      Left e → expectationFailure e
      Right rk → do
        mkRegionKnowledge region (regionKnowledgeClasses rk) (regionKnowledgeColumns rk) `shouldBe` Just rk
        mkRegionKnowledge region [] [] `shouldBe` Nothing
        mkRegionKnowledge region [[(0, 31, CellKnowledge NoSolid VoidKnown)]] [] `shouldBe` Nothing

  it "has no plan, whichever axis puts it outside" $ do
    let far = 2 ^ (59 ∷ Int)
    forM_ [RegionCoord far 0 0, RegionCoord 0 far 0, RegionCoord 0 0 far, RegionCoord 0 0 (negate far - 1)] $ \region' →
      isNothing (planRegionKnowledgeCells region') `shouldBe` True
  where
    fixture (name, rig0) = it name $ do
      let rig = rig0
      fnCompareDrained rig `shouldBe` []
      mapM_ (\region → (region, regionMismatches rig region) `shouldBe` (region, [])) (regionsOf rig)

-- ---------------------------------------------------------------------------
-- Scenes: the six of the issue, each with its removals applied and drained

fixtures ∷ [(String, FnRig)]
fixtures =
  [ ("a cavity opened to the sky", settle cavity)
  , ("a roof over a removed gap", settle roof)
  , ("a ramp beside an undiscovered void", settle ramps)
  , ("a deep shaft across a region seam", settle shaft)
  , ("buried removals", settle buried)
  , ("a two-opening reveal", settle twoOpenings)
  , ("two sealed rooms of one shape, one of them opened", settle twoRooms)
  ]

-- | A scene and the cells it removes.
data Fixture = Fixture FnScene [Cell3]

-- | A cave along X sealed under a sky at level 8, and two removals that open it.
cavity ∷ Fixture
cavity = Fixture (fnGroundScene "cavity" 8 (-3, 10) (-3, 4) 6 (fnCaveRow 0 5 2 6)) [(2, 0, 7), (2, 0, 6)]

-- | A cell removed under the cave's roof joins the sealed cave and reveals nothing; a shaft elsewhere
-- reveals the cave below it.
roof ∷ Fixture
roof = Fixture (fnGroundScene "roof" 8 (-3, 12) (-3, 4) 6 (fnCaveRow 0 5 2 8)) [(4, 0, 6), (8, 1, 7), (8, 1, 6), (8, 1, 5)]

-- | A known corridor beside an N ramp whose empty side is unknown, and a sealed cavity behind it.
ramps ∷ Fixture
ramps =
  Fixture
    ( fnGroundScene "ramps" 8 (-3, 12) (-5, 6) 6 $
        fnCaveRow 1 5 1 7
          <> [((4, 0, 5), Just ("slab", 12))]
          <> [((4, 0, 6), Just ("stone", 15))]
          <> [((2, -3, 5), Nothing), ((2, -2, 5), Nothing)]
    )
    [(1, 1, 7), (1, 1, 6), (1, 1, 5)]

-- | A shaft from the sky down past level 0 into the region below.
shaft ∷ Fixture
shaft = Fixture (fnGroundScene "shaft" 8 (-2, 6) (-2, 4) 40 []) [(2, 1, z) | z ← [7, 6 .. -20]]

-- | Removals deep in the stone that reach nothing.
buried ∷ Fixture
buried = Fixture (fnGroundScene "buried" 8 (-2, 8) (-2, 5) 12 []) [(3, 1, -2), (3, 1, -3), (4, 1, -3), (5, 2, 1)]

-- | A cave reached first through one end, then through the other.
twoOpenings ∷ Fixture
twoOpenings =
  Fixture
    (fnGroundScene "two openings" 8 (-3, 13) (-3, 6) 6 (fnCaveRow 0 5 2 8 <> [((5, y, 5), Nothing) | y ← [1 .. 3]]))
    ([(1, 0, z) | z ← [5 .. 7]] <> [(9, 0, z) | z ← [5 .. 7]])

-- | Two sealed rooms of the same shape in one chunk, and two removals that open the first: columns of the same runs, one known and one
-- not.
twoRooms ∷ Fixture
twoRooms = Fixture (fnGroundScene "two rooms" 8 (-3, 14) (-3, 4) 6 (fnCaveRow 0 5 2 4 <> fnCaveRow 0 5 8 10)) [(3, 0, 7), (3, 0, 6)]

-- | Covered air from level -200 to -20 under stone: nothing opens it.
coveredAir ∷ Fixture
coveredAir = Fixture scene {fnSceneGround = StatedGround ["stone", "slab"] 8 [(-200, "stone", 15), (-20, "stone", 0), (8, "stone", 15)] []} []
  where
    scene = fnGroundScene "covered air" 8 (0, 3) (0, 3) 6 []

-- | Apply a fixture's removals and drain its obligations; the driver fails on any violation (a removal
-- whose outcome the stated ground does not lead to expect, a drain that does not end in the oracle's
-- knowledge, a state or a report out of bounds). The rig holds
-- the chunks of the regions the window meets and of the regions across each of their faces, so that
-- every cell of a checked region can be answered.
settle ∷ Fixture → FnRig
settle = settleHolding []

-- | A covered stack of N ramps: stacked non-flat cells never connect between levels, so each level is
-- its own space.
rampStack ∷ Fixture
rampStack = Fixture (fnGroundScene "ramp stack" 8 (-2, 6) (-2, 6) 9 [((2, 2, z), Just ("slab", 12)) | z ← [0 .. 7]]) []

-- | 'settle', holding the chunks of the named regions and of the regions beside them as well.
settleHolding ∷ [(Integer, Integer, Integer)] → Fixture → FnRig
settleHolding more (Fixture scene removals) = drainFnRig allowance (foldl edit start removals)
  where
    edit rig cell = case editFnRigChecked allowance cell rig of
      (rig', EditApplied _) → drainFnRig allowance rig'
      (rig', _) → rig'
    allowance = allowanceOf defaultDiscoveryLimits
    inWindow = windowRegions (fnSceneWindow scene) <> more
    beside = nub [(x + dx, y + dy, z + dz) | (x, y, z) ← inWindow, (dx, dy, dz) ← [(0, 0, 0), (1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]]
    start = newFnRigHolding beside defaultDiscoveryLimits scene

-- ---------------------------------------------------------------------------
-- Checks

-- | The regions a fixture's oracle window meets.
regionsOf ∷ FnRig → [RegionCoord]
regionsOf rig =
  [ RegionCoord (fromInteger rx) (fromInteger ry) (fromInteger rz)
  | rx ← [x0 `div` 16 .. (x1 - 1) `div` 16]
  , ry ← [y0 `div` 16 .. (y1 - 1) `div` 16]
  , rz ← [z0 `div` 32 .. (z1 - 1) `div` 32]
  ]
  where
    Window (x0, x1) (y0, y1) (z0, z1) = fnSceneWindow (fnRigScene rig)

-- | The removed runs a plan reads: those of the region's columns and of the columns beside it, over
-- its read levels.
runsFor ∷ FnRig → RegionCoord → Map.Map Column [(Int64, Int64, RunValue)]
runsFor rig region =
  Map.fromListWith
    (flip (<>))
    [ (column, [(fromInteger (zRangeLo range), fromInteger (zRangeHi range), plainRun payload)])
    | (column, range, payload) ← retainedReplacements (fnRigRetained rig)
    , Set.member column wanted
    , zRangeHi range > toInteger lo
    , zRangeLo range < toInteger hi
    ]
  where
    wanted = Set.fromList (regionColumns region <> regionHaloColumns region)
    (lo, hi) = regionReadLevels region

planOf ∷ FnRig → RegionCoord → KnowledgePlan
planOf rig region = planByRuns (fnRigEnv rig) region (runsFor rig region)

-- | The region's compressed knowledge, evaluated through the plan.
regionOf ∷ FnRig → RegionCoord → Either String RegionKnowledge
regionOf rig region = do
  let plan = planOf rig region
  answers ← traverse (\tile → either (Left . show) Right (observedValue (queryCell (fnRigEnv rig) (fnRigProvider rig) tile))) (planTiles plan)
  maybe (Left "the answers do not match the plan") Right (assembleRegionKnowledge plan answers)

-- | Every cell of the region whose compressed answer differs from 'queryCell'.
regionMismatches ∷ FnRig → RegionCoord → [String]
regionMismatches rig region@(RegionCoord rx ry rz) = case regionOf rig region of
  Left e → [e]
  Right rk →
    [ show (x, y, z) <> ": region " <> show got <> ", queryCell " <> show want
    | x ← [16 * toInteger rx .. 16 * toInteger rx + 15]
    , y ← [16 * toInteger ry .. 16 * toInteger ry + 15]
    , z ← [32 * toInteger rz .. 32 * toInteger rz + 31]
    , let tile = mustTile x y z
          got = regionKnowledgeAt rk tile
          want = either (const Nothing) Just (observedValue (queryCell (fnRigEnv rig) (fnRigProvider rig) tile))
    , got /= want || got == Nothing
    ]
