-- | The transaction bounds, exactly and one past them, and the observation that no
-- work grows with the history.
--
-- A plan writes at most 256 pages (1 MiB, metadata included), reserves at most 4 MiB
-- of RAM through at most 512 decoded pages, and a discovery batch performs at most 64
-- structural updates; each bound is met exactly and refused one past it with the
-- typed result. Tighter bounds are injected to reach the stop-earlier behaviour a
-- batch has when another bound is tighter than 64 updates. The supported minimum
-- removal is shown to fit at the format's worst-case tree height. Finally the
-- allocation of an edit, a read, a reclamation step and a usage report is measured at
-- two history sizes: a history-sized map or bitmap built behind the interface would
-- make the larger history allocate proportionally more, and fails these.
module Test.TerrainRuntime.Store.Bounds (spec, pureSpec, wide, wide20000, exact256, allocationRatios) where

import Test.TerrainRuntime.Output (printLine)
import Control.Monad (foldM, forM_)
import qualified Data.ByteString as BS
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import GHC.Conc (getAllocationCounter)
import GHC.Stats (RTSStats (..), GCDetails (..), getRTSStats, getRTSStatsEnabled)
import Hetoimasia.Terrain.Discovery (Node (..), Record (..), RecordKey (..), Root (..), Todo (..), maxBatchUpdates)
import Hetoimasia.Terrain.Palette (emptyPalette)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Body (..), Child (..), Page (..), encodePage)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (encodeKey, encodeValue)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Control.Exception (evaluate)
import System.IO.Unsafe (unsafePerformIO)
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.Isolation (assertSequential)
import Test.TerrainRuntime.Store.Depth (Fixture, newFixture, readFixture)
import Test.TerrainRuntime.Store.FunctionRecords (caveEnv, drainThrough, regionAt, stageThrough)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference
import Test.TerrainRuntime.Store.Scenes
import Test.TerrainRuntime.Store.Workload

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

-- | A store whose runs tree holds @n@ runs in sequential columns: wide and shallow.
wide ∷ Int → Either String (H, [RecordKey])
wide n = do
  let keys = [runKey (toInteger (i `div` 50)) (toInteger (i `mod` 50)) 10 | i ← [0 .. n - 1]]
      -- at most the records a plan is sized for (3 per update of a 64-update batch, 'worstPlanCharge')
      chunk = 3 * maxBatchUpdates - 2
      go h [] = Right h
      go h ks = do
        let (a, b) = splitAt chunk ks
        (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) True False 1 [(k, Just (runRec 20)) | k ← a])
        case out of
          Committed _ → go h' b
          other → Left ("history was not built: " <> show other)
  h ← go (newH smallSpec ident0) keys
  Right (h, keys)

-- | A delta replacing the value of runs spread one per leaf, at a given stride.
spread ∷ [RecordKey] → Int → Int → Int → [(RecordKey, Maybe Record)]
spread keys stride offset k = [(key, Just (runRec 30)) | i ← [0 .. k - 1], let key = keys !! (offset + i * stride)]

-- | The live heap after a major collection.
liveBytes ∷ IO Word64
liveBytes = assertSequential "a live-heap reading" >> performMajorGC >> (gcdetails_live_bytes . gc <$> getRTSStats)

-- | The bytes a forced computation allocates on the calling thread: the difference between two readings of the thread's own
-- allocation counter around it, which counts down as the thread allocates. The computation must be forced inside the action
-- (each caller 'evaluate's its result), so the work is inside the window. Another thread's allocation, a collection and the
-- runtime's own work are not this thread's allocation and never enter the figure.
measure ∷ IO a → IO Word64
measure act = do
  assertSequential "an allocation measurement"
  start ← getAllocationCounter
  _ ← act
  end ← getAllocationCounter
  pure (fromIntegral (start - end))

-- | A plan that writes exactly 256 pages, and the page count one more write needs (past
-- the bound, so refused), found by bisecting the writes spread one per leaf.
findExact256 ∷ H → [RecordKey] → Either String (Plan, Int)
findExact256 h keys = case [r | off ← [0, 7, 13, 29, 41, 53, 3, 19, 31, 47], Right (Just r) ← [attempt off]] of
  (r : _) → Right r
  [] → Left "no exact 256-page plan with a refused successor"
  where
    -- the page bound is measured with the record-writes allowance lifted: on this shallow history a plan reaches 256 pages only with more
    -- writes than the admission is sized for (3 per update of a batch), which the planner would refuse first
    relaxed = standardBounds {bdWorst = worstChargeWith maxTxnPages (maxTxnPages * 100) maxReadFactBytes}
    planPages off k = (\(p, _, _) → p) <$> fillWith h (\w → planDeltaPinned relaxed (hCfg h) (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)) w Ordinary (deltaFor (hStore h) True False 1 (spread keys 60 off k)))
    pagesFor off k = case planPages off k of
      Right (Planned p) → Right (mPagesWritten (plMeasure p), Just p)
      Right (Refused (Capacity (TxnPagesExceeded n _))) → Right (n, Nothing)
      other → Left (show other)
    -- the page count never decreases as writes are added: bisect for the first k past 256
    bisect off lo hi
      | hi - lo <= 1 = do
          a ← pagesFor off lo
          b ← pagesFor off hi
          Right (a, b)
      | otherwise = do
          let mid = (lo + hi) `div` 2
          (n, _) ← pagesFor off mid
          if n <= 256 then bisect off mid hi else bisect off lo mid
    attempt off = do
      (a, b) ← bisect off (60 ∷ Int) 260
      case (a, b) of
        ((256, Just p), (n, Nothing)) | n > 256 → Right (Just (p, n))
        _ → Right Nothing

