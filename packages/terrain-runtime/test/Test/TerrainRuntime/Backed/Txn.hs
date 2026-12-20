-- | The owner's transaction runner ("Hetoimasia.Terrain.Runtime.Backed.Txn") through the
-- PRODUCTION storage backend, on real files.
--
-- Nothing here replaces the transaction with an in-memory imitation: the plan is made by the
-- production planner through the production protocol driver, its pages are read from and
-- written to the arena's real reserved file by the backend's two workers, and what the file
-- holds afterwards is read back page by page and compared with an independent reference of the
-- expected records (#661's own plain retained model, applied to the same candidates).
--
-- The waits are one blocking STM wait on the job the runner names ('Blocked'), as the owner
-- composes them with its other sources: no example polls, and none sleeps. A fault is injected
-- at the backend's native seam, so a failure is a real worker meeting a real error, not a
-- doctored outcome.
module Test.TerrainRuntime.Backed.Txn (spec) where

import Control.Concurrent.STM (atomically)
import Control.Exception (finally, mask_)
import Control.Monad (foldM, forM, forM_)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Cell (Column)
import Hetoimasia.Terrain.Discovery (Record (..), RecordKey (..), Retained, RunBody (..), allowanceOf, applyCandidate, envLimits, newRetained, retainedHeader, retainedProvider, retainedRecords, stageRemoval)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Backed.Backend
import Hetoimasia.Terrain.Runtime.Backed.Fault
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.Txn
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Backed.Growth (GrowthEnd (..), GrowthRun, GrowthStep (..), abandonGrowth, advanceGrowth, growthDraining, startGrowth)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (BackingView (..), ReadMode (..), backingView, submitRead)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..), WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), TreeId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition (..), GrowthDecision (..), Store, acquireReader, proposeGrowth, publish, storeConfig, storeRoots, storeVersion, upkeepOwed)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (plPages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (maintenancePlanner, narrowingPlanner, removalPlanner)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (maxEditWrites, maxPendingEntries, maxReaders, rHeld, rHw)
import Test.Hspec
import Test.TerrainRuntime.Storage.Harness
  ( Act (..)
  , Env (..)
  , addGate
  , awaitOutcome
  , addRule
  , awaitReached
  , countEvents
  , openAllGates
  , openBacking
  , openGate
  , readPages
  , withEnv
  )
import Test.TerrainRuntime.Regional (directStore)
import Test.TerrainRuntime.Store.Harness (H (..), checkH, columnAt, compareRecords, heightOf, ident0, newH, smallSpec, tileAt)
import Test.TerrainRuntime.Store.Reference (diskWrite, emptyDisk)
import Test.TerrainRuntime.Store.Scenes (groundEnv, limitsWith, sealedStackGround, supplying)

-- | The environment of a scene, as #661's discovery model is configured for it, with the chunks of the row of cells one example
-- removes.
sceneEnv ∷ D.Env
sceneEnv = groundEnv (limitsWith 64) (supplying [tileAt x 2 3 | x ← [0 .. 599]] sealedStackGround)

-- | Settle a run: take every step that needs no waiting, wait (one blocking transaction) for the
-- job the runner names, and go on. Called masked, as the owner calls it.
settle ∷ Io → Store → Run → IO (Store, Run, Progress)
settle io store run = do
  (store', run', progress) ← mask_ (advance io OwnerRunning store run)
  case progress of
    More → settle io store' run'
    Blocked wait → atomically wait >> settle io store' run'
    ReadyToPublish {} → pure (store', run', progress)
    Finished _ → pure (store', run', progress)

-- | Take a growth's steps, waiting for each job it names, until its extra is obtained. Called masked, as the owner calls it.
grownTo ∷ Io → Store → GrowthRun → IO (Store, GrowthRun)
grownTo io store run = do
  (store', run', step) ← mask_ (advanceGrowth io OwnerRunning store run)
  case step of
    GrowthMore → grownTo io store' run'
    GrowthBlocked wait → atomically wait >> grownTo io store' run'
    GrowthReady _ → pure (store', run')
    GrowthOver end → fail ("the growth ended before its extra was obtained: " <> show end)
    GrowthPressed → fail "the growth was refused for pressure with nothing in flight"

-- | Take the steps of a growth the owner decided against, waiting for each job it names, until it ends.
givenUp ∷ Io → Store → GrowthRun → IO (Store, GrowthEnd)
givenUp io store run = do
  (store', run', step) ← mask_ (abandonGrowth io store run)
  case step of
    GrowthBlocked wait → atomically wait >> givenUp io store' run'
    GrowthMore → givenUp io store' run'
    GrowthOver end → pure (store', end)
    GrowthReady _ → fail "a growth the owner decided against was ready to commit"
    GrowthPressed → fail "the give-back was refused for pressure with nothing in flight"

-- | What an owner opens: a backing over the arena's reserved file, for a store of the 64 MiB
-- allowance, and the runner's view of both.
withArena ∷ (Env → Io → Store → IO a) → IO a
withArena body = withEnv $ \env → do
  let h = newH smallSpec ident0
  backing ← openBacking env ident0 (hCfg h)
  body env (Io (envSvc env) backing ExplicitWork) (hStore h)

-- | Remove one cell through the runner, and publish when it is ready (the owner's arbitration,
-- here unconditional).
removeAndPublish ∷ Io → Store → TileCoord → IO (Either Done Store)
removeAndPublish io store tile = do
  (store', _, progress) ← settle io store (start store (removalPlanner sceneEnv store tile))
  case progress of
    ReadyToPublish tid _ → case publish tid store' of
      Right (_, published) → pure (Right published)
      Left refusal → fail ("publish refused: " <> show refusal)
    Finished d → pure (Left d)
    Blocked _ → fail "settle returned a wait"
    More → fail "settle returned a step"

-- | Remove one cell as the owner does: maintenance makes room for the next edit before anything else.
removeMaintained ∷ Io → Store → TileCoord → IO Store
removeMaintained io store0 tile = removeAndPublish io store0 tile >>= either (\d → fail ("a removal ended without publishing: " <> show d)) (maintained io)

-- | Maintenance transactions until there is room for one more edit.
maintained ∷ Io → Store → IO Store
maintained io store
  | not (upkeepOwed store) = pure store
  | otherwise = do
      (store', _, progress) ← settle io store (start store (maintenancePlanner store))
      case progress of
        ReadyToPublish tid _ → either (fail . show) (maintained io . snd) (publish tid store')
        Finished d → fail ("maintenance ended as " <> show d)
        _ → fail "settle returned a step or a wait"

-- | Narrow one cell to a corner mask through the runner and publish when it is ready, as 'removeAndPublish' does.
narrowAndPublish ∷ Io → Store → TileCoord → CornerMask → IO (Either Done Store)
narrowAndPublish io store tile target = do
  (store', _, progress) ← settle io store (start store (narrowingPlanner sceneEnv store tile target))
  case progress of
    ReadyToPublish tid _ → case publish tid store' of
      Right (_, published) → pure (Right published)
      Left refusal → fail ("publish refused: " <> show refusal)
    Finished d → pure (Left d)
    Blocked _ → fail "settle returned a wait"
    More → fail "settle returned a step"

-- | The claims of an ended transaction are retired: the store takes the next transaction from the same
-- committed root (a claim left behind would refuse it as busy).
plansAgain ∷ Io → Store → IO ()
plansAgain io store = do
  (_, _, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 3 3 3)))
  case progress of
    ReadyToPublish {} → pure ()
    Finished d → expectationFailure ("the next transaction was refused: " <> show d)
    Blocked _ → expectationFailure "settle returned a wait"
    More → expectationFailure "settle returned a step"

-- | Read the runs of columns from the committed version through the backend, as the owner does: every
-- step masked, one blocking wait between steps. The pin is released on every exit.
gatherRuns ∷ Io → Int → Store → [Column] → IO (Store, GProgressResult, Int)
gatherRuns io pin store0 columns = case startGatherWith pin store0 [(c, minBound, maxBound) | c ← columns] of
  Left refusal → fail ("no reader: " <> show refusal)
  Right (store1, g0) → do
    let loop g = do
          (g', progress) ← mask_ (stepGather io OwnerRunning store1 g)
          case progress of
            GMore → loop g'
            GBlocked wait → atomically wait >> loop g'
            GDone runs → pure (g', Right (packedRunList runs))
            GChanges {} → pure (g', Left (HandleDefect "a gather built an overlay"))
            GFailed handling → pure (g', Left handling)
            GDrained → pure (g', Left HandleClosing)
    (g, result) ← loop g0
    pure (endGather store1 g, result, gatherPeakWindow g)

type GProgressResult = Either Handling [GatherRun]

-- | The reference's runs of the columns, in the order the columns were asked.
refRuns ∷ Retained → [Column] → [GatherRun]
refRuns ref columns = [(c, lo, hi, tag) | c ← columns, (KeyRun c' lo, rec) ← Map.toAscList (retainedRecordMap ref), c' == c, Just (hi, tag) ← [tagged rec]]
  where
    retainedRecordMap = Map.fromList . retainedRecords
    tagged = \case
      RecRun hi → Just (hi, BodyAir)
      RecMaskRun hi m → Just (hi, BodyMask m)
      _ → Nothing

-- | The reference's records after the same removal: #661's own retained model, applied to the
-- candidate it stages.
refRemove ∷ Retained → TileCoord → IO Retained
refRemove ref tile =
  case stageRemoval sceneEnv (retainedHeader ref) (retainedProvider ref) (allowanceOf (envLimits sceneEnv)) tile of
    Right D.NoChange → pure ref
    Right (D.Staged cand) → either (\e → fail ("reference apply: " <> show e)) pure (applyCandidate cand ref)
    Right (D.EditSuspended why) → fail ("reference staging suspended: " <> show why)
    Left e → fail ("reference staging: " <> show e)

-- | The reference's records after the same narrowing: the pure model's own retained value, applied to the candidate it stages.
refNarrow ∷ Retained → TileCoord → CornerMask → IO Retained
refNarrow ref tile target =
  case D.stageNarrowing sceneEnv (retainedHeader ref) (retainedProvider ref) (allowanceOf (envLimits sceneEnv)) tile target of
    Right D.NarrowRefused → pure ref
    Right (D.NarrowStaged cand) → either (\e → fail ("reference apply: " <> show e)) pure (applyCandidate cand ref)
    Right (D.NarrowSuspended why) → fail ("reference staging suspended: " <> show why)
    Left e → fail ("reference staging: " <> show e)

-- | The file's pages below the high-water mark, read back through the backend, as a disk the
-- store model's checker understands.
fileAsH ∷ Env → Io → Store → IO H
fileAsH env io store = do
  let cfg = storeConfig store
      hw = rHw (storeRoots store)
      chunks = takeWhile (< hw) [0, 256 ..]
  pages ← fmap concat . forM chunks $ \firstPage → do
    r ← readPages env (ioBacking io) cfg firstPage (fromIntegral (min 256 (hw - firstPage))) ReadProbe
    either (\f → fail ("read back: " <> show f)) pure r
  pure ((newH smallSpec ident0) {hStore = store, hDisk = foldl (\d (p, bs) → diskWrite p bs d) emptyDisk pages})

spec ∷ Spec
spec = describe "the owner's transaction runner, through the production storage backend on real files" $ do
  it "plans a removal, writes its pages and stops at ReadyToPublish: written and in flight are not published" $
    withArena $ \_ io store → do
      (store', run, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 2 2 3)))
      case progress of
        ReadyToPublish _ plan → do
          -- the committed roots are untouched until the owner publishes
          storeVersion store' `shouldBe` storeVersion store
          isJust (runTxnId run) `shouldBe` True
          length (plPages plan) `shouldSatisfy` (> 0)
        other → expectationFailure ("not ready: " <> show (finishedOf other))
  it "commits every edit in one transaction past the boundary changes one leaf holds, with the room for the largest edit made after each commit" $
    withArena $ \_ io store0 → do
      let edits store [] = pure (store, 0)
          edits store (t : rest) = do
            edited ← removeAndPublish io store t >>= either (\d → fail ("an edit ended as " <> show d)) pure
            storeVersion edited `shouldBe` storeVersion store + 1
            ready ← maintained io edited
            maxPendingEntries - rHeld (storeRoots ready) `shouldSatisfy` (>= 14 * maxEditWrites)
            fmap (+ (if upkeepOwed edited then 1 else 0)) <$> edits ready rest
      (_, filled) ← edits store0 [tileAt (4 * i) (4 * i + 1) (-3 * i - 2) | i ← [0 .. 59]]
      -- commits that left less room than that were followed by more edits
      filled `shouldSatisfy` (> (1 ∷ Int))
  it "writes exactly the plan's pages to the file, at the plan's page numbers" $
    withArena $ \env io store → do
      (store', _, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 2 2 3)))
      case progress of
        ReadyToPublish _ plan → do
          back ← readPages env (ioBacking io) (storeConfig store') 0 (fromIntegral (maximum (map ((\(PageNo n) → n) . fst) (plPages plan)) + 1)) ReadProbe
          got ← either (\f → fail (show f)) (pure . Map.fromList . map (\(PageNo n, bs) → (n, bs))) back
          forM_ (plPages plan) $ \(PageNo n, bytes) → Map.lookup n got `shouldBe` Just bytes
        other → expectationFailure ("not ready: " <> show (finishedOf other))
  it "reads back from the file exactly the reference's records after a run of removals that each read pages the last one wrote" $
    withArena $ \env io store0 → do
      ref0 ← pure (newRetained (ArenaId 1))
      let tiles = [tileAt 2 2 z | z ← [3, 5, 4]] <> [tileAt 3 2 z | z ← [3, 4]]
      (store, ref, readCount) ← foldM
        ( \(s, r, n) tile → do
            readsBefore ← atomically (countEvents (envProbe env) isRead)
            out ← removeAndPublish io s tile
            readsAfter ← atomically (countEvents (envProbe env) isRead)
            r' ← refRemove r tile
            case out of
              Right s' → pure (s', r', n + (readsAfter - readsBefore))
              Left d → fail ("a removal ended without publishing: " <> show d)
        )
        (store0, ref0, 0)
        tiles
      -- the runner asked for pages and the backend really read them
      readCount `shouldSatisfy` (> 0)
      h ← fileAsH env io store
      either expectationFailure pure (compareRecords (retainedRecords ref) h)
      either expectationFailure pure (checkH h)
      storeVersion store `shouldBe` storeVersion store0 + fromIntegral (length tiles)
  it "writes tagged runs to the file and reads them back, through the pages and through a pinned gather, as the pure model holds them" $
    withArena $ \env io store0 → do
      let mask n = either (error . show) id (mkCornerMask n)
          column = columnAt 2 2
          edits = [(3, 12), (4, 12), (5, 8), (4, 0), (7, 12), (6, 12)]
      (store, ref) ← foldM
        ( \(s, r) (z, m) → do
            out ← narrowAndPublish io s (tileAt 2 2 z) (mask m)
            r' ← refNarrow r (tileAt 2 2 z) (mask m)
            case out of
              Right s' → pure (s', r')
              Left d → fail ("a narrowing ended without publishing: " <> show d)
        )
        (store0, newRetained (ArenaId 1))
        edits
      h ← fileAsH env io store
      either expectationFailure pure (compareRecords (retainedRecords ref) h)
      either expectationFailure pure (checkH h)
      -- the pinned gather reads the runs with their tags, one run for each level at the most
      (_, gathered, _) ← gatherRuns io gatherPinLimit store [column]
      gathered `shouldBe` Right (refRuns ref [column])
      fmap (map (\(_, lo, hi, tag) → (lo, hi, tag))) gathered
        `shouldBe` Right [(3, 4, BodyMask (mask 12)), (4, 5, BodyAir), (5, 6, BodyMask (mask 8)), (6, 8, BodyMask (mask 12))]
  it "appends no history for a removal that changes nothing (air)" $
    withArena $ \_ io store → do
      out ← removeAndPublish io store (tileAt 2 2 9)
      case out of
        Left NothingToDo → pure ()
        Left other → expectationFailure ("expected nothing to do, got " <> show other)
        Right _ → expectationFailure "a removal of air published"
  it "aborts a write that fails on a page: nothing is published, the pause is for io, the old root reads on" $
    withArena $ \env io store0 → do
      Right store ← removeAndPublish io store0 (tileAt 2 2 3)
      addRule (envProbe env) 1 isWrite (FailWith (Errno 5))
      (storeAfter, _, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 2 2 4)))
      case progress of
        Finished (Aborted handling) → handling `shouldSatisfy` \case HandlePause CondIo f → faultCode f == "storage_io"; _ → False
        other → expectationFailure ("expected an abort: " <> show (finishedOf other))
      -- the committed root is the one before: same version, and no transaction claims pages
      storeVersion storeAfter `shouldBe` storeVersion store
      h ← fileAsH env io storeAfter
      either expectationFailure pure (checkH h)
      -- the failed transaction's claims are retired
      plansAgain io storeAfter
  it "cancelling while the write job is running waits for the job: the claims stay until it returned" $
    withArena $ \env io store → do
      gate ← addGate (envProbe env) isWrite
      (s1, run, progress) ← mask_ (advance io OwnerRunning store (start store (removalPlanner sceneEnv store (tileAt 2 2 3))))
      -- drive to the write, stopping at the first wait that is the write job (the reads before it run to completion)
      let toWrite s r p = case p of
            More → mask_ (advance io OwnerRunning s r) >>= \(s', r', p') → toWrite s' r' p'
            Blocked wait | runPhaseName r /= "writing" → atomically wait >> mask_ (advance io OwnerRunning s r) >>= \(s', r', p') → toWrite s' r' p'
            _ → pure (s, r, p)
      (s2, run2, _) ← toWrite s1 run progress
      runPhaseName run2 `shouldBe` "writing"
      awaitReached gate 1
      (s3, run3, p3) ← mask_ (cancel io s2 run2)
      -- the job is held inside the native write: nothing is released, the runner waits for it
      runPhaseName run3 `shouldBe` "draining"
      case p3 of
        Blocked _ → pure ()
        More → pure ()
        other → expectationFailure ("cancel did not wait for the running job: " <> show (finishedOf other))
      openGate gate
      (s4, _, p4) ← settle io s3 run3
      finishedOf p4 `shouldBe` Just Drained
      -- nothing was published and nothing is claimed: the version is the old one
      storeVersion s4 `shouldBe` storeVersion store
      h ← fileAsH env io s4
      either expectationFailure pure (checkH h)
      plansAgain io s4
      openAllGates (envProbe env)
  it "cancelling a transaction that has written every page aborts without a write" $
    withArena $ \env io store → do
      (s1, run, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 2 2 3)))
      case progress of
        ReadyToPublish {} → pure ()
        other → expectationFailure ("not ready: " <> show (finishedOf other))
      writesBefore ← atomically (countEvents (envProbe env) isWrite)
      (s2, _, p2) ← mask_ (cancel io s1 run)
      finishedOf p2 `shouldBe` Just Drained
      writesAfter ← atomically (countEvents (envProbe env) isWrite)
      writesAfter `shouldBe` writesBefore
      storeVersion s2 `shouldBe` storeVersion store
      plansAgain io s2
  it "a read that fails while planning aborts as a pause for io, with nothing admitted" $
    withArena $ \env io store0 → do
      Right store ← removeAndPublish io store0 (tileAt 2 2 3)
      addRule (envProbe env) 1 isRead (FailWith (Errno 5))
      (storeAfter, run, progress) ← settle io store (start store (removalPlanner sceneEnv store (tileAt 2 2 4)))
      case progress of
        Finished (Aborted handling) → handling `shouldSatisfy` \case HandlePause CondIo _ → True; _ → False
        other → expectationFailure ("expected an abort: " <> show (finishedOf other))
      isJust (runTxnId run) `shouldBe` False
      storeVersion storeAfter `shouldBe` storeVersion store
  it "keeps a prepared growth the owner decided against, whose give-back the full storage queue refused, waiting for capacity with its extra, and gives the extra back once capacity changed" $
    withArena $ \env io store → do
      proposal ← case proposeGrowth store (128 * 1024 * 1024) of
        GrowthProposed p → pure p
        other → fail ("a growth to 128 MiB was not proposed: " <> show other)
      let view = atomically (backingView (ioService io) (ioBacking io))
          -- one page of the arena's file, read raw: the cheapest job the queue takes
          readJob n = submitRead (ioService io) (ioBacking io) ExplicitWork (storeConfig store) (PageNo n) 1 ReadProbe >>= either (fail . show) pure
      committed ← view
      (ready, run) ← grownTo io store (startGrowth proposal)
      -- both workers held in a read, and eight more reads queued: the service takes no further job
      held ← addGate (envProbe env) isRead
      (decided, waiting, jobs) ← flip finally (openGate held) $ do
        running ← forM [100, 101] readJob
        awaitReached held 2
        queued ← forM [102 .. 109] readJob
        -- the owner decides against the growth: its give-back is refused for that pressure
        (decided, waiting, step) ← mask_ (abandonGrowth io ready run)
        case step of
          GrowthPressed → pure ()
          _ → expectationFailure "the give-back met the full queue and was not refused for pressure"
        -- the run waits for capacity to change, as the owner waits for a draining run; the extra is still the run's to give back
        growthDraining waiting `shouldBe` True
        fmap (\v → (bvGrowthPrepared v, bvPendingReservation v)) <$> view `shouldReturn` Just (True, Nothing)
        pure (decided, waiting, running <> queued)
      forM_ jobs (awaitOutcome env)
      -- capacity changed: the extra is given back
      (_, end) ← givenUp io decided waiting
      end `shouldBe` GrowthWithdrawn
      fmap (\v → (bvReservedBytes v, bvGrowthPrepared v, bvPendingReservation v)) <$> view `shouldReturn` fmap (\v → (bvReservedBytes v, False, Nothing)) committed

  describe "reading the removed runs of columns from a pinned committed version through the backend" $ do
    it "gathers exactly the reference's runs, ascending, through reads the backend really made, and releases its pin" $
      withArena $ \env io store0 → do
        let tiles = [tileAt 2 2 z | z ← [3, 5, 4]] <> [tileAt 3 2 z | z ← [3, 4]]
            columns = [columnAt 3 2, columnAt 2 2, columnAt 9 9]
        (store, ref) ← foldM
          ( \(s, r) tile → do
              s' ← removeMaintained io s tile
              r' ← refRemove r tile
              pure (s', r')
          )
          (store0, newRetained (ArenaId 1))
          tiles
        readsBefore ← atomically (countEvents (envProbe env) isRead)
        (released, result, _) ← gatherRuns io gatherPinLimit store columns
        readsAfter ← atomically (countEvents (envProbe env) isRead)
        result `shouldBe` Right (refRuns ref columns)
        refRuns ref columns `shouldSatisfy` (not . null)
        -- the pages were really read through the backend
        (readsAfter - readsBefore) `shouldSatisfy` (> 0)
        -- the pin is gone: every reader the store allows (16) can still be taken, and no more
        full ← foldM (\s _ → either (\e → fail ("a pin leaked: " <> show e)) (pure . snd) (acquireReader s)) released [1 .. maxReaders]
        case acquireReader full of
          Left _ → pure ()
          Right _ → expectationFailure "more readers than the store allows were taken"
    it "restarts a read that fills a small window with fewer records, and fails closed below what one lookup needs" $
      withEnv $ \env → do
        -- one removed cell a column, committed as runs in bulk; the reference removes the same cells one by one
        (store, io) ← directStore env [(x, 2, 3) | x ← [0 .. 599]]
        ref ← foldM refRemove (newRetained (ArenaId 1)) [tileAt x 2 3 | x ← [0 .. 599]]
        let columns = [columnAt x 2 | x ← [0, 300, 599]]
        -- the pages a full-width ranged read touches when the reader may pin all it may
        (_, wide, widePeak) ← gatherRuns io gatherPinLimit store columns
        wide `shouldBe` Right (refRuns ref columns)
        -- the smallest window the read succeeds in, by search: below it the read ends as a defect (never a loop
        -- and never an answer); at it the answer is the reference's, reached by asking for fewer records, in
        -- fewer pages than the full-width call touched
        outcomes ← forM [1 .. gatherPinLimit] $ \pin → (\(_, r, _) → (pin, r)) <$> gatherRuns io pin store columns
        let works = [pin | (pin, Right runs) ← outcomes, runs == refRuns ref columns]
            fails = [pin | (pin, Left (HandleDefect _)) ← outcomes]
            others = [pin | (pin, r) ← outcomes, pin `notElem` works, pin `notElem` fails, isRight' r]
        others `shouldBe` []
        case works of
          smallest : _ → do
            fails `shouldBe` [1 .. smallest - 1]
            smallest `shouldSatisfy` (< widePeak)
          [] → expectationFailure "no window up to the reader's limit answered"
    -- 520 runs, one a column, more than two full batches of 256 records: column (100, 1) has none and lies
    -- between (99, 2) and (100, 2) in the tree's key order
    it "ends a column with no runs at the first key of a later column: the read keeps nothing and reads no more pages than a read of that later column" $
      withEnv $ \env → do
        (store, io) ← directStore env [(x, 2, 3) | x ← [0 .. 519]]
        let readCount = atomically (countEvents (envProbe env) isRead)
            pagesOf columns = do
              readsBefore ← readCount
              (_, result, _) ← gatherRuns io gatherPinLimit store columns
              readsAfter ← readCount
              pure (result, readsAfter - readsBefore)
        -- the floor lands on (99, 2)'s run, below the column: passed over; (100, 2)'s run ends the column
        (absent, absentPages) ← pagesOf [columnAt 100 1]
        absent `shouldBe` Right []
        -- the later column's own read takes the same first batch from the same floor
        (later, laterPages) ← pagesOf [columnAt 100 2]
        later `shouldBe` Right [(columnAt 100 2, 3, 4, BodyAir)]
        (absentPages, laterPages) `shouldSatisfy` \(a, b) → a > 0 && a <= b
        -- a read step needs the tree's path and the leaves beside the target (the height and two pages): a window of exactly
        -- that answers, in a tree of the height this store has
        h ← fileAsH env io store
        (_, atBoundary, _) ← gatherRuns io (heightOf h TreeRuns + 2) store [columnAt 100 2]
        atBoundary `shouldBe` Right [(columnAt 100 2, 3, 4, BodyAir)]
  where
    isRight' = either (const False) (const True)
    isWrite op = case op of OpWriteAt _ _ → True; _ → False
    isRead op = case op of OpReadAt _ _ → True; _ → False
    finishedOf = \case Finished d → Just d; _ → Nothing
