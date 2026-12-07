-- | A regional build over a store that holds exact runs: what the native regional copy answers for terrain and knowledge, for the
-- committed version it pins, against the pure model's answers for the same history.
--
-- The history is staged through the production planner ('Test.TerrainRuntime.Store.Scenes.placeCells', which checks its records against
-- the pure reference's after every step). The records of each stage are then written to a real file through the storage service, a
-- version for each, and a build is driven directly over each version's store, as a reader pins it. A copy's runs, read back with the
-- arena's palette, and its knowledge are compared with the overlay and with 'queryCell' of the reference, tile by tile over a window
-- that holds the boundaries between regions on each axis.
module Test.TerrainRuntime.ExactRegional (spec, commitRecords) where

import Control.Concurrent.STM (atomically)
import Control.Monad (foldM, forM, forM_)
import Data.Int (Int64)
import Data.Word (Word64)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkMaterialId)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), Changes, ChangeRun (..), changesFromRuns)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, decomposeTile, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Hetoimasia.Terrain.Source (Source, defaultSourceLimits, mkSource)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy (..), unpackKnowledge, unpackTerrain)
import Hetoimasia.Terrain.Runtime.Backed.Gather (GProgress (..), PackedRuns (..), chunkRuns, gatherPinLimit, chunkList, keepRuns, packedRunCount, packedRunList, packedRunListDescending, startGatherChanges, startGatherFloored, stepGather)
import Hetoimasia.Terrain.Runtime.Backed.Query (QProgress (..), queryCharge, queryOnPin, queryWindow, stepQuery)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), Build, startBuild, stepBuild)
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, surfaceCursorAt, surfaceHighest, surfaceProbe, surfaceProbeTop, surfaceStepDown)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import qualified Hetoimasia.Terrain.Runtime.Backed.Txn as Txn
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (Backing)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import qualified Data.ByteString.Short as SBS
import Control.Exception (evaluate)
import qualified Data.ByteString as BS
import Hetoimasia.Terrain.Connectivity (Axis (..), mkComponentKey)
import Hetoimasia.Terrain.Coordinate (axisFromInteger)
import Hetoimasia.Terrain.Discovery (Node (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..), TreeId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey, decodeValue, encodeKey, encodeValue)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (BuildStep (..), Placed (..), ReaderToken, Store, acquireReader, planBuildStep, planClosure, publish, readerVersion, readerWindow, storeHeader, storeWindow)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..), Planned (NoWork))
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (Planner)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (typedReadBytes, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, recordFactBytes, windowReadFactBytes, windowSize)
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import Test.Hspec hiding (after, before)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), fillPlan, newH, runPlanned, smallSpec)
import qualified Test.TerrainRuntime.Store.Building as Building
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, stoneCorner, slab ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))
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
gatherRuns ∷ Io → Store → [(Column, Int64, Int64)] → IO PackedRuns
gatherRuns io store ranges = gatherRunsCapped (length ranges * 64 + length ranges) io store ranges

