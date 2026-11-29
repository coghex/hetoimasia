-- | A regional build over a store that holds exact runs: what the native regional copy answers for terrain and knowledge, for the
-- committed version it pins, against the pure model's answers for the same history.
--
-- The history is staged through the production planner ('Test.TerrainRuntime.Store.Scenes.placeCells', which checks its records against
-- the pure reference's after every step). The records of each stage are then written to a real file through the storage service, a
-- version for each, and a build is driven directly over each version's store, as a reader pins it. A copy's runs, read back with the
-- arena's palette, and its knowledge are compared with the overlay and with 'queryCell' of the reference, tile by tile over a window
-- that holds the boundaries between regions on each axis.
module Test.TerrainRuntime.ExactRegional (spec) where

import Control.Concurrent.STM (atomically)
import Control.Monad (foldM, forM_)
import qualified Data.Map.Strict as Map
import Data.Int (Int64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkMaterialId)
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), Changes, ChangeRun (..), changesFromRuns)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, decomposeTile, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Shape (mkCornerMask, mkShapeId)
import Hetoimasia.Terrain.Source (Source, defaultSourceLimits, mkSource)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy (..), unpackKnowledge, unpackTerrain)
import Hetoimasia.Terrain.Runtime.Backed.Gather (GProgress (..), gatherPinLimit, startGatherFloored, stepGather)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), startBuild, stepBuild)
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, surfaceKnown, surfaceProbe, surfaceProbeTop, surfaceStepDown)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Store)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Planned (..), TxClass (..))
import Test.Hspec
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), deltaFor, fillPlan, newH, runPlanned, smallSpec)
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, stoneCorner, slab ∷ Cell
stone = Solid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkShapeId 0))
stoneCorner = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 7))
slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkCornerMask 9))

source ∷ Source
source = either (error . show) id (mkSource defaultSourceLimits (Scenes.sceneSpec Scenes.yard))

-- | The overlay a reference's runs make: exact cells and tagged runs together.
overlayOf ∷ D.Retained → Changes
overlayOf ref = either (error . show) id (changesFromRuns (ChangeLimits maxBound) (exact <> tagged))
  where
    exact = [(c, z, Exact cell) | (c, z, cell) ← D.retainedExactRuns ref]
    tagged = [(c, z, Tagged r) | (c, z, r) ← D.retainedReplacements ref]

-- | The tiles of the window: both sides of the region boundaries at x 15 and 16 and at level 32, around the cells the history edits.
window ∷ [TileCoord]
window = [tile x y z | x ← [14 .. 17], y ← [1 .. 4], z ← [2 .. 6] <> [30 .. 34]]

-- | A history of final cells, a stage each, each stage a committed version: a pile that fills one cell beside its narrowed source across
-- a region boundary, alternating payloads up one column, and two exact cells in another column on either side of the level where two
-- regions meet (one run across the boundary).
stages ∷ [[(TileCoord, Cell)]]
stages =
  [ [(tile 15 2 3, stoneCorner), (tile 16 2 4, stone)]
  , [(tile 3 3 4, stone)]
  , [(tile 3 3 5, slab)]
  , [(tile 3 3 6, stone)]
  , [(tile 4 4 31, stone)]
  , [(tile 4 4 32, stone)]
  ]

-- | The stores of a history, one for each stage: the file's versions, each a store a reader can pin, and the pure runs they were written from.
versions ∷ H.Env → IO (StoreIdentity, Io, [(Scenes.Run, Store)])
versions env = do
  let ident = Scenes.identFor Scenes.yard
      h0 = newH smallSpec ident
  backing ← H.openBacking env ident (hCfg h0)
  let io = Io (H.envSvc env) backing ExplicitWork
      -- the pure history: a run after every stage, each placed by the production planner and checked against the reference
      stage (run, done) entries = do
        let observed = [CellReplacement t (cellAt source (overlayOf (Scenes.runRef run)) t) final | (t, final) ← entries]
        placed ← either fail pure (Scenes.placeCells run observed)
        case placed of
          Scenes.Placed run' → pure (run', done <> [run'])
          other → fail ("a stage was not placed: " <> show other)
  (_, runs) ← foldM stage (Scenes.newRun smallSpec Scenes.yard 64, []) stages
  -- the records of each stage written as one delta over the one before
  let commit (h, store, olds) run = do
        let new = Map.fromList (D.retainedRecords (Scenes.runRef run))
            writes = [(k, Just r) | (k, r) ← Map.toList new, Map.lookup k olds /= Just r] <> [(k, Nothing) | k ← Map.keys (Map.difference olds new)]
        (h', store') ← foldM write (h, store) (chunks writes)
        pure (h', store', new)
      write (h, store) records = do
        plan ← case fillPlan h (deltaFor (hStore h) True False 1 records) Ordinary of
          Right (Planned p) → pure p
          Right other → fail ("the records were not planned: " <> show other)
          Left why → fail ("the records were not planned: " <> why)
        txn ← H.runTxn env backing store plan
        store' ← H.finishPublish txn
        h' ← either fail (pure . fst) (runPlanned h (Planned plan))
        pure (h', store')
      chunks xs = case splitAt 64 xs of
        ([], _) → []
        (now, later) → now : chunks later
  (_, stores) ← foldM (\(acc, ss) run → (\acc'@(_, s, _) → (acc', ss <> [s])) <$> commit acc run) ((h0, hStore h0, Map.empty), []) runs
  pure (ident, io, zip runs stores)

