-- | The measurements the TRA-20 evidence records, asserted and printed.
--
-- Each example checks a bound and prints @EVIDENCE@ lines naming the fixture, the seed
-- and the figures, so the evidence document is the output of one command
-- (@cabal test ... --test-option=--match --test-option="TRA-20 evidence"@ on
-- @terrain-runtime-tests@ at the routine depth, on @terrain-runtime-full-depth-tests@ at the depth the TRA-20 record quotes),
-- not a paraphrase. The reference comparison, the growth and the cycles are printed under the
-- same heading by the examples that run those histories ("Test.TerrainRuntime.Store.Trees",
-- "Test.TerrainRuntime.Store.Cycles"), once each. These are observations of the pure model and
-- the codec: encoded page counts, total writes, peak RAM reservations and working copies, used, staged,
-- retired, free and protected bytes, pinned roots and the most bounded read and
-- planning steps; they are not physical filesystem, durability or latency figures.
module Test.TerrainRuntime.Store.Evidence (spec, fullSpec, pureSpec, measuredSpec) where

import Control.Monad (forM_)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Discovery (maxBatchUpdates, Record, RecordKey)
import Data.Word (Word64)
import Hetoimasia.Terrain.Runtime.Store.Admission (Failure (..), classifyAdmit, classifyPlan, worstTransactionCharge)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Test.TerrainRuntime.Output (printLine)
import Test.Hspec
import Test.TerrainRuntime.Store.Bounds (allocationRatios, exact256, wide20000)
import Test.TerrainRuntime.Store.Depth (readFixture)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference
import Test.TerrainRuntime.Store.Workload

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

ev ∷ String → IO ()
ev line = printLine ("EVIDENCE " <> line)

mibI ∷ Integer
mibI = 1024 * 1024

-- | The usage of a store as one evidence line.
usageLine ∷ Usage → String
usageLine u =
  "allowance=" <> show (usAllowanceBytes u)
    <> " used=" <> show (usUsedBytes u)
    <> " live=" <> show (usLiveBytes u)
    <> " staged=" <> show (usStagedBytes u)
    <> " retired(pending reclaim)=" <> show (usRetiredBytes u)
    <> " loose=" <> show (usLooseBytes u)
    <> " free=" <> show (usFreeBytes u)
    <> " protected=" <> show (usProtectedBytes u)
    <> " available=" <> show (usAvailableBytes u)
    <> " readers=" <> show (usReaders u)
    <> " pinnedVersions=" <> show (usPinnedVersions u)

