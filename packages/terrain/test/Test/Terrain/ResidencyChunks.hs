-- | Generated chunks in the residency model: a held chunk is charged at its packed
-- bytes beside its region's detail, and a job that loads one reserves the chunk
-- figure in the resident bank and in staging.
--
-- Every example drives 'step' with controlled events and checks, after each step,
-- the invariants and every ledger recomputed from the observable records
-- ("Test.Terrain.ResidencySupport"). Unless an example says otherwise its regions
-- are two cells side by side (two columns of one level) and the chunk figure is 400:
--
-- * a region stores at most 256 + 2 x 48 + 2 x 35 = 422 bytes, and a job over its
--   extent reserves at most 2 x 48 + 2 x 100 = 296 more, so a query of two regions
--   that ask for their chunks needs 2 x (422 + 296 + 400) = 2,236 resident bytes;
-- * a one-cell job reserves 404 resident bytes and 332 of scratch, and stores 338;
--   a two-cell job in a fresh region reserves 256 + 2 x 48 + 2 x 100 = 552;
-- * a job that loads the chunk reserves 400 more in each bank; one that loads the
--   chunk and no cell reserves 400 resident bytes and 256 + 400 of staging.
module Test.Terrain.ResidencyChunks (spec) where

import Control.Monad (foldM, forM_)
import Data.List (permutations, sort)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord, tileCoord)
import Hetoimasia.Terrain.Generated (maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency
import Test.Hspec
import Test.Terrain.ResidencySupport

spec ∷ Spec
spec = describe "Generated chunks in the residency model" $ do
  limitExamples
  loadExamples
  releaseExamples
  victimExamples
  editExamples
  cameraExamples

-- ---------------------------------------------------------------------------
-- Fixtures

-- | The chunk figure of 'chunky'.
chunk ∷ Word64
chunk = 400

-- | Two-cell regions, a chunk figure of 400 and room to spare, with some figures changed.
chunkySpec ∷ (LimitsSpec → LimitsSpec) → LimitsSpec
chunkySpec change =
  change
    baseSpec
      { specExtentX = 2
      , specChunkBytes = toInteger chunk
      , specResidentBytes = 8000
      , specStagingBytes = 8000
      , specQueuedCommands = 8
      }

mk ∷ LimitsSpec → IO Limits
mk s = either (\e → expectationFailure (show e) >> fail "limits") pure (mkLimits s)

chunky ∷ (LimitsSpec → LimitsSpec) → Limits
chunky change = either (error . show) id (mkLimits (chunkySpec change))

roomy ∷ Limits
roomy = chunky id

-- | The resident bank at its minimum, 2,236: the explicit reserve alone.
tight ∷ Limits
tight = chunky (\s → s {specResidentBytes = 2236})

-- | The approved initial limits as a specification.
defaultSpec ∷ LimitsSpec
defaultSpec =
  LimitsSpec
    { specResidentBytes = 256 * 1048576
    , specEditBytes = 64 * 1048576
    , specStagingBytes = 128 * 1048576
    , specLoadJobs = 128
    , specQueuedCommands = 256
    , specPinsPerView = 2
    , specAgingQuanta = 8
    , specQueryRegions = 257
    , specExtentX = 16
    , specExtentY = 16
    , specExtentZ = 32
    , specHoldRegions = 256
    , specCameraRegions = 16384
    , specChunkBytes = 18008
    }

c0, c1, both ∷ Coverage
c0 = cell 0 0 0
c1 = cell 1 0 0
both = coverageUnion c0 c1

r0, r1, r2, r3, r4, r5, r6 ∷ RegionCoord
r0 = reg 0 0 0
r1 = reg 1 0 0
r2 = reg 2 0 0
r3 = reg 3 0 0
r4 = reg 4 0 0
r5 = reg 5 0 0
r6 = reg 6 0 0

v1 ∷ ViewId
v1 = ViewId 1

tileAt ∷ Integer → Integer → Integer → TileCoord
tileAt x y z = either (error . show) id (tileCoord x y z)

owner ∷ Integer → Owner
owner = OwnerRequest . RequestId . fromInteger

opened ∷ Limits → IO Model
opened limits = fst <$> stepOk (newModel limits) (OpenArena a1 rev0)

queryAt ∷ Revision → Integer → [RegionDemand] → Event
queryAt rv rid = SubmitQuery (RequestId (fromInteger rid)) a1 rv

query ∷ Integer → [RegionDemand] → Event
query = queryAt rev0

-- | A query for cells of one region that asks for its chunk.
ask ∷ Integer → RegionCoord → Coverage → Event
ask rid r c = query rid [chunkDemand r c]

-- | A query for cells of one region that asks for no chunk.
plain ∷ Integer → RegionCoord → Coverage → Event
plain rid r c = query rid [demand r c]

withdraw ∷ Model → Integer → IO (Model, Report)
withdraw m rid = stepOk m (Withdraw (RequestId (fromInteger rid)))

admission ∷ Report → Admission
admission r = case reportDecision r of
  Accepted a → a
  d → error ("not an admission: " <> show d)

jobsOf ∷ Report → [JobId]
jobsOf = map fst . admissionJobs . admission

onlyJob ∷ Report → IO JobId
onlyJob r = case jobsOf r of
  [j] → pure j
  other → expectationFailure ("expected one job, got " <> show other) >> fail "no single job"

-- | The one job a model holds.
onlyJobOf ∷ Model → IO JobId
onlyJobOf m = case modelJobs m of
  [x] → pure (jobId x)
  other → expectationFailure ("expected one job, got " <> show other) >> fail "no single job"

jobInfo ∷ Model → JobId → IO JobInfo
jobInfo m j = case [x | x ← modelJobs m, jobId x == j] of
  [x] → pure x
  _ → expectationFailure ("no job " <> show j) >> fail "no job"

regionInfo ∷ Model → RegionCoord → IO RegionInfo
regionInfo m r = case [x | x ← modelRegions m, regionCoord x == r] of
  [x] → pure x
  _ → expectationFailure ("no region " <> show r) >> fail "no region"

chunkOf ∷ Model → RegionCoord → Maybe Word64
chunkOf m r = case [x | x ← modelRegions m, regionCoord x == r] of
  [x] → regionChunkBytes x
  _ → Nothing

residentOf, stagingOf ∷ Model → (Word, Word)
residentOf = resident . ledgersOf
stagingOf = staging . ledgersOf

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

-- | Submit a query for one region, run its one job and complete it, reporting a
-- chunk of these bytes when the job loads one. The request stays open.
loaded ∷ Model → Event → Word64 → IO Model
loaded m event n = do
  (m1, accepted) ← stepOk m event
  j ← onlyJob accepted
  m2 ← dispatchUntil m1 j
  x ← jobInfo m2 j
  fst <$> complete m2 j (if jobLoadsChunk x then n else 0)

-- | The same, then withdrawn: the region is left with nothing that keeps it.
loadedAndWithdrawn ∷ Model → Integer → Event → Word64 → IO Model
loadedAndWithdrawn m rid event n = do
  m1 ← loaded m event n
  fst <$> withdraw m1 rid

decisionOwners ∷ Decision → [Owner]
decisionOwners = \case
  Published _ os _ _ → sort os
  JobFailedFor _ os _ _ → sort os
  Committed _ _ os _ _ → sort os
  _ → []

cameraTotal ∷ Model → Word64
cameraTotal m = let CameraCount h r d = modelCameraCount m in h + r + d

-- ---------------------------------------------------------------------------

limitExamples ∷ Spec
limitExamples = describe "limits" $ do
  it "gives the default limits the packed maximum as their chunk figure, charged in every reserve and minimum budget" $ do
    let l = defaultLimits
    mkLimits defaultSpec `shouldBe` Right l
    limitChunkBytes l `shouldBe` fromIntegral maxPackedChunkBytes
    limitChunkBytes l `shouldBe` 18008
    -- Without chunks a 257-region query needs 257 x (299,264 + 421,888) resident bytes and
    -- 128 + 32 x 257 + 64 x 257 + 257 x 241,920 of staging; each region's chunk adds 18,008 to both.
    limitExplicitResidentBytes l `shouldBe` 257 * (299264 + 421888) + 257 * 18008
    limitExplicitStagingBytes l `shouldBe` 128 + 32 * 257 + 64 * 257 + 257 * 241920 + 257 * 18008
    -- Beside the reserve: the largest hold, 256 regions at their stored maximum, in the
    -- resident bank, and a camera unit (a one-region description, its interest, the
    -- region's scratch and the chunk) in staging.
    minimumBytes defaultSpec ResidentBank `shouldBe` 257 * (299264 + 421888 + 18008) + 256 * 299264
    minimumBytes defaultSpec StagingBank `shouldBe` 128 + 32 * 257 + 64 * 257 + 257 * (241920 + 18008) + 192 + 64 + 241920 + 18008
    limitCameraRegionStagingBytes l `shouldBe` 64 + 241920 + 18008

  it "keeps today's minimum budgets under a chunk figure of zero, and refuses a demand that asks for a chunk there" $ do
    let s0 = defaultSpec {specChunkBytes = 0}
    minimumBytes s0 ResidentBank `shouldBe` 257 * (299264 + 421888) + 256 * 299264
    minimumBytes s0 StagingBank `shouldBe` 128 + 32 * 257 + 64 * 257 + 257 * 241920 + 192 + 64 + 241920
    l0 ← mk s0
    limitCameraRegionStagingBytes l0 `shouldBe` 64 + 241920
    -- With the camera and holds off as well, the explicit reserve alone: two one-cell
    -- regions, each 339 stored and a 148-byte job.
    minimumBytes baseSpec ResidentBank `shouldBe` 2 * (339 + 148)
    explicitMinimumBytes baseSpec ResidentBank `shouldBe` 2 * (339 + 148)
    m0 ← opened tiny
    stepRefused m0 (ask 1 r0 c0) `shouldReturn` Invalid (ChunksDisabled r0)
    (m1, _) ← stepOk m0 (plain 1 r0 c0)
    stepRefused m1 (ask 2 r0 c0) `shouldReturn` Invalid (ChunksDisabled r0)
    stepRefused m1 (queryAt (Revision 7) 2 [chunkDemand r0 c0]) `shouldReturn` Invalid (ChunksDisabled r0)

  it "admits a one-region camera description whole under a staging bank at its minimum" $ do
    let s = chunkySpec (\x → x {specCameraRegions = 64})
    limits ← mk s {specStagingBytes = minimumBytes s StagingBank}
    m0 ← opened limits
    (m1, r) ← stepOk m0 (SetCameraDemand v1 a1 [demand r0 both])
    case reportDecision r of
      CameraSet admitted left _ _ _ _ _ → do
        map (map snd . admissionJobs) admitted `shouldBe` [[r0]]
        left `shouldBe` []
      other → expectationFailure (show other)
    map jobCoverage (modelJobs m1) `shouldBe` [both]

  it "decides the cells an edit may write without the chunk figure" $ do
    -- Banks at the minimum of a chunk figure of 2,048. Without chunks the explicit staging
    -- reserve is a removal's 1,132 (command 160, removal 576, interest 64, scratch 332),
    -- short of a two-cell edit's 192 + 2 x (576 + 64 + 256 + 4 + 72) = 2,136; with them a
    -- query's 192 + 128 + 2 x (332 + 2,048) = 5,080 would hold it.
    let s2048 = baseSpec {specChunkBytes = 2048}
        sized = s2048 {specResidentBytes = minimumBytes s2048 ResidentBank, specStagingBytes = minimumBytes s2048 StagingBank}
    explicitMinimumBytes sized {specChunkBytes = 0} StagingBank `shouldBe` 1132
    explicitMinimumBytes sized StagingBank `shouldBe` 5080
    l0 ← mk sized {specChunkBytes = 0}
    l2048 ← mk sized
    forM_ allBanks $ \b → limitBytes l0 b `shouldBe` limitBytes l2048 b
    (limitEditCells l0, limitEditCells l2048) `shouldBe` (1, 1)

  it "admits the largest query that asks for every region's chunk, into an empty model and over regions at their stored maximum" $ do
    -- Extent 2 x 1 x 6: a region stores at most 772 bytes and a job beyond it reserves
    -- 696, so two regions and their chunks need 2 x (772 + 696 + 400) = 3,736.
    let s0 = chunkySpec (\x → x {specExtentZ = 6, specResidentBytes = 3736})
        s = s0 {specStagingBytes = minimumBytes s0 StagingBank}
        cols zs = foldr1 coverageUnion [cell x 0 z | x ← [0, 1], z ← zs]
        pair' rid c ask' = query rid [RegionDemand r0 c ask', RegionDemand r1 c ask']
    minimumBytes s ResidentBank `shouldBe` 3736
    limits ← mk s
    m0 ← opened limits
    (_, intoEmpty) ← stepOk m0 (pair' 1 (cols [0, 2, 4]) True)
    (admissionVictims (admission intoEmpty), admissionChunkVictims (admission intoEmpty), length (jobsOf intoEmpty)) `shouldBe` ([], [], 2)
    -- Every region at its stored maximum: the loads of every other level report twelve
    -- segments of three payload bytes, 256 + 2 x 48 + 12 x 32 + 36 = 772.
    (m1, first) ← stepOk m0 (pair' 1 (cols [1, 3, 5]) False)
    m2 ← stepsOk m1 (Dispatch : Dispatch : [JobCompleted j (Cost 2 12 36) 0 | j ← jobsOf first])
    map regionBytes (modelRegions m2) `shouldBe` [772, 772]
    (m3, _) ← withdraw m2 1
    (m4, second) ← stepOk m3 (pair' 2 (cols [0, 2, 4]) True)
    (admissionVictims (admission second), admissionChunkVictims (admission second), admissionDeferred (admission second)) `shouldBe` ([], [], 0)
    sort [(jobLoadsChunk j, jobChunkReserved j) | j ← modelJobs m4] `shouldBe` [(True, chunk), (True, chunk)]
    -- Each job reserves its two column entries, six intervals and the chunk: the bank is full.
    residentOf m4 `shouldBe` (2 * 772, 2 * (96 + 600 + 400))
    uncurry (+) (residentOf m4) `shouldBe` 3736

-- ---------------------------------------------------------------------------

loadExamples ∷ Spec
loadExamples = describe "loading a chunk" $ do
  it "loads the chunk with the cells of a one-cell query and charges it at the bytes reported" $ do
    m0 ← opened roomy
    (m1, accepted) ← stepOk m0 (ask 1 r0 c0)
    j ← onlyJob accepted
    x ← jobInfo m1 j
    (jobLoadsChunk x, jobChunkReserved x, jobActive x, jobScratch x) `shouldBe` (True, chunk, 404 + chunk, 332 + chunk)
    residentOf m1 `shouldBe` (0, 404 + 400)
    stagingOf m1 `shouldBe` (64 + 160, 332 + 400)
    (m2, dispatched) ← stepOk m1 Dispatch
    reportDecision dispatched `shouldBe` Dispatched j (a1, r0) c0 True
    (m3, done) ← stepOk m2 (JobCompleted j oneCellCost 123)
    reportDecision done `shouldBe` Published j [owner 1] [] []
    chunkOf m3 r0 `shouldBe` Just 123
    residentOf m3 `shouldBe` (338 + 123, 0)
    stagingOf m3 `shouldBe` (64 + 160, 0)

  it "lets two jobs load one chunk at once and charges it once, at the first bytes reported" $ do
    m0 ← opened roomy
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    (m2, b) ← stepOk m1 (ask 2 r0 c1)
    j1 ← onlyJob a
    j2 ← onlyJob b
    forM_ [j1, j2] $ \j → do
      x ← jobInfo m2 j
      (jobLoadsChunk x, jobChunkReserved x) `shouldBe` (True, chunk)
    (m3, d1) ← stepOk m2 Dispatch
    (m4, d2) ← stepOk m3 Dispatch
    sort [(j, loads) | Dispatched j _ _ loads ← map reportDecision [d1, d2]] `shouldBe` sort [(j1, True), (j2, True)]
    (m5, p1) ← complete m4 j1 150
    reportDecision p1 `shouldBe` Published j1 [owner 1] [] []
    chunkOf m5 r0 `shouldBe` Just 150
    x2 ← jobInfo m5 j2
    (jobChunkReserved x2, jobScratch x2) `shouldBe` (0, 332 + chunk)
    (m6, p2) ← complete m5 j2 170
    reportDecision p2 `shouldBe` Published j2 [owner 2] [] []
    chunkOf m6 r0 `shouldBe` Just 150
    modelJobs m6 `shouldBe` []
    (snd (residentOf m6), snd (stagingOf m6)) `shouldBe` (0, 0)

  it "dispatches a second chunk job after the chunk is held as not to load it, and returns its staging at completion" $ do
    m0 ← opened (chunky (\s → s {specLoadJobs = 1}))
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    (m2, b) ← stepOk m1 (ask 2 r0 c1)
    j1 ← onlyJob a
    j2 ← onlyJob b
    m3 ← dispatchUntil m2 j1
    (m4, _) ← complete m3 j1 150
    (m5, d) ← stepOk m4 Dispatch
    reportDecision d `shouldBe` Dispatched j2 (a1, r0) c1 False
    x2 ← jobInfo m5 j2
    jobScratch x2 `shouldBe` 332 + chunk
    (m6, _) ← complete m5 j2 0
    snd (stagingOf m6) `shouldBe` 0

  it "creates one job to load the chunk and no cell when the cells are resident, and lets a third caller share it" $ do
    m0 ← opened roomy
    m1 ← loaded m0 (plain 1 r0 c0) 0
    (m2, b) ← stepOk m1 (ask 2 r0 c0)
    j ← onlyJob b
    x ← jobInfo m2 j
    (coverageIsEmpty (jobCoverage x), jobLoadsChunk x, jobActive x, jobScratch x) `shouldBe` (True, True, chunk, 256 + chunk)
    (snd (residentOf m2), snd (stagingOf m2)) `shouldBe` (400, 256 + 400)
    (m3, c) ← stepOk m2 (ask 3 r0 c0)
    (jobsOf c, admissionShared (admission c)) `shouldBe` ([], [r0])
    snd (residentOf m3) `shouldBe` 400
    m4 ← dispatchUntil m3 j
    (m5, done) ← stepOk m4 (JobCompleted j (Cost 0 0 0) 90)
    decisionOwners (reportDecision done) `shouldBe` [owner 2, owner 3]
    chunkOf m5 r0 `shouldBe` Just 90
    -- A caller that asks for the chunk and no cell of a fresh region is reported the same way.
    (m6, e) ← stepOk m5 (ask 4 r1 (coverageDifference c0 c0))
    jChunk ← onlyJob e
    m7 ← dispatchUntil m6 jChunk
    (_, chunkDone) ← stepOk m7 (JobCompleted jChunk (Cost 0 0 0) 90)
    decisionOwners (reportDecision chunkDone) `shouldBe` [owner 4]

  it "drops a waiting chunk job another job's chunk serves, and leaves its victim's bytes to no job" $ do
    -- Resident bank 2,236. Two unreferenced one-cell regions (338 each), a third kept by
    -- request 3, and request 4's two queued two-cell jobs (1,104) leave 118 free.
    m0 ← opened tight
    m1 ← loadedAndWithdrawn m0 1 (plain 1 r1 c0) 0
    m2 ← loadedAndWithdrawn m1 2 (plain 2 r2 c0) 0
    m3 ← loaded m2 (plain 3 r0 c0) 0
    (m4, _) ← stepOk m3 (query 4 [demand r3 both, demand r4 both])
    residentOf m4 `shouldBe` (3 * 338, 1104)
    -- The chunk alone needs 400: 282 short, so the older region goes.
    (m5, waiting) ← stepOk m4 (ask 5 r0 c0)
    j5 ← onlyJob waiting
    admissionVictims (admission waiting) `shouldBe` [(a1, r1)]
    fmap jobPhase (jobInfo m5 j5) `shouldReturn` JobWaiting
    (m6, _) ← withdraw m5 4
    (m7, other) ← stepOk m6 (ask 6 r0 c1)
    j6 ← onlyJob other
    admissionVictims (admission other) `shouldBe` []
    m8 ← dispatchUntil m7 j6
    (m9, done) ← complete m8 j6 200
    case reportDecision done of
      Published j owners gone cancelling → (j, sort owners, gone, cancelling) `shouldBe` (j6, [owner 5, owner 6], [j5], [])
      other' → expectationFailure (show other')
    reportFunded done `shouldBe` []
    modelJobs m9 `shouldBe` []
    snd (stagingOf m9) `shouldBe` 0
    (m10, freed) ← stepOk m9 (VictimReleased a1 r1)
    reportDecision freed `shouldBe` VictimFreed
    reportFunded freed `shouldBe` []
    fst (residentOf m10) `shouldBe` fst (residentOf m9) - 338
    snd (residentOf m10) `shouldBe` 0

  it "funds a job waiting for its chunk reservation when another job makes the chunk held" $ do
    -- An unreferenced two-cell region (420) and request 4's queued jobs (1,104) leave 712
    -- free of 2,236: room for the cell (404) and not its chunk, 92 short.
    m0 ← opened tight
    m1 ← loadedAndWithdrawn m0 1 (plain 1 r1 both) 0
    (m2, _) ← stepOk m1 (query 4 [demand r3 both, demand r4 both])
    (m3, waiting) ← stepOk m2 (ask 5 r0 c0)
    j5 ← onlyJob waiting
    admissionVictims (admission waiting) `shouldBe` [(a1, r1)]
    fmap jobPhase (jobInfo m3 j5) `shouldReturn` JobWaiting
    (m4, _) ← withdraw m3 4
    (m5, other) ← stepOk m4 (ask 6 r0 c1)
    j6 ← onlyJob other
    m6 ← dispatchUntil m5 j6
    (m7, done) ← complete m6 j6 200
    reportDecision done `shouldBe` Published j6 [owner 6] [] []
    reportFunded done `shouldBe` [j5]
    x5 ← jobInfo m7 j5
    (jobPhase x5, jobDeferred x5, jobChunkReserved x5) `shouldBe` (JobQueued, 0, 0)
    (m8, d) ← stepOk m7 Dispatch
    reportDecision d `shouldBe` Dispatched j5 (a1, r0) c0 False
    (m9, p) ← complete m8 j5 0
    reportDecision p `shouldBe` Published j5 [owner 5] [] []
    (m10, _) ← stepOk m9 (VictimReleased a1 r1)
    modelJobs m10 `shouldBe` []
    snd (residentOf m10) `shouldBe` 0

  it "cancels a running chunk job another job's chunk serves, returning its staging and slot at acknowledgement" $ do
    m0 ← opened roomy
    m1 ← loaded m0 (plain 1 r0 c0) 0
    (m2, b) ← stepOk m1 (ask 2 r0 c0)
    j2 ← onlyJob b
    m3 ← dispatchUntil m2 j2
    (m4, c) ← stepOk m3 (ask 3 r0 c1)
    j3 ← onlyJob c
    m5 ← dispatchUntil m4 j3
    (m6, done) ← complete m5 j3 200
    case reportDecision done of
      Published j owners gone cancelling → (j, sort owners, gone, cancelling) `shouldBe` (j3, [owner 2, owner 3], [], [j2])
      other → expectationFailure (show other)
    x2 ← jobInfo m6 j2
    (jobPhase x2, jobActive x2, jobScratch x2) `shouldBe` (JobCancellingPhase, 0, 256 + chunk)
    slotInUse m6 LoadJobSlot `shouldBe` 1
    (m7, _) ← stepOk m6 (JobAcknowledged j2)
    snd (stagingOf m7) `shouldBe` 0
    slotInUse m7 LoadJobSlot `shouldBe` 0

  it "lets a caller that asks for no chunk share a chunk job, which stays for it when the first caller withdraws" $ do
    m0 ← opened roomy
    (m1, a) ← stepOk m0 (ask 1 r0 both)
    j ← onlyJob a
    (m2, b) ← stepOk m1 (plain 2 r0 c0)
    jobsOf b `shouldBe` []
    snd (residentOf m2) `shouldBe` snd (residentOf m1)
    -- Both are reported by the shared completion.
    m3 ← dispatchUntil m2 j
    (_, done) ← complete m3 j 100
    decisionOwners (reportDecision done) `shouldBe` [owner 1, owner 2]
    -- Or the first withdraws first: the job stays and the second is still served.
    (m4, _) ← withdraw m2 1
    map jobId (modelJobs m4) `shouldBe` [j]
    m5 ← dispatchUntil m4 j
    (_, served) ← complete m5 j 100
    decisionOwners (reportDecision served) `shouldBe` [owner 2]

  it "serves a caller that asks for no chunk from a job waiting for its chunk only once the victim is released" $ do
    m0 ← opened tight
    m1 ← loadedAndWithdrawn m0 1 (plain 1 r1 both) 0
    (m2, _) ← stepOk m1 (query 4 [demand r3 both, demand r4 both])
    (m3, waiting) ← stepOk m2 (ask 5 r0 c0)
    j5 ← onlyJob waiting
    fmap jobPhase (jobInfo m3 j5) `shouldReturn` JobWaiting
    (m4, b) ← stepOk m3 (plain 6 r0 c0)
    jobsOf b `shouldBe` []
    residentOf m4 `shouldBe` residentOf m3
    (m5, _) ← stepOk m4 Dispatch
    fmap jobPhase (jobInfo m5 j5) `shouldReturn` JobWaiting
    (m6, freed) ← stepOk m5 (VictimReleased a1 r1)
    reportFunded freed `shouldBe` [j5]
    m7 ← dispatchUntil m6 j5
    (_, done) ← complete m7 j5 200
    decisionOwners (reportDecision done) `shouldBe` [owner 5, owner 6]

  it "creates no job for a held chunk, and a chunk job for the same demand once the chunk is released" $ do
    -- Request 1 keeps the cell; the chunk, once its asker has gone, nothing keeps.
    m0 ← opened tight
    m1 ← loaded m0 (plain 1 r0 c0) 0
    m2 ← loadedAndWithdrawn m1 2 (ask 2 r0 c0) 400
    (m3, again) ← stepOk m2 (ask 3 r0 c0)
    jobsOf again `shouldBe` []
    (m4, _) ← withdraw m3 3
    -- 738 resident and 956 queued leave 542 free; a one-cell job of 404 more is short
    -- 266 only after another of 552: the chunk goes alone.
    (m5, _) ← stepOk m4 (query 4 [demand r3 both, demand r4 c0])
    (m6, short) ← stepOk m5 (plain 5 r5 both)
    (admissionVictims (admission short), admissionChunkVictims (admission short)) `shouldBe` ([], [(a1, r0)])
    (m7, _) ← stepOk m6 (VictimReleased a1 r0)
    chunkOf m7 r0 `shouldBe` Nothing
    (m8, _) ← withdraw m7 4
    (m9, reload) ← stepOk m8 (ask 6 r0 c0)
    (admissionVictims (admission reload), admissionChunkVictims (admission reload)) `shouldBe` ([], [])
    j ← onlyJob reload
    x ← jobInfo m9 j
    (coverageIsEmpty (jobCoverage x), jobLoadsChunk x) `shouldBe` (True, True)

-- ---------------------------------------------------------------------------

releaseExamples ∷ Spec
releaseExamples = describe "failures, refused reports and commits" $ do
  it "drops only the callers a failed chunk job served" $ do
    m0 ← opened roomy
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    (m2, b) ← stepOk m1 (ask 2 r0 c1)
    j1 ← onlyJob a
    j2 ← onlyJob b
    m3 ← dispatchUntil m2 j1
    x2 ← jobInfo m3 j2
    (m4, failed) ← stepOk m3 (JobFailed j1)
    reportDecision failed `shouldBe` JobFailedFor j1 [owner 1] [] []
    jobInfo m4 j2 `shouldReturn` x2
    [i | i ← modelInterests m4, interestOwner i == owner 2] `shouldBe` [i | i ← modelInterests m3, interestOwner i == owner 2]
    -- A caller waiting only for the chunk is dropped with the one job that loads it.
    m5 ← loaded m4 (plain 3 r1 c0) 0
    (m6, c) ← stepOk m5 (ask 4 r1 c0)
    j4 ← onlyJob c
    m7 ← dispatchUntil m6 j4
    (_, failed4) ← stepOk m7 (JobFailed j4)
    reportDecision failed4 `shouldBe` JobFailedFor j4 [owner 4] [] []

  it "refuses a chunk report above the chunk figure, and an empty one that would make the chunk held" $ do
    m0 ← opened roomy
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    j ← onlyJob a
    m2 ← dispatchUntil m1 j
    stepRefused m2 (JobCompleted j oneCellCost (chunk + 1)) `shouldReturn` ContractFailure (ChunkExceedsLimit (chunk + 1) chunk)
    stepRefused m2 (JobCompleted j oneCellCost 0) `shouldReturn` ContractFailure (ChunkReportedEmpty j)

  it "discards an over-limit report of a cancelled or superseded chunk job, returning everything it held" $ do
    m0 ← opened roomy
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    j ← onlyJob a
    m2 ← dispatchUntil m1 j
    (m3, _) ← withdraw m2 1
    (m4, late) ← stepOk m3 (JobCompleted j oneCellCost (chunk + 1))
    reportDecision late `shouldBe` Discarded j
    slotInUse m4 LoadJobSlot `shouldBe` 0
    ledgersOf m4 `shouldBe` Ledgers (0, 0) (0, 0) (0, 0)
    modelRegions m4 `shouldBe` []
    -- Superseded by a removal's commit in its region.
    (m5, b) ← stepOk m0 (ask 2 r0 c0)
    j2 ← onlyJob b
    m6 ← dispatchUntil m5 j2
    m7 ← loaded m6 (SubmitRemoval (RequestId 3) a1 rev0 (tileAt 1 0 0) False) 0
    (m8, committed) ← stepOk m7 (RemovalCommitted (RequestId 3) (Revision 1) 72 0)
    reportDecision committed `shouldBe` Committed (Revision 1) 0 [owner 2] [] [j2]
    (m9, superseded) ← stepOk m8 (JobCompleted j2 oneCellCost (chunk + 1))
    reportDecision superseded `shouldBe` Discarded j2
    slotInUse m9 LoadJobSlot `shouldBe` 0
    (snd (residentOf m9), snd (stagingOf m9)) `shouldBe` (0, 0)
    chunkOf m9 r0 `shouldBe` Nothing

  it "keeps a held chunk through a commit, and makes none held from a job the commit superseded" $ do
    m0 ← opened roomy
    m1 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 250
    m2 ← loaded m1 (SubmitRemoval (RequestId 2) a1 rev0 (tileAt 1 0 0) False) 0
    (m3, _) ← stepOk m2 (RemovalCommitted (RequestId 2) (Revision 1) 72 0)
    chunkOf m3 r0 `shouldBe` Just 250
    -- A running chunk job in another region.
    (m4, b) ← stepOk m3 (SubmitQuery (RequestId 3) a1 (Revision 1) [chunkDemand r1 c0])
    j3 ← onlyJob b
    m5 ← dispatchUntil m4 j3
    m6 ← loaded m5 (SubmitRemoval (RequestId 4) a1 (Revision 1) (tileAt 17 0 0) False) 0
    (m7, committed) ← stepOk m6 (RemovalCommitted (RequestId 4) (Revision 2) 72 0)
    reportDecision committed `shouldBe` Committed (Revision 2) 0 [owner 3] [] [j3]
    (m8, late) ← complete m7 j3 300
    reportDecision late `shouldBe` Discarded j3
    chunkOf m8 r1 `shouldBe` Nothing
    chunkOf m8 r0 `shouldBe` Just 250

  it "supersedes a shared chunk job its asker left, reporting the caller that remains" $ do
    m0 ← opened roomy
    -- The cell the removal takes is resident already, so it needs no job.
    m1 ← loadedAndWithdrawn m0 1 (plain 1 r0 c1) 0
    (m2, a) ← stepOk m1 (ask 2 r0 c0)
    j ← onlyJob a
    (m3, _) ← stepOk m2 (plain 3 r0 c0)
    (m4, _) ← withdraw m3 2
    (m5, removal) ← stepOk m4 (SubmitRemoval (RequestId 4) a1 rev0 (tileAt 1 0 0) False)
    jobsOf removal `shouldBe` []
    (m6, committed) ← stepOk m5 (RemovalCommitted (RequestId 4) (Revision 1) 72 0)
    reportDecision committed `shouldBe` Committed (Revision 1) 0 [owner 3] [j] []
    modelJobs m6 `shouldBe` []

-- ---------------------------------------------------------------------------

victimExamples ∷ Spec
victimExamples = describe "chunks as victims" $ do
  it "takes a region with its chunk, a chunk alone where its detail is kept, and no chunk that is kept" $ do
    -- One hold region: the resident minimum is 2,236 + 422. Five one-cell regions with
    -- chunks of 400 (738 each) and two queued one-cell jobs (148 each) occupy 3,986 of 4,486.
    m0 ← opened (chunky (\s → s {specHoldRegions = 1, specResidentBytes = 4486}))
    -- Nothing keeps r0; r1 is pinned; r2's only interest and job ask for no chunk;
    -- r3's live job asks for it; an explicit request that asked keeps r4's.
    m1 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 400
    m2 ← loadedAndWithdrawn m1 2 (ask 2 r1 c0) 400
    (m3, _) ← stepOk m2 (AcquireHold (HoldId 1) a1 (Pin v1) [r1])
    m4 ← loaded m3 (ask 9 r4 c0) 400
    m5 ← loadedAndWithdrawn m4 6 (ask 6 r3 c0) 400
    m6 ← loadedAndWithdrawn m5 3 (ask 3 r2 c0) 400
    (m7, _) ← stepOk m6 (plain 4 r2 both)
    (m8, _) ← stepOk m7 (ask 7 r3 c1)
    (m9, _) ← stepOk m8 (plain 8 r3 c1)
    (m10, _) ← withdraw m9 7
    residentOf m10 `shouldBe` (5 * 738, 2 * 148)
    -- Two fresh regions and their chunks need 1,904: 1,404 short. Only all three
    -- candidates together cover it: r0 whole (738) and the chunks of r1 and r2.
    (m11, short) ← stepOk m10 (query 10 [chunkDemand r5 both, chunkDemand r6 both])
    let adm = admission short
    (admissionVictims adm, sort (admissionChunkVictims adm), admissionDeferred adm) `shouldBe` ([(a1, r0)], [(a1, r1), (a1, r2)], 1404)
    m12 ← stepsOk m11 [VictimReleased a1 r0, VictimReleased a1 r1]
    (m13, _) ← stepOk m12 (VictimReleased a1 r2)
    fundedAll m13 (jobsOf short)
    sort [(regionCoord r, regionBytes r, regionChunkBytes r) | r ← modelRegions m13]
      `shouldBe` [(r1, 338, Nothing), (r2, 338, Nothing), (r3, 338, Just 400), (r4, 338, Just 400)]
    map (\(h, _, _, _) → h) (modelHolds m13) `shouldBe` [HoldId 1]
    -- Nothing else can be taken.
    (_, nothing) ← case step m13 (plain 11 (reg 7 0 0) c0) of
      (m', Left refusal) → pure (m', refusal)
      (_, Right report) → expectationFailure (show report) >> fail "accepted"
    nothing `shouldSatisfy` \case
      Busy (NoEligibleEviction {}) → True
      _ → False

  it "keeps a chunk a view-shared asking job keeps, counts it for the camera, and takes it alone once the job has ended" $ do
    -- Camera on, resident bank at its minimum, 3,354: 1,118 of camera share.
    m0 ← opened (chunky (\s → s {specCameraRegions = 64, specResidentBytes = 3354}))
    m1 ← loaded m0 (plain 1 r1 both) 0
    (m2, a) ← stepOk m1 (ask 2 r0 c0)
    j2 ← onlyJob a
    (m3, _) ← stepOk m2 (SetCameraDemand v1 a1 [demand r0 c0])
    fmap jobCamera (jobInfo m3 j2) `shouldReturn` True
    (m4, b) ← stepOk m3 (ask 3 r0 c1)
    j3 ← onlyJob b
    m5 ← dispatchUntil m4 j2
    m6 ← dispatchUntil m5 j3
    (m7, _) ← complete m6 j3 400
    -- An explicit request keeps the region's detail (the view's interest does not), and
    -- asks for no chunk.
    (m7', _) ← stepOk m7 (plain 6 r0 c1)
    (m7'', _) ← stepOk m7' (plain 5 r2 c0)
    (m8, _) ← withdraw m7'' 3
    -- 420 + 338 + 400 occupied, request 5's 404 and job 2's 148 (r0 has detail, so it returned
    -- the region's record) leave 1,644 free; two fresh regions and their chunks need 1,904, and
    -- only the chunk the shared job keeps would cover the rest.
    stepRefused m8 (query 4 [chunkDemand r5 both, chunkDemand r6 both]) >>= (`shouldSatisfy` \case
      Busy (NoEligibleEviction {}) → True
      _ → False)
    cameraChunkBytes (modelCameraCount m8) `shouldBe` 400
    (m9, _) ← complete m8 j2 0
    (m10, _) ← withdraw m9 2
    -- r0 at 420 and its chunk, r1 at 420 and request 5's 404 leave 1,710 free.
    (_, taken) ← stepOk m10 (query 4 [chunkDemand r5 both, chunkDemand r6 both])
    (admissionVictims (admission taken), admissionChunkVictims (admission taken)) `shouldBe` ([], [(a1, r0)])

  it "funds a replacement from a chunk of one of its own regions, which goes alone" $ do
    -- Extent 4 x 2 x 25, one region a query, chunk figure 18,008, the camera and holds
    -- off: the resident minimum is 36,432.
    let s0 =
          baseSpec
            { specExtentX = 4
            , specExtentY = 2
            , specExtentZ = 25
            , specQueryRegions = 1
            , specChunkBytes = 18008
            , specResidentBytes = 36432
            , specStagingBytes = 100000
            }
        s = s0 {specStagingBytes = minimumBytes s0 StagingBank}
    minimumBytes s ResidentBank `shouldBe` 36432
    limits ← mk s
    m0 ← opened limits
    -- Each region is left with a chunk of 18,008 and no detail: 416 bytes are free.
    let chunkOnly m (rid, r) = do
          (ma, a) ← stepOk m (plain rid r c0)
          (mb, b) ← stepOk ma (ask (rid + 1) r c0)
          jCell ← onlyJob a
          jChunk ← onlyJob b
          mc ← dispatchUntil mb jChunk >>= (`dispatchUntil` jCell)
          (md, _) ← stepOk mc (JobCompleted jChunk (Cost 0 0 0) 18008)
          (me, _) ← withdraw md rid
          (mf, _) ← withdraw me (rid + 1)
          fst <$> stepOk mf (JobAcknowledged jCell)
    m1 ← chunkOnly m0 (1, r0)
    m2 ← chunkOnly m1 (3, r1)
    residentOf m2 `shouldBe` (2 * 18008, 0)
    -- Two one-cell jobs in regions with no detail and two segments' growth: 2 x 404 + 2 x 66 = 940.
    (m3, short) ← stepOk m2 (SubmitReplacement (RequestId 5) a1 rev0 [(tileAt 0 0 0, False), (tileAt 16 0 0, False)])
    let adm = admission short
    (admissionVictims adm, admissionDeferred adm) `shouldBe` ([], 524)
    case admissionChunkVictims adm of
      [(_, r)] → do
        r `shouldSatisfy` (`elem` [r0, r1])
        (m4, _) ← stepOk m3 (VictimReleased a1 r)
        fundedAll m4 (jobsOf short)
        m5 ← drain m4
        (_, committed) ← stepOk m5 (ReplacementCommitted (RequestId 5) (Revision 1) 0 [(r0, 0), (r1, 0)])
        reportDecision committed `shouldSatisfy` \case
          Committed (Revision 1) _ _ _ _ → True
          _ → False
      other → expectationFailure ("expected one chunk victim, got " <> show other)

  it "does not take the chunk a query names and asks for, and takes it alone, before a newer region, when the query does not ask" $ do
    m0 ← opened tight
    -- r0's chunk is older than r1's two cells (420), and nothing but the query keeps either.
    m1 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 400
    m2 ← loadedAndWithdrawn m1 2 (plain 2 r1 both) 0
    (m3, _) ← stepOk m2 (query 3 [demand r3 both, demand r4 c0])
    residentOf m3 `shouldBe` (738 + 420, 552 + 404)
    (_, accepted) ← stepOk m3 (query 4 [chunkDemand r0 c0, demand r5 c0])
    let adm = admission accepted
    (admissionVictims adm, admissionChunkVictims adm, map snd (admissionJobs adm)) `shouldBe` ([(a1, r1)], [], [r5])
    -- Naming r0 without asking leaves its chunk unkept: either it or r1 would cover the
    -- 282 short, and the older goes.
    (_, older) ← stepOk m3 (query 4 [demand r0 c0, demand r5 c0])
    (admissionVictims (admission older), admissionChunkVictims (admission older)) `shouldBe` ([], [(a1, r0)])

  it "lists a region with a chunk and no detail, charges it the chunk alone, and takes it as a victim" $ do
    m0 ← opened tight
    (m1, a) ← stepOk m0 (plain 1 r0 c0)
    (m2, b) ← stepOk m1 (ask 2 r0 c0)
    jCell ← onlyJob a
    jChunk ← onlyJob b
    m3 ← dispatchUntil m2 jChunk >>= (`dispatchUntil` jCell)
    (m4, _) ← stepOk m3 (JobCompleted jChunk (Cost 0 0 0) 400)
    (m5, _) ← withdraw m4 1
    (m6, _) ← withdraw m5 2
    (m7, _) ← stepOk m6 (JobAcknowledged jCell)
    x ← regionInfo m7 r0
    (coverageIsEmpty (regionCoverage x), regionBytes x, regionChunkBytes x) `shouldBe` (True, 0, Just 400)
    fst (residentOf m7) `shouldBe` 400
    -- 400 occupied and 1,104 queued leave 732 of 2,236; a region and its chunk need 952.
    (m8, _) ← stepOk m7 (query 3 [demand r3 both, demand r4 both])
    (m9, short) ← stepOk m8 (ask 4 r5 both)
    (admissionVictims (admission short), admissionChunkVictims (admission short)) `shouldBe` ([], [(a1, r0)])
    j ← onlyJob short
    (m10, _) ← stepOk m9 (VictimReleased a1 r0)
    [regionCoord r | r ← modelRegions m10] `shouldBe` []
    fst (residentOf m10) `shouldBe` 0
    x' ← jobInfo m10 j
    (jobActive x', jobDeferred x') `shouldBe` (552 + 400, 0)

  it "lets an edit's region release its chunk alone while its detail stays in use, refusing an asking demand meanwhile" $ do
    -- One hold region: a resident bank of 2,658, its minimum.
    m0 ← opened (chunky (\s → s {specHoldRegions = 1, specResidentBytes = 2658}))
    m1 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 400
    (m2, _) ← stepOk m1 (SubmitRemoval (RequestId 2) a1 rev0 (tileAt 0 0 0) False)
    (m3, _) ← stepOk m2 (query 3 [demand r3 both, demand r4 both])
    -- 738 + 66 + 1,104 leave 750; a region and its chunk need 952.
    (m4, short) ← stepOk m3 (ask 6 r5 both)
    (admissionVictims (admission short), admissionChunkVictims (admission short)) `shouldBe` ([], [(a1, r0)])
    (m5, _) ← withdraw m4 3
    (m6, cells) ← stepOk m5 (plain 4 r0 c1)
    (admissionVictims (admission cells), admissionChunkVictims (admission cells)) `shouldBe` ([], [])
    j4 ← onlyJob cells
    m7 ← dispatchUntil m6 j4
    (m8, _) ← complete m7 j4 0
    (m9, held) ← stepOk m8 (AcquireHold (HoldId 1) a1 Borrow [r0])
    reportDecision held `shouldBe` HoldAcquired
    (m10, committed) ← stepOk m9 (RemovalCommitted (RequestId 2) (Revision 1) 72 0)
    reportDecision committed `shouldSatisfy` \case
      Committed (Revision 1) _ _ _ _ → True
      _ → False
    stepRefused m10 (queryAt (Revision 1) 5 [chunkDemand r0 c1]) `shouldReturn` Busy (ChunkEvicting r0)
    (m11, _) ← stepOk m10 (VictimReleased a1 r0)
    (m12, reload) ← stepOk m11 (queryAt (Revision 1) 5 [chunkDemand r0 c1])
    j5 ← onlyJob reload
    fmap jobLoadsChunk (jobInfo m12 j5) `shouldReturn` True

-- ---------------------------------------------------------------------------

-- | A removal of one cell, and a replacement of these, that ask for their regions' chunks.
removalAsking ∷ Integer → TileCoord → Event
removalAsking rid tile = SubmitRemoval (RequestId (fromInteger rid)) a1 rev0 tile True

replacementAsking ∷ Integer → [TileCoord] → Event
replacementAsking rid tiles = SubmitReplacement (RequestId (fromInteger rid)) a1 rev0 [(t, True) | t ← tiles]

editExamples ∷ Spec
editExamples = describe "edits that ask for their chunks" $ do
  it "loads a removal's chunk as a query's, keeps it from an admission that needs the room, and commits with it held" $ do
    m0 ← opened tight
    (asQuery, q) ← stepOk m0 (ask 1 r0 c0)
    queried ← onlyJob q >>= jobInfo asQuery
    (m1, a) ← stepOk m0 (removalAsking 1 (tileAt 0 0 0))
    j ← onlyJob a
    x ← jobInfo m1 j
    x `shouldBe` queried
    (jobLoadsChunk x, jobActive x, jobScratch x) `shouldBe` (True, 404 + 400, 332 + 400)
    -- Beside the job: the segment's growth, the retained growth, the command and the interest, and the staging.
    ledgersOf m1 `shouldBe` Ledgers (0, 804 + 66) (0, 72) (160 + 64, 732 + 576)
    m2 ← dispatchUntil m1 j
    (m3, _) ← complete m2 j 250
    chunkOf m3 r0 `shouldBe` Just 250
    -- r0 is older than r1, and 654 + 420 of 2,236 are in use: 1,356 more are 194 short.
    m4 ← loadedAndWithdrawn m3 2 (plain 2 r1 both) 0
    (m5, short) ← stepOk m4 (query 3 [chunkDemand r2 both, demand r3 c0])
    (admissionVictims (admission short), admissionChunkVictims (admission short)) `shouldBe` ([(a1, r1)], [])
    (m6, _) ← stepOk m5 (RemovalCommitted (RequestId 1) (Revision 1) 72 0)
    chunkOf m6 r0 `shouldBe` Just 250
    fst (residentOf m6) `shouldBe` 338 + 250 + 420

  it "loads only the chunk for a removal whose cell is resident, and nothing where the chunk is held" $ do
    m0 ← opened roomy
    m1 ← loadedAndWithdrawn m0 1 (plain 1 r0 c0) 0
    (m2, a) ← stepOk m1 (removalAsking 2 (tileAt 0 0 0))
    x ← onlyJob a >>= jobInfo m2
    (coverageIsEmpty (jobCoverage x), jobLoadsChunk x, jobActive x) `shouldBe` (True, True, 400)
    m3 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 250
    (_, held) ← stepOk m3 (removalAsking 2 (tileAt 0 0 0))
    (admissionJobs (admission held), admissionShared (admission held)) `shouldBe` ([], [r0])

  it "admits a replacement in two regions with both chunks or not at all, and commits it only when both are held" $ do
    -- Four regions a query, so that the reserves hold two asking cells; the resident bank at its minimum, 4 x 1,118.
    limits ← mk (chunkySpec (\s → s {specQueryRegions = 4, specResidentBytes = 4472}))
    m0 ← opened limits
    let tiles = [tileAt 0 0 0, tileAt 16 0 0]
    -- 1,464 free: two one-cell jobs and two segments' growth need 940, one chunk 1,340 and two chunks 1,740.
    (m1, _) ← stepOk m0 (query 1 [chunkDemand r2 both, chunkDemand r3 both, demand r4 both, demand r5 both])
    stepRefused m1 (replacementAsking 2 tiles) >>= (`shouldSatisfy` \case
      Busy (NoEligibleEviction 276 0 _) → True
      _ → False)
    -- Asking in r0 alone, it fits, and its commit needs no chunk of r1.
    (one1, _) ← stepOk m1 (SubmitReplacement (RequestId 2) a1 rev0 (zip tiles [True, False]))
    one2 ← withdraw one1 1 >>= drain . fst
    (one3, _) ← stepOk one2 (ReplacementCommitted (RequestId 2) (Revision 1) 144 [(r0, 0), (r1, 0)])
    (chunkOf one3 r0, chunkOf one3 r1) `shouldBe` (Just 1, Nothing)
    (m2, _) ← withdraw m1 1
    (m3, both2) ← stepOk m2 (replacementAsking 2 tiles)
    map snd (admissionJobs (admission both2)) `shouldBe` [r0, r1]
    map jobLoadsChunk (modelJobs m3) `shouldBe` [True, True]
    residentOf m3 `shouldBe` (0, 1740)
    -- Both cells resident and r0's chunk held: the one job loads r1's chunk and no cell.
    m4 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 250
    m5 ← loadedAndWithdrawn m4 2 (plain 2 r1 c0) 0
    (m6, a) ← stepOk m5 (replacementAsking 3 tiles)
    j ← onlyJob a
    x ← jobInfo m6 j
    (jobRegion x, coverageIsEmpty (jobCoverage x), jobLoadsChunk x) `shouldBe` (r1, True, True)
    [(requestResidentActive r, requestResidentDeferred r) | r ← modelRequests m6] `shouldBe` [(132, 0)]
    m7 ← dispatchUntil m6 j
    let commit = ReplacementCommitted (RequestId 3) (Revision 1) 144 [(r0, 0), (r1, 0)]
    stepRefused m7 commit `shouldReturn` ContractFailure (EditBeforeResident (RequestId 3))
    -- Should the job fail, the edit's interest in r1 is gone and the commit still needs the chunk it asked for.
    (f1, failed) ← stepOk m7 (JobFailed j)
    reportDecision failed `shouldBe` JobFailedFor j [owner 3] [] []
    stepRefused f1 commit `shouldReturn` ContractFailure (EditBeforeResident (RequestId 3))
    (f2, _) ← withdraw f1 3
    ledgersOf f2 `shouldBe` Ledgers (2 * 338 + 250, 0) (0, 0) (0, 0)
    -- Another request makes that chunk held, which is enough for the commit. Nothing keeps it now: four fresh regions
    -- need 3,408 of the 3,114 free, the chunk goes alone, and while it goes the commit is refused again.
    g1 ← loadedAndWithdrawn f1 4 (ask 4 r1 c0) 300
    (g2, _) ← stepOk g1 (plain 5 r1 c0)
    _ ← stepOk g2 commit
    (g3, short) ← stepOk g2 (query 6 [chunkDemand r2 both, chunkDemand r3 both, chunkDemand r4 both, demand r5 both])
    (admissionVictims (admission short), admissionChunkVictims (admission short)) `shouldBe` ([], [(a1, r1)])
    stepRefused g3 commit `shouldReturn` ContractFailure (EditBeforeResident (RequestId 3))
    -- Should it complete, the commit is accepted.
    (m8, _) ← complete m7 j 300
    (m9, committed) ← stepOk m8 commit
    reportDecision committed `shouldBe` Committed (Revision 1) 0 [] [] []
    (chunkOf m9 r0, chunkOf m9 r1) `shouldBe` (Just 250, Just 300)
    residentOf m9 `shouldBe` (2 * 338 + 250 + 300, 0)

  it "asks for a region's chunk once when either of its two cells asks, and refuses a repeated tile whatever its asks" $ do
    limits ← mk (chunkySpec (\s → s {specQueryRegions = 4}))
    m0 ← opened limits
    let replacing x y = SubmitReplacement (RequestId 1) a1 rev0 [(tileAt 0 0 0, x), (y, not x)]
    forM_ [True, False] $ \first → do
      (m1, a) ← stepOk m0 (replacing first (tileAt 1 0 0))
      j ← onlyJob a
      x ← jobInfo m1 j
      (jobCoverage x, jobLoadsChunk x, jobActive x) `shouldBe` (both, True, 552 + 400)
      m2 ← dispatchUntil m1 j
      (m3, _) ← complete m2 j 250
      (m4, _) ← stepOk m3 (ReplacementCommitted (RequestId 1) (Revision 1) 144 [(r0, 0)])
      chunkOf m4 r0 `shouldBe` Just 250
      stepRefused m0 (replacing first (tileAt 0 0 0)) `shouldReturn` Invalid EmptyDemand

  it "demands a region once for the cells of a replacement that lie in it, with its chunk when any of them asks, and takes one growth for each region" $ do
    -- six regions a query: the reserves hold three cells, with their chunks or without
    limits ← mk (chunkySpec (\s → s {specQueryRegions = 6}))
    m0 ← opened limits
    forM_ (permutations [(tileAt 0 0 0, False), (tileAt 16 0 0, False), (tileAt 1 0 0, True)]) $ \cells → do
      (m1, a) ← stepOk m0 (SubmitReplacement (RequestId 1) a1 rev0 cells)
      jobs ← mapM (jobInfo m1) (jobsOf a)
      sort [(jobRegion x, jobCoverage x == both, jobLoadsChunk x) | x ← jobs] `shouldBe` [(r0, True, True), (r1, False, False)]
      m2 ← drain m1
      let commit growths = ReplacementCommitted (RequestId 1) (Revision 1) 216 growths
      forM_ [[(r0, 0)], [(r0, 0), (r0, 0), (r1, 0)], [(r0, 0), (r1, 0), (r2, 0)]] $ \growths →
        stepRefused m2 (commit growths) `shouldReturn` ContractFailure (EditRegionsMismatch (RequestId 1))
      (m3, _) ← stepOk m2 (commit [(r1, 0), (r0, 0)])
      (chunkOf m3 r0, chunkOf m3 r1) `shouldBe` (Just 1, Nothing)

  it "holds three cells in three regions with the largest chunks on the default banks, whichever kind the arena, and gives everything back" $ do
    funded ← either (fail . show) pure (fundExactCorners defaultLimits)
    forM_ [(defaultLimits, OpenArena), (funded, OpenArena), (funded, OpenExactArena)] $ \(limits, open) → do
      m0 ← fst <$> stepOk (newModel limits) (open a1 rev0)
      let regions = [reg 0 0 0, reg 0 1 0, reg 1 0 0]
          commit growths = ReplacementCommitted (RequestId 1) (Revision 1) 216 growths
          whole = commit [(r, 0) | r ← regions]
          nothing = Ledgers (0, 0) (0, 0) (0, 0)
      (m1, a) ← stepOk m0 (replacementAsking 1 [tileAt 15 15 1, tileAt 16 15 1, tileAt 15 16 1])
      sort (map snd (admissionJobs (admission a))) `shouldBe` regions
      fundedAll m1 (jobsOf a)
      withinReserve limits m1
      -- withdrawn before a load starts, it leaves nothing
      withdraw m1 1 >>= (`shouldBe` nothing) . ledgersOf . fst
      m2 ← foldM dispatchUntil m1 (jobsOf a)
      -- two loads complete with the largest chunk there is; without the third nothing commits
      let (missing, others) = splitAt 1 (jobsOf a)
      m3 ← foldM (\m j → fst <$> complete m j (limitChunkBytes limits)) m2 others
      stepRefused m3 whole `shouldReturn` ContractFailure (EditBeforeResident (RequestId 1))
      -- withdrawn then, the edit keeps no reservation once its running load is acknowledged
      (cancelled, _) ← withdraw m3 1
      settled ← foldM (\m j → fst <$> stepOk m (JobAcknowledged j)) cancelled missing
      (snd (residentOf settled), edit (ledgersOf settled), stagingOf settled) `shouldBe` (0, (0, 0), (0, 0))
      -- complete, it commits every cell at one revision, and the arena's retirement releases it all
      m4 ← foldM (\m j → fst <$> complete m j (limitChunkBytes limits)) m3 missing
      (m5, _) ← stepOk m4 whole
      map (chunkOf m5) regions `shouldBe` replicate 3 (Just (limitChunkBytes limits))
      [arenaRevision x | x ← modelArenas m5] `shouldBe` [Revision 1]
      (snd (residentOf m5), edit (ledgersOf m5), stagingOf m5) `shouldBe` (0, (216, 0), (0, 0))
      (m6, retired) ← stepOk m5 (RetireArena a1)
      (reportSettled retired, ledgersOf m6) `shouldBe` ([a1], nothing)

  it "takes three cells in three regions up to the figure whose reserve holds them, and past it refuses them whole from an idle model and takes two" $ do
    let atMinimum s = s {specResidentBytes = minimumBytes s ResidentBank, specStagingBytes = minimumBytes s StagingBank}
        small n = atMinimum baseSpec {specQueryRegions = n}
        whole figure = atMinimum baseSpec {specExtentX = 16, specExtentY = 16, specExtentZ = 32, specChunkBytes = figure}
        tiles = [tileAt 0 0 0, tileAt 16 0 0, tileAt 32 0 0]
        replacing asks n = SubmitReplacement (RequestId 1) a1 rev0 [(t, asks) | t ← take n tiles]
        -- limits that hold three cells, the same one step below, and whether the cells ask for their chunks
        boundary asks holds below = do
          let ceiling' l = if asks then min (limitEditCells l) (limitEditChunkCells l) else limitEditCells l
          enough ← mk holds
          short ← mk below
          (ceiling' enough, ceiling' short) `shouldBe` (3, 2)
          m0 ← opened enough
          (m1, a) ← stepOk m0 (replacing asks 3)
          fundedAll m1 (jobsOf a)
          withinReserve enough m1
          m2 ← drain m1
          (m3, _) ← stepOk m2 (ReplacementCommitted (RequestId 1) (Revision 1) 216 [(r, 0) | r ← [r0, r1, r2]])
          edit (ledgersOf m3) `shouldBe` (216, 0)
          s0 ← opened short
          stepRefused s0 (replacing asks 3) `shouldReturn` Invalid (EditTooLarge 3 2)
          (s1, pair) ← stepOk s0 (replacing asks 2)
          fundedAll s1 (jobsOf pair)
          withinReserve short s1
          pure m1
    -- without chunks: one-cell regions, a staging reserve of 3,552 for eight of them a query and of 3,124 for seven, and three cells
    -- take a command of 224 and 3 x (64 + 332 + 576)
    map (\n → explicitMinimumBytes (small n) StagingBank) [8, 7] `shouldBe` [3552, 3124]
    m ← boundary False (small 8) (small 7)
    uncurry (+) (stagingOf m) `shouldBe` 3140
    -- and an edit bank of 72 for each cell, or one byte less
    _ ← boundary False (small 8) (small 8) {specEditBytes = 215}
    -- with them: whole regions, two a query, so that the edit names more regions than a query may; their staging reserve is 484,160
    -- and two chunks, and three cells need 224, 3 x (576 + 64 + 256 + 128 + 816) and three chunks
    map (\figure → explicitMinimumBytes (whole figure) StagingBank) [0, 478416] `shouldBe` [484160, 484160 + 2 * 478416]
    _ ← boundary True (whole 478416) (whole 478417)
    pure ()

  it "refuses an asking edit of more cells than the limits hold with their chunks, whatever the arena's state" $ do
    let removing = SubmitRemoval (RequestId 1) a1
        cell0 = tileAt 0 0 0
        -- One-cell regions, a chunk figure of 2,048 and banks at their minimum, with this query cap.
        sized n = atMinimum baseSpec {specChunkBytes = 2048, specQueryRegions = n}
        atMinimum s = s {specResidentBytes = minimumBytes s ResidentBank, specStagingBytes = minimumBytes s StagingBank}
        figures l = (limitEditCells l, limitEditChunkCells l)
    limitEditChunkCells tiny `shouldBe` 0
    t0 ← opened tiny
    stepRefused t0 (removing (Revision 7) cell0 True) `shouldReturn` Invalid (ChunksDisabled r0)
    -- One region a query: the reserves hold 2,535 and 2,604 bytes, and one cell with its chunk needs
    -- 339 + 148 + 66 + 2,048 = 2,601 and 160 + 576 + 64 + 332 + 2,048 = 3,180.
    map (explicitMinimumBytes (sized 1)) [ResidentBank, StagingBank] `shouldBe` [2535, 2604]
    one ← mk (sized 1)
    figures one `shouldBe` (1, 0)
    o0 ← opened one
    stepRefused o0 (removing (Revision 7) cell0 True) `shouldReturn` Invalid (EditTooLarge 1 0)
    _ ← stepOk o0 (removing rev0 cell0 False)
    -- The reserves of 'tight' hold one cell with its chunk. The revision is stale, so only the asking edit's own check
    -- can refuse two.
    figures tight `shouldBe` (1, 1)
    g0 ← opened tight
    stepRefused g0 (SubmitReplacement (RequestId 1) a1 (Revision 7) [(cell0, True), (tileAt 16 0 0, True)]) `shouldReturn` Invalid (EditTooLarge 2 1)
    -- Three regions a query: 7,605 and 7,556 hold two cells with their chunks (5,202 and 6,232), while without the
    -- chunk figure the staging reserve is 1,412, short of a two-cell edit's 2,136.
    map (explicitMinimumBytes (sized 3)) [ResidentBank, StagingBank] `shouldBe` [7605, 7556]
    three ← mk (sized 3)
    figures three `shouldBe` (1, 2)
    h0 ← opened three
    forM_ [True, False] $ \asks →
      stepRefused h0 (SubmitReplacement (RequestId 1) a1 rev0 [(cell0, asks), (tileAt 16 0 0, asks)]) `shouldReturn` Invalid (EditTooLarge 2 1)
    -- Whole regions, one a query, and a chunk figure of 150,000: the resident reserve, 871,152, is short of two cells
    -- with their chunks, 2 x (299,264 + 148 + 66 + 150,000) = 898,956, while the staging reserve holds them.
    let whole = atMinimum baseSpec {specChunkBytes = 150000, specQueryRegions = 1, specExtentX = 16, specExtentY = 16, specExtentZ = 32}
    explicitMinimumBytes whole ResidentBank `shouldBe` 871152
    wide ← mk whole
    figures wide `shouldBe` (2, 1)
    -- Every written cell counts, not only those that ask: two cells of one region, one asking.
    w0 ← opened wide
    stepRefused w0 (SubmitReplacement (RequestId 1) a1 rev0 [(cell0, True), (tileAt 1 0 0, False)]) `shouldReturn` Invalid (EditTooLarge 2 1)
    figures defaultLimits `shouldBe` (3, 3)

-- | What an edit alone in a model holds and reserves lies within the reserve camera work and holds leave free.
withinReserve ∷ HasCallStack ⇒ Limits → Model → IO ()
withinReserve limits m = do
  uncurry (+) (residentOf m) `shouldSatisfy` (<= fromIntegral (limitExplicitResidentBytes limits))
  uncurry (+) (stagingOf m) `shouldSatisfy` (<= fromIntegral (limitExplicitStagingBytes limits))

-- | Every job of an admission funded: none waits for a victim.
fundedAll ∷ HasCallStack ⇒ Model → [JobId] → IO ()
fundedAll m js = [(jobPhase j, jobDeferred j) | j ← modelJobs m, jobId j `elem` js] `shouldBe` [(JobQueued, 0) | _ ← js]

-- | Let the owner carry out every job, each storing the least it can.
drain ∷ Model → IO Model
drain m = case [j | j ← modelJobs m, jobPhase j == JobRunningPhase] of
  j : _ → stepOk m (JobCompleted (jobId j) (honestCost m j) (if jobLoadsChunk j then 1 else 0)) >>= drain . fst
  []
    | any ((== JobQueued) . jobPhase) (modelJobs m) → stepOk m Dispatch >>= drain . fst
    | otherwise → pure m

-- ---------------------------------------------------------------------------

cameraExamples ∷ Spec
cameraExamples = describe "camera work" $ do
  forM_ [(True, "shares it and counts it"), (False, "under a share with no room shares nothing and drops it")] $ \(room, how) →
    it ("admits a superseded view's region by the explicit replacement job: " <> how) $ do
      -- Camera on, resident bank at its minimum, 3,354: 1,118 of camera share.
      m0 ← opened (chunky (\s → s {specCameraRegions = 64, specResidentBytes = 3354}))
      (m1, _) ← stepOk m0 (SetCameraDemand v1 a1 [demand r0 c0])
      jView ← onlyJobOf m1
      m2 ← dispatchUntil m1 jView
      m3 ← loaded m2 (SubmitRemoval (RequestId 1) a1 rev0 (tileAt 1 0 0) False) 0
      (m4, committed) ← stepOk m3 (RemovalCommitted (RequestId 1) (Revision 1) 72 0)
      reportDecision committed `shouldBe` Committed (Revision 1) 0 [OwnerView v1] [] [jView]
      map viewPending (modelViews m4) `shouldBe` [[r0]]
      [() | i ← modelInterests m4, interestOwner i == OwnerView v1] `shouldBe` []
      (m5, _) ← stepOk m4 (JobAcknowledged jView)
      -- Another view's two two-cell jobs (1,104) leave the share no room for a one-cell job.
      m6 ← if room then pure m5 else fst <$> stepOk m5 (SetCameraDemand (ViewId 2) a1 [demand r3 both, demand r4 both])
      (m7, explicit) ← stepOk m6 (queryAt (Revision 1) 2 [demand r0 c0])
      j2 ← onlyJob explicit
      (m8, serviced) ← stepOk m7 Service
      let reserved m = cameraReservedBytes (modelCameraCount m)
      x2 ← jobInfo m8 j2
      if room
        then do
          case reportDecision serviced of
            Serviced [(v, adm)] → (v, admissionJobs adm, admissionShared adm) `shouldBe` (v1, [], [r0])
            other → expectationFailure (show other)
          jobCamera x2 `shouldBe` True
          reserved m8 `shouldBe` reserved m6 + jobActive x2
        else do
          reportDecision serviced `shouldBe` Serviced []
          map viewPending [v | v ← modelViews m8, viewId v == v1] `shouldBe` [[r0]]
          reserved m8 `shouldBe` reserved m6
      (m9, withdrawn) ← withdraw m8 2
      reportDecision withdrawn `shouldBe` (if room then Withdrawn [] [] else Withdrawn [j2] [])
      reserved m9 `shouldSatisfy` (<= 1118)
      reserved m9 `shouldBe` (if room then reserved m8 else reserved m6)
      x ← regionInfo m9 r0
      m10 ← stepsOk m9 [BeginHandoff a1 r0 (regionBytes x), HandoffConfirmed a1 r0]
      _ ← stepOk m10 (queryAt (Revision 1) 3 [chunkDemand r5 both, chunkDemand r6 both])
      pure ()

  it "acquires a hold beside a camera job whatever detail explicit work added in the job's region" $ do
    -- Camera on and one hold region: the resident bank 2,236 + 1,200, so a camera share of
    -- 1,200. The held region and the camera job's region each count at their stored maximum
    -- (422), and the camera job its reservation less the record its region now holds (148):
    -- 992, whether explicit work stored a cell of 338 or of 396 beside the job.
    let limits = chunky (\s → s {specCameraRegions = 64, specHoldRegions = 1, specResidentBytes = 3436})
        attempt payload = do
          m0 ← opened limits
          m1 ← loadedAndWithdrawn m0 1 (plain 1 r1 c0) 0
          (m2, _) ← stepOk m1 (SetCameraDemand v1 a1 [demand r0 c0])
          (m3, a) ← stepOk m2 (plain 2 r0 c1)
          j ← onlyJob a
          m4 ← dispatchUntil m3 j
          (m5, _) ← stepOk m4 (JobCompleted j (Cost 0 1 payload) 0)
          chargeCheck m5 `shouldBe` []
          pure (step m5 (AcquireHold (HoldId 1) a1 Borrow [r1]))
    forM_ [60, 2] $ \payload →
      attempt payload >>= \case
        (m, Right report) → do
          reportDecision report `shouldBe` HoldAcquired
          checkModel "hold" m
          modelCameraCount m `shouldBe` CameraCount (2 * 422) 148 0
        (_, Left refusal) → expectationFailure ("refused: " <> show refusal)

  it "leaves held chunks' charges alone under a hold, and counts only the held regions' stored maximum for the camera" $ do
    m0 ← opened (chunky (\s → s {specHoldRegions = 2, specCameraRegions = 64}))
    m1 ← loadedAndWithdrawn m0 1 (ask 1 r0 c0) 300
    m2 ← loadedAndWithdrawn m1 2 (ask 2 r1 c0) 350
    (m3, _) ← stepOk m2 (AcquireHold (HoldId 1) a1 Borrow [r0, r1])
    (chunkOf m3 r0, chunkOf m3 r1) `shouldBe` (Just 300, Just 350)
    residentOf m3 `shouldBe` residentOf m2
    modelCameraCount m3 `shouldBe` CameraCount (2 * 422) 0 0

  forM_ [chunk, 0] $ \figure →
    it ("charges a view the explicit job it shares at its admission, chunk figure " <> show figure) $ do
      -- Holds off and the resident bank at its minimum: a camera share of 422 + 296 + the
      -- figure, room for one shared one-cell job (404 + the figure) and not two.
      let s = chunkySpec (\x → x {specCameraRegions = 64, specChunkBytes = toInteger figure})
      limits ← mk s {specResidentBytes = minimumBytes s ResidentBank}
      let asking = figure > 0
      m0 ← opened limits
      (m1, a) ← stepOk m0 (query 1 [RegionDemand r0 c0 asking, RegionDemand r1 c0 asking])
      let jobs = jobsOf a
      length jobs `shouldBe` 2
      (m2, _) ← stepOk m1 (SetCameraDemand v1 a1 [demand r0 c0, demand r1 c0])
      let shared = cameraReservedBytes (modelCameraCount m2)
      -- The shared job's 404 + the figure, less the record its region's stored maximum holds.
      modelCameraCount m2 `shouldBe` CameraCount 422 (148 + figure) 0
      [(viewPending v, v) | v ← modelViews m2] `shouldSatisfy` \case
        [(left, _)] → length left == 1
        _ → False
      length [() | i ← modelInterests m2, interestOwner i == OwnerView v1] `shouldBe` 1
      (m3, withdrawn) ← withdraw m2 1
      case reportDecision withdrawn of
        Withdrawn dropped _ → do
          length dropped `shouldBe` 1
          dropped `shouldSatisfy` all (`elem` jobs)
        other → expectationFailure (show other)
      cameraReservedBytes (modelCameraCount m3) `shouldBe` shared
      _ ← stepOk m3 (query 2 [RegionDemand r5 both asking, RegionDemand r6 both asking])
      pure ()

  it "keeps the camera's count from rising when a view-shared asking job makes its chunk held" $ do
    m0 ← opened (chunky (\s → s {specCameraRegions = 64}))
    (m1, a) ← stepOk m0 (ask 1 r0 c0)
    j ← onlyJob a
    (m2, _) ← stepOk m1 (SetCameraDemand v1 a1 [demand r0 c0])
    -- The shared job's 404 + the chunk, less the record its region's stored maximum holds.
    cameraReservedBytes (modelCameraCount m2) `shouldBe` 148 + chunk
    m3 ← dispatchUntil m2 j
    (m4, done) ← complete m3 j 400
    decisionOwners (reportDecision done) `shouldBe` sort [owner 1, OwnerView v1]
    chunkOf m4 r0 `shouldBe` Just 400
    cameraTotal m4 `shouldSatisfy` (<= cameraTotal m2)
    chargeCheck m4 `shouldBe` []

  it "returns every bank to zero when an arena with held chunks and a running chunk job retires" $ do
    m0 ← opened roomy
    m1 ← loaded m0 (ask 1 r0 c0) 300
    (m2, b) ← stepOk m1 (ask 2 r1 c0)
    j ← onlyJob b
    m3 ← dispatchUntil m2 j
    (m4, _) ← stepOk m3 (RetireArena a1)
    (m5, acked) ← stepOk m4 (JobAcknowledged j)
    reportSettled acked `shouldBe` [a1]
    ledgersOf m5 `shouldBe` Ledgers (0, 0) (0, 0) (0, 0)
