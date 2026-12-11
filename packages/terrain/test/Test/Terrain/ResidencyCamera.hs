-- | Camera views that ask for their regions' generated chunks in the residency model.
--
-- Every example drives 'step' with controlled events and checks, after each step, the
-- invariants and every ledger recomputed from the observable records
-- ("Test.Terrain.ResidencySupport"). Unless an example says otherwise the limits are
-- #872's small fixture with the camera on and holds off: regions of two cells side by
-- side, queries of at most two regions and a chunk figure of 400, so a region stores at
-- most 422 bytes and its largest job reserves 296 more. Its explicit resident reserve is
-- 2 x (422 + 296 + 400) = 2,236 and the camera share holds one camera region at its
-- worst, 1,118, so the resident bank's minimum is 3,354. A one-cell job in a fresh region
-- reserves 404 resident bytes (148 where the region is resident), a job that loads the
-- chunk 400 more, and one cell is stored at 338.
module Test.Terrain.ResidencyCamera (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Residency
import Test.Hspec
import Test.Terrain.ResidencySupport

spec ∷ Spec
spec = describe "Camera views and generated chunks" $ do
  it "loads the cells and the chunk for a view that asks in a fresh region, and holds the chunk at the bytes reported" $ do
    m0 ← opened =<< mk (small id)
    (m1, _) ← view m0 v1 [chunkDemand r0 c0]
    j ← onlyJobOf m1
    x ← jobInfo m1 j
    (coverageCells (jobCoverage x), jobLoadsChunk x, jobCamera x) `shouldBe` (1, True, True)
    m2 ← dispatchUntil m1 j
    (m3, done) ← complete m2 j 300
    reportDecision done `shouldBe` Published j [OwnerView v1] [] []
    chunkOf m3 r0 `shouldBe` Just 300
    ledgerOccupied (bankLedger m3 ResidentBank) `shouldBe` 338 + 300
    pendingOf m3 v1 `shouldBe` []

  it "shares an explicit job loading the chunk of a view's resident cells while the camera share has room, and leaves the demand pending when it is full" $ do
    m0 ← opened =<< atMinimum (small id)
    m1 ← loadedAndWithdrawn m0 1 [demand r0 c0] 0
    -- The explicit job loads the other cell and the chunk: 148 + 400.
    (m2, a) ← stepOk m1 (query 2 [chunkDemand r0 c1])
    e ← onlyJob a
    (m3, _) ← view m2 v1 [chunkDemand r0 c0]
    jobCamera <$> jobInfo m3 e `shouldReturn` True
    map interestChunk (interestsOf m3 v1) `shouldBe` [True]
    cameraReservedBytes (modelCameraCount m3) `shouldBe` 548
    -- Another view's camera job in a fresh region first takes 422 + 804 - 256 = 970 of the 1,118.
    (m4, _) ← view m2 v2 [chunkDemand r1 c0]
    modelCameraCount m4 `shouldBe` CameraCount 422 548 0
    (m5, _) ← view m4 v1 [chunkDemand r0 c0]
    pendingOf m5 v1 `shouldBe` [r0]
    interestsOf m5 v1 `shouldBe` []
    jobCamera <$> jobInfo m5 e `shouldReturn` False
    modelCameraCount m5 `shouldBe` CameraCount 422 548 0
    bankLedger m5 ResidentBank `shouldBe` bankLedger m4 ResidentBank

  it "keeps the chunk's part of the camera's count from rising when explicit work makes the chunk of a view's asking job held" $ do
    let s = small id
    minimumBytes s ResidentBank `shouldBe` 3354
    m0 ← opened =<< atMinimum s
    (m1, _) ← view m0 v1 [chunkDemand r0 c0]
    j ← onlyJobOf m1
    (m2, a) ← stepOk m1 (query 1 [chunkDemand r0 c1])
    e ← onlyJob a
    chunkPart m2 `shouldBe` 400
    m3 ← dispatchUntil m2 e
    (m4, _) ← complete m3 e 300
    x ← jobInfo m4 j
    -- The completion also gave the region its first detail, so the job returned the record with the chunk figure.
    (jobChunkReserved x, jobActive x + jobDeferred x) `shouldBe` (0, 404 - 256)
    chunkOf m4 r0 `shouldBe` Just 300
    chunkPart m4 `shouldBe` 300
    chargeCheck m4 `shouldBe` []

  it "counts both chunk reservations of two views' jobs in one fresh region, leaves a camera region past the share pending, and admits the largest explicit query" $ do
    -- Six-cell regions: a region stores at most 256 + 6 x 83 = 754 and its largest job reserves 6 x 148 = 888, so the
    -- minimum camera share is 754 + 888 + 400 = 2,042 beside a reserve of twice that. The two jobs count the region once,
    -- both reservations and one record less, 754 + 2 x 804 - 256 = 2,106: the share is set to that.
    let s = small (\x → x {specExtentX = 6})
    minimumBytes s ResidentBank `shouldBe` 3 * 2042
    m0 ← opened =<< mk s {specResidentBytes = 2 * 2042 + 2106}
    (m1, _) ← view m0 v1 [chunkDemand r0 c0]
    (m2, _) ← view m1 v2 [chunkDemand r0 c1]
    let jobs2 = modelJobs m2
    (length jobs2, all jobCamera jobs2, sum (map jobChunkReserved jobs2)) `shouldBe` (2, True, 800)
    modelCameraCount m2 `shouldBe` CameraCount 754 (2 * 804 - 256) 0
    (m3, _) ← view m2 v3 [chunkDemand r1 c0]
    pendingOf m3 v3 `shouldBe` [r1]
    interestsOf m3 v3 `shouldBe` []
    bankLedger m3 ResidentBank `shouldBe` bankLedger m2 ResidentBank
    (_, big) ← stepOk m3 (query 1 [chunkDemand r5 (box 0 6 0 1 0 1), chunkDemand r6 (box 0 6 0 1 0 1)])
    (length (admissionJobs (admission big)), admissionVictims (admission big)) `shouldBe` (2, [])

  it "counts a pinned region, a view's asking job in it and its held chunk, leaves a second camera region pending, and admits the largest explicit query" $ do
    let s = small (\x → x {specHoldRegions = 1})
    minimumBytes s ResidentBank `shouldBe` 3354
    m0 ← opened =<< atMinimum s
    m1 ← loadedAndWithdrawn m0 1 [chunkDemand r0 c0] 300
    (m2, _) ← stepOk m1 (AcquireHold (HoldId 1) a1 (Pin v1) [r0])
    (m3, _) ← view m2 v1 [chunkDemand r0 c1]
    j ← onlyJobOf m3
    x ← jobInfo m3 j
    (jobAsksChunk x, jobLoadsChunk x, jobCamera x) `shouldBe` (True, False, True)
    modelCameraCount m3 `shouldBe` CameraCount 422 148 300
    (m4, _) ← view m3 v2 [chunkDemand r1 c0]
    pendingOf m4 v2 `shouldBe` [r1]
    interestsOf m4 v2 `shouldBe` []
    bankLedger m4 ResidentBank `shouldBe` bankLedger m3 ResidentBank
    (_, big) ← stepOk m4 (query 2 [chunkDemand r5 both, chunkDemand r6 both])
    length (admissionJobs (admission big)) `shouldBe` 2

  it "lets an explicit admission take the region of a view's satisfied asking interest, or its chunk alone under a hold, and leaves the view pending" $ do
    let satisfied s = do
          m0 ← opened =<< atMinimum s
          (m1, _) ← view m0 v1 [chunkDemand r0 c0]
          j ← onlyJobOf m1
          m2 ← dispatchUntil m1 j
          fst <$> complete m2 j 300
        -- 1,904 of the 2,716 left, then 952 more: 140 short.
        fill m = fst <$> stepOk m (query 1 [chunkDemand r1 both, chunkDemand r2 both])
        squeeze m = stepOk m (query 2 [chunkDemand r3 both])
    whole ← satisfied (small id) >>= fill
    (m1, taken) ← squeeze whole
    (admissionVictims (admission taken), admissionChunkVictims (admission taken)) `shouldBe` ([(a1, r0)], [])
    (interestsOf m1 v1, pendingOf m1 v1) `shouldBe` ([], [r0])
    loaded' ← satisfied (small (\x → x {specHoldRegions = 1}))
    (held, _) ← stepOk loaded' (AcquireHold (HoldId 1) a1 Borrow [r0])
    (m2, alone) ← fill held >>= squeeze
    (admissionVictims (admission alone), admissionChunkVictims (admission alone)) `shouldBe` ([], [(a1, r0)])
    (interestsOf m2 v1, pendingOf m2 v1) `shouldBe` ([], [r0])

  it "drops a job a view alone kept when an explicit admission takes the chunk the view asked for, and returns its credits" $ do
    m0 ← opened =<< atMinimum (small id)
    m1 ← loadedAndWithdrawn m0 1 [chunkDemand r0 c0] 300
    (m2, a) ← stepOk m1 (query 2 [demand r0 c1])
    e ← onlyJob a
    (m3, _) ← view m2 v1 [chunkDemand r0 c1]
    jobCamera <$> jobInfo m3 e `shouldReturn` True
    (m4, _) ← withdraw m3 2
    map jobId (modelJobs m4) `shouldBe` [e]
    -- 1,904 of the 2,568 left, then 952 more: 288 short, and only the chunk, 300, may go.
    (m5, _) ← stepOk m4 (query 3 [chunkDemand r1 both, chunkDemand r2 both])
    let reserved = ledgerReserved (bankLedger m5 ResidentBank)
    (m6, taken) ← stepOk m5 (query 4 [chunkDemand r3 both])
    let adm = admission taken
    (admissionVictims adm, admissionChunkVictims adm) `shouldBe` ([], [(a1, r0)])
    (admissionDropped adm, admissionCancelling adm) `shouldBe` ([e], [])
    interestsOf m6 v1 `shouldBe` []
    new ← onlyJob taken
    active ← jobActive <$> jobInfo m6 new
    e `elem` map jobId (modelJobs m6) `shouldBe` False
    ledgerReserved (bankLedger m6 ResidentBank) `shouldBe` reserved + active - 148

  it "drops the job of an explicit query that also loads a view's chunk when the query withdraws, and leaves the camera's count as it was" $ do
    m0 ← opened =<< atMinimum (small id)
    (m1, _) ← view m0 v1 [chunkDemand r0 c0]
    j ← onlyJobOf m1
    let count = modelCameraCount m1
    (m2, a) ← stepOk m1 (query 1 [chunkDemand r0 c1])
    e ← onlyJob a
    x ← jobInfo m2 e
    (jobLoadsChunk x, jobCamera x) `shouldBe` (True, False)
    (m3, withdrawn) ← withdraw m2 1
    case reportDecision withdrawn of
      Withdrawn dropped cancelling → dropped <> cancelling `shouldBe` [e]
      other → expectationFailure (show other)
    map jobId (modelJobs m3) `shouldBe` [j]
    jobLoadsChunk <$> jobInfo m3 j `shouldReturn` True
    modelCameraCount m3 `shouldBe` count

  it "fails a view whose resident cells' only chunk loader fails, and Service admits nothing for it; a loader the failure leaves only explicit work in keeps it pending" $ do
    m0 ← opened =<< atMinimum (small id)
    m1 ← loadedAndWithdrawn m0 1 [demand r0 c0] 0
    (m2, a) ← stepOk m1 (query 2 [chunkDemand r0 c1])
    e ← onlyJob a
    (m3, _) ← view m2 v1 [chunkDemand r0 c0]
    (m4, _) ← withdraw m3 2
    m5 ← dispatchUntil m4 e
    (m6, failed) ← stepOk m5 (JobFailed e)
    reportDecision failed `shouldBe` JobFailedFor e [OwnerView v1] [] []
    interestsOf m6 v1 `shouldBe` []
    (pendingOf m6 v1, failedOf m6 v1) `shouldBe` ([r0], [r0])
    (m7, serviced) ← stepOk m6 Service
    reportDecision serviced `shouldBe` Serviced []
    modelJobs m7 `shouldBe` []
    -- The view shares a query's chunk loader; a second, explicit loader comes after it. The failure also fails the
    -- query, which drops its interest: the second loader ends with it unless another explicit query keeps it, and the
    -- view is failed only where no loader is left; with one left, only explicit work, it is pending and not failed.
    forM_ [False, True] $ \kept → do
      w0 ← opened =<< mk (small (\x → x {specExtentX = 6}))
      w1 ← loadedAndWithdrawn w0 1 [demand r0 c0] 0
      (w2, b) ← stepOk w1 (query 2 [chunkDemand r0 c1])
      first ← onlyJob b
      (w3, _) ← view w2 v1 [chunkDemand r0 c0]
      (w4, b') ← stepOk w3 (query 3 [chunkDemand r0 (cell 2 0 0)])
      second ← onlyJob b'
      w5 ← if kept then pure w4 else fst <$> withdraw w4 3
      w6 ← dispatchUntil w5 first
      (w7, lost) ← stepOk w6 (JobFailed first)
      reportDecision lost `shouldBe` JobFailedFor first (OwnerRequest (RequestId 2) : [OwnerView v1 | not kept]) [second | not kept] []
      interestsOf w7 v1 `shouldBe` []
      (pendingOf w7 v1, failedOf w7 v1) `shouldBe` ([r0], [r0 | not kept])

  it "merges a region's entries into one demand that asks when any asks, and excludes an asking entry that clips to no cell" $ do
    m0 ← opened =<< mk (small id)
    (m1, _) ← view m0 v1 [demand r0 c0, chunkDemand r0 c1]
    [map demandChunk (viewDemand x) | x ← modelViews m1] `shouldBe` [[True]]
    map interestChunk (interestsOf m1 v1) `shouldBe` [True]
    j ← onlyJobOf m1
    x ← jobInfo m1 j
    (coverageCells (jobCoverage x), jobLoadsChunk x) `shouldBe` (2, True)
    (m2, set2) ← view m0 v1 [demand r0 c0, chunkDemand r1 outside]
    case set2 of
      CameraSet {cameraExcluded = excluded} → excluded `shouldBe` [r1]
      other → expectationFailure (show other)
    map interestRegion (interestsOf m2 v1) `shouldBe` [r0]
    [(jobRegion y, jobLoadsChunk y) | y ← modelJobs m2] `shouldBe` [(r0, False)]

  it "refuses a description that asks for a chunk under a chunk figure of zero, before clipping, and keeps the view's earlier demand" $ do
    m0 ← opened =<< mk (small (\x → x {specChunkBytes = 0}))
    stepRefused m0 (SetCameraDemand v1 a1 [chunkDemand r0 c0]) `shouldReturn` Invalid (ChunksDisabled r0)
    (m1, _) ← view m0 v1 [demand r0 c0]
    -- 'stepRefused' also requires the model it was given back, the earlier demand included.
    stepRefused m1 (SetCameraDemand v1 a1 [chunkDemand r1 outside, demand r2 c0]) `shouldReturn` Invalid (ChunksDisabled r1)
    [viewDemand x | x ← modelViews m1] `shouldBe` [[demand r0 c0]]

-- ---------------------------------------------------------------------------
-- Fixtures

-- | #872's small fixture with the camera on, holds off and room to spare, with some figures changed.
small ∷ (LimitsSpec → LimitsSpec) → LimitsSpec
small change =
  change
    baseSpec
      { specExtentX = 2
      , specChunkBytes = 400
      , specResidentBytes = 8000
      , specStagingBytes = 8000
      , specQueuedCommands = 8
      , specCameraRegions = 64
      }

mk ∷ LimitsSpec → IO Limits
mk s = either (\e → expectationFailure (show e) >> fail "limits") pure (mkLimits s)

-- | The same limits with the resident bank exactly at its minimum.
atMinimum ∷ LimitsSpec → IO Limits
atMinimum s = mk s {specResidentBytes = minimumBytes s ResidentBank}

c0, c1, both, outside ∷ Coverage
c0 = cell 0 0 0
c1 = cell 1 0 0
both = coverageUnion c0 c1
-- | A cell beyond the two-cell extent: an entry naming it alone clips to none.
outside = cell 2 0 0

r0, r1, r2, r3, r5, r6 ∷ RegionCoord
r0 = reg 0 0 0
r1 = reg 1 0 0
r2 = reg 2 0 0
r3 = reg 3 0 0
r5 = reg 5 0 0
r6 = reg 6 0 0

v1, v2, v3 ∷ ViewId
v1 = ViewId 1
v2 = ViewId 2
v3 = ViewId 3

opened ∷ Limits → IO Model
opened limits = fst <$> stepOk (newModel limits) (OpenArena a1 rev0)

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

interestsOf ∷ Model → ViewId → [InterestInfo]
interestsOf m v = [i | i ← modelInterests m, interestOwner i == OwnerView v]

pendingOf, failedOf ∷ Model → ViewId → [RegionCoord]
pendingOf m v = concat [viewPending x | x ← modelViews m, viewId x == v]
failedOf m v = concat [viewFailed x | x ← modelViews m, viewId x == v]

chunkOf ∷ Model → RegionCoord → Maybe Word64
chunkOf m r = case [x | x ← modelRegions m, regionCoord x == r] of
  [x] → regionChunkBytes x
  _ → Nothing

-- | The chunk's part of the camera's count in region 'r0': camera work's resident reservations for it, and the held
-- chunk once a live camera job that asked for it keeps it.
chunkPart ∷ Model → Word64
chunkPart m =
  sum [jobChunkReserved x | x ← camera]
    + (if any jobAsksChunk [x | x ← camera, jobPhase x /= JobCancellingPhase] then fromMaybe 0 (chunkOf m r0) else 0)
  where
    camera = [x | x ← modelJobs m, jobCamera x, jobRegion x == r0]

-- | Complete a running job as an honest owner would, reporting a chunk of these bytes.
complete ∷ Model → JobId → Word64 → IO (Model, Report)
complete m j n = do
  x ← jobInfo m j
  stepOk m (JobCompleted j (honestCost m x) n)

-- | Dispatch until this job runs.
dispatchUntil ∷ Model → JobId → IO Model
dispatchUntil m j = go (8 ∷ Int) m
  where
    go 0 _ = expectationFailure ("job " <> show j <> " was not dispatched") >> fail "no dispatch"
    go n mm = do
      x ← jobInfo mm j
      if jobPhase x == JobRunningPhase then pure mm else stepOk mm Dispatch >>= go (n - 1) . fst

-- | Submit an explicit query, run its one job and complete it, reporting a chunk of these bytes when the job loads one,
-- then withdraw it: the region is left with nothing that keeps it.
loadedAndWithdrawn ∷ Model → Integer → [RegionDemand] → Word64 → IO Model
loadedAndWithdrawn m rid ds n = do
  (m1, accepted) ← stepOk m (query rid ds)
  j ← onlyJob accepted
  m2 ← dispatchUntil m1 j
  x ← jobInfo m2 j
  (m3, _) ← complete m2 j (if jobLoadsChunk x then n else 0)
  fst <$> withdraw m3 rid
