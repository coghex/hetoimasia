-- | An arena's reveal chain asking for chunks alone in the residency model ('AskChunk', 'ReleaseChunkAsk').
--
-- Every example drives 'step' with controlled events and checks, after each step, the invariants and every ledger
-- recomputed from the observable records ("Test.Terrain.ResidencySupport"). The limits are #872's small fixture with
-- the camera on and holds off: regions of two cells side by side, queries of at most two regions and a chunk figure of
-- 400, so a region stores at most 422 bytes. Its explicit resident reserve is 2,236 and, at the resident minimum of
-- 3,354, the camera share is 1,118. A job that loads the chunk and no cell reserves 400 resident bytes and 256 + 400 of
-- staging, and the camera counts its fresh region at 422 beside it; a one-cell job in a fresh region reserves 404 (952
-- for two cells and the chunk), and one cell is stored at 338.
module Test.Terrain.ResidencyChain (spec) where

import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Residency
import Test.Hspec
import Test.Terrain.ResidencySupport

spec ∷ Spec
spec = describe "The reveal chain's asks in the residency model" $ do
  it "asks for a chunk with one job that loads it and no cell, holds it at the bytes reported, and admits nothing when asked again" $ do
    m0 ← opened =<< mk (small id)
    (m1, asked) ← stepOk m0 (AskChunk a1 r0)
    j ← askJob asked
    x ← jobInfo m1 j
    (coverageIsEmpty (jobCoverage x), jobLoadsChunk x, jobAsksChunk x, jobCamera x) `shouldBe` (True, True, True, True)
    [(interestOwner i, coverageIsEmpty (interestCoverage i), interestChunk i) | i ← modelInterests m1] `shouldBe` [(OwnerChain a1, True, True)]
    ledgersOf m1 `shouldBe` Ledgers {resident = (0, 400), edit = (0, 0), staging = (64, 256 + 400)}
    askedAgain m1
    -- An explicit query that asks for the chunk and no cell shares the job.
    (m2, shared) ← stepOk m1 (query 1 [chunkDemand r0 none])
    (admissionJobs (admission shared), admissionShared (admission shared)) `shouldBe` ([], [r0])
    askedAgain m2
    -- One that asks with a cell loads the chunk too, as explicit work, which an ask admitted again would share.
    (m3, own) ← stepOk m2 (query 2 [chunkDemand r0 c0])
    e ← onlyJob own
    jobCamera <$> jobInfo m3 e `shouldReturn` False
    askedAgain m3
    m4 ← dispatchUntil m3 j
    (m5, _) ← complete m4 j 300
    chunkOf m5 r0 `shouldBe` Just 300
    fst (resident (ledgersOf m5)) `shouldBe` 300
    askedAgain m5

  it "keeps a held chunk it asked for from camera work, loses it to an explicit admission whole or alone and reports the ask, and lets camera work take it once released" $ do
    m0 ← opened =<< atMinimum (small id)
    -- Region 0 holds one cell and its chunk, 638 bytes, and nothing keeps them; the ask creates no job.
    m1 ← loadedAndWithdrawn m0 1 [chunkDemand r0 c0] 300
    (m2, asked) ← stepOk m1 (AskChunk a1 r0)
    reportDecision asked `shouldBe` ChunkAsked (Admission [] [r0] [] 0 [] [] [])
    -- Explicit work takes 1,904 of the 2,716 left; a camera region then needs 952 of the 812 left.
    (m3, _) ← stepOk m2 (query 2 [chunkDemand r1 both, chunkDemand r2 both])
    (m4, viewed) ← stepOk m3 (SetCameraDemand v1 a1 [chunkDemand r3 both])
    (pendingOf m4 v1, chunkOf m4 r0, chainAsksOf m4, reportChainDropped viewed) `shouldBe` ([r3], Just 300, [r0], [])
    -- An explicit admission takes the region whole and drops the ask.
    (m5, whole) ← stepOk m4 (query 3 [chunkDemand r3 both])
    (admissionVictims (admission whole), admissionChunkVictims (admission whole)) `shouldBe` ([(a1, r0)], [])
    (reportChainDropped whole, chainAsksOf m5) `shouldBe` ([(a1, r0)], [])
    -- An explicit admission takes the chunk alone of a region that holds no detail, and drops the ask.
    (_, alone) ← takenAlone
    (admissionVictims (admission alone), admissionChunkVictims (admission alone)) `shouldBe` ([], [(a1, r0)])
    reportChainDropped alone `shouldBe` [(a1, r0)]
    -- With the ask released instead, the camera region takes the region whole, and no report lists the ask.
    (m6, released) ← stepOk m4 (ReleaseChunkAsk a1 r0)
    (reportDecision released, reportChainDropped released) `shouldBe` (ChunkAskReleased [] [], [])
    (_, serviced) ← stepOk m6 Service
    case reportDecision serviced of
      Serviced [(v, adm)] → (v, admissionVictims adm) `shouldBe` (v1, [(a1, r0)])
      other → expectationFailure (show other)
    reportChainDropped serviced `shouldBe` []
    (m7, again) ← stepOk m6 (ReleaseChunkAsk a1 r0)
    (reportDecision again, reportChainDropped again) `shouldBe` (ChunkAskReleased [] [], [])
    observed m7 `shouldBe` observed m6

  it "admits the largest explicit query with the camera share full of asks' reservations, and refuses one more ask as busy" $ do
    let s = small id
    minimumBytes s ResidentBank `shouldBe` 3354
    -- The share holds two asks in fresh regions: 2 x (422 + 400).
    m0 ← opened =<< mk s {specResidentBytes = 2236 + 2 * 822}
    (m1, _) ← stepOk m0 (AskChunk a1 r0)
    (m2, _) ← stepOk m1 (AskChunk a1 r1)
    modelCameraCount m2 `shouldBe` CameraCount 844 800 0
    (_, big) ← stepOk m2 (query 1 [chunkDemand r5 both, chunkDemand r6 both])
    length (admissionJobs (admission big)) `shouldBe` 2
    stepRefused m2 (AskChunk a1 r2) `shouldReturn` Busy (BankFull ResidentBank 1644 1644 822)

  it "keeps an ask whose chunk a failed job also loaded when the chunk is held or camera work still loads it, and drops it otherwise" $ do
    -- Held: the chain's own job made the chunk held before an explicit query's job that also loaded it fails.
    held0 ← opened =<< mk (small id)
    (held1, asked) ← stepOk held0 (AskChunk a1 r0)
    j ← askJob asked
    (held2, q) ← stepOk held1 (query 1 [chunkDemand r0 c0])
    e ← onlyJob q
    held3 ← dispatchUntil held2 j >>= \m → dispatchUntil m e
    (held4, _) ← complete held3 j 300
    (held5, heldFailed) ← stepOk held4 (JobFailed e)
    (reportDecision heldFailed, reportChainDropped heldFailed) `shouldBe` (JobFailedFor e [OwnerRequest (RequestId 1)] [] [], [])
    chainAsksOf held5 `shouldBe` [r0]
    -- A view's job also loads the chunk.
    view0 ← opened =<< mk (small id)
    (view1, viewAsked) ← stepOk view0 (AskChunk a1 r0)
    jv ← askJob viewAsked
    (view2, _) ← stepOk view1 (SetCameraDemand v1 a1 [chunkDemand r0 c0])
    [(jobLoadsChunk y, jobCamera y) | y ← modelJobs view2, jobId y /= jv] `shouldBe` [(True, True)]
    view3 ← dispatchUntil view2 jv
    (view4, viewFailed) ← stepOk view3 (JobFailed jv)
    (reportDecision viewFailed, reportChainDropped viewFailed) `shouldBe` (JobFailedFor jv [] [] [], [])
    chainAsksOf view4 `shouldBe` [r0]
    -- No other loader: the chain is failed and may ask again.
    lone0 ← opened =<< mk (small id)
    (lone1, loneAsked) ← stepOk lone0 (AskChunk a1 r0)
    jl ← askJob loneAsked
    lone2 ← dispatchUntil lone1 jl
    (lone3, loneFailed) ← stepOk lone2 (JobFailed jl)
    (reportDecision loneFailed, reportChainDropped loneFailed) `shouldBe` (JobFailedFor jl [OwnerChain a1] [] [], [(a1, r0)])
    chainAsksOf lone3 `shouldBe` []
    (_, askedAgain') ← stepOk lone3 (AskChunk a1 r0)
    _ ← askJob askedAgain'
    -- Only an explicit query's job still loads it: the ask is dropped and the chain is not failed.
    expl0 ← opened =<< mk (small id)
    (expl1, explAsked) ← stepOk expl0 (AskChunk a1 r0)
    je ← askJob explAsked
    (expl2, _) ← stepOk expl1 (query 1 [chunkDemand r0 c0])
    expl3 ← dispatchUntil expl2 je
    (expl4, explFailed) ← stepOk expl3 (JobFailed je)
    (reportDecision explFailed, reportChainDropped explFailed) `shouldBe` (JobFailedFor je [] [] [], [(a1, r0)])
    chainAsksOf expl4 `shouldBe` []

  it "refuses an ask under a chunk figure of zero, for an unsupported region, and for a region or a chunk being released, each leaving the model unchanged" $ do
    off ← opened =<< mk (small (\x → x {specChunkBytes = 0}))
    stepRefused off (AskChunk a1 r0) `shouldReturn` Invalid (ChunksDisabled r0)
    m0 ← opened =<< atMinimum (small id)
    stepRefused m0 (AskChunk a1 unsupported) `shouldReturn` Invalid (UnsupportedRegion unsupported)
    -- Region 0, one cell and its chunk that nothing keeps, is taken whole by an explicit admission.
    m1 ← loadedAndWithdrawn m0 1 [chunkDemand r0 c0] 300
    (m2, _) ← stepOk m1 (query 2 [chunkDemand r1 both, chunkDemand r2 both])
    (m3, whole) ← stepOk m2 (query 3 [chunkDemand r3 both])
    admissionVictims (admission whole) `shouldBe` [(a1, r0)]
    stepRefused m3 (AskChunk a1 r0) `shouldReturn` Busy (RegionEvicting r0)
    (m4, _) ← takenAlone
    stepRefused m4 (AskChunk a1 r0) `shouldReturn` Busy (ChunkEvicting r0)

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

c0, both, none ∷ Coverage
c0 = cell 0 0 0
both = coverageUnion c0 (cell 1 0 0)
none = coverageDifference c0 c0

r0, r1, r2, r3, r4, r5, r6, unsupported ∷ RegionCoord
r0 = reg 0 0 0
r1 = reg 1 0 0
r2 = reg 2 0 0
r3 = reg 3 0 0
r4 = reg 4 0 0
r5 = reg 5 0 0
r6 = reg 6 0 0
unsupported = RegionCoord maxBound 0 0

v1 ∷ ViewId
v1 = ViewId 1

opened ∷ Limits → IO Model
opened limits = fst <$> stepOk (newModel limits) (OpenArena a1 rev0)

query ∷ Integer → [RegionDemand] → Event
query rid = SubmitQuery (RequestId (fromInteger rid)) a1 rev0

admission ∷ Report → Admission
admission r = case reportDecision r of
  Accepted a → a
  d → error ("not an admission: " <> show d)

onlyJob ∷ Report → IO JobId
onlyJob r = case admissionJobs (admission r) of
  [(j, _)] → pure j
  other → expectationFailure ("expected one job, got " <> show other) >> fail "no single job"

-- | The one job an admitted ask created.
askJob ∷ Report → IO JobId
askJob r = case reportDecision r of
  ChunkAsked Admission {admissionJobs = [(j, _)]} → pure j
  other → expectationFailure ("expected an ask with one job, got " <> show other) >> fail "no ask job"

jobInfo ∷ Model → JobId → IO JobInfo
jobInfo m j = case [x | x ← modelJobs m, jobId x == j] of
  [x] → pure x
  _ → expectationFailure ("no job " <> show j) >> fail "no job"

chainAsksOf ∷ Model → [RegionCoord]
chainAsksOf m = [interestRegion i | i ← modelInterests m, interestOwner i == OwnerChain a1]

pendingOf ∷ Model → ViewId → [RegionCoord]
pendingOf m v = concat [viewPending x | x ← modelViews m, viewId x == v]

chunkOf ∷ Model → RegionCoord → Maybe Word
chunkOf m r = case [x | x ← modelRegions m, regionCoord x == r] of
  [x] → fromIntegral <$> regionChunkBytes x
  _ → Nothing

-- | What an ask that is not admitted again leaves as it was: the interests, the jobs (what counts as camera work
-- included), every bank, the regions with their last use, and the camera's count.
observed ∷ Model → ([InterestInfo], [JobInfo], Ledgers, [RegionInfo], CameraCount)
observed m = (modelInterests m, modelJobs m, ledgersOf m, modelRegions m, modelCameraCount m)

-- | Ask for region 0's chunk again: accepted, admitted nothing, and nothing but the clock changed.
askedAgain ∷ Model → IO ()
askedAgain m = do
  (m', again) ← stepOk m (AskChunk a1 r0)
  (reportDecision again, reportChainDropped again) `shouldBe` (ChunkAskHeld, [])
  observed m' `shouldBe` observed m

-- | Complete a running job as an honest owner would, reporting a chunk of these bytes.
complete ∷ Model → JobId → Word → IO (Model, Report)
complete m j n = do
  x ← jobInfo m j
  stepOk m (JobCompleted j (honestCost m x) (fromIntegral n))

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
loadedAndWithdrawn ∷ Model → Integer → [RegionDemand] → Word → IO Model
loadedAndWithdrawn m rid ds n = do
  (m1, accepted) ← stepOk m (query rid ds)
  j ← onlyJob accepted
  m2 ← dispatchUntil m1 j
  x ← jobInfo m2 j
  (m3, _) ← complete m2 j (if jobLoadsChunk x then n else 0)
  fst <$> stepOk m3 (Withdraw (RequestId (fromInteger rid)))

-- | At the resident minimum, the chain's own job makes region 0's chunk held at 300 with no detail; explicit work then
-- takes 1,904 and 404 of the 3,054 left, and a one-cell query asking for its chunk needs 804, 58 more than is free: it
-- takes the asked chunk alone. Returns the model and that admission's report.
takenAlone ∷ IO (Model, Report)
takenAlone = do
  m0 ← opened =<< atMinimum (small id)
  (m1, asked) ← stepOk m0 (AskChunk a1 r0)
  j ← askJob asked
  m2 ← dispatchUntil m1 j
  (m3, _) ← complete m2 j 300
  (m4, _) ← stepOk m3 (query 1 [chunkDemand r1 both, chunkDemand r2 both])
  (m5, _) ← stepOk m4 (query 2 [demand r4 c0])
  stepOk m5 (query 3 [chunkDemand r3 c0])
