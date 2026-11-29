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
import Control.Monad (foldM, forM, forM_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.Map.Strict as Map
import Data.Int (Int64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkMaterialId)
import Hetoimasia.Terrain.Residency (Revision (..))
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
import Hetoimasia.Terrain.Runtime.Backed.Gather (gatherWindow)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), startBuild, stepBuild)
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, surfaceCursorAt, surfaceKnown, surfaceProbe, surfaceProbeTop, surfaceStepDown)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Store, storeHeader)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..))
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import Test.Hspec
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), fillPlan, newH, runPlanned, smallSpec)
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

-- | The tiles of the window: both sides of the region boundaries at x 15 and 16 and at level 32, around the cells the history edits, and the
-- columns of the alternating payloads and of the two exact cells that meet at level 32.
window ∷ [TileCoord]
window = [tile x y z | x ← [14 .. 17], y ← [1 .. 4], z ← [2 .. 6] <> [30 .. 34]] <> [tile 3 3 z | z ← [2 .. 8]] <> [tile 4 4 z | z ← [29 .. 34]]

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

-- | A history through the file: the pure runs of each stage, placed by the production planner, and the planner's own plans (the records, the
-- header with its replacement flag and the revisions) written through the storage service one after another. The function is applied to each
-- version as it is committed, with the next commit still to come, so what it returns was read while later versions did not yet exist and is
-- held across them.
versionsWith ∷ H.Env → (StoreIdentity → Io → Scenes.Run → Store → IO a) → IO (StoreIdentity, [(Scenes.Run, a)])
versionsWith env look = do
  let ident = Scenes.identFor Scenes.yard
      h0 = newH smallSpec ident
  backing ← H.openBacking env ident (hCfg h0)
  let io = Io (H.envSvc env) backing ExplicitWork
      stage (run, done) entries = do
        let observed = [CellReplacement t (cellAt source (overlayOf (Scenes.runRef run)) t) final | (t, final) ← entries]
        placed ← either fail pure (Scenes.placeCells run observed)
        case placed of
          Scenes.Placed run' → pure (run', done <> [run'])
          other → fail ("a stage was not placed: " <> show other)
  (lastRun, runs) ← foldM stage (Scenes.newRun smallSpec Scenes.yard 64, []) stages
  let plans = reverse (Scenes.runPlans lastRun)
  length plans `shouldBe` length runs
  let commit (store, seen) (run, plan) = do
        txn ← H.runTxn env backing store plan
        store' ← H.finishPublish txn
        seen' ← look ident io run store'
        pure (store', seen <> [(run, seen')])
  (_, seen) ← foldM commit (hStore h0, []) (zip runs plans)
  pure (ident, seen)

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
  densitySpec
  retentionSpec

-- | The columns a surface is read of: the pile beside its narrowed support, the alternating column, the two exact cells either side of the
-- boundary between two regions vertically, an empty column and a column the history never touches.
surfaceColumns ∷ [(Integer, Integer)]
surfaceColumns = [(16, 2), (15, 2), (3, 3), (4, 4), (7, 7), (14, 1)]