-- | The runs a floored gather reads over some ranges of a version.
gatherRuns ∷ Io → Store → [(Column, Int64, Int64)] → IO [(Column, Int64, Int64, D.RunBody)]
gatherRuns io store ranges = do
  (pinned, g0) ← either (fail . show) pure (startGatherFloored gatherPinLimit (length ranges * 64 + length ranges) store ranges)
  let loop g = do
        (g', p) ← stepGather io OwnerRunning pinned g
        case p of
          GMore → loop g'
          GBlocked wait → atomically wait >> loop g'
          GDone runs → pure runs
          other → fail ("a gather ended unexpectedly: " <> show (const () <$> Just other))
  loop g0

-- | A surface read through a version as the service reads it: the first read finds where the windows start, and each window steps down.
surfaceThrough ∷ Io → Store → Column → IO (Maybe Int64)
surfaceThrough io store column = start
  where
    levels = 8
    start = do
      runs ← gatherRuns io store [(column, fst surfaceProbe, snd surfaceProbe)]
      case surfaceProbeTop source column runs of
        Nothing → pure (answer emptyOverlay)
        Just top → slide (top - levels, top)
    slide (lo, hi) = do
      runs ← gatherRuns io store [(column, lo, hi)]
      changes ← either (fail . show) pure (changesOfGathered (surfaceKnown source column hi runs))
      case surfaceStepDown source column changes lo runs of
        Nothing → pure (answer changes)
        Just top → let top' = min lo top in slide (top' - 2 * (hi - lo), top')
    answer changes = axisValue . Q.occupiedLevel <$> Q.highestOccupied source changes column
    emptyOverlay = either (error . show) id (changesFromRuns (ChangeLimits maxBound) [])

spec ∷ Spec
spec = do
  runtimeSpec
  surfaceSpec

-- | The surface and the column of a version, read by windows over the exact runs, equal the pure query's: a solid above the source's top, a
-- solid in a source-air gap, restored cells and an empty column.
surfaceSpec ∷ Spec
surfaceSpec = describe "a surface read over a store that holds exact runs" $
  it "finds the highest occupied cell of a column as the pure query does, for every committed version" $
    H.withEnv $ \env → do
      (_, io, versionsHere) ← versions env
      forM_ (zip [1 ∷ Int ..] versionsHere) $ \(n, (run, store)) → do
        let changes = overlayOf (Scenes.runRef run)
        forM_ [(16, 2), (15, 2), (3, 3), (4, 4), (7, 7), (14, 1)] $ \(x, y) → do
          let column = either (error . show) id (mkColumn x y)
          read' ← surfaceThrough io store column
          (n, x, y, read') `shouldBe` (n, x, y, axisValue . Q.occupiedLevel <$> Q.highestOccupied source changes column)

runtimeSpec ∷ Spec
runtimeSpec = describe "a regional build over a store that holds exact runs" $
  it "copies the terrain and the knowledge the pure model answers, for every committed version, across the boundaries between regions" $
    H.withEnv $ \env → do
      (ident, io, versionsHere) ← versions env
      let pal = siPalette ident
          denv = Scenes.envFor (Scenes.limitsWith 64) Scenes.yard
          runs = map fst versionsHere
          stores = map snd versionsHere
      length stores `shouldBe` length runs
      -- every version, read through a build that pinned it, answers as the reference at that stage does
      forM_ (zip3 [1 ∷ Int ..] runs stores) $ \(n, run, store) → do
        let ref = Scenes.runRef run
            changes = overlayOf ref
            regions = [RegionCoord x 0 z | x ← [0, 1], z ← [0, 1]]
        copies ← buildOver io store denv regions
        length copies `shouldBe` length regions
        forM_ copies $ \(region, copy) → do
          terrain ← maybe (fail ("stage " <> show n <> ": no terrain part")) pure (rcTerrain copy)
          runsHere ← maybe (fail "a terrain part is malformed") pure (unpackTerrain pal region terrain)
          mine ← either (fail . show) pure (changesFromRuns (ChangeLimits maxBound) runsHere)
          knowledge ← maybe (fail ("stage " <> show n <> ": no knowledge part")) pure (rcKnowledge copy)
          rk ← maybe (fail "a knowledge part is malformed") pure (unpackKnowledge region knowledge)
          forM_ [t | t ← window, fst (decomposeTile t) == region] $ \t → do
            -- the cell the pinned version holds, as the pure overlay answers it, and what is known of it
            (n, t, cellAt source mine t) `shouldBe` (n, t, cellAt source changes t)
            (n, t, D.regionKnowledgeAt rk t) `shouldBe` (n, t, either (const Nothing) Just (D.observedValue (D.queryCell denv (D.retainedProvider ref) t)))
      -- the versions differ: the last holds records the first does not
      map (length . D.retainedRecords . Scenes.runRef) runs `shouldSatisfy` (\sizes → and (zipWith (<=) sizes (drop 1 sizes)) && take 1 sizes /= take 1 (reverse sizes))
  where
    buildOver io store denv regions = do
      (pinned, b) ← either (fail . show) pure (startBuild store denv regions)
      let go b' = do
            (b'', p) ← stepBuild io OwnerRunning pinned b'
            case p of
              BMore → go b''
              BNoted _ → go b''
              BBlocked wait → atomically wait >> go b''
              BDone copies → pure copies
              BPressed busy → fail ("pressed " <> show busy)
              BFailed handling → fail ("failed " <> show handling)
              BDrained → fail "drained"
      go b
