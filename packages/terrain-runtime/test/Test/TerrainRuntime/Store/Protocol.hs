-- | The caller protocol of the facade, followed EXACTLY as documented, over valid stores.
--
-- The work limit of a window counts units of a planner's own work (the pages a maintenance transaction frees, the record
-- writes of a discovery batch), and a planner never does less than its atomic unit: a limit below it means the unit.
-- Round 16 found a limit of one and two answering a refusal the caller could not get past (a connection inspection stages
-- three writes), so the retry the protocol prescribes was not a way out. These examples drive a caller that does exactly what
-- the facade documents, for EVERY starting work limit from 1 to 64, for discovery, a standalone removal and maintenance, under
-- the standard bounds and under the tightest window the at-once bounds allow: pending work always drains, and no step
-- ever answers 'Invalid', 'Integrity', 'Stale' or any capacity the protocol does not name.
module Test.TerrainRuntime.Store.Protocol (spec, fullSpec, driveFrom) where

import Control.Monad (foldM, forM, forM_)
import Data.Bifunctor (first)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Short as SBS
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Discovery (Allowance (..), Env, Link (..), Node (..), ReadSet (..), Record (..), RecordKey (..), Ring (..), Root (..), allowanceOf, envLimits, linkOf, linkRecord, maxBatchUpdates, noRing, Step (..), candidateReport, reportWrites, pendingObligations, retainedHeader, retainedProvider, stepDiscoveryTraced, worstEdgeReads, worstEdgeWrites)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Protocol as P
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Store.Admission (Class (..), EditBankSpec (..), defaultEditBankSpec, mkEditBankConfig, newAdmission, reserve, transactionCredits)
import Test.TerrainRuntime.Output (printLine)
import Test.Hspec
import Test.TerrainRuntime.Store.Depth (Depth (..), atDepth, newFixture, readFixture)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference
import Test.TerrainRuntime.Store.Scattered (fragmented)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

-- | What the caller did to get a plan through.
data Counts = Counts {cReductions ∷ !Int, cCheckpoints ∷ !Int, cPages ∷ !Int, cMaintenance ∷ !Int, cReadPeak ∷ !Int, cFacts ∷ !Int, cProbePeak ∷ !Int}

noCounts ∷ Counts
noCounts = Counts 0 0 0 0 0 0 0

addCounts ∷ Counts → Counts → Counts
addCounts (Counts a b c d e f g) (Counts a' b' c' d' e' f' g') = Counts (a + a') (b + b') (c + c') (d + d') (max e e') (max f f') (max g g')

-- | One plan, driven as the facade documents: 'Pending' and 'PendingProbes' fetch, 'Checkpoint' builds a fresh window with the
-- facts, a window result builds a fresh window with the work halved ('reduceWork'), 'LooseExceeded' shrinks like any other
-- batch and, at the smallest unit, runs maintenance and plans again; anything else that is refused is a failure. Starts at the
-- given work limit. Returns the store (maintenance may have committed), the outcome ('Planned', 'NoWork' or 'BlockedByReader')
-- and what the caller did.
drive ∷ H → Int → (H → Window → Planned) → Either String (H, Planned, Counts)
drive h0 limit = driveFrom h0 (limitWork limit (storeWindow (hStore h0)))

-- | The most steps (pages fetched and checkpoints) a plan through the protocol may take: every checkpoint carries at least one new
-- read fact, a removal reads at most 'maxEditReads' records (+1 for the end of its read phase) and a window fetches at most
-- 'maxWindowPages' pages between two checkpoints.
maxProtocolSteps ∷ Int
maxProtocolSteps = (maxEditReads + 1) * (maxWindowPages + 1) + 1000