-- | The bytes one forced computation allocates for an edit plan, a pinned point read and
-- a usage report, over a small and a large history: the figures the observation compares,
-- each the calling thread's own allocation ('measure').
allocationRatios ∷ H → [RecordKey] → IO [(String, Word64, Word64)]
allocationRatios hBig keysBig = do
  (hSmall, keysSmall) ← must (wide 500)
  let edit h keys = case fillPlan h (deltaFor (hStore h) True False 1 [(keys !! 200, Just (runRec 31))]) Ordinary of
        Right (Planned p) → evaluate (sum (map (BS.length . snd) (plPages p)) + mPagesWritten (plMeasure p))
        other → expectationFailure (show other) >> pure 0
      readOne h keys = do
        (tok, s1) ← must (either (Left . show) Right (acquireReader (hStore h)))
        let w0 = either (const (error "stale")) id (readerWindow s1 tok)
            loop w = case readerLookup s1 tok w (keys !! 200) of
              Read r → pure r
              ReadNeeds p → case diskRead (hDisk h) p of
                Just bs → loop (either (error . show) id (windowInsert (cfgUsablePages (hCfg h)) p bs w))
                Nothing → fail "page"
              other → fail (show other)
        r ← loop w0
        evaluate (maybe 0 (const (1 ∷ Int)) r)
      usageStep h = evaluate (usUsedBytes (usage (hStore h)) + fromIntegral (controlBytes (hStore h)))
      churned n = do
        let go (h, ref, g) _ = do
              let (ws, g') = genWrites g ref 20
              (h', _) ← commitDelta h Ordinary (stepDelta (hStore h) 0 ws)
              Right (h', applyRef ws ref, g')
        foldM go (newH smallSpec ident0, Map.empty, mkRng 4) [1 .. (n `div` 20 + 5 ∷ Int)]
      reclaimStep h = case fillWith h (planMaintenance (hStore h)) of
        Right (Planned p, _, _) → evaluate (length (plPages p))
        Right _ → pure 0
        Left e → fail e
  -- warm up so first-use costs do not decide
  _ ← edit hSmall keysSmall
  _ ← edit hBig keysBig
  -- the stores and their keys are prepared before the first reading; the usage report is not run here, so whatever it demands of
  -- the store is demanded inside its own window
  _ ← evaluate hSmall
  _ ← evaluate hBig
  _ ← evaluate (length keysSmall + length keysBig)
  e1 ← measure (edit hSmall keysSmall)
  e2 ← measure (edit hBig keysBig)
  r1 ← measure (readOne hSmall keysSmall)
  r2 ← measure (readOne hBig keysBig)
  u1 ← measure (usageStep hSmall)
  u2 ← measure (usageStep hBig)
  (hr1, _, _) ← must (churned 600)
  (hr2, _, _) ← must (churned 600)
  c1 ← measure (reclaimStep hr1)
  c2 ← measure (reclaimStep hr2)
  -- the control: a structure that grows with the history, which these observations must catch
  m1 ← measure (evaluate (Map.size (Map.fromList [(k, ()) | k ← keysSmall])))
  m2 ← measure (evaluate (Map.size (Map.fromList [(k, ()) | k ← keysBig])))
  pure
    [ ("a one-record edit plan", e1, e2)
    , ("a pinned point read", r1, r2)
    , ("a usage and control report", u1, u2)
    , ("a reclamation step over an equal retirement list", c1, c2)
    , ("control: a map of every record key", m1, m2)
    ]

-- | The 20,000-run store the exact-256-page plan and the allocation observations read (a plan reaches 256 pages only
-- through writes spread one per leaf at a stride of 60 keys, so it cannot be smaller than 15,600 runs). Built by the
-- first example of the process that reads it, once, whatever module reads it; the evidence examples share it.
-- State: one cell, written by the first read and then only read; the process owns it and it is never reset.
wide20000 ∷ Fixture (H, [RecordKey])
wide20000 = unsafePerformIO (newFixture "Bounds.wide 20000" (must (wide 20000)))
{-# NOINLINE wide20000 #-}

-- | The exact 256-page plan over 'wide20000' and the page count one write more needs ('findExact256'), searched for once:
-- the example below and the evidence line of "Test.TerrainRuntime.Store.Evidence" read the same one. State: one cell,
-- written by the first read and then only read; the process owns it and it is never reset.
exact256 ∷ Fixture (Plan, Int)
exact256 = unsafePerformIO (newFixture "Bounds.exact256" (readFixture wide20000 >>= must . uncurry findExact256))
{-# NOINLINE exact256 #-}

groupLabel ∷ String
groupLabel = "transaction bounds, exactly and one past, and work independent of history"

-- | The example of the group that reads no runtime statistic: a pure search over a fixture, so it may run in parallel.
pureSpec ∷ Spec
pureSpec = describe groupLabel $
  it "writes at most 256 pages: met exactly, refused one past, with the RAM and window inside their bounds" $ do
    (_, keysBig) ← readFixture wide20000
    length keysBig `shouldBe` 20000
    (p, n) ← readFixture exact256
    mPagesWritten (plMeasure p) `shouldBe` 256
    length (plPages p) * pageSize `shouldBe` maxTxnBytes
    n `shouldSatisfy` (> 256)
    ramTotal (mRam (plMeasure p)) `shouldSatisfy` (<= txnRamLimit)
    mWindowPages (plMeasure p) `shouldSatisfy` (<= maxWindowPages)

spec ∷ Spec
spec = describe groupLabel $ do
  it "bounds the window by its accounted bytes (the whole pages the byte limit holds accepted, one more refused) and by its page count" $ do
    let cfg = either (error . show) id (mkStoreConfig smallSpec)
        roots = storeRoots (hStore (newH smallSpec ident0))
        total = cfgUsablePages cfg
        leaf n = Page TreeRuns 0 (PageNo n) (Leaf [(encodeKey (runKey 0 0 (10 * toInteger n)), encodeValue emptyPalette (runRec (10 * toInteger n + 3)))])
        windowOf m = foldl (\w n → either (error . show) id (windowInsert total (PageNo n) (either (error . show) id (encodePage ident0 (leaf n))) w)) (uncheckedWindow ident0 0) [1 .. m]
        d = deltaFor (hStore (newH smallSpec ident0)) True False 1 [(runKey 0 0 1, Just (runRec 3))]
        run m = planDelta cfg ident0 roots (windowOf m) Ordinary d
        tight = planDeltaWith (Bounds maxTxnPages txnRamLimit 5 maxWindowBytes bookkeepingReserve maxBookkeepingPages worstPlanCharge maxTypedReads readResiduePages maxMemoBytes) cfg ident0 roots
    -- the most whole pages the byte limit holds at the MEASURED page cost (4,288 bytes a page)
    let fitting = maxWindowBytes `div` windowPageBytes
        fitN = fromIntegral fitting
    -- it holds the worst explicit edit at the tallest trees with every reader pinned, the figure the byte limit is derived from
    fitting `shouldSatisfy` (>= editWindowPages maxEditWrites maxRetireInternals (maxLevel + 1) (maxLevel + 1) maxReaders)
    windowBytes (windowOf fitN) `shouldBe` fitting * windowPageBytes
    windowBytes (windowOf fitN) `shouldSatisfy` (<= maxWindowBytes)
    windowBytes (windowOf (fitN + 1)) `shouldSatisfy` (> maxWindowBytes)
    case run fitN of
      Planned p → ramTotal (mRam (plMeasure p)) `shouldSatisfy` (<= txnRamLimit)
      other → expectationFailure (show other)
    run (fitN + 1) `shouldBe` Refused (Capacity (WindowBytesExceeded ((fitting + 1) * windowPageBytes) maxWindowBytes))
    case tight (windowOf 5) Ordinary d of
      Planned _ → pure ()
      other → expectationFailure (show other)
    tight (windowOf 6) Ordinary d `shouldBe` Refused (Capacity (WindowExceeded 6 5))
  it "holds a window of dense pages in memory close to what it accounts" $ do
    enabled ← getRTSStatsEnabled
    enabled `shouldBe` True
    let cfg = either (error . show) id (mkStoreConfig smallSpec)
        total = cfgUsablePages cfg
        dense n = Page TreeRuns 0 (PageNo n) (Leaf [(encodeKey (runKey 0 (toInteger n) (100 * i)), encodeValue emptyPalette (runRec (100 * i + 3))) | i ← [1 .. 115]])
        build = foldl (\w n → either (error . show) id (windowInsert total (PageNo n) (either (error . show) id (encodePage ident0 (dense n))) w)) (uncheckedWindow ident0 0) [1 .. 310]
    liveBefore ← liveBytes
    w ← evaluate (let w' = build in windowBytes w' `seq` w')
    liveAfter ← liveBytes
    -- keep the window alive across the measurement
    windowSize w `shouldBe` 310
    let held = liveAfter - liveBefore
    (held < 2 * fromIntegral (windowBytes w)) `shouldBe` True
  it "holds a dense 180-leaf plan within the RAM it reports, the window and the output included" $ do
    enabled ← getRTSStatsEnabled
    enabled `shouldBe` True
    let leaves = 180 ∷ Int
        perLeaf = 115 ∷ Int
        -- hand-built tree of full leaves: pages 0 .. leaves-1, two internal pages, one root
        leafKey ∷ Int → Int → RecordKey
        leafKey l i = runKey (toInteger l) 0 (100 * toInteger i)
        leafPage l = Page TreeRuns 0 (PageNo (fromIntegral l)) (Leaf [(encodeKey (leafKey l i), encodeValue emptyPalette (runRec (100 * toInteger i + 3))) | i ← [1 .. perLeaf]])
        -- an internal entry records the checksum its child page carries
        childOf ∷ Page → Child
        childOf pg = Child (pgNo pg) (getLe32' (either (error . show) id (encodePage ident0 pg)) 4092)
        innerPage ∷ Word64 → [Int] → Page
        innerPage no ls = Page TreeRuns 1 (PageNo no) (Inner [(encodeKey (leafKey l 1), childOf (leafPage l)) | l ← ls])
        half = leaves `div` 2
        left = innerPage (fromIntegral leaves) [0 .. half - 1]
        right = innerPage (fromIntegral leaves + 1) [half .. leaves - 1]
        rootPage = Page TreeRuns 2 (PageNo (fromIntegral leaves + 2)) (Inner [(encodeKey (leafKey 0 1), childOf left), (encodeKey (leafKey half 1), childOf right)])
        pages = [leafPage l | l ← [0 .. leaves - 1]] ++ [left, right, rootPage]
        h0 = newH smallSpec ident0
        disk = foldl (\dk pg → diskWrite (pgNo pg) (either (error . show) id (encodePage ident0 pg)) dk) (hDisk h0) pages
        total = fromIntegral (length pages) ∷ Word64
        roots0 = storeRoots (hStore h0)
        roots = roots0 {rVersion = 1, rRuns = Just (PageNo (fromIntegral leaves + 2)), rHw = total, rLivePages = total, rRootCrcs = rootCrcs [(TreeRuns, childCrc (childOf rootPage))]}
        store = storeFromRoots (hCfg h0) ident0 roots
        h = h0 {hStore = store, hDisk = disk}
        delta = deltaFor store True False 1 [(leafKey l 5, Just (runRec 509)) | l ← [0 .. leaves - 1]]
    must (checkH h)
    liveBefore ← liveBytes
    (planned, win, _) ← must (fillWith h (\w → planDelta (hCfg h) ident0 (storeRoots store) w Ordinary delta))
    plan ← case planned of
      Planned p → pure p
      other → expectationFailure ("dense plan: " <> take 300 (show other)) >> fail "plan"
    -- force every output buffer and keep the plan and its window alive across the measurement
    _ ← evaluate (sum (map (BS.length . snd) (plPages plan)))
    liveAfter ← liveBytes
    windowSize win `shouldSatisfy` (> leaves)
    mPagesWritten (plMeasure plan) `shouldSatisfy` (> leaves)
    let held = liveAfter - liveBefore
        reported = fromIntegral (ramTotal (mRam (plMeasure plan))) ∷ Word64
        output = fromIntegral (mPagesWritten (plMeasure plan) * pageSize) ∷ Word64
    -- what the plan and its window really retain stays inside what the plan reports ...
    (if held <= reported then pure () else expectationFailure ("held " <> show held <> " reported " <> show reported))
    -- ... and the plan alone retains its output pages and little else: no parsed page survives it
    (if held <= output + output `div` 4 + fromIntegral (windowBytes win) then pure () else expectationFailure ("held " <> show held <> " but the output is " <> show output))
  it "holds EVERY kind of plan to the worst-case charge: a header-only candidate of no-op writes plans at 192 writes and is refused, typed and shrinkable, at 193" $ do
    (h, keys) ← must (wide 400)
    -- every write sets the value a record already has, so the plan changes the header and nothing else (no page is written)
    let noOps n = deltaFor (hStore h) True False 1 [(k, Just (runRec 20)) | k ← take n keys]
        plan n = fillPlan h (noOps n) Ordinary
        most = 3 * maxBatchUpdates
    case plan most of
      Right (Planned p) → do
        mPagesWritten (plMeasure p) `shouldBe` 0
        must (chargeDominated p)
      other → expectationFailure ("192 no-op writes were not planned: " <> take 200 (show other))
    -- one more is outside the worst case: the typed, shrinkable refusal (it was handed to the admission unchecked)
    case plan (most + 1) of
      Right (Refused why@(Capacity (TxnRamExceeded _ _))) → shrinkable why `shouldBe` True
      other → expectationFailure ("193 no-op writes were not refused as TxnRamExceeded: " <> take 200 (show other))
    -- a caller shrinks the candidate: both halves plan, and each is charged within the worst case
    forM_ [96, 97 ∷ Int] $ \n → case plan n of
      Right (Planned p) → must (chargeDominated p)
      other → expectationFailure (show n <> " no-op writes were not planned: " <> take 200 (show other))
  it "bounds a plan's RAM below 4 MiB by ONE gate, component by component (the sum of the worst components is an account bound)" $ do
    -- the worst charge is the one builder a real plan is charged by, at worst-case arguments. At the MEASURED costs every component's
    -- worst held at once, with no read facts, is more than 4 MiB (the window at its byte limit, 256 written pages and the largest edit
    -- cannot all be one plan): the sum bounds the ACCOUNTS, and 'chargeFor' refuses (TxnRamExceeded) a plan whose own total is past the
    -- limit. The promised extremes are each planned and fit: the exact 256-page plan, the minimum removal and the discovery unit.
    let w = worstChargeWith maxTxnPages (3 * maxBatchUpdates) 0
        comps = [ramIoBuffers w, ramDecodedCopies w, ramKeys w, ramScratch w, ramPagePins w, ramRootControl w, ramContinuation w]
    all (< txnRamLimit) comps `shouldBe` True
    ramTotal w `shouldSatisfy` (> txnRamLimit)
    (minimumRemovalRam, minimumDiscoveryUnitRam) `shouldSatisfy` (\(a, b) → a <= txnRamLimit && b <= txnRamLimit)
    -- every page a plan writes is charged at what it retains in the plan's list, the buffer and what holds it
    ramIoBuffers w `shouldBe` maxTxnPages * writtenPageBytes
  it "refuses one past the 64-update batch and a tighter bound stops a batch earlier" $ do
    let cfg = either (error . show) id (mkStoreConfig smallSpec)
        h0 = newH smallSpec ident0
        s0 = hStore h0
        w = [(runKey 0 0 1, Just (runRec 3))]
    -- the delta's updates are checked against the validated 64
    let go n = planDelta cfg ident0 (storeRoots s0) (uncheckedWindow ident0 0) Ordinary (deltaFor s0 True False n w)
    case go 64 of
      Planned _ → pure ()
      other → expectationFailure (show other)
    go 65 `shouldBe` Refused (Invalid (TooManyUpdates 65))
    -- a tighter page bound stops a discovery batch after fewer updates, keeping the rest pending
    let run0 = newGroundRun smallSpec twoOpeningsGround 64
        scene = runEnv run0
    r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA)
    let h1 = runH r1
        tight = Bounds 5 txnRamLimit maxWindowPages maxWindowBytes bookkeepingReserve maxBookkeepingPages worstPlanCharge maxTypedReads readResiduePages maxMemoBytes
    (full, _, _) ← must (fillWith h1 (planDiscovery scene (hStore h1)))
    (small, _, _) ← must (fillWith h1 (planDiscoveryWith tight scene (hStore h1)))
    case (full, small) of
      (Planned a, Planned b) → do
        mUpdates (plMeasure a) `shouldSatisfy` (<= 64)
        mPagesWritten (plMeasure b) `shouldSatisfy` (<= 5)
        mUpdates (plMeasure b) `shouldSatisfy` (<= mUpdates (plMeasure a))
      other → expectationFailure (show other)
  it "a discovery batch is bounded by the work of its window, and the retry halves that work down to one write" $ do
    -- the caller's bounded retry (a fresh window with half the work, 'reduceWork') reaches discovery through the window:
    -- a plan through a window of work k plans at most k writes, so each retry plans a smaller batch than the last
    let run0 = newGroundRun smallSpec twoOpeningsGround 64
        scene = runEnv run0
    r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA)
    let h1 = runH r1
        batchAt wk = do
          (q, _, _) ← must (fillFrom h1 (limitWork wk (storeWindow (hStore h1))) (planDiscovery scene (hStore h1)))
          case q of
            Planned pl → pure (mUpdates (plMeasure pl))
            other → expectationFailure ("a batch was expected: " <> take 200 (show other)) >> fail "batch"
    -- the window of a retry: 64, then 32, ... never below one
    let ladder = takeWhile (>= 1) (iterate (\k → windowWork (reduceWork (limitWork k (storeWindow (hStore h1))) (storeWindow (hStore h1)))) 64)
    take 3 ladder `shouldBe` [64, 32, 16]
    windowWork (reduceWork (limitWork 1 (storeWindow (hStore h1))) (storeWindow (hStore h1))) `shouldBe` 1
    sizes ← mapM batchAt [64, 8, 4, 2]
    printLine ("DISCOVERY batch updates at work 64, 8, 4, 2: " <> show sizes)
    -- each smaller work plans a smaller batch than the full one, down to the least
    (sizes !! 3 < sizes !! 0) `shouldBe` True
    and (zipWith (>=) sizes (drop 1 sizes)) `shouldBe` True
  it "plans a standalone removal, which cannot shrink, with a window of exactly its at-once bound, 16 distinct pinned versions and no tail left" $ do
    -- the removal holds its whole edit at once; only the proofs of the pages it overwrites go through checkpoints
    let run0 = newGroundRun smallSpec sealedStackGround 64
    r1 ← must (removeCell run0 (tileAt 1 1 3))
    r2 ← must (removeCell r1 (tileAt 1 1 4))
    -- unrelated runs far from the scene deepen the runs tree, and the head of the free extent holds old leaves of it
    let preloadKeys = [runKey x y 10 | x ← [500 .. 560], y ← [0 .. 99]]
        chunks [] = []
        chunks xs = let (q, rest) = splitAt 40 xs in q : chunks rest
        preload h ks = do
          (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) False False 1 [(k, Just (runRec 20)) | k ← ks])
          case out of
            Committed _ → Right h'
            other → Left ("preload: " <> show other)
    hLoaded ← must (foldM preload (runH r2) (chunks preloadKeys))
    hNoTail ← must (noTailWithOldLeaves TreeRuns 200 hLoaded)
    (hP, toks) ← must (withPins (\i → (runKey (toInteger (500 + 3 * i)) (toInteger (7 * i)) 10, runRec 30)) 16 hNoTail)
    let hrec = maximum [heightOf hP t | t ← [TreeRuns, TreeLinks, TreeTodo]]
        hf = heightOf hP TreeFree
        internals = max 0 (heightOf hP TreeRetire - 1) * 1
        lim = removalWindowPages internals hf hrec 16
        bounds = standardBounds {bdWindowPages = lim, bdWindowBytes = lim * windowPageBytes}
        env = runEnv r2
        tile = tileAt 2 2 3
    (p, wEnd, _, cps) ← must (fillCounting hP (storeWindow (hStore hP)) (\w → planRemovalWith bounds env (hStore hP) w tile))
    -- the proof phase of the removal on a store with no tail holds no more probes than the pages it writes (what 'removalWorstProbes' is)
    (windowProbeCount wEnd <= removalWorstProbes) `shouldBe` True
    printLine ("REMOVAL at once: probes held " <> show (windowProbeCount wEnd) <> " of " <> show removalWorstProbes)
    case p of
      Planned pl → do
        (mWindowPages (plMeasure pl) <= lim) `shouldBe` True
        printLine ("REMOVAL at once: heights " <> show (hrec, hf, internals) <> ", window bound " <> show lim <> ", held " <> show (mWindowPages (plMeasure pl)) <> ", " <> show cps <> " checkpoints, " <> show (mPagesWritten (plMeasure pl)) <> " pages written")
      other → expectationFailure ("the removal did not fit its at-once bound of " <> show lim <> " pages: " <> take 300 (show other))
    -- and after the readers release, the same removal plans under the bound of no readers
    let released = hP {hStore = foldl (\st t → snd (releaseReader t st)) (hStore hP) toks}
        lim0 = removalWindowPages internals hf hrec 0
        bounds0 = standardBounds {bdWindowPages = lim0, bdWindowBytes = lim0 * windowPageBytes}
    (q, _, _, _) ← must (fillCounting released (storeWindow (hStore released)) (\w → planRemovalWith bounds0 env (hStore released) w tile))
    case q of
      Planned _ → pure ()
      other → expectationFailure ("the removal did not plan after the readers released, bound " <> show lim0 <> ": " <> take 300 (show other))
  it "plans a function source's chunk and a unit of its discovery within a unit of discovery's at-once bound, pages and RAM, over deep trees and 16 pinned versions" $ do
    -- the chunk that reaches the sky and the one beside it processed and drained: the cave is known, the chunk under the second is
    -- wanted for the shaft that goes down into it, and its obligation will compare the face it shares with the second
    hCaves ← must (foldM (stageThrough caveEnv) (newH smallSpec ident0) [(1, 0, 2), (0, 0, 2)] >>= drainThrough caveEnv)
    recs0 ← must (storeRecords hCaves)
    (KeyWanted (regionAt (0, 0, 1)) `elem` map fst recs0) `shouldBe` True
    -- records far from the caves deepen the trees a chunk's plans write, the links and the obligations, and the head of the free
    -- extent holds old leaves of the links tree; neither the chunk nor its comparison reads them
    let far i = RunNode (columnAt (500 + toInteger i `div` 100) (toInteger i `mod` 100)) 10
        padding =
          [(KeyLink (far i), Just (RecRoot (Root 1 False))) | i ← [0 .. 3999 ∷ Int]]
            <> [(KeyTodo (2 ^ (40 ∷ Int) + fromIntegral i), Just (RecTodo (Todo (tileAt (500 + toInteger i `div` 100) (toInteger i `mod` 100) 10) 1))) | i ← [0 .. 3999 ∷ Int]]
        chunks [] = []
        chunks xs = let (q, rest) = splitAt 40 xs in q : chunks rest
        preload h ws = do
          (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) False False 1 ws)
          case out of
            Committed _ → Right h'
            other → Left ("preload: " <> show other)
    hLoaded ← must (foldM preload hCaves (chunks padding))
    hNoTail ← must (noTailWithOldLeaves TreeLinks 200 hLoaded)
    -- each pinned version holds a links tree of its own
    (hP, _) ← must (withPins (\i → (KeyLink (far (3 * i)), RecRoot (Root 2 False))) 16 hNoTail)
    [(t, heightOf hP t >= 2) | t ← [TreeLinks, TreeTodo]] `shouldBe` [(TreeLinks, True), (TreeTodo, True)]
    let boundsOf h =
          let hrec = maximum [heightOf h t | t ← [TreeRuns, TreeLinks, TreeTodo]]
              hf = heightOf h TreeFree
              internals = max 0 (heightOf h TreeRetire - 1)
              lim = discoveryUnitWindowPages internals hf hrec 16
           in ((hrec, hf, internals), lim, standardBounds {bdWindowPages = lim, bdWindowBytes = lim * windowPageBytes})
        within what h plan = do
          let (heights, lim, bounds) = boundsOf h
          (p, _, _, cps) ← must (fillCounting h (limitWork 1 (storeWindow (hStore h))) (plan bounds))
          case p of
            Planned pl → do
              let m = plMeasure pl
              (what ∷ String, mWindowPages m <= lim, mPagesWritten m <= discoveryUnitPagesWritten, ramTotal (mRam m) <= minimumDiscoveryUnitRam) `shouldBe` (what, True, True, True)
              printLine ("FUNCTION SOURCE " <> what <> ": heights " <> show heights <> ", 16 pinned, window bound " <> show lim <> ", held " <> show (mWindowPages m) <> ", " <> show cps <> " checkpoints, " <> show (mPagesWritten m) <> " pages written")
            other → expectationFailure (what <> " did not fit a unit of discovery's at-once bound of " <> show lim <> " pages: " <> take 300 (show other))
    -- the wanted chunk: its processed record and its obligation written, its want deleted
    within "the chunk" hP (\bounds w → planChunkWith bounds caveEnv (hStore hP) w (regionAt (0, 0, 1)))
    -- committed, its first unit compares the face it shares with the chunk above it: two links and its obligation
    hStaged ← must (stageThrough caveEnv hP (0, 0, 1))
    within "a unit of its discovery" hStaged (\bounds w → planDiscoveryWith bounds caveEnv (hStore hStaged) w)
  it "with no retirement entry left and the loose list at exactly its cap: a removal plans, and maintenance still drains the list to its soft cap" $ do
    let run0 = newGroundRun smallSpec sealedStackGround 64
    r1 ← must (removeCell run0 (tileAt 1 1 3))
    r2 ← must (removeCell r1 (tileAt 1 1 4))
    -- every entry reclaimed: nothing is left to reclaim
    (hClean, _) ← must (reclaimAll (runH r2))
    (rRetiredPages (storeRoots (hStore hClean))) `shouldBe` 0
    let roots = storeRoots (hStore hClean)
        extra = looseCap - length (rLoose roots)
        fresh = [PageNo (rHw roots + fromIntegral i) | i ← [0 .. extra - 1]]
        hFull = hClean {hStore = modifyRoots (\r → r {rHw = rHw r + fromIntegral extra, rLoose = rLoose r ++ fresh}) (hStore hClean)}
    length (rLoose (storeRoots (hStore hFull))) `shouldBe` looseCap
    must (checkH hFull)
    -- the atomic removal fits: an ordinary plan takes loose pages first and replaces no more pages than it writes
    (p, _, _, _) ← must (fillCounting hFull (storeWindow (hStore hFull)) (\w → planRemoval (runEnv r2) (hStore hFull) w (tileAt 2 2 3)))
    case p of
      Planned pl → do
        h1 ← must (commitPlan hFull pl)
        must (checkH h1)
        (length (rLoose (storeRoots (hStore h1))) <= looseCap) `shouldBe` True
      other → expectationFailure ("a removal at a full loose list was not planned: " <> take 200 (show other))
    -- and maintenance is owed with nothing to reclaim: it spills, each transaction lowering the list, until the soft cap, and every
    -- spill keeps the mark of the region the two removals changed
    let marked = Set.singleton (0, 0, 0)
    must (marksH hFull) `shouldReturn` marked
    let spillAll h n
          | not (maintenanceOwed (hStore h)) = Right h
          | n > (200 ∷ Int) = Left "the drain did not end"
          | otherwise = do
              (m, _, _) ← fillWith h (planMaintenance (hStore h))
              let l = length (rLoose (storeRoots (hStore h)))
              case m of
                Planned pl → do
                  h' ← commitPlan h pl
                  marks ← marksH h'
                  if marks /= marked then Left ("spill " <> show n <> " changed the marks to " <> show (Set.toList marks)) else Right ()
                  if mFreed (plMeasure pl) == 0 && length (rLoose (storeRoots (hStore h'))) < l then spillAll h' (n + 1) else Left ("a spill did not lower the list: " <> show (l, length (rLoose (storeRoots (hStore h')))))
                other → Left ("maintenance with nothing to reclaim answered " <> take 200 (show other))
    hDone ← must (spillAll hFull 0)
    length (rLoose (storeRoots (hStore hDone))) `shouldBe` looseSoftCap
    must (checkH hDone)
  it "fits the supported minimum removal at the format's worst-case height, in the smallest and default allowances" $ do
    forM_ [smallSpec, defaultStoreSpec, specOf (64 * 1024 * 1024) (Just (40 * 1024 * 1024))] $ \spec' → do
      cfg ← must (either (Left . show) Right (mkStoreConfig spec'))
      minimumRemovalFeasible cfg `shouldBe` Right ()
    minimumRemovalPages `shouldSatisfy` (<= maxTxnPages)
    minimumRemovalRam `shouldSatisfy` (<= txnRamLimit)
    -- and a real removal in an empty workspace is far below that bound
    let run0 = newGroundRun smallSpec sealedStackGround 64
    r1 ← must (removeCell run0 (tileAt 1 1 3))
    case runPlans r1 of
      (p : _) → do
        mPagesWritten (plMeasure p) `shouldSatisfy` (<= minimumRemovalPages)
        mUpdates (plMeasure p) `shouldSatisfy` (<= 1)
      [] → expectationFailure "a plan was expected"
    worstUpdatePages (maxLevel + 1) `shouldBe` 17
    bookkeepingReserve `shouldBe` 68
  it "allocates no more for an edit, a read, a reclamation step or a usage report in a history forty times larger" $ do
    (hBig, keysBig) ← readFixture wide20000
    rows ← allocationRatios hBig keysBig
    forM_ rows $ \(name, small, big) → do
      let ratio = fromIntegral big / fromIntegral (max 1 small) ∷ Double
      case name of
        "a usage and control report" → big `shouldSatisfy` (<= small + 4096)
        -- the control shows the observation would notice a history-sized structure
        "control: a map of every record key" → ratio `shouldSatisfy` (> 10.0)
        -- an edit proves each page it writes is owned by no retirement entry by one descent of
        -- the retired-page index per page: in a small history they share one leaf, in a large
        -- one each meets its own, so the ratio is bounded by the pages written and not by the
        -- history (see the plateau example below)
        "a one-record edit plan" → (name, ratio < 12.0) `shouldBe` (name, True)
        _ → (name, ratio < 3.0) `shouldBe` (name, True)
  it "keeps nothing of a page buffer behind a probe, and bounds the probes a window may hold" $ do
    enabled ← getRTSStatsEnabled
    enabled `shouldBe` True
    let cfg = either (error . show) id (mkStoreConfig smallSpec)
        total = cfgUsablePages cfg
        roots = storeRoots (hStore (newH smallSpec ident0))
        leaf n = Page TreeRuns 0 (PageNo n) (Leaf [(encodeKey (runKey 0 0 (10 * toInteger n)), encodeValue emptyPalette (runRec (10 * toInteger n + 3)))])
        -- each buffer is a slice of one large read, the shape that keeps the whole read alive
        bigRead ∷ Word64 → BS.ByteString
        bigRead n = BS.concat [either (error . show) id (encodePage ident0 (leaf i)) | i ← [1 .. n]]
        sliceOf ∷ BS.ByteString → Word64 → BS.ByteString
        sliceOf big i = BS.take pageSize (BS.drop (fromIntegral (i - 1) * pageSize) big)
        probes n = let big = bigRead n in foldl (\w i → windowProbe total (PageNo i) (sliceOf big i) w) (uncheckedWindow ident0 0) [1 .. n]
    liveBefore ← liveBytes
    w ← evaluate (let w' = probes 500 in windowProbeCount w' `seq` w')
    liveAfter ← liveBytes
    windowProbeCount w `shouldBe` 500
    -- what the probes really retain stays inside what they account, and far below the pages they were read from
    let held = liveAfter - liveBefore
    (if held <= fromIntegral (windowProbeBytes w) then pure () else expectationFailure ("held " <> show held <> " but accounted " <> show (windowProbeBytes w)))
    held `shouldSatisfy` (< 500 * fromIntegral pageSize `div` 4)
    -- a window never keeps the caller's buffer: one page of a large read keeps one page
    liveBefore2 ← liveBytes
    w2 ← evaluate (let big = bigRead 500 in either (error . show) id (windowInsert total (PageNo 1) (sliceOf big 1) (uncheckedWindow ident0 0)))
    liveAfter2 ← liveBytes
    windowSize w2 `shouldBe` 1
    (liveAfter2 - liveBefore2) `shouldSatisfy` (< 4 * fromIntegral pageSize)
    -- a window with more probes than a plan may hold is refused, not planned through
    let d = deltaFor (hStore (newH smallSpec ident0)) True False 1 [(runKey 0 0 1, Just (runRec 3))]
        manyProbes = foldl (\x i → windowProbe total (PageNo i) (BS.replicate pageSize 0) x) (uncheckedWindow ident0 0) [1 .. fromIntegral (maxWindowProbes + 1)]
    windowProbeCount manyProbes `shouldBe` maxWindowProbes + 1
    planDelta cfg ident0 roots manyProbes Ordinary d `shouldBe` Refused (Capacity (ProbesExceeded (maxWindowProbes + 1) maxWindowProbes))
    -- exactly the bound is accepted
    let atBound = foldl (\x i → windowProbe total (PageNo i) (BS.replicate pageSize 0) x) (uncheckedWindow ident0 0) [1 .. fromIntegral maxWindowProbes]
    case planDelta cfg ident0 roots atBound Ordinary d of
      Planned _ → pure ()
      other → expectationFailure (show other)