-- | The surface of a column of each version, read by windows over the exact runs as the service reads it, equals the pure query's.
surfaceSpec ∷ Spec
surfaceSpec = describe "a surface read over a store that holds exact runs" $ do
  it "goes on with a window only at the content revision its predecessor was read at, and starts over at any other" $ do
    surfaceCursorAt (Revision 3) (Just (Revision 3, (8, 16))) `shouldBe` Just (8, 16)
    surfaceCursorAt (Revision 4) (Just (Revision 3, (8, 16))) `shouldBe` Nothing
    surfaceCursorAt (Revision 3) Nothing `shouldBe` Nothing
  it "finds the highest occupied cell of a column as the pure query does, for every committed version" $
    H.withEnv $ \env → do
      (_, seen) ← versionsWith env $ \_ io _ store →
        forM surfaceColumns $ \(x, y) → do
          let column = either (error . show) id (mkColumn x y)
          (,) (x, y) <$> surfaceThrough io store column
      forM_ (zip [1 ∷ Int ..] seen) $ \(n, (run, reads')) → do
        let changes = overlayOf (Scenes.runRef run)
        forM_ reads' $ \((x, y), read') → do
          let column = either (error . show) id (mkColumn x y)
          (n, x, y, read') `shouldBe` (n, x, y, axisValue . Q.occupiedLevel <$> Q.highestOccupied source changes column)

runtimeSpec ∷ Spec
runtimeSpec = describe "a regional build over a store that holds exact runs" $
  it "copies the terrain and the knowledge the pure model answers, for every committed version, across the boundaries between regions" $
    H.withEnv $ \env → do
      let denv = Scenes.envFor (Scenes.limitsWith 64) Scenes.yard
          regions = [RegionCoord x 0 z | x ← [0, 1], z ← [0, 1]]
      -- each version is copied as it is committed; the copies, completed, are held across every later commit and judged at the end
      (ident, seen) ← versionsWith env (\_ io _ store → buildOver io store denv regions)
      let pal = siPalette ident
      forM_ (zip [1 ∷ Int ..] seen) $ \(n, (run, copies)) → do
        let ref = Scenes.runRef run
            changes = overlayOf ref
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
      map (length . D.retainedRecords . Scenes.runRef . fst) seen `shouldSatisfy` (\sizes → and (zipWith (<=) sizes (drop 1 sizes)) && take 1 sizes /= take 1 (reverse sizes))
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

-- | Two columns of exact cells, one run for every level (alternating cells, so no two coalesce), one of 600 levels and one of 1,200, each gathered at its
-- cap: past the records the last read holds (at most 256, whatever the column), what a gather holds while it reads grows by the 24 bytes a kept run
-- is charged, never by the boxed runs of a list.
densitySpec ∷ Spec
densitySpec = describe "a gather of a dense exact column" $
  it "keeps its runs at the charged layout while it reads, and returns every one" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
          h0 = newH smallSpec ident
          few = either (error . show) id (mkColumn 5 5)
          many = either (error . show) id (mkColumn 6 6)
          cellAtLevel ∷ Int → Cell
          cellAtLevel z = if even z then stone else slab
          recordsOf ∷ Column → Int → [(D.RecordKey, Maybe D.Record)]
          recordsOf column n = [(D.KeyRun column (fromIntegral z), Just (D.RecRunWith (fromIntegral z + 1) (D.RunValue (D.BodyExact (cellAtLevel z)) Nothing))) | z ← [0 .. n - 1]]
          records = recordsOf few 600 <> recordsOf many 1200
      backing ← H.openBacking env ident (hCfg h0)
      let io = Io (H.envSvc env) backing ExplicitWork
          commit (h, store) chunk = do
            let hdr = storeHeader (hStore h)
                D.Authority a (Revision c) k (Revision st) = D.hAuthority hdr
                next = hdr {D.hAuthority = D.Authority a (Revision (c + 1)) k (Revision (st + 1)), D.hReplaced = True}
            plan ← case fillPlan h (Delta (D.hAuthority hdr) next True False 1 chunk) Plan.Ordinary of
              Right (Plan.Planned p) → pure p
              Right other → fail ("not planned: " <> show other)
              Left why → fail why
            txn ← H.runTxn env backing store plan
            store' ← H.finishPublish txn
            h' ← either fail (pure . fst) (runPlanned h (Plan.Planned plan))
            pure (h', store')
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
      (_, store) ← foldM commit (h0, hStore h0) (chunked records)
      let peakOf column n = do
            (pinned, g0) ← either (fail . show) pure (startGatherFloored gatherPinLimit (n + 2) store [(column, 0, fromIntegral n)])
            peak ← newIORef (0 ∷ Int)
            let loop g = do
                  (g', p) ← stepGather io OwnerRunning pinned g
                  -- the gather's runs, without the window it reads through (its pages are the credit's other half)
                  r ← retainedBy ["Palette", "Window", "VPage", "Probe", "Store", "Source"] [] g'
                  modifyIORef' peak (max (retBytes r))
                  case p of
                    GMore → loop g'
                    GBlocked wait → atomically wait >> loop g'
                    GDone runs → pure runs
                    other → fail ("a gather ended unexpectedly: " <> show (const () <$> Just other))
            runs ← loop g0
            length runs `shouldBe` n
            (,) <$> readIORef peak <*> pure (gatherWindow g0 `seq` ())
      (fewBytes, _) ← peakOf few 600
      (manyBytes, _) ← peakOf many 1200
      -- 600 more runs hold at most what they are charged, 24 bytes each, and a little more for the container; a boxed list of runs holds over 100 each
      (manyBytes - fewBytes) `shouldSatisfy` (<= 600 * 32)

-- | A dense exact region (an exact cell at every level of sixteen columns) built while its knowledge is read: at every wait the build keeps its packed
-- terrain as evaluated bytes and none of the lists it was encoded from, and the knowledge plan it waits with is there to be seen.
retentionSpec ∷ Spec
retentionSpec = describe "a regional build of a dense exact region" $
  it "holds its packed terrain evaluated at every quantum of the knowledge reads, and none of the encoding lists" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
          h0 = newH smallSpec ident
          denv = Scenes.envFor (Scenes.limitsWith 64) Scenes.yard
          columns = [either (error . show) id (mkColumn x y) | x ← [0 .. 3], y ← [0 .. 3]]
          cellAtLevel ∷ Int → Cell
          cellAtLevel z = if even z then stone else slab
          records = [(D.KeyRun column (fromIntegral z), Just (D.RecRunWith (fromIntegral z + 1) (D.RunValue (D.BodyExact (cellAtLevel z)) Nothing))) | column ← columns, z ← [0 .. 31]]
      backing ← H.openBacking env ident (hCfg h0)
      let io = Io (H.envSvc env) backing ExplicitWork
          commit (h, store) chunk = do
            let hdr = storeHeader (hStore h)
                D.Authority a (Revision c) k (Revision st) = D.hAuthority hdr
                next = hdr {D.hAuthority = D.Authority a (Revision (c + 1)) k (Revision (st + 1)), D.hReplaced = True}
            plan ← case fillPlan h (Delta (D.hAuthority hdr) next True False 1 chunk) Plan.Ordinary of
              Right (Plan.Planned p) → pure p
              Right other → fail ("not planned: " <> show other)
              Left why → fail why
            txn ← H.runTxn env backing store plan
            store' ← H.finishPublish txn
            h' ← either fail (pure . fst) (runPlanned h (Plan.Planned plan))
            pure (h', store')
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
      (_, store) ← foldM commit (h0, hStore h0) (chunked records)
      (pinned, b0) ← either (fail . show) pure (startBuild store denv [RegionCoord 0 0 0])
      samples ← newIORef []
      let go b = do
            (b', p) ← stepBuild io OwnerRunning pinned b
            -- looked at after every quantum: whatever the build waits on, or does next, it holds the same state between them
            r ← retainedBy ["Env", "CellKnowledge", "Span", "Own", "Node", "Column", "I64#", "I#", "Palette", "Window", "VPage", "Source", "SBS"] ["W8#", "KnowledgePlan"] b'
            modifyIORef' samples ((Map.findWithDefault 0 "W8#" (retConstructors r), Map.findWithDefault 0 "KnowledgePlan" (retConstructors r)) :)
            case p of
              BMore → go b'
              BNoted _ → go b'
              BBlocked wait → atomically wait >> go b'
              BDone copies → pure copies
              BPressed busy → fail ("pressed " <> show busy)
              BFailed handling → fail ("failed " <> show handling)
              BDrained → fail "drained"
      copies ← go b0
      seen ← readIORef samples
      -- no encoding list is held: the lists the terrain of this region is encoded from hold more than 3,000 Word8 boxes (sixteen columns of 32 runs of up to six
      -- bytes and a header), and the build holds a few dozen of its own at most
      map fst seen `shouldSatisfy` all (< 500)
      -- and some were taken while the build evaluated knowledge, with its plan: the region's own gathers are long done by then
      map snd seen `shouldSatisfy` any (> 0)
      case copies of
        [(_, copy)] → rcTerrain copy `shouldSatisfy` maybe False (\bytes → not (null (show bytes)))
        other → expectationFailure ("one region was built: " <> show (length other))
