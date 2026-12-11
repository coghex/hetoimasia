-- | Camera work and the explicit reserve: the camera's count holds every region that is held or that a camera job is
-- in at its stored maximum, camera jobs' reservations less one region record for each region where one reserves it,
-- and each held chunk a camera job that asked for it keeps, within the camera share in every state.
--
-- Every example drives 'step' with controlled events and checks, after each step, the invariants and every ledger
-- recomputed from the observable records ("Test.Terrain.ResidencySupport"). Unless an example says otherwise the
-- limits are the trace's: an extent of 16 x 1 x 1, one region a query, holds off and the camera on, with the resident
-- bank at its minimum of 7,904. A region stores at most 256 + 16 x (48 + 35) = 1,584 bytes; a job for the whole region
-- reserves 16 x 148 = 2,368 for its cells and 256 for the record; the explicit reserve and the camera share are each
-- 1,584 + 2,368 = 3,952. A one-cell job in a fresh region reserves 404, and 148 where the region has detail, and one
-- cell is stored at 338.
module Test.Terrain.ResidencyReserve (spec) where

import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Residency
import Test.Hspec
import Test.Terrain.ResidencySupport

spec ∷ Spec
spec = describe "Camera work and the explicit reserve" $ do
  it "admits a view's fresh whole region at the share exactly and leaves its second region pending" $ do
    m0 ← opened trace
    (m1, _) ← view m0 v1 [demand r0 whole, demand r1 whole]
    [(jobRegion x, jobActive x + jobDeferred x) | x ← modelJobs m1] `shouldBe` [(r0, 2624)]
    modelCameraCount m1 `shouldBe` CameraCount 1584 (2624 - 256) 0
    total m1 `shouldBe` 3952
    pendingOf m1 v1 `shouldBe` [r1]
    [interestRegion i | i ← interestsOf m1 v1] `shouldBe` [r0]

  it "counts a one-cell camera job's region at its stored maximum, and leaves the explicit reserve whole after explicit detail under the jobs" $ do
    m0 ← opened trace
    (m1, _) ← view m0 v1 [demand (reg i 0 0) c0 | i ← [0 .. 8]]
    -- 1,584 + 404 - 256 = 1,732 a region: two fit (3,464 of 3,952), a third would make 5,196.
    map jobRegion (modelJobs m1) `shouldBe` [r0, r1]
    total m1 `shouldBe` 2 * 1732
    pendingOf m1 v1 `shouldBe` [reg i 0 0 | i ← [2 .. 8]]
    map interestRegion (interestsOf m1 v1) `shouldBe` [r0, r1]
    -- An explicit request loads the other 15 columns of each region (2,476 reserved, 1,486 stored) and withdraws.
    m2 ← loadedAndWithdrawn m1 1 r0 rest
    m3 ← loadedAndWithdrawn m2 2 r1 rest
    [regionBytes x | x ← modelRegions m3] `shouldBe` [1486, 1486]
    [jobActive x + jobDeferred x | x ← modelJobs m3] `shouldBe` [148, 148]
    total m3 `shouldBe` 2 * 1732
    (_, admitted) ← stepOk m3 (query 3 [demand (reg 9 0 0) whole])
    (map snd (admissionJobs (admission admitted)), admissionVictims (admission admitted)) `shouldBe` ([reg 9 0 0], [])

  it "leaves the count as it was when an explicit job gives a camera job's region detail and its request withdraws" $ do
    m0 ← opened trace
    (m1, _) ← view m0 v1 [demand r0 c0]
    j ← onlyJobOf m1
    granted ← reservationOf m1 j
    let count = total m1
    (m2, a) ← stepOk m1 (query 1 [demand r0 c1])
    e ← onlyJob a
    m3 ← dispatchUntil m2 e
    (m4, _) ← complete m3 e
    (m5, _) ← withdraw m4 1
    left ← reservationOf m5 j
    (granted, left) `shouldBe` (404, 404 - 256)
    map total [m2, m4, m5] `shouldBe` [count, count, count]

  it "counts a region two views' jobs share once with one record less, and both records return when it gets detail" $ do
    m0 ← opened trace
    (m1, _) ← view m0 v1 [demand r0 c0]
    (m2, _) ← view m1 v2 [demand r0 c1]
    modelCameraCount m2 `shouldBe` CameraCount 1584 (2 * 404 - 256) 0
    (m3, a) ← stepOk m2 (query 1 [demand r0 (cell 2 0 0)])
    e ← onlyJob a
    m4 ← dispatchUntil m3 e
    (m5, _) ← complete m4 e
    modelCameraCount m5 `shouldBe` CameraCount 1584 (2 * 148) 0
    total m5 `shouldBe` total m2 - 256

  it "queues and lists as funded a job waiting on a victim for no more than the record when another job gives its region detail" $ do
    m0 ← opened trace
    -- A region of one cell with nothing keeping it, and two whole regions queued: 338 + 2 x 2,624 leave 2,318 free.
    m1 ← loadedAndWithdrawn m0 1 (reg 10 0 0) c0
    (m2, _) ← stepOk m1 (query 2 [demand r2 whole])
    (m3, _) ← stepOk m2 (query 3 [demand r3 whole])
    -- 15 columns of a fresh region need 2,476: 158 wait on the one-cell region's release.
    (m4, short) ← stepOk m3 (query 4 [demand r0 rest])
    (admissionVictims (admission short), admissionDeferred (admission short)) `shouldBe` ([(a1, reg 10 0 0)], 158)
    waiting ← onlyJob short
    -- Withdrawing a queued whole region frees 2,624; a job for the last column of the fresh region is funded from it.
    (m5, _) ← withdraw m4 3
    (m6, a) ← stepOk m5 (query 5 [demand r0 c0])
    j2 ← onlyJob a
    m7 ← dispatchUntil m6 j2
    (m8, done) ← complete m7 j2
    reportFunded done `shouldBe` [waiting]
    x ← jobInfo m8 waiting
    (jobPhase x, jobDeferred x, jobActive x, jobReturned x) `shouldBe` (JobQueued, 0, 2476 - 256, 256)

  it "returns a cancelled camera job's record and chunk reservations when explicit work gives its region detail and its chunk, and keeps the rest until acknowledged" $ do
    m0 ← opened chunky
    (m1, _) ← view m0 v1 [chunkDemand r0 c0]
    j ← onlyJobOf m1
    m2 ← dispatchUntil m1 j
    (m3, _) ← stepOk m2 (ClearCameraDemand v1)
    x0 ← jobInfo m3 j
    jobPhase x0 `shouldBe` JobCancellingPhase
    -- A cancelling camera job still counts: its region at the stored maximum, its reservation less the record.
    modelCameraCount m3 `shouldBe` CameraCount 1584 (404 + 400 - 256) 0
    -- The cancelling job no longer loads the chunk for anyone: an explicit job loads it with a cell.
    (m4a, a) ← stepOk m3 (query 1 [chunkDemand r0 c1])
    e ← onlyJob a
    m4 ← dispatchUntil m4a e
    (m5, _) ← stepOk m4 (JobCompleted e (honestCostOf m4 e) 300)
    x ← jobInfo m5 j
    (jobPhase x, jobActive x + jobDeferred x, jobReturned x) `shouldBe` (JobCancellingPhase, 404 + 400 - 256 - 400, 256 + 400)
    (jobScratch x, slotInUse m5 LoadJobSlot) `shouldBe` (jobScratch x0, 1)
    ledgerReserved (bankLedger m5 ResidentBank) `shouldBe` 148
    modelCameraCount m5 `shouldBe` CameraCount 1584 148 0
    (m6, _) ← stepOk m5 (JobAcknowledged j)
    modelCameraCount m6 `shouldBe` CameraCount 0 0 0

  it "stops counting a camera job's region when the job completes, and the next Service admits a pending region" $ do
    m0 ← opened trace
    (m1, _) ← view m0 v1 [demand r0 whole, demand r1 whole]
    j ← onlyJobOf m1
    m2 ← dispatchUntil m1 j
    (m3, _) ← complete m2 j
    modelCameraCount m3 `shouldBe` CameraCount 0 0 0
    (m4, serviced) ← stepOk m3 Service
    case reportDecision serviced of
      Serviced [(v, adm)] → (v, map snd (admissionJobs adm)) `shouldBe` (v1, [r1])
      other → expectationFailure (show other)
    total m4 `shouldBe` 3952

  it "counts a region that is held and has a camera job once" $ do
    m0 ← opened holding
    m1 ← loadedAndWithdrawn m0 1 r0 c0
    (m2, _) ← stepOk m1 (AcquireHold (HoldId 1) a1 Borrow [r0])
    (m3, _) ← view m2 v1 [demand r0 c1]
    length (modelJobs m3) `shouldBe` 1
    modelCameraCount m3 `shouldBe` CameraCount 1584 148 0

  it "busies a protecting hold whose region would take the count past the share, and acquires it where it would not, with camera jobs in other regions" $ do
    m0 ← opened holding
    m1 ← loadedAndWithdrawn m0 1 r0 c0
    -- A whole-region camera job counts 3,952; the held region would add 1,584.
    (full, _) ← view m1 v1 [demand r1 whole]
    total full `shouldBe` 3952
    stepRefused full (AcquireHold (HoldId 1) a1 Borrow [r0]) `shouldReturn` Busy (BankFull ResidentBank 3952 3952 1584)
    -- A one-cell camera job counts 1,732: with the held region, 3,316.
    (light, _) ← view m1 v1 [demand r1 c0]
    (m2, held) ← stepOk light (AcquireHold (HoldId 1) a1 Borrow [r0])
    reportDecision held `shouldBe` HoldAcquired
    modelCameraCount m2 `shouldBe` CameraCount (2 * 1584) 148 0

  it "counts the held chunk a camera job that asked for it keeps once explicit work made it held, and the count does not rise" $ do
    m0 ← opened chunky
    -- An explicit cell job in a fresh region, and an explicit job for the chunk alone (its cell is being loaded).
    (m1, p) ← stepOk m0 (query 1 [demand r0 c0])
    (m2, a) ← stepOk m1 (query 2 [chunkDemand r0 c0])
    e ← onlyJob a
    fmap (\x → (coverageIsEmpty (jobCoverage x), jobLoadsChunk x)) (jobInfo m2 e) `shouldReturn` (True, True)
    -- The view's job loads its cell, the region's record and the chunk (and the view shares the chunk's loader).
    (m3, _) ← view m2 v1 [chunkDemand r0 c1]
    j ← case [jobId x | x ← modelJobs m3, jobId x `notElem` (e : map fst (admissionJobs (admission p)))] of
      [x] → pure x
      other → expectationFailure ("expected one camera job, got " <> show other) >> fail "no camera job"
    reservationOf m3 j `shouldReturn` 404 + 400
    let counted = total m3
    m4 ← dispatchUntil m3 e
    (m5, _) ← stepOk m4 (JobCompleted e (Cost 0 0 0) 300)
    -- The chunk is held and the region still has no detail: the view's job returns the chunk figure and keeps the record.
    x0 ← jobInfo m5 j
    (jobActive x0 + jobDeferred x0, jobReturned x0) `shouldBe` (404, 400)
    (m6, _) ← withdraw m5 2
    x ← jobInfo m6 j
    (jobPhase x /= JobCancellingPhase, jobAsksChunk x) `shouldBe` (True, True)
    modelCameraCount m6 `shouldBe` CameraCount 1584 148 300
    total m6 `shouldSatisfy` (<= counted)
    -- The record it kept covers its region's first detail.
    m7 ← dispatchUntil m6 j
    _ ← complete m7 j
    pure ()

-- ---------------------------------------------------------------------------
-- Fixtures

-- | The trace's limits with some figures changed, the resident bank at its minimum.
traceWith ∷ (LimitsSpec → LimitsSpec) → Limits
traceWith change =
  let s =
        change
          baseSpec
            { specExtentX = 16
            , specQueryRegions = 1
            , specCameraRegions = 64
            , specStagingBytes = 100000
            , specQueuedCommands = 8
            , specLoadJobs = 8
            }
   in limitsWith (const s {specResidentBytes = minimumBytes s ResidentBank})

-- | The trace's limits: the resident bank at 7,904.
trace ∷ Limits
trace = traceWith id

-- | The same with one hold region; the resident minimum stays 7,904.
holding ∷ Limits
holding = traceWith (\s → s {specHoldRegions = 1})

-- | The same with a chunk figure of 400: the explicit reserve and the camera share are each 4,352.
chunky ∷ Limits
chunky = traceWith (\s → s {specChunkBytes = 400})

c0, c1, whole, rest ∷ Coverage
c0 = cell 0 0 0
c1 = cell 1 0 0
whole = box 0 16 0 1 0 1
-- | Every column but the first.
rest = box 1 16 0 1 0 1

r0, r1, r2, r3 ∷ RegionCoord
r0 = reg 0 0 0
r1 = reg 1 0 0
r2 = reg 2 0 0
r3 = reg 3 0 0

v1, v2 ∷ ViewId
v1 = ViewId 1
v2 = ViewId 2

opened ∷ Limits → IO Model
opened limits = fst <$> stepOk (newModel limits) (OpenArena a1 rev0)

total ∷ Model → Word64
total m = let CameraCount r q c = modelCameraCount m in r + q + c

query ∷ Integer → [RegionDemand] → Event
query rid = SubmitQuery (RequestId (fromInteger rid)) a1 rev0

view ∷ Model → ViewId → [RegionDemand] → IO (Model, Decision)
view m v ds = fmap reportDecision <$> stepOk m (SetCameraDemand v a1 ds)

withdraw ∷ Model → Integer → IO (Model, Report)
withdraw m rid = stepOk m (Withdraw (RequestId (fromInteger rid)))

admission ∷ Report → Admission
admission r = case reportDecision r of
  Accepted a → a
  d → error ("not an admission: " <> show d)

onlyJob ∷ Report → IO JobId
onlyJob r = case admissionJobs (admission r) of
  [(j, _)] → pure j
  other → expectationFailure ("expected one job, got " <> show other) >> fail "no single job"

onlyJobOf ∷ Model → IO JobId
onlyJobOf m = case modelJobs m of
  [x] → pure (jobId x)
  other → expectationFailure ("expected one job, got " <> show other) >> fail "no single job"

jobInfo ∷ Model → JobId → IO JobInfo
jobInfo m j = case [x | x ← modelJobs m, jobId x == j] of
  [x] → pure x
  _ → expectationFailure ("no job " <> show j) >> fail "no job"

reservationOf ∷ Model → JobId → IO Word64
reservationOf m j = (\x → jobActive x + jobDeferred x) <$> jobInfo m j

interestsOf ∷ Model → ViewId → [InterestInfo]
interestsOf m v = [i | i ← modelInterests m, interestOwner i == OwnerView v]

pendingOf ∷ Model → ViewId → [RegionCoord]
pendingOf m v = concat [viewPending x | x ← modelViews m, viewId x == v]

-- | What an honest data layer reports for this job.
honestCostOf ∷ Model → JobId → Cost
honestCostOf m j = case [x | x ← modelJobs m, jobId x == j] of
  [x] → honestCost m x
  _ → error ("no job " <> show j)

-- | Complete a running job as an honest owner would, with no chunk.
complete ∷ Model → JobId → IO (Model, Report)
complete m j = stepOk m (JobCompleted j (honestCostOf m j) 0)

-- | Dispatch until this job runs.
dispatchUntil ∷ Model → JobId → IO Model
dispatchUntil m j = go (8 ∷ Int) m
  where
    go 0 _ = expectationFailure ("job " <> show j <> " was not dispatched") >> fail "no dispatch"
    go n mm = do
      x ← jobInfo mm j
      if jobPhase x == JobRunningPhase then pure mm else stepOk mm Dispatch >>= go (n - 1) . fst

-- | Submit an explicit query for these cells of one region, run its one job, complete it and withdraw the query.
loadedAndWithdrawn ∷ Model → Integer → RegionCoord → Coverage → IO Model
loadedAndWithdrawn m rid r c = do
  (m1, accepted) ← stepOk m (query rid [demand r c])
  j ← onlyJob accepted
  m2 ← dispatchUntil m1 j
  (m3, _) ← complete m2 j
  fst <$> withdraw m3 rid