-- | The examples of this module have one depth: the optional full-depth probe runs the same ones ('fullSpec'). The examples
-- that read no process-wide statistic are 'pureSpec' (they may run in parallel with other pure examples, see
-- "Test.TerrainRuntime.Parallel"); the one that measures allocated bytes is 'measuredSpec' and runs alone.
spec, fullSpec, pureSpec, measuredSpec ∷ Spec
spec = pureSpec >> measuredSpec
fullSpec = spec
pureSpec = describe "TRA-20 evidence" $ do
  it "transaction bounds: exactly 256 pages, one past refused, RAM and window" $ do
    (p, n) ← readFixture exact256
    let m = plMeasure p
    ev ("bounds history=20000runs exactPlan pages=" <> show (mPagesWritten m) <> " bytes=" <> show (mPagesWritten m * pageSize)
          <> " recordPages=" <> show (mRecordPages m) <> " listPages=" <> show (mListPages m) <> " bookkeepingPages=" <> show (mBookkeepingPages m)
          <> " replacedRecordPages=" <> show (mReplacedRecord m) <> " replacedBookkeepingPages=" <> show (mReplacedBookkeeping m)
          <> " slack=" <> show (mSlack m) <> " claimed=" <> show (mClaimed m) <> " windowPages=" <> show (mWindowPages m)
          <> " readSteps=" <> show (mReadSteps m) <> " ramTotal=" <> show (ramTotal (mRam m)))
    ev ("bounds onePastPages=" <> show n <> " refused=TxnPagesExceeded")
    let w = worstTransactionCharge
    ev ("bounds worstTransactionRam io=" <> show (ramIoBuffers w) <> " decoded=" <> show (ramDecodedCopies w) <> " keys=" <> show (ramKeys w)
          <> " scratch=" <> show (ramScratch w) <> " pagePins=" <> show (ramPagePins w) <> " rootControl=" <> show (ramRootControl w)
          <> " continuation=" <> show (ramContinuation w) <> " total=" <> show (ramTotal w) <> " limit=" <> show txnRamLimit)
    ev ("bounds format maxLevel=" <> show maxLevel <> " worstUpdatePagesAtMaxHeight=" <> show (2 * (maxLevel + 1) + 1)
          <> " bookkeepingReserve=" <> show bookkeepingReserve <> " maxClaimPages=" <> show maxClaimPages
          <> " minimumRemovalPages=" <> show minimumRemovalPages <> " minimumRemovalRam=" <> show minimumRemovalRam)
    mPagesWritten m `shouldBe` 256
    -- the component-wise worst holds the read facts at their ceiling ('maxReadFactBytes'): the sum of the worst of every component is a
    -- bound for the ACCOUNTS (at the measured costs it exceeds the plan limit by design); a plan's own total is checked against
    -- 'txnRamLimit' by the planner's one gate
    ramTotal (worstChargeWith maxTxnPages (3 * maxBatchUpdates) 0) `shouldSatisfy` (> txnRamLimit)
    ramContinuation w - ramContinuation (worstChargeWith maxTxnPages (3 * maxBatchUpdates) 0) `shouldBe` maxReadFactBytes
  it "fault and reader traces" $ do
    -- a staged transaction abandoned after every prefix of its writes
    (h, ref, plan) ← faultFixture
    let n = length (plPages plan)
    outcomes ← mapM (\k → prefixOutcome h ref plan k) [0 .. n]
    ev ("fault fixture pages=" <> show n <> " prefixes=" <> show (length outcomes) <> " oldRootIntactInEvery=" <> show (and outcomes)
          <> " rollbackWrites=0 usageRestored=True")
    and outcomes `shouldBe` True
    -- readers pinned across later writes, then released
    (hr, tok1, tok2, v1, v2) ← readerFixture
    ev ("readers pinnedVersions=" <> show [v1, v2] <> " retiredBytesWhileHeld=" <> show (usRetiredBytes (usage (hStore hr)))
          <> " oldestPin=" <> show (oldestPin (hStore hr)))
    (hpre, preSteps) ← must (reclaimAll hr)
    ev ("readers reclaimedBeforeThePin transactions=" <> show preSteps <> " retiredBytesStillHeld=" <> show (usRetiredBytes (usage (hStore hpre))))
    (blocked, _, _) ← must (fillWith hpre (planMaintenance (hStore hpre)))
    ev ("readers reclaimOutcomeWhileHeld=" <> (case blocked of BlockedByReader e o → "BlockedByReader entry=" <> show e <> " pin=" <> show o; other → show (fmap' other)))
    (case blocked of BlockedByReader {} → pure (); other → expectationFailure (show (fmap' other)))
    let (_, s1) = releaseReader tok2 (hStore hpre)
        (_, s2) = releaseReader tok1 s1
    (hd, steps) ← must (reclaimAll hpre {hStore = s2})
    ev ("readers afterLastRelease reclaimTransactions=" <> show steps <> " retiredBytes=" <> show (usRetiredBytes (usage (hStore hd)))
          <> " maxPagesPerTransaction=" <> show (mxPages (hMaxes hd)) <> " totalPagesFreed=" <> show (mxFreed (hMaxes hd)))
    must (checkH hd)
  it "exhaustion, the protected reserve and incremental reclamation" $ do
    -- the one fill to exhaustion with no reader; the fill with a pinned one is in "Test.TerrainRuntime.Store.Allowance"
    (hf, ref, g, why, commits) ← must (fillUntilFull (newH tightSpec ident0) Map.empty (mkRng 5))
    ev ("exhaustion tight=64MiB allowance, 48MiB overhead commits=" <> show commits <> " refusal=" <> show why)
    ev ("exhaustion at refusal " <> usageLine (usage (hStore hf)))
    classifyPlan why `shouldBe` FailDisk
    let u = usage (hStore hf)
        refusedOfTheDisk = \case
          Capacity (DiskFull needed avail prot) → do
            prot `shouldBe` reservePages
            (avail < needed + prot) `shouldBe` True
          other → expectationFailure (show other)
        (ws, _) = genWrites g ref 30
        attempt h = must (fillPlan h (stepDelta (hStore h) 0 ws) Ordinary)
    refusedOfTheDisk why
    usProtectedBytes u `shouldBe` 8 * fromIntegral mibI
    (usFreeBytes u >= usProtectedBytes u) `shouldBe` True
    -- less is left than one worst-case transaction needs, beyond the reserve
    (usAvailableBytes u < fromIntegral maxClaimPages * 4096) `shouldBe` True
    -- the refusal changed nothing: the allowance did not grow, and the committed state and its records are intact
    usAllowanceBytes u `shouldBe` 64 * fromIntegral mibI
    must (checkH hf)
    must (compareRecords (Map.toList ref) hf)
    -- the next ordinary batch is refused of the disk too, not told to wait as a busy store is
    attempt hf >>= \case
      Refused r → refusedOfTheDisk r
      other → expectationFailure ("ordinary history should be refused, got " <> fmap' other)
    classifyAdmit BusyTransaction `shouldBe` FailBusy
    -- reclamation spends the reserve and frees history that no reader holds
    (hr, steps) ← must (reclaimAll hf)
    ev ("exhaustion after " <> show steps <> " reclaim transactions " <> usageLine (usage (hStore hr)))
    ev ("exhaustion maxPagesPerTransaction=" <> show (mxPages (hMaxes hr)) <> " totalPagesFreed=" <> show (mxFreed (hMaxes hr)))
    steps `shouldSatisfy` (> 0)
    must (checkH hr)
    mxPages (hMaxes hr) `shouldSatisfy` (<= 256)
    usRetiredBytes (usage (hStore hr)) `shouldBe` 0
    (usAvailableBytes (usage (hStore hr)) > 0) `shouldBe` True
    -- and ordinary history resumes, with the batch refused before
    attempt hr >>= \case
      Planned _ → pure ()
      other → expectationFailure ("ordinary history should resume, got " <> fmap' other)
  where
    fmap' p = case p of Planned _ → "Planned"; NoWork → "NoWork"; Pending _ → "Pending"; PendingProbes _ → "Pending"; Checkpoint _ → "Checkpoint"; Refused r → "Refused " <> show r; BlockedByReader _ _ → "Blocked"; ChunkNeeded _ → "ChunkNeeded"

-- | The observation of allocated bytes: each figure is the measuring thread's own allocation, the difference of two readings
-- of its allocation counter around the forced computation ('Test.TerrainRuntime.Store.Bounds.allocationRatios'), so no other
-- thread or collection is in it. It stays a sequential example beside the process measurements of its module.
measuredSpec = describe "TRA-20 evidence" $
  it "allocation: work independent of the history" $ do
    (h, keys) ← readFixture wide20000
    rows ← allocationRatios h keys
    forM_ rows $ \(name, small, big) →
      ev ("allocation " <> name <> " history500runs=" <> show small <> "B history20000runs=" <> show big <> "B ratio=" <> show (ratioOf small big))
    length rows `shouldBe` 5
    -- no more for an edit, a read, a reclamation step or a usage report in a history forty times larger
    forM_ rows $ \(name, small, big) → do
      let ratio = ratioOf small big
      case name of
        "a usage and control report" → big `shouldSatisfy` (<= small + 4096)
        -- the control shows the observation would notice a history-sized structure
        "control: a map of every record key" → ratio `shouldSatisfy` (> 10.0)
        -- an edit proves each page it writes is owned by no retirement entry by one descent of
        -- the retired-page index per page: in a small history they share one leaf, in a large
        -- one each meets its own, so the ratio is bounded by the pages written and not by the
        -- history (see the plateau example of "Test.TerrainRuntime.Store.Bounds")
        "a one-record edit plan" → (name, ratio < 12.0) `shouldBe` (name, True)
        _ → (name, ratio < 3.0) `shouldBe` (name, True)
  where
    ratioOf ∷ Word64 → Word64 → Double
    ratioOf small big = fromIntegral big / fromIntegral (max 1 small)

faultFixture ∷ IO (H, Map.Map RecordKey Record, Plan)
faultFixture = do
  let go g h ref i
        | i >= (60 ∷ Int) = Right (h, ref, g)
        | otherwise = do
            let (ws, g') = genWrites g ref 25
            (h', _) ← commitDelta h Ordinary (stepDelta (hStore h) 0 ws)
            go g' h' (applyRef ws ref) (i + 1)
  (h, ref, g) ← must (go (mkRng 2024) (newH smallSpec ident0) Map.empty 0)
  let (ws, _) = genWrites g ref 40
  p ← must (fillPlan h (stepDelta (hStore h) 0 ws) Ordinary)
  case p of
    Planned plan → pure (h, ref, plan)
    other → expectationFailure (show other) >> fail "no plan"

-- | Whether abandoning the plan after @k@ completed writes and a failed one leaves
-- the committed roots, usage, records and pages as they were, without a write.
prefixOutcome ∷ H → Map.Map RecordKey Record → Plan → Int → IO Bool
prefixOutcome h ref plan k = do
  (tid, s1) ← must (either (Left . show) Right (admit plan (hStore h)))
  let (done, rest) = splitAt k (plPages plan)
      step (s, d) (p, bs) = let (_, sa) = dispatchWrite tid p s; (_, sb) = completeWrite tid p WriteDone sa in (sb, diskWrite p bs d)
      (s2, d2) = foldl step (s1, hDisk h) done
      s3 = case rest of
        ((p, _) : _) → snd (completeWrite tid p WriteFailed (snd (dispatchWrite tid p s2)))
        [] → s2
  s4 ← must (either (Left . show) Right (abortTransaction tid s3))
  let h4 = h {hStore = s4, hDisk = d2}
  pure
    ( storeRoots s4 == storeRoots (hStore h)
        && usage s4 == usage (hStore h)
        && checkH h4 == Right ()
        && compareRecords (Map.toList ref) h4 == Right ()
    )

readerFixture ∷ IO (H, ReaderToken, ReaderToken, Word64, Word64)
readerFixture = do
  let churn' (h, ref, g) = do
        let (ws, g') = genWrites g ref 30
        (h', _) ← commitDelta h Ordinary (stepDelta (hStore h) 0 ws)
        Right (h', applyRef ws ref, g')
      run st n = foldl (\acc _ → acc >>= churn') (Right st) [1 .. n ∷ Int]
  st1@(h1, ref1, g1) ← must (run (newH smallSpec ident0, Map.empty, mkRng 77) 40)
  _ ← pure st1
  (t1, s1) ← must (either (Left . show) Right (acquireReader (hStore h1)))
  (h2, ref2, g2) ← must (run (h1 {hStore = s1}, ref1, g1) 25)
  (t2, s2) ← must (either (Left . show) Right (acquireReader (hStore h2)))
  (h3, _, _) ← must (run (h2 {hStore = s2}, ref2, g2) 40)
  v1 ← must (either (const (Left "stale")) Right (readerVersion s1 t1))
  v2 ← must (either (const (Left "stale")) Right (readerVersion s2 t2))
  pure (h3, t1, t2, v1, v2)