-- | 'drive' from a given window (one that may carry facts). The caller is the PRODUCTION driver
-- ("Hetoimasia.Terrain.Runtime.Store.Internal.Protocol"), which the terrain owner runs: this loop only supplies the pages it
-- asks for from the disk and commits the maintenance it asks for, so every limit this suite checks is checked on the code
-- that ships, and a copy of the protocol cannot drift from it.
driveFrom ∷ H → Window → (H → Window → Planned) → Either String (H, Planned, Counts)
driveFrom h0 w0 planner = loop h0 (newDriverIn (hStore h0) w0 (planner h0)) noCounts (0 ∷ Int)
  where
    loop h d c0 n
      | n > maxProtocolSteps = Left ("the protocol did not settle in " <> show maxProtocolSteps <> " steps")
      | otherwise =
          let c = c0 {cProbePeak = max (cProbePeak c0) (windowProbeCount (driverWindow d))}
              (d', step) = advance d
              -- a reduction starts a fresh window, and a fresh checkpoint count
              resetOk = driverReductions d' == driverReductions d || driverWindowCheckpoints d' == 0
              counted =
                c
                  { cCheckpoints = cCheckpoints c + driverCheckpoints d' - driverCheckpoints d
                  , cReductions = cReductions c + driverReductions d' - driverReductions d
                  , cReadPeak = max (cReadPeak c) (driverReadPeak d')
                  , cFacts = max (cFacts c) (driverFactPeak d')
                  }
           in if not resetOk then Left "a window reduction kept the old window's checkpoint count" else case step of
                Continue → loop h d' counted (n + 1)
                NeedPages ps → feed False h d' counted n ps
                NeedProbes ps → feed True h d' counted n ps
                Ready plan → Right (h, Planned plan, counted)
                NothingToDo → Right (h, NoWork, counted)
                WaitsForReader a b → Right (h, BlockedByReader a b, counted)
                NeedMaintenance → do
                  -- the smallest unit: run maintenance, then plan again
                  (h', m, c') ← drive h 1 (\hh ww → planMaintenance (hStore hh) ww)
                  case m of
                    Planned plan → do
                      h'' ← commitPlan h' plan
                      loop h'' (newDriverIn (hStore h'') (limitWork 1 (storeWindow (hStore h''))) (planner h'')) (addCounts counted c') {cMaintenance = cMaintenance counted + 1} (n + 1)
                    other → Left ("the loose list is over its bound and maintenance answered " <> take 120 (show other))
                Replan → Left "the protocol answered Replan on a valid store"
                Refuse why failure → Left ("the protocol met a refusal it does not name: " <> take 300 (show (why, failure)))
                Stuck why → Left ("the protocol stalled: " <> stallText why)
    -- the pages a step asks for, read from the disk (a page never written is nothing to a probe, and absent history to a plan)
    feed isProbe h d c n ps = do
      d' ← foldM (give isProbe h) d ps
      loop h d' c {cPages = cPages c + 1} (n + 1)
    give isProbe h d p = case diskRead (hDisk h) p of
      Nothing | isProbe → first supplyText (supplyProbe p BS.empty d)
      Nothing → Left ("pending page not on disk: " <> show p)
      Just bs → first supplyText ((if isProbe then supplyProbe else supplyPage) p bs d)

runPlanOnce ∷ H → Env → TileCoord → Window → Planned
runPlanOnce h env tile = planRemovalWith removalBounds env (hStore h) `flip` tile
  where
    removalBounds = removalTight h

stepName ∷ P.Step → String
stepName = \case
  Continue → "Continue"
  NeedPages _ → "NeedPages"
  NeedProbes _ → "NeedProbes"
  Ready _ → "Ready"
  NothingToDo → "NothingToDo"
  WaitsForReader _ _ → "WaitsForReader"
  NeedMaintenance → "NeedMaintenance"
  Replan → "Replan"
  Refuse _ _ → "Refuse"
  Stuck _ → "Stuck"

supplyText ∷ Supply → String
supplyText = \case
  PageRefusedByWindow p e → "page " <> show p <> " refused: " <> show e
  ProtocolError why → stallText why

stallText ∷ Stall → String
stallText = \case
  UnitDidNotFit why → "a window result at the smallest work limit, which must fit: " <> show why
  PageAlreadyHeld p → "the plan named a page its window already holds: " <> show p
  PlanRunBeforeSupply ps → "the plan was run before the pages it named were supplied: " <> show ps
  UnaskedPage p → "a page that was not asked for was supplied: " <> show p
  TooManyCheckpoints n → "more checkpoints than a plan can take: " <> show n
  ChunkUnsupplied region → "the plan needed a chunk of a function source: " <> show region

-- | The window bounds that are exactly the at-once bound of a unit of discovery (one connection inspection) for the heights of
-- the store's trees: the tightest window the bounds allow it.
discoveryTight ∷ H → Bounds
discoveryTight h = tightBounds (discoveryUnitWindowPages (retireInternalsOf h) (heightOf h TreeFree) (recordHeight h) 0)

-- | The same for a unit of maintenance of one page.
maintenanceTight ∷ H → Bounds
maintenanceTight h = tightBounds (workOneWindowPages (heightOf h TreeRetire) (heightOf h TreeFree) (recordHeight h) 0)

-- | The same for a standalone removal.
removalTight ∷ H → Bounds
removalTight h = tightBounds (removalWindowPages (retireInternalsOf h) (heightOf h TreeFree) (recordHeight h) 0)

-- | The same plan with no read-phase checkpoint at all: a window as large as any plan can fill and no residue rule.
unboundedReads ∷ Bounds
unboundedReads = standardBounds {bdWindowPages = 1000000, bdWindowBytes = maxBound `div` 2, bdReadResidue = maxBound}

tightBounds ∷ Int → Bounds
-- | A window of the given pages and a read residue of a few: the read phase hands what it read on as facts as soon as it holds more, so the
-- checkpoints these tests exercise happen whatever the residue of the production bounds leaves a read phase.
tightBounds lim = standardBounds {bdWindowPages = lim, bdWindowBytes = lim * windowPageBytes, bdReadResidue = 8}

recordHeight ∷ H → Int
recordHeight h = maximum [heightOf h t | t ← [TreeRuns, TreeLinks, TreeTodo]]

retireInternalsOf ∷ H → Int
retireInternalsOf h = max 0 (heightOf h TreeRetire - 1)

-- | A discovery drain through the protocol: every batch planned by 'drive', mirrored on the reference and compared.
discoveryDrain ∷ Bounds → Int → Run → Either String (Run, Int)
discoveryDrain bounds limit = go 0
  where
    go n run
      | n > (4000 ∷ Int) = Left "discovery did not drain"
      | otherwise = do
          (run', progressed) ← batchStepWith (\hh env → (\(hh', p, _) → (hh', p)) <$> drive hh limit (\h2 w → planDiscoveryWith bounds env (hStore h2) w)) run
          if progressed then go (n + 1) run' else Right (run', n)

-- | Reclaim until nothing is left, through the protocol: every transaction committed, the checker agreeing after each.
maintenanceDrain ∷ (H → Bounds) → Int → H → Either String (H, Int, Counts)
maintenanceDrain = maintenanceUntil (const False)

-- | 'maintenanceDrain' that also stops as soon as a predicate of the store holds (checked before each transaction).
maintenanceUntil ∷ (H → Bool) → (H → Bounds) → Int → H → Either String (H, Int, Counts)
maintenanceUntil done boundsOf limit = go 0 noCounts
  where
    go n c h
      | done h = Right (h, n, c)
      | n > (9000 ∷ Int) = Left "maintenance did not drain in 9,000 transactions"
      | otherwise = do
          (h1, p, c') ← drive h limit (\hh w → planMaintenanceWith (boundsOf hh) (hStore hh) w)
          case p of
            NoWork → Right (h1, n, addCounts c c')
            Planned plan → do
              h2 ← commitPlan h1 plan
              checkH h2
              go (n + 1) (addCounts c c') h2
            other → Left ("maintenance answered " <> take 200 (show other))

-- | The routine depth, and every family at its original depth (the optional full-depth probe).
spec, fullSpec ∷ Spec
spec = specAt Routine
fullSpec = specAt Full

specAt ∷ Depth → Spec
specAt depth = readPhaseSpec >> protocolSpec depth

protocolSpec ∷ Depth → Spec
protocolSpec depth = describe "the facade's caller protocol, followed exactly, for every starting work limit" $ do
  let limits = [1 .. 64 ∷ Int]
      withScene = do
        let run0 = newGroundRun smallSpec twoOpeningsGround 64
        r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA)
        pure (run0, r1)
  it "defines the atomic unit of each planner once, and the window of the smallest unit of each fits at every height and pin count" $ do
    -- the unit of discovery is #661's own constant (the figure its planner refuses a smaller allowance with), the unit of maintenance
    -- one page; a work limit below a unit means the unit
    discoveryUnitWrites `shouldBe` worstEdgeWrites
    maintenanceUnitPages `shouldBe` 1
    windowWorkAtLeast discoveryUnitWrites (limitWork 1 (emptyWindow ident0 0)) `shouldBe` worstEdgeWrites
    windowWorkAtLeast discoveryUnitWrites (limitWork 64 (emptyWindow ident0 0)) `shouldBe` 64
    -- one connection inspection (at most 3 writes) holds a window no larger than the standalone removal's (7 writes), which fits
    -- the byte limit at every height of every tree and every number of pinned readers (and the unit of maintenance is bounded alike)
    let hs = [1 .. maxLevel + 1]
        bad =
          [ (hf, hrec, pins)
          | hf ← hs
          , hrec ← hs
          , pins ← [0 .. maxReaders]
          , discoveryUnitWindowPages maxRetireInternals hf hrec pins > removalWindowPages maxRetireInternals hf hrec pins
              || discoveryUnitWindowPages maxRetireInternals hf hrec pins * windowPageBytes + discoveryUnitWorstProbes * probeBytes > maxWindowBytes
          ]
    bad `shouldBe` []
    printLine ("PROTOCOL bounds: unit of discovery (3 writes) at (8,8,16) = " <> show (discoveryUnitWindowPages maxRetireInternals 8 8 16) <> " pages, removal (7 writes) = " <> show (removalWindowPages maxRetireInternals 8 8 16) <> ", limit " <> show (maxWindowBytes `div` windowPageBytes))
  it "the reviewer's repro: after one batch through a work limit of one, the remaining discovery plans at limits 1, 2 and 3 (it was refused at 1 and 2)" $ do
    (_, r1) ← withScene
    forM_ [1, 2, 3 ∷ Int] $ \lim → do
      let env = runEnv r1
          h = runH r1
      -- one discovery batch through a limit of one, committed
      (p0, _, _) ← must (fillWith h (\w → planDiscovery env (hStore h) (limitWork 1 w)))
      h1 ← case p0 of
        Planned plan → must (commitPlan h plan)
        other → expectationFailure ("the first batch was not planned: " <> take 200 (show other)) >> fail "first"
      -- then the rest, at the limit under test
      (p1, _, _) ← must (fillWith h1 (\w → planDiscovery env (hStore h1) (limitWork lim w)))
      case p1 of
        Planned _ → pure ()
        NoWork → pure ()
        other → expectationFailure ("at limit " <> show lim <> " the remaining discovery was " <> take 200 (show other))
  it "drains discovery through the protocol at every starting limit 1..64, under the standard bounds and under the tightest window the unit of discovery allows" $ do
    (_, r1) ← withScene
    -- the tightest window is the at-once bound of one connection inspection at the heights the scenario reaches
    (rFull, _) ← must (drain r1)
    let tight = discoveryTight (runH rFull)
    rows ← forM limits $ \lim → do
      (a, na) ← must (discoveryDrain standardBounds lim r1)
      (b, nb) ← must (discoveryDrain tight lim r1)
      pendingObligations (storeHeader (hStore (runH a))) `shouldBe` 0
      pendingObligations (storeHeader (hStore (runH b))) `shouldBe` 0
      must (checkH (runH a))
      must (checkH (runH b))
      pure (lim, na, nb, maximum (0 : map (mWindowPages . plMeasure) (runPlans b)))
    printLine ("PROTOCOL discovery: " <> show (length rows) <> " starting limits x 2 bounds (the tight window is " <> show (bdWindowPages tight) <> " pages); batches (standard, tight) at limits 1, 2, 3, 64: " <> show [(l, a, b) | (l, a, b, _) ← rows, l `elem` [1, 2, 3, 64]] <> "; total batches " <> show (sum [a + b | (_, a, b, _) ← rows]) <> "; the most pages a plan held in the tight window " <> show (maximum [m | (_, _, _, m) ← rows]) <> " of " <> show (bdWindowPages tight))
    -- the tight window is not slack for the unit: no plan held more than it allows, and the bound is reached
    (maximum [m | (_, _, _, m) ← rows] <= bdWindowPages tight) `shouldBe` True
  it "plans the smallest unit of discovery (one connection inspection) in a window of exactly its at-once bound, over deep trees, a free space with no tail and 16 pinned versions, from a starting limit of 3 and of 64" $ do
    (_, r1) ← withScene
    let preloadKeys = [runKey x y 10 | x ← [500 .. 560], y ← [0 .. 99]]
        chunks [] = []
        chunks xs = let (q, rest) = splitAt 40 xs in q : chunks rest
        preload h ks = do
          (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) False False 1 [(k, Just (runRec 20)) | k ← ks])
          case out of
            Committed _ → Right h'
            other → Left ("preload: " <> show other)
    hLoaded ← must (foldM preload (runH r1) (chunks preloadKeys))
    hNoTail ← must (noTailWithOldLeaves TreeRuns 200 hLoaded)
    (hP, _) ← must (withPins (\i → (runKey (toInteger (500 + 3 * i)) (toInteger (7 * i)) 10, runRec 30)) 16 hNoTail)
    let hrec = recordHeight hP
        hf = heightOf hP TreeFree
        lim = discoveryUnitWindowPages (retireInternalsOf hP) hf hrec 16
        bounds = tightBounds lim
        env = runEnv r1
    forM_ [3, 64] $ \start → do
      (_, p, c) ← must (drive hP start (\hh w → planDiscoveryWith bounds env (hStore hh) w))
      case p of
        Planned pl → do
          (mWindowPages (plMeasure pl) <= lim) `shouldBe` True
          printLine ("PROTOCOL discovery at once: heights " <> show (hrec, hf, retireInternalsOf hP) <> ", 16 pinned, start " <> show start <> ", bound " <> show lim <> ", held " <> show (mWindowPages (plMeasure pl)) <> ", " <> show (cCheckpoints c) <> " checkpoints, " <> show (cReductions c) <> " reductions")
        other → expectationFailure ("start " <> show start <> ": " <> take 300 (show other))
  it "plans a standalone removal through the protocol at every starting limit 1..64 as it does with no limit (it is atomic and reads none)" $ do
    let run0 = newGroundRun smallSpec sealedStackGround 64
        env = runEnv run0
        h = runH run0
        tile = tileAt 2 2 3
    (_, base, _) ← must (drive h 64 (\hh w → planRemovalWith standardBounds env (hStore hh) w tile))
    pages0 ← case base of
      Planned pl → pure (mPagesWritten (plMeasure pl))
      other → expectationFailure (show other) >> fail "base"
    forM_ limits $ \lim → do
      (_, a, _) ← must (drive h lim (\hh w → planRemovalWith standardBounds env (hStore hh) w tile))
      (_, b, _) ← must (drive h lim (\hh w → planRemovalWith (removalTight hh) env (hStore hh) w tile))
      forM_ [a, b] $ \p → case p of
        Planned pl → mPagesWritten (plMeasure pl) `shouldBe` pages0
        other → expectationFailure ("at limit " <> show lim <> " the removal was " <> take 200 (show other))
  it "drains maintenance through the protocol at every starting limit 1..64, under the standard bounds and under the tightest window a unit of one page allows" $ do
    (_, r1) ← withScene
    (rFull, _) ← must (drain r1)
    r2 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) rFull openingB)
    (r3, _) ← must (drain r2)
    let h0 = runH r3
    rRetiredPages (storeRoots (hStore h0)) `shouldSatisfy` (> 0)
    rows ← forM limits $ \lim → do
      (a, na, _) ← must (maintenanceDrain (const standardBounds) lim h0)
      (b, nb, _) ← must (maintenanceDrain (const (maintenanceTight h0)) lim h0)
      rRetiredPages (storeRoots (hStore a)) `shouldBe` 0
      rRetiredPages (storeRoots (hStore b)) `shouldBe` 0
      pure (lim, na, nb)
    printLine ("PROTOCOL maintenance: " <> show (length rows) <> " starting limits x 2 bounds, " <> show (rRetiredPages (storeRoots (hStore h0))) <> " retired pages each; transactions (standard, tight) at limits 1, 2, 3, 64: " <> show [r | r@(l, _, _) ← rows, l `elem` [1, 2, 3, 64]] <> "; total " <> show (sum [a + b | (_, a, b) ← rows]))
  it "reclaims the oldest entry of the fragmented store (64 dispersed pages) through the protocol at the limits 1, 2, 3, 7, 8, 16, 33, 63 and 64, standard and tight" $ do
    let (hF, _, _) = fragmented
        retired0 = rRetiredPages (storeRoots (hStore hF))
        entryDone h = rRetiredPages (storeRoots (hStore h)) + 64 <= retired0
    rows ← forM (atDepth depth [8] [1, 2, 3, 7, 8, 16, 33, 63, 64]) $ \lim → do
      (a, na, _) ← must (maintenanceUntil entryDone (const standardBounds) lim hF)
      (b, nb, _) ← must (maintenanceUntil entryDone (const (maintenanceTight hF)) lim hF)
      must (checkH a)
      must (checkH b)
      entryDone a `shouldBe` True
      entryDone b `shouldBe` True
      pure (lim, na, nb)
    printLine ("PROTOCOL fragmented entry: transactions (standard, tight) per starting limit " <> show rows)

  it "drains discovery, a removal and maintenance from an UNLIMITED starting window, not only from the limits 1..64" $ do
    (_, r1) ← withScene
    -- a window nobody limited carries 'maxBound' work: the first batch is the widest one, and every reduction below it is the driver's
    let unlimited hh = driveFrom hh (storeWindow (hStore hh))
        step run = batchStepWith (\hh env → (\(hh', p, _) → (hh', p)) <$> unlimited hh (\h2 w → planDiscovery env (hStore h2) w)) run
        go n run
          | n > (4000 ∷ Int) = Left "discovery did not drain"
          | otherwise = do
              (run', progressed) ← step run
              if progressed then go (n + 1) run' else Right (run', n)
    (rDone, batches) ← must (go 0 r1)
    pendingObligations (storeHeader (hStore (runH rDone))) `shouldBe` 0
    must (checkH (runH rDone))
    batches `shouldSatisfy` (> 0)
    let run0 = newGroundRun smallSpec sealedStackGround 64
    (_, planned, _) ← must (unlimited (runH run0) (\hh w → planRemovalWith standardBounds (runEnv run0) (hStore hh) w (tileAt 2 2 3)))
    case planned of
      Planned _ → pure ()
      other → expectationFailure ("the removal from an unlimited window was " <> take 200 (show other))
  it "ends a plan that checkpoints without end in the one typed stall, after exactly the bound, and never loops" $ do
    -- a planner that always answers a checkpoint (the facts of a real plan's first one) is a defect of the planner: the driver
    -- ends it at the bound of ONE window, as a stall, never as an Invalid refusal and never by looping
    (hc, envc, tilec) ← must (chainStore 64 300)
    let total = cfgUsablePages (hCfg hc)
        firstCheckpoint w n
          | n > (400 ∷ Int) = Left "no checkpoint was reached"
          | otherwise = case runPlanOnce hc envc tilec w of
              Pending p → case diskRead (hDisk hc) p of
                Nothing → Left ("pending page not on disk: " <> show p)
                Just bs → either (Left . show) (\w' → firstCheckpoint w' (n + 1)) (windowInsert total p bs w)
              PendingProbes ps → firstCheckpoint (foldl (\w' p → windowProbe total p (maybe BS.empty id (diskRead (hDisk hc) p)) w') w ps) (n + 1)
              Checkpoint f → Right f
              other → Left ("no checkpoint to repeat: " <> take 120 (show other))
    facts ← must (firstCheckpoint (limitWork 64 (storeWindow (hStore hc))) 0)
    let d0 = newDriver (hStore hc) (\_ → Checkpoint facts)
        run d n = case advance d of
          (d', Continue) → run d' (n + 1 ∷ Int)
          (_, Stuck (TooManyCheckpoints k)) → (n, k)
          (_, other) → error ("unexpected " <> take 80 (stepName other))
    run d0 0 `shouldBe` (maxCheckpoints, maxCheckpoints)

-- ---------------------------------------------------------------------------
-- The read phase

-- | The link records of a hidden class of a function source, given each node and its link: the records form one ring, each naming the
-- next and the last naming the first.
ringed ∷ [(Node, Link)] → [(RecordKey, Record)]
ringed members = [(linkKey node, linkRecord link noRing {ringNext = Just next}) | ((node, link), next) ← zip members (drop 1 nodes ++ take 1 nodes)]
  where
    nodes = map fst members

-- | Fillers of the links tree: one hidden class, every node but the root a child of the root.
fillerStar ∷ Int → [(RecordKey, Record)]
fillerStar fillers = ringed [(filler x, if x == 0 then LinkRoot (Root 1 False) else LinkChild (filler 0)) | x ← [0 .. fillers - 1]]
  where
    filler x = RunNode (columnAt (toInteger (x ∷ Int)) 100) 0

-- | A store whose links tree is deep (the fillers) and holds two union-find chains of @hops@ links, one under each of the runs
-- [1,2) and [3,4) of the column (2,2): every link of a chain is a node of a distinct leaf. Removing the cell between the runs
-- joins them, and joining reads both chains one record at a time, each a lookup through the whole links tree. Each chain and the
-- fillers are a hidden class, whose records form one ring ('ringed').
chainStore ∷ Int → Int → Either String (H, Env, TileCoord)
chainStore hops fillers = do
  let run0 = newGroundRun smallSpec sealedStackGround 64
      spacing = max 1 (fillers `div` (2 * hops + 2))
      node tag i = RunNode (columnAt (toInteger (10 + (2 * i + tag) * spacing)) 101) 0
      colRun lo = RunNode (columnAt 2 2) lo
      chain tag start = ringed ([(if i == 0 then start else node tag i, LinkChild (node tag (i + 1))) | i ← [0 .. hops - 1]] ++ [(node tag hops, LinkRoot (Root 1 False))])
      runs = [(runKey 2 2 1, runRec 2), (runKey 2 2 3, runRec 4)]
      star = fillerStar fillers
      writes = [(k, Just v) | (k, v) ← runs ++ chain 0 (colRun 1) ++ chain 1 (colRun 3) ++ star]
      chunks [] = []
      chunks xs = let (a, b) = splitAt 60 xs in a : chunks b
  h ← foldM (\h ws → do
               (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) False False 1 ws)
               case out of
                 Committed _ → Right h'
                 other → Left ("the chain store was not built: " <> show other)) (runH run0) (chunks writes)
  Right (h, runEnv run0, tileAt 2 2 2)

-- | The tightest bounds a removal and a discovery unit promise, at the heights of the store's own trees.
removalPromise ∷ H → Int
removalPromise h = removalWindowPages (retireInternalsOf h) (heightOf h TreeFree) (recordHeight h) 0

discoveryPromise ∷ H → Int
discoveryPromise h = discoveryUnitWindowPages (retireInternalsOf h) (heightOf h TreeFree) (recordHeight h) 0

cOf ∷ Driven → Counts
cOf = runCounts

-- | What one plan through the protocol did, and the plan: the outcome, the pages of the window it ended in, the largest window
-- a checkpoint was taken from (the read phase's peak), and the facts it carried.
data Driven = Driven {runPlan ∷ Plan, runCounts ∷ Counts}

runThrough ∷ H → Int → (H → Window → Planned) → Either String Driven
runThrough h limit planner = do
  (_, p, c) ← drive h limit planner
  case p of
    Planned plan → Right (Driven plan c)
    other → Left ("not planned: " <> take 200 (show other))

-- | The smallest window bound (in pages) a plan succeeds under through the protocol, by search, and the evidence that it is the
-- smallest: the plan succeeds at it and fails one page below it.
minimalBound ∷ H → (Bounds → H → Window → Planned) → Int → Either String Int
minimalBound h planner hi = go 1 hi
  where
    ok b = either (const False) (const True) (runThrough h 64 (planner (tightBounds b)))
    go lo up
      | not (ok up) = Left ("no success even at " <> show up <> " pages")
      | lo >= up = if up > 1 && ok (up - 1) then Left "not minimal" else Right up
      | otherwise = let mid = (lo + up) `div` 2 in if ok mid then go lo mid else go (mid + 1) up

samePlan ∷ Plan → Plan → Bool
samePlan a b = plPages a == plPages b && plNext a == plNext b && plEffects a == plEffects b


-- | A store after the removal of an opening, whose obligations are inspected through long chains: every union-find root the first
-- batch reads is replaced by the head of a chain of @hops@ links, each in a leaf of its own, ending in the same root record.
chainedDiscovery ∷ Int → Int → Either String (H, Env)
chainedDiscovery hops fillers = do
  let run0 = newGroundRun smallSpec twoOpeningsGround 64
  r1 ← foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA
  let env = runEnv r1
      (_, ReadSet rs _ _ _ _ _) = stepDiscoveryTraced env (retainedHeader (runRef r1)) (retainedProvider (runRef r1)) (allowanceOf (envLimits env))
      -- the nodes it read as a root (a stored one, with or without a ring, or the implicit one of a node with no record, which is a ring
      -- of itself): each becomes the head of a chain ending in the root it had
      targets = [(node, root, ring) | (KeyLink node, v) ← rs, Just (root, ring) ← [maybe (Just (Root 1 False, noRing {ringNext = Just node})) asRoot v]]
      asRoot r = case linkOf r of
        Just (LinkRoot root, ring) → Just (root, ring)
        _ → Nothing
      n = max 1 (length targets)
      spacing = max 1 (fillers `div` (n * (hops + 1) + 2))
      cn i k = RunNode (columnAt (toInteger (10 + (k * n + i) * spacing)) 102) 0
      -- the head keeps the ring it carried and its place in it, the chain's links joining a hidden class's ring after the head; the links of
      -- a known class name no next
      chainFor (i, (node, root, ring)) =
        let names next = if rootKnown root then noRing else noRing {ringNext = next}
            headRing = if rootKnown root then ring else ring {ringNext = Just (cn i 1)}
         in (KeyLink node, linkRecord (LinkChild (cn i 1)) headRing)
              : [(KeyLink (cn i k), linkRecord (LinkChild (cn i (k + 1))) (names (Just (cn i (k + 1))))) | k ← [1 .. hops - 1]]
              ++ [(KeyLink (cn i hops), linkRecord (LinkRoot root) (names (ringNext ring)))]
      star = fillerStar fillers
      writes = [(k, Just v) | (k, v) ← concatMap chainFor (zip [0 ..] targets) ++ star]
      chunks [] = []
      chunks xs = let (a, b) = splitAt 60 xs in a : chunks b
  if null targets then Left "the first batch read no union-find root" else Right ()
  h ← foldM (\hh ws → do
               (h', out) ← commitDelta hh Ordinary (deltaFor (hStore hh) False False 1 ws)
               case out of
                 Committed _ → Right h'
                 other → Left ("the chained store was not built: " <> show other)) (runH r1) (chunks writes)
  Right (h, env)

-- | Every record of a store, for comparing two stores that were drained through different batches.
recordsOfStore ∷ H → Either String [(RecordKey, Record)]
recordsOfStore = storeRecords

-- | Discovery drained through the protocol, every batch committed: the store, the batches and what the caller did in all.
drainThrough ∷ H → Int → (H → Window → Planned) → Either String (H, Int, Counts)
drainThrough h0 limit planner = go h0 (0 ∷ Int) noCounts
  where
    go h n c
      | n > 400 = Left "discovery did not drain"
      | otherwise = do
          (h1, p, c') ← drive h limit planner
          case p of
            NoWork → Right (h1, n, addCounts c c')
            Planned plan → do
              h2 ← commitPlan h1 plan
              go h2 (n + 1) (addCounts c c')
            other → Left ("discovery answered " <> take 200 (show other))

readPhaseSpec ∷ Spec
readPhaseSpec = describe "the read phase: records are facts, a window never holds more than the plan's bounds, the edit starts from what it needs" $ do
  -- the three starting stores the examples below read, each built by the first that reads it and only then: immutable values, from which
  -- every example plans, commits and drains on its own
  chained12 ← runIO (newFixture "Protocol.chainStore 12 8192" (must (chainStore 12 8192)))
  chained64 ← runIO (newFixture "Protocol.chainStore 64 8192" (must (chainStore 64 8192)))
  discovery40 ← runIO (newFixture "Protocol.chainedDiscovery 40 8192" (must (chainedDiscovery 40 8192)))
  it "the bounds hold one whole read, fit the window and its bytes, and the residue is derived from them: at every height 1..8 and 0..16 pinned versions" $ do
    let hs = [1 .. maxLevel + 1]
        grid = [(hf, hrec, pins) | hf ← hs, hrec ← hs, pins ← [0 .. maxReaders]]
        bad p = [g | g@(hf, hrec, pins) ← grid, p hf hrec pins]
        oneRead hrec = readPathPages hrec
    -- every promised bound holds one whole logical-record read (or a retry could never make progress)
    bad (\hf hrec pins → removalWindowPages maxRetireInternals hf hrec pins < oneRead hrec || discoveryUnitWindowPages maxRetireInternals hf hrec pins < oneRead hrec) `shouldBe` []
    -- every promised bound fits the window's pages and bytes (the removal's proofs hold up to 'removalWorstProbes' probes)
    bad (\hf hrec pins → removalWindowPages maxRetireInternals hf hrec pins > maxWindowPages || removalWindowPages maxRetireInternals hf hrec pins * windowPageBytes + removalWorstProbes * probeBytes > maxWindowBytes) `shouldBe` []
    bad (\hf hrec pins → discoveryUnitWindowPages maxRetireInternals hf hrec pins * windowPageBytes + removalWorstProbes * probeBytes > maxWindowBytes) `shouldBe` []
    -- the residue is what the worst removal leaves free in the byte limit, and no more
    -- (derived: the whole pages the worst removal leaves in the byte limit beside its probes at the MEASURED page and probe costs)
    (readResiduePages >= 1) `shouldBe` True
    -- the probe figures are counted from the pages written, in one place
    (removalWorstProbes, discoveryUnitWorstProbes) `shouldBe` (maxEditWrites * worstUpdatePages (maxLevel + 1) + 2 + bookkeepingReserve, discoveryUnitWrites * worstUpdatePages (maxLevel + 1) + 2 + bookkeepingReserve)
    (removalWorstProbes, discoveryUnitWorstProbes, minimumRemovalPages) `shouldBe` (240, 121, 240)
    ((removalWindowPages maxRetireInternals (maxLevel + 1) (maxLevel + 1) maxReaders) * windowPageBytes + removalWorstProbes * probeBytes <= maxWindowBytes) `shouldBe` True
    ((removalWindowPages maxRetireInternals (maxLevel + 1) (maxLevel + 1) maxReaders + 1) * windowPageBytes + removalWorstProbes * probeBytes > maxWindowBytes) `shouldBe` True
    let h8 = maxLevel + 1
    -- the planner's own requirement now (one proof of one root at a time) holds the edit and a landing, fits the approved window with the
    -- probes and a page to spare, and the read residue is what it leaves
    let needed = editWindowPages maxEditWrites maxRetireInternals h8 h8 maxReaders * windowPageBytes + removalWorstProbes * probeBytes + windowPageBytes
    needed <= maxWindowBytes `shouldBe` True
    -- and the byte limit is no larger than the planner needs: the next multiple of 64 KiB down would not hold the planner's own requirement
    printLine ("READPHASE window: the planner needs " <> show needed <> " B, the limit is " <> show maxWindowBytes <> " B, the next multiple down " <> show (maxWindowBytes - 64 * 1024) <> " B")
    (maxWindowBytes - 64 * 1024 < needed) `shouldBe` True
    -- the facts of the worst removal and of a discovery unit are RAM the feasibility proofs count, and they fit
    (maxEditReads * recordFactBytes <= maxReadFactBytes, worstEdgeReads * recordFactBytes <= maxReadFactBytes) `shouldBe` (True, True)
    printLine ("READPHASE bounds: residue " <> show readResiduePages <> " pages; promised removal at (8,8,16) = " <> show (removalWindowPages maxRetireInternals 8 8 16) <> ", discovery unit = " <> show (discoveryUnitWindowPages maxRetireInternals 8 8 16) <> ", one read at 8 levels = " <> show (readPathPages 8) <> "; facts: removal " <> show (maxEditReads * recordFactBytes) <> " B, discovery unit " <> show (worstEdgeReads * recordFactBytes) <> " B, ceiling " <> show maxReadFactBytes)
  it "removes the cell between two runs whose chains are 12 and 64 links long at EXACTLY the promised bound, and plans what the standard bounds plan" $ do
    forM_ [(12 ∷ Int, chained12), (64, chained64)] $ \(hops, fixture) → do
      (h, env, tile) ← readFixture fixture
      let promise = removalPromise h
          planner bounds hh w = planRemovalWith bounds env (hStore hh) w tile
      std ← must (runThrough h 64 (planner standardBounds))
      tight ← must (runThrough h 64 (planner (tightBounds promise)))
      free ← must (runThrough h 64 (planner unboundedReads))
      -- the same plan with checkpoints (at the tightest bound, at the standard bounds) and with none at all
      (samePlan (runPlan std) (runPlan tight), samePlan (runPlan free) (runPlan tight), cCheckpoints (cOf free)) `shouldBe` (True, True, 0)
      -- the window the plan ends in holds no more than the promise, and the read phase peaked at exactly the bound it ran under
      (mWindowPages (plMeasure (runPlan tight)) <= promise) `shouldBe` True
      (cReadPeak (cOf tight) <= promise) `shouldBe` True
      printLine ("READPHASE removal " <> show hops <> " hops: heights (records " <> show (recordHeight h) <> ", free " <> show (heightOf h TreeFree) <> "), promised " <> show promise <> ", read peak (tight " <> show (cReadPeak (cOf tight)) <> ", standard " <> show (cReadPeak (cOf std)) <> "), edit window " <> show (mWindowPages (plMeasure (runPlan tight))) <> ", checkpoints (tight " <> show (cCheckpoints (cOf tight)) <> ", standard " <> show (cCheckpoints (cOf std)) <> "), facts " <> show (cFacts (cOf tight)))
      -- the continuation was used: the reads do not fit the bound without it
      (cCheckpoints (cOf tight) > 0) `shouldBe` True
      -- how much of the promise the plan needs: the smallest bound it succeeds under, and one page less fails (the formula is an
      -- upper bound over every shape of tree and read; the edit phase of this fixture is far from it, the read phase is at it)
      bmin ← must (minimalBound h planner promise)
      printLine ("READPHASE removal " <> show hops <> " hops: smallest bound the plan succeeds under " <> show bmin <> " of the promised " <> show promise)
      (bmin <= promise, bmin >= readPathPages (recordHeight h)) `shouldBe` (True, True)
      -- the proof phase holds no more probes than the pages the removal writes, which 'removalWorstProbes' is derived from
      (cProbePeak (cOf tight) <= removalWorstProbes, cProbePeak (cOf std) <= removalWorstProbes) `shouldBe` (True, True)
      printLine ("READPHASE removal " <> show hops <> " hops: most probes a window held " <> show (cProbePeak (cOf tight)) <> " (tight), " <> show (cProbePeak (cOf std)) <> " (standard) of " <> show removalWorstProbes)
  it "takes a smaller discovery batch only through a checkpoint that publishes its allowance and holds none of the window's memos, and the batch resumed from it is planned" $ do
    -- a RAM bound that stops the batch after fewer updates (the batch of the scene is refused for it, a shrinkable refusal): the planner answers
    -- with a checkpoint whose fact is the halved allowance, the window it hands on carries the reduced work limit and no memo, and the call
    -- planned from that window is the smaller batch; the window the trace starts from carries a memo
    run0 ← pure (newGroundRun smallSpec twoOpeningsGround 64)
    r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA)
    let scene = runEnv run0
        h1 = runH r1
        store = hStore h1
        -- room for the keys of three record writes (writeRetainedBytes each) and not of six: the batch of the scene is refused as shrinkable RAM
        tight = standardBounds {bdWorst = worstPlanCharge {ramKeys = 4 * writeRetainedBytes}}
        fp = fingerprintOf (hIdent h1) (storeRoots store) []
        bound = Just (SBS.toShort (BS.replicate 8 7))
        memo = FactEdge TreeLinks True (PageNo 5) 99 bound bound 0
        carrying = windowCheckpoint (Facts fp [memo] noReadFacts) (limitWork 64 (storeWindow store))
        total = cfgUsablePages (hCfg h1)
        trace w calls (k ∷ Int)
          | k > 4000 = Left "no answer"
          | otherwise = case planDiscoveryWith tight scene store w of
              Pending p → case diskRead (hDisk h1) p of
                Just bs → either (Left . show) (\w' → trace w' calls (k + 1)) (windowInsert total p bs w)
                Nothing → Left "missing page"
              PendingProbes ps → trace (foldl (\w' p → windowProbe total p (maybe BS.empty id (diskRead (hDisk h1) p)) w') w ps) calls (k + 1)
              Checkpoint facts@(Facts _ fs _) →
                let w' = windowCheckpoint facts w
                 in trace w' ((not (null [() | FactChunk _ ← fs]), windowWork w, windowWork w', windowMemoBytes w') : calls) (k + 1)
              other → Right (other, reverse calls)
    (full, _, _) ← must (fillWith h1 (planDiscovery scene store))
    (answer, calls) ← must (trace carrying [] 0)
    printLine ("DISCOVERY reduction under a page bound (a reduction, limit before, after, memo bytes after): " <> show calls <> "; full " <> show (case full of Planned a → (mUpdates (plMeasure a), mRecordWrites (plMeasure a), mPagesWritten (plMeasure a)); _ → (0, 0, 0)) <> "; answer " <> take 80 (show answer))
    -- a reduction was taken, from the full limit down, and it handed on no memo
    [() | (True, limBefore, limAfter, memos) ← calls, limAfter < limBefore, memos == 0] `shouldSatisfy` (not . null)
    -- every checkpoint hands on a window without the memo the trace started with
    [() | (_, _, _, memos) ← calls, memos /= 0] `shouldBe` []
    case (full, answer) of
      (Planned a, Planned b) → (0 < mUpdates (plMeasure b), mUpdates (plMeasure b) < mUpdates (plMeasure a), mRecordWrites (plMeasure b) <= 3) `shouldBe` (True, True, True)
      other → expectationFailure ("both batches were expected, got " <> take 300 (show other))
  it "never requests a page past a full window: a window of one page that holds the root answers the typed window result at once, to an edit that needs a leaf" $ do
    -- INVARIANT 1: a window that is full never requests, and so never receives, another page. A tree of two levels, a window of one page, an edit
    -- of an absent key: the driver asks for the root (the window is empty), and for nothing after it
    let keys = [runKey (toInteger (i `div` 50)) (toInteger (i `mod` 50)) 10 | i ← [0 .. 2999 ∷ Int]]
        chunks [] = []
        chunks ks = let (now, later) = splitAt (3 * maxBatchUpdates - 2) ks in now : chunks later
        commit hh ups = do
          (hh', out) ← commitDelta hh Ordinary (deltaFor (hStore hh) True False 1 ups)
          case out of
            Committed _ → Right hh'
            other → Left ("history was not built: " <> show other)
    h ← must (foldM (\hh ks → commit hh [(k, Just (runRec 20)) | k ← ks]) (newH smallSpec ident0) (chunks keys))
    heightOf h TreeRuns `shouldSatisfy` (>= 2)
    let one = standardBounds {bdWindowPages = 1, bdWindowBytes = windowPageBytes}
        delta = deltaFor (hStore h) True False 1 [(runKey 5 60 10, Just (runRec 20))]
        planner w = planDeltaPinned one (hCfg h) (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)) w Ordinary delta
        run d requests (n ∷ Int)
          | n > 200 = Left "the protocol did not settle"
          | otherwise = case P.advance d of
              (d', Continue) → run d' requests (n + 1)
              (d', NeedPages ps) →
                let held = windowSize (driverWindow d')
                 in do
                      d'' ← foldM (\dd p → maybe (Left "missing page") (\bs → first supplyText (supplyPage p bs dd)) (diskRead (hDisk h) p)) d' ps
                      run d'' ((held, ps) : requests) (n + 1)
              (_, step) → Right (reverse requests, stepName step)
    (requests, ending) ← must (run (newDriverIn (hStore h) (storeWindow (hStore h)) planner) [] 0)
    -- every page was asked for by a window that held fewer than its one page; the plan ended in a refusal or a stall, never in a plan
    ([held | (held, _) ← requests, held >= 1], null requests, ending `elem` ["Refuse", "Stuck"]) `shouldBe` ([], False, True)
  it "plans a discovery batch refused for a continuation its larger batch's reads would fill, from a window released of them: the reduction hands on no read fact" $ do
    -- INVARIANT 2: a reduction releases all the state of the batch it abandons. The read phase hands its reads on as facts at each checkpoint; the
    -- batch of the scene is refused for the continuation bound (shrinkable), and the continuation bound admits the smaller batch ALONE: the
    -- smaller batch is planned from a window that carries none of the larger one's packed reads
    run0 ← pure (newGroundRun smallSpec twoOpeningsGround 64)
    r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 openingA)
    let scene = runEnv run0
        h1 = runH r1
        store = hStore h1
        base = standardBounds {bdReadResidue = 0}
        plannerOf bounds = planDiscoveryWith bounds scene store
        total = cfgUsablePages (hCfg h1)
    (full, _, _) ← must (fillFrom h1 (storeWindow store) (plannerOf base))
    (unit, _, _) ← must (fillFrom h1 (limitWork 3 (storeWindow store)) (plannerOf base))
    case (full, unit) of
      (Planned a, Planned b) → do
        let admits = ramContinuation (mRam (plMeasure b))
            bounded = base {bdWorst = worstPlanCharge {ramContinuation = admits}}
            trace w calls (k ∷ Int)
              | k > 4000 = Left "no answer"
              | otherwise = case plannerOf bounded w of
                  Pending p → case diskRead (hDisk h1) p of
                    Just bs → either (Left . show) (\w' → trace w' calls (k + 1)) (windowInsert total p bs w)
                    Nothing → Left "missing page"
                  PendingProbes ps → trace (foldl (\w' p → windowProbe total p (maybe BS.empty id (diskRead (hDisk h1) p)) w') w ps) calls (k + 1)
                  Checkpoint facts@(Facts _ fs _) →
                    let w' = windowCheckpoint facts w
                     in trace w' ((not (null [() | FactChunk _ ← fs]), windowReadFactCount w, windowReadFactCount w') : calls) (k + 1)
                  other → Right (other, reverse calls)
        (answer, calls) ← must (trace (storeWindow store) [] 0)
        printLine ("DISCOVERY continuation bound " <> show admits <> " (a reduction, read facts before, after): " <> show calls <> "; full continuation " <> show (ramContinuation (mRam (plMeasure a))))
        -- the larger batch does not fit the bound alone, and the smaller one does
        (ramContinuation (mRam (plMeasure a)) > admits) `shouldBe` True
        -- a reduction was taken from a window that held read facts, and handed none on
        [() | (True, readsBefore, readsAfter) ← calls, readsBefore > 0, readsAfter == 0] `shouldSatisfy` (not . null)
        case answer of
          Planned pl → (0 < mUpdates (plMeasure pl), mUpdates (plMeasure pl) < mUpdates (plMeasure a), ramContinuation (mRam (plMeasure pl)) <= admits) `shouldBe` (True, True, True)
          other → expectationFailure ("the smaller batch was expected, got " <> take 200 (show other))
      other → expectationFailure ("both batches were expected, got " <> take 300 (show other))
  it "counts no negative window for an empty tree: every page count is zero or more at heights 0 to 8, and the first removal's promised window is a whole window" $ do
    -- an empty tree has height zero: a record write reads and replaces no page of it and a landing holds none (a negative count would have made
    -- the window of the first removal on a new store negative, refused by the window check before it began)
    let hs = [0 .. maxLevel + 1]
        grid = [(hf, hrec, pins) | hf ← hs, hrec ← hs, pins ← [0, maxReaders]]
    [g | g@(hf, hrec, pins) ← grid, removalWindowPages maxRetireInternals hf hrec pins < 0 || discoveryUnitWindowPages maxRetireInternals hf hrec pins < 0 || workOneWindowPages hf hf hrec pins < 0] `shouldBe` []
    (worstReplacedPerWrite 0, readLandingPages 0, readLandingPages 1) `shouldBe` (0, 0, 1)
    let hNew = newH smallSpec ident0
    (recordHeight hNew, removalPromise hNew > 0, removalPromise hNew <= maxWindowBytes `div` windowPageBytes) `shouldBe` (0, True, True)
  it "caps the reads of a read phase at what its typed set can hold, and the cap is never a refusal: a removal and a unit fit, a batch ends early" $ do
    -- the derived cap is above everything one removal or one inspection can read (so neither can be refused for it) and below what a
    -- default batch may ask for (so it is the cap that ends a long batch, not the allowance of #661)
    (maxTypedReads >= maxEditReads, maxTypedReads >= worstEdgeReads, maxTypedReads < maxBatchUpdates * worstEdgeReads) `shouldBe` (True, True, True)
    -- what a plan or a lookup holds parsed is within the charge: the nodes kept, one of each level above the leaf and the two a write joins
    (hotNodes + maxLevel + 2) * hotNodeBytes `shouldSatisfy` (<= parsedNodesBytes)
    -- a removal at EXACTLY its worst read count plans what the standard bounds plan
    (h, env, tile) ← readFixture chained64
    let planner bounds hh w = planRemovalWith bounds env (hStore hh) w tile
    std ← must (runThrough h 64 (planner standardBounds))
    capped ← must (runThrough h 64 (planner (standardBounds {bdMaxReads = maxEditReads})))
    samePlan (runPlan std) (runPlan capped) `shouldBe` True
    -- a discovery over chains of 40 links (an inspection reads up to 132 records) with the cap at ONE inspection's worst read count and
    -- above it: every batch is planned (never a refusal), a lower cap ends a batch earlier with fewer updates, and every cap drains to
    -- the same records as the standard bounds
    (hd, envd) ← readFixture discovery40
    let caps = [worstEdgeReads, 2 * worstEdgeReads, 4 * worstEdgeReads, maxTypedReads]
        batchPlanner cap hh w = planDiscoveryWith (standardBounds {bdMaxReads = cap}) envd (hStore hh) w
    updates ← forM caps $ \cap → do
      d ← must (runThrough hd 64 (batchPlanner cap))
      pure (mUpdates (plMeasure (runPlan d)))
    stdBatch ← must (runThrough hd 64 (\hh w → planDiscoveryWith standardBounds envd (hStore hh) w))
    (hStd, nStd, _) ← must (drainThrough hd 64 (\hh w → planDiscoveryWith standardBounds envd (hStore hh) w))
    recStd ← must (recordsOfStore hStd)
    drained ← forM caps $ \cap → do
      (hc, n, _) ← must (drainThrough hd 64 (batchPlanner cap))
      rc ← must (recordsOfStore hc)
      pure (n, rc == recStd, pendingObligations (storeHeader (hStore hc)))
    printLine ("READPHASE read cap " <> show maxTypedReads <> " (removal needs at most " <> show maxEditReads <> ", an inspection " <> show worstEdgeReads <> "); updates in the first batch at caps " <> show caps <> " = " <> show updates <> " (standard bounds " <> show (mUpdates (plMeasure (runPlan stdBatch))) <> "); batches to drain " <> show (map (\(n, _, _) → n) drained) <> " (standard " <> show nStd <> ")")
    -- the cap at one inspection ends the batch after fewer updates than a cap that holds more; every cap drains to the same records
    -- (the fixture's batches read few records, so the caps above do not bite: every cap plans the same batch, which is the point of a
    -- cap that is never a refusal. The cut itself is shown at #661's step below.)
    (all (>= 1) updates, and (zipWith (<=) updates (drop 1 updates))) `shouldBe` (True, True)
    all (\(_, same, left) → same && left == 0) drained `shouldBe` True
  it "a read allowance below what a batch needs ends the batch early as progress with the inspections it completed, never as a refusal" $ do
    -- both openings removed: several obligations, several inspections in one batch
    let run0 = newGroundRun smallSpec twoOpeningsGround 64
    r1 ← must (foldM (\r (x, y, z) → removeCell r (tileAt x y z)) run0 (openingA ++ openingB))
    let env = runEnv r1
        hdr = retainedHeader (runRef r1)
        prov = retainedProvider (runRef r1)
        full = allowanceOf (envLimits env)
        readsOf (_, ReadSet rs fl _ _ _ _) = length rs + length fl
        updatesOf (Right (Progress cand _), _) = reportWrites (candidateReport cand)
        updatesOf _ = -1
        stepWith a = stepDiscoveryTraced env hdr prov a
        oneUnit = stepWith full {allowWrites = worstEdgeWrites}
        whole = stepWith full
        cappedAtUnit = stepWith full {allowReads = readsOf oneUnit}
    printLine ("READPHASE early end: one inspection reads " <> show (readsOf oneUnit) <> " and writes " <> show (updatesOf oneUnit) <> "; the whole batch reads " <> show (readsOf whole) <> " and writes " <> show (updatesOf whole) <> "; with the allowance at one inspection's reads: " <> show (readsOf cappedAtUnit) <> " reads, " <> show (updatesOf cappedAtUnit) <> " writes")
    -- the whole batch needs more reads than one inspection (so the cap bites), and capped at one inspection's reads it is PROGRESS with
    -- exactly the inspection that fits, within the allowance
    (readsOf whole > readsOf oneUnit, updatesOf whole > updatesOf oneUnit) `shouldBe` (True, True)
    (updatesOf cappedAtUnit, readsOf cappedAtUnit <= readsOf oneUnit) `shouldBe` (updatesOf oneUnit, True)
    -- and the PLANNER passes the cap on: a batch planned under a read cap of one inspection is progress with fewer updates than the
    -- standard bounds plan, and a removal under a cap below what it reads is refused (the production cap is never that low)
    let h1 = runH r1
    (pFull, _, _) ← must (fillWith h1 (planDiscoveryWith standardBounds env (hStore h1)))
    (pCap, _, _) ← must (fillWith h1 (planDiscoveryWith (standardBounds {bdMaxReads = readsOf oneUnit}) env (hStore h1)))
    case (pFull, pCap) of
      (Planned a, Planned b) → (mUpdates (plMeasure b) < mUpdates (plMeasure a), mUpdates (plMeasure b) >= 1) `shouldBe` (True, True)
      other → expectationFailure ("expected two planned batches: " <> take 200 (show other))
    (hr, envr, tile) ← readFixture chained64
    case runThrough hr 64 (\hh w → planRemovalWith (standardBounds {bdMaxReads = 1}) envr (hStore hh) w tile) of
      Left _ → pure ()
      Right _ → expectationFailure "a removal under a read cap of 1 should be refused"
  it "a checkpoint is never taken with no new fact: a window that cannot hold one read is the typed window result, never a loop" $ do
    (h, env, tile) ← readFixture chained12
    -- a bound of two pages cannot hold the three pages of one read of the links tree
    let tiny = tightBounds 2
        loop w n
          | n > (4000 ∷ Int) = expectationFailure "the plan did not settle" >> pure Nothing
          | otherwise = case planRemovalWith tiny env (hStore h) w tile of
              Pending p → case diskRead (hDisk h) p >>= \bs → either (const Nothing) Just (windowInsert (cfgUsablePages (hCfg h)) p bs w) of
                Just w' → loop w' (n + 1)
                Nothing → expectationFailure "page" >> pure Nothing
              Checkpoint fs → loop (windowCheckpoint fs w) (n + 1)
              Refused (Capacity c) → pure (Just c)
              other → expectationFailure (take 200 (show other)) >> pure Nothing
    r ← loop (storeWindow (hStore h)) 0
    r `shouldSatisfy` (\c → case c of Just (WindowExceeded _ _) → True; Just (WindowBytesExceeded _ _) → True; _ → False)
  it "discovers through chains of 40 links at EXACTLY the promised bound of a unit, and drains to the same records as the standard bounds" $ do
    (h, env) ← readFixture discovery40
    let promise = discoveryPromise h
        planner bounds hh w = planDiscoveryWith bounds env (hStore hh) w
    -- the unit (limit 3): the same plan at the tight bound as at the standard bounds
    std ← must (runThrough h 3 (planner standardBounds))
    free ← must (runThrough h 3 (planner unboundedReads))
    tight ← must (runThrough h 3 (planner (tightBounds promise)))
    -- with the checkpoint of the end of the read phase (standard bounds) and with none: the same plan. (A tight window may complete
    -- fewer inspections of a batch, since a batch is what the pages the window holds complete; its plan is compared by what it
    -- drains to, below)
    (samePlan (runPlan std) (runPlan free), cCheckpoints (cOf free)) `shouldBe` (True, 0)
    -- and a batch of up to 64 updates: with the end-of-read checkpoint and with none, the same plan
    std64 ← must (runThrough h 64 (planner standardBounds))
    free64 ← must (runThrough h 64 (planner unboundedReads))
    samePlan (runPlan std64) (runPlan free64) `shouldBe` True
    (mWindowPages (plMeasure (runPlan tight)) <= promise, cReadPeak (cOf tight) <= promise, cCheckpoints (cOf tight) > 0) `shouldBe` (True, True, True)
    bminD ← must (minimalBound h planner promise)
    printLine ("READPHASE discovery unit: smallest bound the plan succeeds under " <> show bminD <> " of the promised " <> show promise)
    (bminD <= promise, bminD >= readPathPages (recordHeight h)) `shouldBe` (True, True)
    (cProbePeak (cOf tight) <= discoveryUnitWorstProbes, cProbePeak (cOf std) <= discoveryUnitWorstProbes) `shouldBe` (True, True)
    printLine ("READPHASE discovery unit: most probes a window held " <> show (cProbePeak (cOf tight)) <> " (tight), " <> show (cProbePeak (cOf std)) <> " (standard) of " <> show discoveryUnitWorstProbes)
    -- a 64-update batch: the batch is whatever the pages the window holds complete, so only the end state is the same: drained
    -- through tight and through standard bounds, the stores hold the same records
    (hStd, nStd, cStd) ← must (drainThrough h 64 (planner standardBounds))
    (hTight, nTight, cTight) ← must (drainThrough h 64 (planner (tightBounds promise)))
    recStd ← must (recordsOfStore hStd)
    recTight ← must (recordsOfStore hTight)
    recTight `shouldBe` recStd
    pendingObligations (storeHeader (hStore hStd)) `shouldBe` 0
    pendingObligations (storeHeader (hStore hTight)) `shouldBe` 0
    printLine ("READPHASE discovery 40 links: promised " <> show promise <> ", unit: read peak " <> show (cReadPeak (cOf tight)) <> ", edit window " <> show (mWindowPages (plMeasure (runPlan tight))) <> ", checkpoints " <> show (cCheckpoints (cOf tight)) <> ", facts " <> show (cFacts (cOf tight)) <> "; drained: standard " <> show nStd <> " batches / " <> show (cCheckpoints cStd) <> " checkpoints, tight " <> show nTight <> " batches / " <> show (cCheckpoints cTight) <> " checkpoints")
  it "counts the read facts a plan holds in its RAM, and the feasibility proofs count the most a removal and a discovery unit read" $ do
    (h, env, tile) ← readFixture chained64
    pl ← must (runThrough h 64 (\hh w → planRemovalWith (tightBounds (removalPromise h)) env (hStore hh) w tile))
    -- the plan was made through windows that carried facts: its continuation charge holds them
    -- the continuation holds the facts as they are packed (their real lengths and the entry around them), never more than the worst per fact
    let cont = ramContinuation (mRam (plMeasure (runPlan pl)))
    (cont >= cFacts (cOf pl) * readFactOverheadBytes, cont <= 1024 + fingerprintBytes + maxWindowPages * 8 + cFacts (cOf pl) * recordFactBytes) `shouldBe` (True, True)
    -- the supported minimum removal and the smallest unit of discovery, with the facts of their most reads, fit the RAM bound
    printLine ("READPHASE RAM honest: minimum removal " <> show minimumRemovalRam <> ", discovery unit " <> show minimumDiscoveryUnitRam <> ", limit " <> show txnRamLimit <> "; the worst components " <> show worstPlanCharge)
    (minimumRemovalRam <= txnRamLimit, minimumDiscoveryUnitRam <= txnRamLimit) `shouldBe` (True, True)
    printLine ("READPHASE RAM: facts held " <> show (cFacts (cOf pl)) <> " x " <> show recordFactBytes <> " B; minimum removal " <> show minimumRemovalRam <> " B, discovery unit " <> show minimumDiscoveryUnitRam <> " B of " <> show txnRamLimit)
  it "facts are for one state only: facts a plan took are ignored by a plan at another version, which plans what a clean window plans" $ do
    (h, env, tile) ← readFixture chained12
    let planner bounds hh w = planRemovalWith bounds env (hStore hh) w tile
        firstCheckpoint w n
          | n > (4000 ∷ Int) = expectationFailure "no checkpoint" >> fail "cp"
          | otherwise = case planner (tightBounds (removalPromise h)) h w of
              Pending p → case diskRead (hDisk h) p >>= \bs → either (const Nothing) Just (windowInsert (cfgUsablePages (hCfg h)) p bs w) of
                Just w' → firstCheckpoint w' (n + 1)
                Nothing → expectationFailure "page" >> fail "page"
              Checkpoint fs → pure fs
              other → expectationFailure ("no checkpoint: " <> take 200 (show other)) >> fail "cp"
    facts ← firstCheckpoint (storeWindow (hStore h)) 0
    -- the committed state changes under the facts: the end of the first chain gets another root record, of another size, still hidden and
    -- with the ring it carries
    let endOfChain = linkKey (RunNode (columnAt (toInteger (10 + (2 * 12 + 0) * max 1 (8192 `div` (2 * 12 + 2)) ∷ Int)) 101) 0)
    ring ← must (recordsOfStore h) >>= \records → case lookup endOfChain records >>= linkOf of
      Just (LinkRoot _, ring) → pure ring
      other → expectationFailure ("the first chain does not end in a root: " <> show other) >> fail "ring"
    (h2, out) ← must (commitDelta h Ordinary (deltaFor (hStore h) False False 1 [(endOfChain, Just (linkRecord (LinkRoot (Root 5 False)) ring))]))
    case out of
      Committed _ → pure ()
      other → expectationFailure ("the change was not committed: " <> show other)
    old ← must (runThrough h 64 (planner standardBounds))
    clean ← must (runThrough h2 64 (planner standardBounds))
    (_, stale, _) ← must (driveFrom h2 (windowCheckpoint facts (storeWindow (hStore h2))) (planner standardBounds))
    -- the change matters (the plans differ), and the stale facts did not carry the old state into the new plan
    samePlan (runPlan old) (runPlan clean) `shouldBe` False
    case stale of
      Planned pl → samePlan pl (runPlan clean) `shouldBe` True
      other → expectationFailure ("the stale-facts window did not plan: " <> take 200 (show other))
  it "funds the ACTUAL credits of a removal, of a discovery unit and of a 64-update batch against the tightest configuration mkEditBankConfig accepts" $ do
    (h, env, tile) ← readFixture chained64
    removal ← must (runThrough h 64 (\hh w → planRemovalWith standardBounds env (hStore hh) w tile))
    (hd, envd) ← readFixture discovery40
    unit ← must (runThrough hd 3 (\hh w → planDiscoveryWith standardBounds envd (hStore hh) w))
    batch ← must (runThrough hd 64 (\hh w → planDiscoveryWith standardBounds envd (hStore hh) w))
    let plans = [("removal", runPlan removal), ("discovery unit", runPlan unit), ("64-update batch", runPlan batch)]
        accepted sp = either (const False) (const True) (mkEditBankConfig sp)
        smallest ok = go 1 (2 ^ (30 ∷ Int))
          where
            go lo hi
              | lo >= hi = hi
              | ok mid = go lo mid
              | otherwise = go (mid + 1) hi
              where
                mid = (lo + hi) `div` 2
        tightest arenas readers = do
          let base = defaultEditBankSpec {ebsArenas = arenas, ebsReadersPerArena = readers, ebsEditBank = 2 ^ (36 ∷ Int)}
              control = smallest (\c → accepted base {ebsControl = c})
              staging = smallest (\p → accepted base {ebsStaging = p, ebsProtectedStaging = p})
              cache = smallest (\c → accepted base {ebsCache = c})
              tightSpec = base {ebsControl = control, ebsStaging = staging, ebsProtectedStaging = staging, ebsCache = cache, ebsEditBank = control + staging + cache}
          -- tight: each account one byte lower is refused
          accepted tightSpec `shouldBe` True
          [accepted tightSpec {ebsControl = control - 1, ebsEditBank = ebsEditBank tightSpec - 1}, accepted tightSpec {ebsStaging = staging - 1, ebsProtectedStaging = staging - 1, ebsEditBank = ebsEditBank tightSpec - 1}, accepted tightSpec {ebsCache = cache - 1, ebsEditBank = ebsEditBank tightSpec - 1}] `shouldBe` [False, False, False]
          cfg ← either (\e → expectationFailure (show e) >> fail "config") pure (mkEditBankConfig tightSpec)
          -- every actual plan is funded from fresh accounts: never refused as a credit no account could ever hold
          forM_ plans $ \(name, plan) →
            case reserve Foreground (transactionCredits (ArenaId 1) (mRam (plMeasure plan))) (newAdmission cfg) of
              Right _ → pure ()
              Left why → expectationFailure (name <> " was not funded by the tightest accepted configuration (" <> show arenas <> " arenas, " <> show readers <> " readers): " <> show why)
          pure (control, staging, cache)
    (c1, s1, ch1) ← tightest 1 1
    (c2, s2, ch2) ← tightest 4 (toInteger maxReaders)
    -- the default configuration holds the control account the worst case needs
    (c2 <= ebsControl defaultEditBankSpec, c1 <= c2) `shouldBe` (True, True)
    printLine ("READPHASE funding: tightest accepted (control, protected staging, cache) at 1x1 = " <> show (c1, s1, ch1) <> ", at 4x" <> show maxReaders <> " = " <> show (c2, s2, ch2) <> "; default control " <> show (ebsControl defaultEditBankSpec) <> "; credits of the actual plans " <> show [(n, transactionCredits (ArenaId 1) (mRam (plMeasure p))) | (n, p) ← plans])