-- | 'gatherRuns' keeping at most @cap@ runs.
gatherRunsCapped ∷ Int → Io → Store → [(Column, Int64, Int64)] → IO PackedRuns
gatherRunsCapped cap io store ranges = do
  (pinned, g0) ← either (fail . show) pure (startGatherFloored gatherPinLimit cap store ranges)
  let loop g = do
        (g', p) ← stepGather io OwnerRunning pinned g
        case p of
          GMore → loop g'
          GBlocked wait → atomically wait >> loop g'
          GDone runs → pure runs
          other → fail ("a gather ended unexpectedly: " <> show (const () <$> Just other))
  loop g0

-- | The overlay a load's gather builds as it reads, and the runs it read.
gatherOverlay ∷ Io → Store → [(Column, Int64, Int64)] → IO (Changes, Int)
gatherOverlay io store ranges = do
  (pinned, g0) ← either (fail . show) pure (startGatherChanges store ranges)
  let loop g = do
        (g', p) ← stepGather io OwnerRunning pinned g
        case p of
          GMore → loop g'
          GBlocked wait → atomically wait >> loop g'
          GChanges changes count → pure (changes, count)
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
        Nothing → pure (level (surfaceHighest source column Nothing runs))
        Just top → slide (top - levels, top)
    slide (lo, hi) = do
      runs ← gatherRuns io store [(column, lo, hi)]
      let found = level (surfaceHighest source column (Just hi) runs)
      case surfaceStepDown found lo runs of
        Nothing → pure found
        Just top → let top' = min lo top in slide (top' - 2 * (hi - lo), top')
    level = fmap (axisValue . Q.occupiedLevel)

spec ∷ Spec
spec = do
  runtimeSpec
  closureSpec
  surfaceSpec
  densitySpec
  carrySpec
  chunkSpec
  recordSpec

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

-- | A copy of some regions, against the pure model's answers for the same history: every cell's terrain and knowledge at the given tiles.
judged ∷ StoreIdentity → Source → D.Env → D.Retained → [TileCoord] → [(RegionCoord, RegionCopy)] → IO ()
judged ident src denv ref tiles copies =
  forM_ copies $ \(region, copy) → do
    terrain ← maybe (fail "no terrain part") pure (rcTerrain copy)
    runsHere ← maybe (fail "a terrain part is malformed") pure (unpackTerrain (siPalette ident) region terrain)
    mine ← either (fail . show) pure (changesFromRuns (ChangeLimits maxBound) runsHere)
    knowledge ← maybe (fail "no knowledge part") pure (rcKnowledge copy)
    rk ← maybe (fail "a knowledge part is malformed") pure (unpackKnowledge region knowledge)
    forM_ [t | t ← tiles, fst (decomposeTile t) == region] $ \t → do
      (t, cellAt src mine t) `shouldBe` (t, cellAt src (overlayOf ref) t)
      (t, D.regionKnowledgeAt rk t) `shouldBe` (t, either (const Nothing) Just (D.observedValue (D.queryCell denv (D.retainedProvider ref) t)))

-- | Run a build that has begun, over the store it is pinned in.
finishBuild ∷ Io → Store → Build → IO [(RegionCoord, RegionCopy)]
finishBuild io pinned b = do
  (b', p) ← stepBuild io OwnerRunning pinned b
  case p of
    BMore → finishBuild io pinned b'
    BNoted _ → finishBuild io pinned b'
    BBlocked wait → atomically wait >> finishBuild io pinned b'
    BDone copies → pure copies
    BPressed busy → fail ("pressed " <> show busy)
    BFailed handling → fail ("failed " <> show handling)
    BDrained → fail "drained"

-- | Plan against a version, write it to its file and publish it, as the arena's owner does. A plan with nothing to do changes nothing.
published ∷ Io → Store → Planner → IO (Maybe Store)
published io store planner = go store (Txn.start store planner)
  where
    go st run = do
      (st', run', progress) ← Txn.advance io OwnerRunning st run
      case progress of
        Txn.More → go st' run'
        Txn.Blocked wait → atomically wait >> go st' run'
        Txn.ReadyToPublish tid _ → either (fail . show) (pure . Just . snd) (publish tid st')
        Txn.Finished Txn.NothingToDo → pure Nothing
        Txn.Finished why → fail ("not published: " <> show why)

-- | A junction cut on a real file, every step planned, written and published as the owner does it: a build pinned before the cut and
-- finished after it copies the version it pinned, and one begun after it copies the closure's classes.
closureSpec ∷ Spec
closureSpec = describe "a regional build over a store that holds a closure" $
  it "copies the version it pinned, before the cut and after it, as the pure model answers each" $
    H.withEnv $ \env → do
      before ← Building.worked
      (cut, _) ← Building.seal Building.brisk before [(tile 8 8 4, Building.stone)]
      let ident = Scenes.identFor Building.junction
          src = either (error . show) id (mkSource defaultSourceLimits (Scenes.sceneSpec Building.junction))
          denv = Scenes.runEnv before
          h0 = newH smallSpec ident
          regions = [RegionCoord 0 0 0]
          tiles = [tile x y z | x ← [3 .. 13], y ← [3 .. 13], z ← [0 .. 9]]
      backing ← H.openBacking env ident (hCfg h0)
      let io = Io (H.envSvc env) backing ExplicitWork
          begins store w = case planClosure denv store w (Building.entriesOf before [(tile 8 8 4, Building.stone)]) of
            PlacedBy planned → planned
            _ → NoWork
          finished store = case planBuildStep denv store (storeWindow store) of
            BuildEnded → pure store
            _ →
              published io store (\w → case planBuildStep denv store w of BuildBy planned → planned; BuildExhausted _ planned → planned; BuildEnded → NoWork)
                >>= maybe (fail "a build step planned nothing") finished
      uncut ← foldM (\store plan → H.runTxn env backing store plan >>= H.finishPublish) (hStore h0) (reverse (Scenes.runPlans before))
      (pinned, held) ← either (fail . show) pure (startBuild uncut denv regions)
      store ← published io pinned (begins pinned) >>= maybe (fail "no build began") finished
      finishBuild io store held >>= judged ident src denv (Scenes.runRef before) tiles
      (fresh, b) ← either (fail . show) pure (startBuild store denv regions)
      finishBuild io fresh b >>= judged ident src denv (Scenes.runRef cut) tiles
      -- a whole component's readers, and each cell's class with a credit of a few pages
      let reads' ∷ (Eq a, Show a) ⇒ Int → (D.Provider → D.Observed a) → Expectation
          reads' pages q = do
            answer ← queryWithin pages io store q
            Right answer `shouldBe` D.observedValue (q (D.retainedProvider (Scenes.runRef cut)))
      component ← case D.observedValue (D.queryCellClass denv (D.retainedProvider (D.newRetained (D.authArena (D.hAuthority (storeHeader store))))) (tile 5 8 4)) of
        Right (Just (SrcNode key)) → pure key
        other → fail ("no source component: " <> show other)
      reads' 5 (\p → D.queryComponentParts denv p component)
      reads' 5 (\p → D.queryComponentKnown denv p component)
      forM_ [tile x 8 4 | x ← [5 .. 11]] $ \t → reads' 5 (\p → D.queryCellClass denv p t)

-- | Run a query over a store's committed version, as the arena's owner does, using no more pages of credit than given.
queryWithin ∷ Int → Io → Store → (D.Provider → D.Observed a) → IO a
queryWithin pages io store q = do
  (tok, pinned) ← either (fail . show) pure (acquireReader store)
  window' ← either (fail . show) pure (readerWindow pinned tok)
  version ← either (fail . show) pure (readerVersion pinned tok)
  (\(answer, _, _) → answer) <$> queryFrom pages io pinned tok version window' q

-- | The same on a pin and a window given: the answer, whether the query dropped its pages and went on with answers it carried, and the
-- pages its window held at the end.
queryFrom ∷ Int → Io → Store → ReaderToken → Word64 → Window → (D.Provider → D.Observed a) → IO (a, Bool, Int)
queryFrom pages io store tok version window' q = go False (queryOnPin pages tok version window' Map.empty q)
  where
    go carried query = do
      queryCharge query `shouldSatisfy` (<= pages)
      (query', p) ← stepQuery io OwnerRunning store query
      let dropped = windowSize (queryWindow query) > 0 && windowSize (queryWindow query') == 0 && windowReadFactBytes (queryWindow query') > 0
          again = go (carried || dropped) query'
      case p of
        QMore → again
        QBlocked wait → atomically wait >> again
        QDone answer → pure (answer, carried, windowSize (queryWindow query'))
        QFailed handling → fail ("failed " <> show handling)
        QDrained → fail "drained"

-- | A query that asks for more than its credit, one lookup at a time. A floor lookup reads the path to its run and the leaves beside it, so the
-- credit is what one lookup reads, found by asking it alone with production's credit, and one page: a page holds the lookup it waits for and
-- the answers carried.
carrySpec ∷ Spec
carrySpec = describe "a pinned query of more lookups than its credit holds" $
  it "drops its pages, carries its answers, and answers as the version it pinned" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
          h0 = newH smallSpec ident
          column = either (error . show) id (mkColumn 5 5)
          cellAtLevel ∷ Int64 → Cell
          cellAtLevel z = if even z then stone else slab
          runOf cell z = (D.KeyRun column z, Just (D.RecRunWith (z + 1) (D.RunValue (D.BodyExact cell) Nothing)))
          levels = [100, 250, 400, 550]
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
          floors ∷ [Int64] → D.Provider → D.Observed [Maybe (Int64, Int64, D.RunValue)]
          floors zs prov = D.Observed (traverse one zs) (length zs)
            where
              one z = case D.fetchFloorRun prov column z of
                D.Found run → Right (Just run)
                D.Absent → Right Nothing
                D.Unavailable key → Left (D.MissingRecord key)
          answered cells = [Just (z, z + 1, D.RunValue (D.BodyExact cell) Nothing) | (z, cell) ← cells]
      backing ← H.openBacking env ident (hCfg h0)
      let io = Io (H.envSvc env) backing ExplicitWork
      (h, store) ← foldM (commitRecords env backing) (h0, hStore h0) (chunked [runOf (cellAtLevel z) z | z ← [0 .. 599]])
      (tok, pinned) ← either (fail . show) pure (acquireReader store)
      version ← either (fail . show) pure (readerVersion pinned tok)
      window' ← either (fail . show) pure (readerWindow pinned tok)
      -- the cells the query asks for are replaced after it pinned its version
      (_, later) ← commitRecords env backing (h {hStore = pinned}, pinned) [runOf stoneCorner z | z ← levels]
      alone ← forM levels $ \z → (\(_, _, pages) → pages) <$> queryFrom gatherPinLimit io later tok version window' (floors [z])
      (_, _, together) ← queryFrom gatherPinLimit io later tok version window' (floors levels)
      let credit = maximum alone + 1
      length levels * (recordFactBytes + typedReadBytes) `shouldSatisfy` (<= windowPageBytes)
      together `shouldSatisfy` (> credit)
      (answer, carried, _) ← queryFrom credit io later tok version window' (floors levels)
      answer `shouldBe` answered [(z, cellAtLevel z) | z ← levels]
      carried `shouldBe` True
      now ← queryWithin gatherPinLimit io later (floors levels)
      now `shouldBe` answered [(z, stoneCorner) | z ← levels]

runtimeSpec ∷ Spec
runtimeSpec = describe "a regional build over a store that holds exact runs" $
  it "copies the terrain and the knowledge the pure model answers, for every committed version, across the boundaries between regions" $
    H.withEnv $ \env → do
      let denv = Scenes.envFor (Scenes.limitsWith 64) Scenes.yard
          regions = [RegionCoord x 0 z | x ← [0, 1], z ← [0, 1]]
      -- each version is copied as it is committed; the copies, completed, are held across every later commit and judged at the end
      (ident, seen) ← versionsWith env (\_ io _ store → buildOver io store denv regions)
      forM_ seen $ \(run, copies) → do
        length copies `shouldBe` length regions
        judged ident source denv (Scenes.runRef run) window copies
      -- the versions differ: the last holds records the first does not
      map (length . D.retainedRecords . Scenes.runRef . fst) seen `shouldSatisfy` (\sizes → and (zipWith (<=) sizes (drop 1 sizes)) && take 1 sizes /= take 1 (reverse sizes))
  where
    buildOver io store denv regions = do
      (pinned, b) ← either (fail . show) pure (startBuild store denv regions)
      finishBuild io pinned b

-- | Write records to a real file and publish them, as one commit.
commitRecords ∷ H.Env → Backing → (H, Store) → [(D.RecordKey, Maybe D.Record)] → IO (H, Store)
commitRecords env backing (h, store) chunk = do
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

-- | Two columns of exact cells, one run for every level (alternating cells, so no two coalesce), one of 600 levels and one of 1,200, written to a real
-- file and gathered from it: every run comes back with its column, its levels and its cell, and the overlay a load builds as it reads is the one those
-- runs make.
densitySpec ∷ Spec
densitySpec = describe "a gather of a dense exact column" $
  it "returns every run as the file holds it, and a load builds the overlay those runs make" $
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
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
      (_, store) ← foldM (commitRecords env backing) (h0, hStore h0) (chunked records)
      let ranges = [(few, 0, 600), (many, 0, 1200)]
          expected = [(column, z, z + 1, D.BodyExact (cellAtLevel (fromIntegral z))) | (column, lo, hi) ← ranges, z ← [lo .. hi - 1]]
      packed ← gatherRunsCapped 2000 io store ranges
      packedRunList packed `shouldBe` expected
      -- a load's gather reads the same stream and keeps no runs: the overlay it builds as it reads is the one the packed runs make, from the same count
      (overlay, count) ← gatherOverlay io store ranges
      count `shouldBe` packedRunCount packed
      either (fail . show) pure (changesOfGathered packed) >>= (overlay `shouldBe`)

-- | The chunks a gather keeps a column in, at every size its batches may have (a read of 256 records, or fewer after the gather halved its limit): a column of
-- @n@ runs is held in at most @ceiling (n / chunkRuns)@ chunks of at most 'chunkRuns' runs whatever the batch size, so what a gather is charged for its chunks
-- does not depend on how it was read, and the runs come back in order, none lost or repeated.
chunkSpec ∷ Spec
chunkSpec = describe "the chunks a gather keeps its runs in" $
  it "hold a column of n runs in at most ceiling (n / chunkRuns) chunks of at most chunkRuns runs, at every batch size, and return every run in order" $ do
    let pal = siPalette (Scenes.identFor Scenes.yard)
        columns = [either (error . show) id (mkColumn x 1) | x ← [1 .. 3]]
        cellAtLevel ∷ Int → Cell
        cellAtLevel z = if even z then stone else slab
        n = 300 ∷ Int
        runsOf column = [(column, fromIntegral z, fromIntegral z + 1, D.BodyExact (cellAtLevel z)) | z ← [0 .. n - 1]]
        batchesOf size xs = case splitAt size xs of ([], _) → []; (now, later) → now : batchesOf size later
        gatherAt size = foldM (\acc batch → maybe (Left ("a run has no packed form" ∷ String)) Right (keepRuns pal batch acc)) [] (concatMap (batchesOf size . runsOf) columns)
    forM_ [1, 7, 63, 64, 65, 100, 255, 256] $ \size → do
      kept ← either fail pure (gatherAt size)
      let packed = PackedRuns pal kept
      -- every run is there, in order, whatever the batches were
      packedRunList packed `shouldBe` concatMap runsOf columns
      -- and the same runs backward, the highest of the last column first
      packedRunListDescending packed `shouldBe` reverse (concatMap runsOf columns)
      packedRunCount packed `shouldBe` length columns * n
      forM_ (map (fmap chunkList) kept) $ \(_, chunks) → do
        -- at most ceiling (n / 64) chunks for a column, none above 64 runs (1,536 bytes), and none empty
        length chunks `shouldSatisfy` (<= (n + chunkRuns - 1) `div` chunkRuns)
        map SBS.length chunks `shouldSatisfy` all (\bytes → bytes > 0 && bytes <= 24 * chunkRuns)

-- | A step decodes one record at a time, and its figure ('gatheredStepBytes') holds that one record at 1,024 bytes: the widest run record, an exact cell
-- that names a source component of three parameters, as the codec decodes it, is within it.
recordSpec ∷ Spec
recordSpec = describe "the record a gather's step holds decoded" $
  it "is within its 1,024 bytes when it is the widest: an exact cell naming a three-parameter source component" $ do
    let pal = siPalette (Scenes.identFor Scenes.yard)
        column = either (error . show) id (mkColumn 7 7)
        axis n = either (error . show) id (axisFromInteger n)
        origin = SrcNode (maybe (error "key") id (mkComponentKey (either (error . show) id (tileCoord 1000000 2000000 3000)) [(AxisX, axis 500000), (AxisY, axis 600000), (AxisZ, axis 7000)]))
        key = encodeKey (D.KeyRun column 100000)
        value = encodeValue pal (D.RecRunWith 100001 (D.RunValue (D.BodyExact slab) (Just origin)))
    BS.length value `shouldBe` 64
    decoded ← case decodeKey TreeRuns key of
      Just k | Just r ← decodeValue pal k value → (,) <$> evaluate k <*> evaluate r
      _ → fail "the widest record did not decode"
    _ ← evaluate (length (show decoded))
    held ← retainedBy ["Palette"] [] decoded
    retBytes held `shouldSatisfy` (\bytes → bytes > 0 && bytes <= 1024)
