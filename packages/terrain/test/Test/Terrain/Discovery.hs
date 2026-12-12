-- | Examples for the discovery model (TRA-19), over function ground.
--
-- Every scene is an authored world small enough for the explicit oracle of
-- "Test.Terrain.DiscoveryHarness" to flood cell by cell, its ground stated as
-- data for a function source. Each trace is a list of ordered events
-- (removals, discovery batches, drains); it starts from the rig's prepared
-- state, in which every chunk the rig holds has been processed and its
-- obligations drained. After every event the retained state is checked for
-- legitimacy and the production knowledge is checked against the oracle's
-- sandwich (see the harness), and when the obligations are drained against the
-- oracle exactly. A failure names the scene, the event and the cell. Generated
-- traces are pure functions of a printed seed.
module Test.Terrain.Discovery (spec) where

import Control.Exception (evaluate)
import Data.IORef (newIORef, readIORef)
import Control.Monad (forM_, unless)
import Data.Word (Word64)
import GHC.Stats (RTSStats (allocated_bytes), getRTSStats, getRTSStatsEnabled)
import System.Mem (performMajorGC)
import Data.Maybe (fromMaybe)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Column (..), mkColumn)
import Hetoimasia.Terrain.Changes (ChangeLimits (..), changesFromIntervals, removedIntervals)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Test.Hspec
import Test.Terrain.ConnectivityFixtures (R, below, runR)
import Test.Terrain.ConnectivityOracle (Cell3, Window (..))
import Test.Terrain.DiscoveryHarness
import Test.Terrain.Model (StatedGround (..), highest, lowest, mustTile, topEnd)

-- ---------------------------------------------------------------------------
-- Traces

data Action
  = Edit Cell3
  | Batch Allowance
  | Drain Allowance
  | Replay
  -- ^ Rebuild the retained value from its own records alone.
  deriving stock (Show)

apply ∷ Action → FnRig → FnRig
apply (Edit c) rig = fst (editFnRigChecked fullAllowance c rig)
apply (Batch a) rig = fst (batchFnRigChecked a rig)
apply (Drain a) rig = drainFnRig a rig
apply Replay rig = case retainedFromRecords (retainedHeader (fnRigRetained rig)) (retainedRecords (fnRigRetained rig)) of
  Right retained → fnCheckedState "a replay" rig {fnRigRetained = retained}
  Left e → error (fnSceneName (fnRigScene rig) <> ": replay refused " <> show e)

-- | Run a trace. Every edit, batch and replay checks the state it leaves, and a
-- drain ends in the oracle's knowledge, or the example fails at once.
runTrace ∷ FnRig → [Action] → FnRig
runTrace = foldl (flip apply)

-- | Run a trace to its end; ended drained, its knowledge must be the oracle's.
cleanly ∷ FnRig → [Action] → Expectation
cleanly rig actions =
  let end = runTrace rig actions
   in (if fnPendingOf end == 0 then fnCompareDrained end else []) `shouldBe` []

fullAllowance ∷ Allowance
fullAllowance = allowanceOf defaultDiscoveryLimits

limitsWith ∷ Integer → DiscoveryLimits
limitsWith batch = either (error . show) id (mkDiscoveryLimits baseSpec {specBatchUpdates = batch})

baseSpec ∷ DiscoverySpec
baseSpec =
  DiscoverySpec
    { specBatchUpdates = 64
    , specInspectedRecords = 100000
    , specDeltaRecords = 100000
    , specDeltaBytes = 1048576
    , specScratchBytes = 4194304
    , specPendingObligations = 65536
    , specRetainedBytes = 50331648
    , specBoundaryFaces = 1024
    }

-- ---------------------------------------------------------------------------
-- Scenes

-- | A cave along X with a side branch, sealed in stone below a sky at level 8.
twoOpenings ∷ FnScene
twoOpenings =
  fnGroundScene "two openings" 8 (-3, 13) (-3, 6) 6 $
    fnCaveRow 0 5 2 8 <> [((5, y, 5), Nothing) | y ← [1 .. 3]]

-- | The wall cell and shaft up to the sky at each end of the cave.
openingA, openingB ∷ [Cell3]
openingA = [(1, 0, z) | z ← [5 .. 7]]
openingB = [(9, 0, z) | z ← [5 .. 7]]

-- | Two sealed pockets, a sealed stack of cells that a long run will fill, and a
-- cave that will be opened to the sky.
pockets ∷ FnScene
pockets =
  fnGroundScene "sealed pockets" 8 (-3, 14) (-3, 5) 6 $
    fnCaveRow 0 5 2 3 <> fnCaveRow 0 5 5 6 <> fnCaveRow 0 5 8 9

-- | A known corridor beside an N ramp whose empty side is unknown and a barrier
-- with a separate sealed cavity behind it.
ramps ∷ FnScene
ramps =
  fnGroundScene "ramp and barrier" 8 (-3, 12) (-5, 6) 6 $
    fnCaveRow 1 5 1 7
      <> [((4, 0, 5), Just ("slab", 12))]
      <> [((4, 0, 6), Just ("stone", 15))]
      <> [((2, -3, 5), Nothing), ((2, -2, 5), Nothing)]

-- | A cave opened to the sky beside two sealed pockets that touch it along an
-- edge and at a corner only.
diagonal ∷ FnScene
diagonal =
  fnGroundScene "edge and point contact" 8 (-3, 10) (-4, 5) 6 $
    fnCaveRow 0 5 2 4 <> [((5, 0, 5), Just ("stone", 15)), ((5, 1, 5), Nothing), ((5, -1, 6), Nothing)]

-- | An N ramp beside an S ramp (a quarter-face overlap), reached by a shaft.
rampPair ∷ FnScene
rampPair =
  fnGroundScene "ramp pair" 8 (-3, 6) (-3, 4) 6 $
    [((1, 0, 5), Just ("slab", 12)), ((2, 0, 5), Just ("slab", 3))]

-- | A uniform N-ramp layer on @[0, w)@ under open sky, with one cell of stone in
-- it.
rampFamily ∷ Integer → FnScene
rampFamily w =
  FnScene
    { fnSceneName = "ramp family " <> show w
    , fnSceneGround = StatedGround ["stone", "slab"] w [(0, "stone", 15), (w, "slab", 12)] [((3, 1, w - 3), Just ("stone", 15))]
    , fnSceneWindow = Window (-1, 5) (-1, 5) (w - 6, w + 3)
    }

familyEdits ∷ Integer → [Cell3]
familyEdits w = [(1, 1, w - 2), (2, 1, w - 3), (1, 1, w - 1)]

-- | A world with a flat ground at level 0 and no other cell.
flatGround ∷ String → FnScene
flatGround name = fnGroundScene name 0 (-4, 8) (-4, 6) 6 []

-- ---------------------------------------------------------------------------
-- Generated scenes

-- | A random 4 × 4 core of stated cells and a random removal sequence inside and
-- around it, placed at an origin and a sky level so that the traces cross the
-- negative region seams (X and Y at zero, Z at multiples of 32). All sixteen
-- shape identities, and so all four rotations of every orientable one, occur
-- as stated cells.
generatedScene ∷ (Integer, Integer, Integer) → Int → (FnScene, [Cell3])
generatedScene (ox, oy, sky) seed = runR build seed
  where
    build = do
      cells ← concat <$> mapM column [(x, y) | x ← [0 .. 3], y ← [0 .. 3]]
      removals ← mapM (const removal) [1 .. 9 ∷ Int]
      pure (fnGroundScene ("generated " <> show (ox, oy, sky, seed)) sky (ox - 2, ox + 6) (oy - 2, oy + 6) 6 cells, removals)
    column (x, y) = do
      present ← pick 4
      if present == 0
        then pure []
        else do
          lo ← (+ (sky - 5)) . toInteger <$> pick 3
          len ← (+ 1) . toInteger <$> pick 2
          content ← randomContent
          pure [((ox + x, oy + y, z), content) | z ← [lo .. lo + len - 1]]
    removal = do
      x ← pick 4
      y ← pick 4
      z ← pick 6
      pure (ox + toInteger x, oy + toInteger y, sky - 5 + toInteger z)

pick ∷ Int → R Int
pick = below

randomContent ∷ R (Maybe (String, Int))
randomContent = do
  r ← pick 12
  if r < 4
    then pure Nothing
    else
      if r < 6
        then pure (Just ("stone", 15))
        else (\s → Just ("slab", s + 1)) <$> pick 15

-- ---------------------------------------------------------------------------

spec ∷ Spec
spec = describe "Discovery" $ do
  limitSpecs
  openingSpecs
  sealedSpecs
  shapeSpecs
  replaySpecs
  authoritySpecs
  familySpecs
  accountingSpecs
  revisionSpecs
  windowSpecs
  boundarySpecs
  controlSpecs
  readSetSpecs

-- ---------------------------------------------------------------------------

openingSpecs ∷ Spec
openingSpecs = describe "two opposite openings" $ do
  let rig = newFnRig (limitsWith 64) twoOpenings
      small = newFnRig (limitsWith 1) twoOpenings
      batchOf n = Batch (allowanceOf (limitsWith n))
  it "agrees across every interleaving of the two openings with partial batches" $ do
    -- the cavern starts unknown; the first opening, drained, knows the whole cavern and its side
    -- branch as empty, the wall beyond the branch as solid, and not the stone further away
    let opened = runTrace rig ([Edit c | c ← openingA] <> [Drain fullAllowance])
        knowledgeOf r c = observedValue (queryCell (fnRigEnv r) (retainedProvider (fnRigRetained r)) (mustTile3 c))
    knowledgeOf rig (5, 0, 5) `shouldBe` Right (CellKnowledge NoSolid VoidUnknown)
    knowledgeOf opened (5, 0, 5) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
    knowledgeOf opened (5, 3, 5) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
    (cellSolid <$> knowledgeOf opened (5, 4, 5)) `shouldBe` Right SolidKnown
    (cellSolid <$> knowledgeOf opened (5, 5, 5)) `shouldBe` Right SolidUnknown
    forM_ [1, 2, 3, 64] $ \n →
      forM_ (interleavings openingA openingB) $ \order →
        cleanly (newFnRig (limitsWith n) twoOpenings) (concat [[Edit c, batchOf n] | c ← order] <> [Drain (allowanceOf (limitsWith n))])
  it "takes the second opening immediately after the first, between batches and after partial expansion" $ do
    let one = Edit <$> openingA
        two = Edit <$> openingB
    cleanly rig (one <> two <> [Drain fullAllowance])
    cleanly rig (two <> one <> [Drain fullAllowance])
    -- both queued, one batch of 1, then the rest: an opening that reaches the sky first leaves the
    -- other front's work queued behind it, still to be inspected
    cleanly small (one <> two <> [batchOf 1, Drain fullAllowance])
    cleanly small (one <> [batchOf 1] <> two <> [Drain fullAllowance])
    cleanly small (one <> [batchOf 1, batchOf 1] <> take 1 two <> [batchOf 1] <> drop 1 two <> [Drain fullAllowance])

interleavings ∷ [a] → [a] → [[a]]
interleavings [] ys = [ys]
interleavings xs [] = [xs]
interleavings (x : xs) (y : ys) = map (x :) (interleavings xs (y : ys)) <> map (y :) (interleavings (x : xs) ys)

mustTile3 ∷ Cell3 → TileCoord
mustTile3 (x, y, z) = mustTile x y z

-- ---------------------------------------------------------------------------

sealedSpecs ∷ Spec
sealedSpecs = describe "raw buried removals" $ do
  let rig = newFnRig (limitsWith 64) pockets
      reveal = [(1, 0, z) | z ← [5 .. 7]]
  it "add no history for air or a repeated removal and keep outstanding work" $ do
    let one = runTrace rig [Edit (4, 0, 5)]
        (again, kind) = editFnRig fullAllowance (4, 0, 5) one
        (air, kindAir) = editFnRig fullAllowance (3, 0, 5) one
    kind `shouldBe` EditNoOp
    kindAir `shouldBe` EditNoOp
    retainedRecords (fnRigRetained again) `shouldBe` retainedRecords (fnRigRetained one)
    retainedHeader (fnRigRetained air) `shouldBe` retainedHeader (fnRigRetained one)
  it "agrees with the oracle for a long coalesced run built in any order, beside pockets bridged while sealed" $ do
    -- the bridges join the three sealed pockets, and are drained, before any opening reaches them
    let cells = [(0, 3, z) | z ← [1 .. 6]]
        bridges = [(4, 0, 5), (7, 0, 5)]
    forM_ [cells, reverse cells, [cells !! 0, cells !! 2, cells !! 4, cells !! 1, cells !! 3, cells !! 5]] $ \order → do
      cleanly rig ([Edit c | c ← order] <> [Drain fullAllowance] <> [Edit c | c ← reveal] <> [Drain fullAllowance])
      cleanly rig ([Edit c | c ← bridges <> order] <> [Drain fullAllowance] <> [Edit c | c ← reveal] <> [Drain fullAllowance])
  it "discover a removal made beside an already expanded known region" $ do
    -- open the first pocket to the sky and drain; then connect another pocket
    -- through a cell beside the already expanded region.
    cleanly rig ([Edit c | c ← reveal] <> [Drain fullAllowance, Edit (4, 0, 5), Drain fullAllowance, Edit (7, 0, 5), Drain fullAllowance])
  it "keeps known solid and known void separate" $ do
    let r = newFnRig (limitsWith 64) ramps
        end = runTrace r ([Edit c | c ← [(0, 1, z) | z ← [5 .. 7]]] <> [Drain fullAllowance])
        view c = observedValue (queryCell (fnRigEnv end) (retainedProvider (fnRigRetained end)) (mustTile3 c))
    -- the corridor south of the ramp exposes its solid south face; its empty
    -- side stays unknown. The barrier between the corridor and the sealed
    -- cavity is known, the cavity is not.
    view (4, 0, 5) `shouldBe` Right (CellKnowledge SolidKnown VoidUnknown)
    (presentation <$> view (4, 0, 5)) `shouldBe` Right KnownSolidUnknownVoid
    view (2, -2, 5) `shouldBe` Right (CellKnowledge NoSolid VoidUnknown)
    (presentation <$> view (2, -2, 5)) `shouldBe` Right FullyUnknown
    (cellSolid <$> view (2, 0, 5)) `shouldBe` Right SolidKnown
    (cellSolid <$> view (2, -1, 5)) `shouldBe` Right SolidUnknown
    (presentation <$> view (2, 1, 5)) `shouldBe` Right Ordinary

-- ---------------------------------------------------------------------------

shapeSpecs ∷ Spec
shapeSpecs = describe "geometry" $ do
  it "agrees with the oracle over generated traces (air and corner masks 1-5, 8-10, 14 and 15, across the negative seams)" $ do
    forM_ [(0, 0, 8), (-2, -2, 8), (-3, -3, 32), (-2, -2, -32)] $ \origin →
      forM_ [1 .. 12 ∷ Int] $ \seed → do
        let (scene, removals) = generatedScene origin seed
            rig = newFnRig (limitsWith 3) scene
            events = concat [[Edit c, Batch (allowanceOf (limitsWith 3))] | c ← removals] <> [Drain fullAllowance]
        cleanly rig events
  it "does not connect edge-only or point-only contacts" $ do
    let rig = newFnRig (limitsWith 64) diagonal
        end = runTrace rig ([Edit c | c ← [(1, 0, z) | z ← [5 .. 7]]] <> [Drain fullAllowance])
        known c = fmap cellVoid (observedValue (queryCell (fnRigEnv end) (retainedProvider (fnRigRetained end)) (mustTile3 c)))
    known (3, 0, 5) `shouldBe` Right VoidKnown
    -- an edge contact and a point contact with the known cave stay sealed.
    known (5, 1, 5) `shouldBe` Right VoidUnknown
    known (5, -1, 6) `shouldBe` Right VoidUnknown
  it "discovers through a real diagonal opening of shaped cells and not through a sealed one" $ do
    -- an N ramp and an S ramp across X each open half of the shared face but
    -- overlap over a quarter of it, so the two voids connect.
    cleanly (newFnRig (limitsWith 64) rampPair) ([Edit c | c ← [(0, 0, z) | z ← [5 .. 7]]] <> [Drain fullAllowance])

-- ---------------------------------------------------------------------------

replaySpecs ∷ Spec
replaySpecs = describe "replay" $ do
  it "distinguishes a record not yet supplied from confirmed unknown, and resumes when it arrives" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        rig1 = runTrace rig0 [Edit c | c ← openingA]
        delayedKey = KeyTodo (hHead (retainedHeader (fnRigRetained rig1)))
        withheld = rig1 {fnRigDelay = Delay mempty (Set.singleton delayedKey)}
        (_, kind) = batchFnRig fullAllowance withheld
    kind `shouldBe` BatchStalled (LookupRecord delayedKey)
    -- the cell's own run is not served: the query is unresolved, not unknown.
    let col = Column <$> axisFromInteger 1 <*> axisFromInteger 0
        blocked = rig1 {fnRigDelay = Delay (maybe mempty Set.singleton (either (const Nothing) Just col)) mempty}
    case observedValue (queryCell (fnRigEnv blocked) (fnRigProvider blocked) (mustTile3 (1, 0, 5))) of
      Left (MissingRecord _) → pure ()
      other → expectationFailure ("expected a missing record, got " <> show other)
    -- restored, the drain completes and matches the oracle.
    let restored = withheld {fnRigDelay = noDelay}
    fnCompareDrained (drainFnRig fullAllowance restored) `shouldBe` []
  it "reports each obligation as unseen, pending or expanded" $ do
    let rig0 = newFnRig (limitsWith 1) twoOpenings
        queued = runTrace rig0 [Edit (1, 0, 5), Edit (9, 0, 5)]
        stateOf rig n = observedValue (queryObligation (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) (fnRigProvider rig) n)
    stateOf queued 0 `shouldBe` Right (Just Unseen)
    stateOf queued 2 `shouldBe` Right Nothing
    -- one removal alone, partly worked by a batch its allowance stops first
    let alone = runTrace rig0 [Edit (1, 0, 5)]
        (started, batch) = batchFnRig (allowanceOf (limitsWith 1)) alone
    -- the batch makes progress and stops at the batch limit of 1, its report at the cap
    case batch of
      BatchProgress report HaltBatchFull → reportUpdates report `shouldBe` 1
      other → expectationFailure ("expected a batch stopped at the limit of 1, got " <> show other)
    stateOf started 0 `shouldBe` Right (Just Pending)
    stateOf (drainFnRig fullAllowance queued) 0 `shouldBe` Right (Just Expanded)
  it "keeps existing logical queries independent of knowledge" $ do
    let rig = newFnRig (limitsWith 64) twoOpenings
        drained = runTrace rig ([Edit c | c ← openingA] <> [Drain fullAllowance])
        partial = runTrace rig [Edit c | c ← openingA]
        changesOf rg = either (error . show) id (changesFromIntervals (ChangeLimits 1000) (retainedRemovals (fnRigRetained rg)))
        answers rg = withFnSceneHeld twoOpenings (fnRigRegions rig) (\held → [cellAt held (changesOf rg) (mustTile3 c) | c ← fnCellsOfWindow twoOpenings])
    -- every read of the held window succeeds, and knowledge changes none of them
    let isRight' = either (const False) (const True)
    (all isRight' (answers drained), all isRight' (answers partial)) `shouldBe` (True, True)
    answers drained `shouldBe` answers partial
    removedIntervals (changesOf drained) (fromMaybe (error "column") (Column <$> either (const Nothing) Just (axisFromInteger 1) <*> either (const Nothing) Just (axisFromInteger 0)))
      `shouldSatisfy` (not . null)

-- ---------------------------------------------------------------------------

limitSpecs ∷ Spec
limitSpecs = describe "limits" $ do
  it "validates every field and refuses rather than clamps" $ do
    mkDiscoveryLimits baseSpec {specBatchUpdates = 0} `shouldBe` Left (LimitNotPositive FieldBatchUpdates 0)
    mkDiscoveryLimits baseSpec {specBatchUpdates = -1} `shouldBe` Left (LimitNotPositive FieldBatchUpdates (-1))
    mkDiscoveryLimits baseSpec {specBatchUpdates = 65} `shouldBe` Left (LimitUnrepresentable FieldBatchUpdates 65 64)
    mkDiscoveryLimits baseSpec {specInspectedRecords = 1} `shouldBe` Left (LimitBelowProgress FieldInspectedRecords 1 (toInteger worstNarrowReads))
    mkDiscoveryLimits baseSpec {specDeltaRecords = 4} `shouldBe` Left (LimitBelowProgress FieldDeltaRecords 4 (toInteger worstNarrowWrites))
    mkDiscoveryLimits baseSpec {specPendingObligations = 0} `shouldBe` Left (LimitNotPositive FieldPendingObligations 0)
    mkDiscoveryLimits baseSpec {specRetainedBytes = 1} `shouldBe` Left (LimitBelowProgress FieldRetainedBytes 1 (toInteger minimumRetainedBytes))
    mkDiscoveryLimits baseSpec {specScratchBytes = 2 ^ (41 ∷ Int)} `shouldBe` Left (LimitUnrepresentable FieldScratchBytes (2 ^ (41 ∷ Int)) (2 ^ (40 ∷ Int)))
    forM_ [1, 64] $ \n → mkDiscoveryLimits baseSpec {specBatchUpdates = n} `shouldSatisfy` either (const False) (const True)
  it "stops at the batch limit and continues an operation of more than 64 updates" $ do
    -- twelve removals queue more face connections than one batch of 64.
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        cells = openingA <> openingB <> [(0, 3, z) | z ← [1 .. 6]]
        queued = runTrace rig0 [Edit c | c ← cells]
        (rig1, first) = batchFnRig fullAllowance queued
    case first of
      BatchProgress report HaltBatchFull → reportUpdates report `shouldBe` 64
      other → expectationFailure ("expected a full batch, got " <> show other)
    fnPendingOf rig1 `shouldSatisfy` (> 0)
    -- the operation continues in later batches: each stops at the batch limit until the last,
    -- which has room below it and reports the queue drained.
    -- a refusal or a stall is a violation, the batches are bounded as a drain's are, and the last
    -- batch must find the queue idle.
    let continue (0 ∷ Int) _ = error "the continued operation did not finish"
        continue n rig = case batchFnRigChecked fullAllowance rig of
          (rig', BatchProgress _ halt) → let (last', later) = continue (n - 1) rig' in (last', halt : later)
          (rig', BatchIdle) → (rig', [])
          (_, other) → error ("the continued operation ended with " <> show other)
        (end, halts) = continue 100000 rig1
    (null halts, all (== HaltBatchFull) (drop 1 (reverse halts)), take 1 (reverse halts)) `shouldBe` (False, True, [HaltDrained])
    fnCompareDrained end `shouldBe` []
  it "stops below the batch limit when the allowance is tighter and resumes with more" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        queued = runTrace rig0 [Edit c | c ← openingA]
        (_, full) = batchFnRig fullAllowance queued
        needed = case full of BatchProgress report _ → reportWrites report; _ → 0
    -- exactly the writes of the full batch is enough; one fewer stops earlier, having made progress.
    let (_, exact) = batchFnRig fullAllowance {allowWrites = needed} queued
        (partial, fewer) = batchFnRig fullAllowance {allowWrites = needed - 1} queued
    case (exact, fewer) of
      (BatchProgress _ HaltDrained, BatchProgress _ (HaltCapacity CapacityWrites)) → fnPendingOf partial `shouldSatisfy` (> 0)
      other → expectationFailure ("unexpected " <> show other)
    fnCompareDrained (drainFnRig fullAllowance partial) `shouldBe` []
  it "refuses an allowance too small for one step, leaving the work pending" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        queued = runTrace rig0 [Edit (1, 0, 5)]
        tight = fullAllowance {allowScratchBytes = 1}
        (same, kind) = batchFnRig tight queued
    kind `shouldSatisfy` isBlocked
    retainedRecords (fnRigRetained same) `shouldBe` retainedRecords (fnRigRetained queued)
    -- an edit that cannot fit is refused and records nothing.
    let (nothing, editKind) = editFnRig fullAllowance {allowReads = 1} (1, 0, 6) queued
    editKind `shouldSatisfy` isRefused
    retainedRecords (fnRigRetained nothing) `shouldBe` retainedRecords (fnRigRetained queued)
  it "stops exactly at an exact allowance of each resource and below it" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        queued = runTrace rig0 [Edit c | c ← openingA <> openingB]
        (fullRig, full) = batchFnRig fullAllowance queued
        report = case full of BatchProgress r _ → r; _ → error "expected progress"
        halt batch = case batch of BatchProgress _ h → Right h; other → Left other
        stateOf rig = (retainedHeader (fnRigRetained rig), retainedRecords (fnRigRetained rig))
    forM_
      [ ("reads", \n → fullAllowance {allowReads = n}, reportReads report, CapacityReads)
      , ("writes", \n → fullAllowance {allowWrites = n}, reportWrites report, CapacityWrites)
      , ("delta bytes", \n → fullAllowance {allowDeltaBytes = n}, reportDeltaBytes report, CapacityDeltaBytes)
      , ("scratch bytes", \n → fullAllowance {allowScratchBytes = n}, reportScratchBytes report, CapacityScratchBytes)
      ]
      $ \(label, with, amount, resource) → do
        -- exactly the amount the full batch used ends as the full batch did, in the same state
        let (exactRig, exact) = batchFnRig (with amount) queued
        (label, halt exact, stateOf exactRig) `shouldBe` (label, halt full, stateOf fullRig)
        -- one unit less stops on that resource, or refuses naming it, and the work resumes
        -- under the full allowance to the oracle's drained knowledge
        let shortAllowance = with (amount - 1)
            (shortRig, short) = batchFnRig shortAllowance queued
        (label, stoppedOn resource short) `shouldBe` (label, True)
        -- a stop leaves work (its report fits that call's allowance, as every batch's must); a
        -- refusal changes nothing
        case short of
          BatchProgress _ (HaltCapacity _) → (label, fnPendingOf shortRig > 0) `shouldBe` (label, True)
          BatchRefused _ → (label, stateOf shortRig) `shouldBe` (label, stateOf queued)
          _ → pure ()
        let resumed = drainFnRig fullAllowance shortRig
        (label, fnCompareDrained resumed) `shouldBe` (label, [])
  it "refuses at the retained-byte and obligation limits and resumes once there is room" $ do
    let tinyPending = either (error . show) id (mkDiscoveryLimits baseSpec {specPendingObligations = 2})
        rig0 = newFnRig tinyPending twoOpenings
        two = runTrace rig0 [Edit (1, 0, 5), Edit (9, 0, 5)]
        (refusedRig, kind) = editFnRig fullAllowance (1, 0, 6) two
    kind `shouldBe` EditRefused (CapacityBlocked CapacityObligations 3 2)
    retainedRecords (fnRigRetained refusedRig) `shouldBe` retainedRecords (fnRigRetained two)
    -- the committed edits are not reissued: after a drain the same edit fits.
    let drained = drainFnRig fullAllowance two
        (resumed, kind') = editFnRig fullAllowance (1, 0, 6) drained
    kind' `shouldSatisfy` (\k → case k of EditApplied _ → True; _ → False)
    fnCompareDrained (drainFnRig fullAllowance resumed) `shouldBe` []
    let tinyBytes = either (error . show) id (mkDiscoveryLimits baseSpec {specRetainedBytes = toInteger minimumRetainedBytes})
        grow rig n
          | n > (40 ∷ Int) = (rig, Nothing)
          | otherwise = case editFnRig fullAllowance (-2 - toInteger n, 0, 4) rig of
              (rig', EditRefused r) → (rig', Just r)
              (rig', EditApplied _) → grow rig' (n + 1)
              (_, other) → error ("a removal west of the window ended " <> show other)
        -- the removals run west out of the window: the rig holds their chunks too
        (fullRig, refusal) = grow (newFnRigHolding [(x, y, 0) | x ← [-3, -2], y ← [-1, 0]] tinyBytes twoOpenings) 0
    refusal `shouldSatisfy` (\r → case r of Just (CapacityBlocked CapacityRetainedBytes _ _) → True; _ → False)
    fnInvariants fullRig `shouldBe` []
  it "stages a later removal while older discovery is suspended, then resumes" $ do
    let rig0 = newFnRig (limitsWith 1) twoOpenings
        queued = runTrace rig0 [Edit c | c ← openingA]
        withheld = queued {fnRigDelay = Delay mempty (Set.singleton (KeyTodo 0))}
        (staged, kind) = editFnRig fullAllowance (9, 0, 5) withheld
        (_, stalled) = batchFnRig fullAllowance staged
    kind `shouldSatisfy` (\k → case k of EditApplied _ → True; _ → False)
    stalled `shouldBe` BatchStalled (LookupRecord (KeyTodo 0))
    let resumed = staged {fnRigDelay = noDelay}
    fnCompareDrained (drainFnRig (allowanceOf (limitsWith 1)) resumed) `shouldBe` []
  where
    isBlocked (BatchRefused (CapacityBlocked _ _ _)) = True
    isBlocked _ = False
    isRefused (EditRefused (CapacityBlocked _ _ _)) = True
    isRefused _ = False
    stoppedOn resource (BatchProgress _ (HaltCapacity r)) = r == resource
    stoppedOn resource (BatchRefused (CapacityBlocked r _ _)) = r == resource
    stoppedOn _ _ = False

-- ---------------------------------------------------------------------------

authoritySpecs ∷ Spec
authoritySpecs = describe "authority" $ do
  let rig0 = newFnRig (limitsWith 64) twoOpenings
  it "refuses a stale candidate and a candidate from another incarnation" $ do
    let provider = fnRigProvider rig0
        header = retainedHeader (fnRigRetained rig0)
        stage tile = case stageRemoval (fnRigEnv rig0) header provider fullAllowance tile of
          Right (Staged c) → c
          other → error ("expected a candidate, got " <> show other)
        a = stage (mustTile 1 0 5)
        b = stage (mustTile 9 0 5)
    applied ← either (\e → expectationFailure (show e) >> pure (fnRigRetained rig0)) pure (applyCandidate a (fnRigRetained rig0))
    applyCandidate b applied `shouldSatisfy` isStale
    applyCandidate a applied `shouldSatisfy` isStale
    applyCandidate a (newRetained (ArenaId 2)) `shouldSatisfy` isWrongArena
  it "does not apply the same frontier work twice" $ do
    let queued = runTrace rig0 [Edit c | c ← openingA]
        header = retainedHeader (fnRigRetained queued)
        stepOf = stepDiscovery (fnRigEnv queued) header (fnRigProvider queued) fullAllowance
    case stepOf of
      Right (Progress c _) → do
        candidateFrontierOnly c `shouldBe` False
        applied ← either (\e → expectationFailure (show e) >> pure (fnRigRetained queued)) pure (applyCandidate c (fnRigRetained queued))
        applyCandidate c applied `shouldSatisfy` isStale
      other → expectationFailure ("unexpected " <> show other)
  it "rejects revision and sequence overflow instead of wrapping" $ do
    let header = retainedHeader (fnRigRetained rig0)
        withAuthority f = header {hAuthority = f (hAuthority header)}
        attempt h = stageRemoval (fnRigEnv rig0) h (fnRigProvider rig0) fullAllowance (mustTile 1 0 5)
    attempt (header {hHead = maxBound, hTail = maxBound}) `shouldBe` Left AuthorityOverflow
    attempt (withAuthority (\a → a {authContent = Revision maxBound})) `shouldBe` Left AuthorityOverflow
    attempt (withAuthority (\a → a {authStore = Revision maxBound})) `shouldBe` Left AuthorityOverflow
  it "records the extreme legal coordinates without wrapping" $ do
    let scene =
          FnScene
            { fnSceneName = "extremes"
            , fnSceneGround = StatedGround ["stone", "slab"] topEnd [(topEnd, "stone", 15)] [((highest - 1, 0, topEnd - 3), Nothing)]
            , fnSceneWindow = Window (highest - 4, highest + 1) (-3, 3) (topEnd - 6, topEnd)
            }
        rig = newFnRig (limitsWith 64) scene
    cleanly rig ([Edit (highest - 1, 0, z) | z ← [topEnd - 2, topEnd - 1]] <> [Drain fullAllowance])
    cleanly rig ([Edit (highest, 0, topEnd - 1), Edit (highest, 0, topEnd - 2), Edit (highest - 1, 0, topEnd - 1), Edit (highest - 1, 0, topEnd - 2), Drain fullAllowance])
    let floorScene =
          scene
            { fnSceneGround = (fnSceneGround scene) {statedCells = [((0, 0, z), Nothing) | z ← [lowest, lowest + 1]]}
            , fnSceneWindow = Window (-3, 3) (-3, 3) (lowest, lowest + 6)
            }
    cleanly (newFnRig (limitsWith 64) floorScene) [Edit (0, 0, lowest + 2), Edit (0, 0, lowest + 3), Drain fullAllowance]
  where
    isStale (Left (StaleBase _ _)) = True
    isStale _ = False
    isWrongArena (Left (WrongArena _ _)) = True
    isWrongArena _ = False

-- ---------------------------------------------------------------------------
-- Bounded windows and allocation

familySpecs ∷ Spec
familySpecs = describe "huge families" $ do
  it "keeps a bounded working window while the retained history grows" $ do
    let base = newFnRig (limitsWith 64) (rampFamily (2 ^ (60 ∷ Int)))
        with n = fnWithHistory n base
        drained rig = drainFnRig fullAllowance (foldl (\r c → fst (editFnRigChecked fullAllowance c r)) rig (familyEdits (2 ^ (60 ∷ Int))))
    forM_ [0, 100000] $ \n → do
      let end = drained (with n)
      (n, map reportCost (fnRigReports end)) `shouldSatisfy` (all (\(reads', writes, bytes) → reads' <= limitInspectedRecords defaultDiscoveryLimits && writes <= limitDeltaRecords defaultDiscoveryLimits && bytes <= limitDeltaBytes defaultDiscoveryLimits) . snd)
  it "allocates alike for short and long histories" $ do
    -- the library's work alone: no check of the driver's runs inside the measurement, but the drain
    -- must end with the queue empty; the same work is checked in full outside it. Every repetition
    -- reads its input through IO and forces its own edits and drain, so none reuses another's result.
    let edits = familyEdits (2 ^ (60 ∷ Int))
        work ref = do
          rig ← readIORef ref
          evaluate (retainedBytes (fnRigRetained (drainFnRigUnchecked fullAllowance (foldl (\r c → editFnRigUnchecked fullAllowance c r) rig edits))))
        checkedWork rig = drainFnRig fullAllowance (foldl (\r c → fst (editFnRigChecked fullAllowance c r)) rig edits)
        base = newFnRig (limitsWith 64) (rampFamily (2 ^ (60 ∷ Int)))
        shortRig = fnWithHistory 100 base
        longRig = fnWithHistory 100000 base
    _ ← evaluate (retainedBytes (fnRigRetained shortRig) + retainedBytes (fnRigRetained longRig))
    forM_ [shortRig, longRig] $ \rig → fnCompareDrained (checkedWork rig) `shouldBe` []
    shortRef ← newIORef shortRig
    longRef ← newIORef longRig
    short ← allocatedBy (repeatN 20 (work shortRef))
    long ← allocatedBy (repeatN 20 (work longRef))
    putStrLn ("allocation, 20 repetitions, history 100 runs: " <> show short <> " B; history 100000 runs: " <> show long <> " B")
    sameCost "history" short long
  where
    reportCost r = (reportReads r, reportWrites r, reportDeltaBytes r)

-- | Bytes the runtime allocated while an action ran, measured across major
-- collections, exactly as the growth specs measure it.
allocatedBy ∷ IO a → IO Word64
allocatedBy action = do
  enabled ← getRTSStatsEnabled
  unless enabled $ expectationFailure "GHC runtime statistics are disabled; build the suite with -with-rtsopts=-T"
  performMajorGC
  began ← allocated_bytes <$> getRTSStats
  _ ← action
  performMajorGC
  ended ← allocated_bytes <$> getRTSStats
  pure (ended - began)

repeatN ∷ Int → IO a → IO ()
repeatN n action = forM_ [1 .. n] (const action)

sameCost ∷ String → Word64 → Word64 → Expectation
sameCost label a b = do
  (label, a <= 64 * 1024 * 1024) `shouldBe` (label, True)
  (label, b <= 64 * 1024 * 1024) `shouldBe` (label, True)
  (label, a <= 2 * b + 65536) `shouldBe` (label, True)
  (label, b <= 2 * a + 65536) `shouldBe` (label, True)

-- ---------------------------------------------------------------------------
-- Negative controls

-- | The independent expectations must reject three wrong behaviours that keep
-- each scenario's premise. A mutant here is a transformation applied to the
-- real result; the production code is mutated separately, locally, and the
-- results recorded with the evidence.
controlSpecs ∷ Spec
controlSpecs = describe "negative controls" $ do
  it "reject ending the whole reveal on reaching the sky" $ do
    let rig = newFnRig (limitsWith 1) pockets
        queued = runTrace rig ([Edit c | c ← [(1, 0, z) | z ← [5 .. 7]]] <> [Edit (4, 0, 5), Edit (7, 0, 5)])
        stopAtSky batch r = case batch of
          BatchProgress report _ | not (null (reportNewlyKnown report)) → forgetObligations r
          _ → r
        mutant = drainFnWith stopAtSky (allowanceOf (limitsWith 1)) queued
        honest = drainFnRig (allowanceOf (limitsWith 1)) queued
    fnCompareDrained honest `shouldBe` []
    oracleRejections (fnCompareDrained mutant) `shouldNotBe` []
  it "reject treating pending work as complete" $ do
    let rig = newFnRig (limitsWith 1) twoOpenings
        queued = runTrace rig [Edit c | c ← openingA]
        (partial, _) = batchFnRig (allowanceOf (limitsWith 1)) queued
    fnPendingOf partial `shouldSatisfy` (> 0)
    -- a model that called this complete would claim knowledge the oracle
    -- already has and the state lacks.
    oracleRejections (fnCompareDrained partial) `shouldNotBe` []
  it "reject deriving a known void from a known solid" $ do
    let rig = newFnRig (limitsWith 64) ramps
        end = runTrace rig ([Edit c | c ← [(0, 1, z) | z ← [5 .. 7]]] <> [Drain fullAllowance])
        mutant ck = if cellSolid ck == SolidKnown then ck {cellVoid = if cellVoid ck == NoVoidHere then NoVoidHere else VoidKnown} else ck
    fnCompareDrained end `shouldBe` []
    oracleRejections (fnCompareDrainedWith mutant end) `shouldNotBe` []
  where
    oracleRejections = filter (\m → "void known" `isInfixOfS` m || "solid known" `isInfixOfS` m)
    isInfixOfS needle hay = any (\i → take (length needle) (drop i hay) == needle) [0 .. length hay - length needle]

-- | The mutant: forget every unfinished obligation, and with it every visit an obligation's list
-- still owes, so each member of a list returns to the plain form without its asks.
forgetObligations ∷ FnRig → FnRig
forgetObligations rig =
  rig
    { fnRigRetained =
        either (error . show) id $
          retainedFromRecords
            header {hHead = hTail header, hBytes = sum [entryBytes k r | (k, r) ← records]}
            records
    }
  where
    header = retainedHeader (fnRigRetained rig)
    stored = retainedRecords (fnRigRetained rig)
    byKey = Map.fromList stored
    owed = Set.fromList (concat [walk (Just first) | (KeyTodo _, RecOwed _ first) ← stored])
    walk = maybe [] (\node → node : walk (Map.lookup (KeyLink node) byKey >>= linkOf >>= ringNext . snd))
    records = [(k, plain k r) | (k, r) ← stored, notTodo k]
    plain (KeyLink node) r
      | Set.member node owed, Just (link, _) ← linkOf r = linkRecord link noRing
    plain _ r = r
    notTodo (KeyTodo _) = False
    notTodo _ = True

-- ---------------------------------------------------------------------------
-- Accounting before the work, restored runs and replay after every batch

accountingSpecs ∷ Spec
accountingSpecs = describe "accounting before the work" $ do
  it "never asks the provider for more than the allowance, on every exit" $ do
    let limits = limitsWith 64
        rig0 = newFnRig limits twoOpenings
        queued = runTrace rig0 [Edit c | c ← openingA <> [(0, 3, 2)]]
        header = retainedHeader (fnRigRetained queued)
        grid =
          [ fullAllowance {allowReads = r, allowScratchBytes = sc, allowWrites = w, allowDeltaBytes = d}
          | r ← [1, 3, 4, 6, 9, 14, 40]
          , sc ← [255, 392, 504, 900, 2500, 12000]
          , w ← [1, 2, 5, 100]
          , d ← [300, 700, 4000, 100000]
          ]
    forM_ grid $ \allow → do
      ref ← newIORef 0
      let result = stepDiscovery (fnRigEnv queued) header (countingProvider ref (fnRigProvider queued)) allow
      _ ← evaluate (length (show result))
      count ← readIORef ref
      (show allow, count <= allowReads allow, count * maxRecordBytes <= allowScratchBytes allow) `shouldBe` (show allow, True, True)
      case result of
        Right (Progress c _) → do
          let report = candidateReport c
          (show allow, reportAttemptedReads report) `shouldBe` (show allow, count)
          (show allow, reportScratchBytes report >= count * maxRecordBytes) `shouldBe` (show allow, True)
          (show allow, reportScratchBytes report <= allowScratchBytes allow, reportWrites report <= allowWrites allow, reportDeltaBytes report <= allowDeltaBytes allow) `shouldBe` (show allow, True, True, True)
        _ → pure ()
    -- the same bound holds for an edit and for a suspended exit.
    forM_ grid $ \allow → do
      ref ← newIORef 0
      let result = stageRemoval (fnRigEnv queued) header (countingProvider ref (fnRigProvider queued)) allow (mustTile 9 0 5)
      _ ← evaluate (length (show result))
      count ← readIORef ref
      (show allow, count <= allowReads allow, count * maxRecordBytes <= allowScratchBytes allow) `shouldBe` (show allow, True, True)
    let withheld = queued {fnRigDelay = Delay mempty (Set.singleton (KeyTodo 1))}
    ref ← newIORef 0
    let suspended = stepDiscovery (fnRigEnv withheld) (retainedHeader (fnRigRetained withheld)) (countingProvider ref (fnRigProvider withheld)) fullAllowance
    _ ← evaluate (length (show suspended))
    seen ← readIORef ref
    seen `shouldSatisfy` (<= limitInspectedRecords limits)
    case suspended of
      Right (Progress c (HaltSuspended _)) → reportAttemptedReads (candidateReport c) `shouldBe` seen
      other → expectationFailure ("expected a suspension after progress, got " <> show other)
  it "reports the reads of a rejected inspection" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        queued = runTrace rig0 [Edit (1, 0, 5)]
        outcomes = [(sc, snd (batchFnRig fullAllowance {allowScratchBytes = sc} queued)) | sc ← [600, 650 .. 4000]]
        rejected = [(sc, r) | (sc, BatchProgress r (HaltCapacity CapacityScratchBytes)) ← outcomes]
    -- some allowance fits the first inspections and rejects a later one, and the
    -- rejected inspection's reads are reported, never above what the scratch pays for.
    rejected `shouldSatisfy` (not . null)
    forM_ rejected $ \(sc, r) → do
      (sc, reportScratchBytes r <= sc) `shouldBe` (sc, True)
      (sc, reportAttemptedReads r * maxRecordBytes <= sc) `shouldBe` (sc, True)
      (sc, reportAttemptedReads r >= reportReads r) `shouldBe` (sc, True)
    any (\(_, r) → reportAttemptedReads r > reportReads r) rejected `shouldBe` True
  it "reports the peak scratch of a rejected inspection, independently counted" $ do
    let rig0 = newFnRig (limitsWith 64) twoOpenings
        queued = runTrace rig0 [Edit (1, 0, 5)]
        header = retainedHeader (fnRigRetained queued)
        allow = fullAllowance {allowScratchBytes = 1400}
    ref ← newIORef 0
    let result = stepDiscovery (fnRigEnv queued) header (countingProvider ref (fnRigProvider queued)) allow
    _ ← evaluate (length (show result))
    count ← readIORef ref
    -- five requests reach the provider, each charged the largest record, plus the
    -- staged obligation entry: 5 x 256 + 104 = 1384, and the sixth is refused.
    count `shouldBe` 5
    case result of
      Right (Progress c (HaltCapacity CapacityScratchBytes)) → do
        reportAttemptedReads (candidateReport c) `shouldBe` 5
        reportScratchBytes (candidateReport c) `shouldBe` 1384
        reportReads (candidateReport c) `shouldSatisfy` (< 5)
      other → expectationFailure ("expected a scratch halt, got " <> show other)
  it "advances the knowledge revision when a removal extends a known run" $ do
    let scene = flatGround "extend a known run"
        rig0 = newFnRig (limitsWith 64) scene
        known = runTrace rig0 ([Edit c | c ← [(0, 0, -3), (1, 0, -3), (1, 0, -2), (1, 0, -1)]] <> [Drain fullAllowance])
        header = retainedHeader (fnRigRetained known)
    case stageRemoval (fnRigEnv known) header (fnRigProvider known) fullAllowance (mustTile 0 0 (-2)) of
      Right (Staged c) → do
        candidateKnowledge c `shouldBe` True
        authKnowledge (hAuthority (candidateNext c)) `shouldNotBe` authKnowledge (candidateBase c)
        reportNewlyKnown (candidateReport c) `shouldSatisfy` (not . null)
      other → expectationFailure ("expected a candidate, got " <> show other)
    -- the edit exposes a wall that was not known before, so the revision was owed.
    let extended = runTrace known [Edit (0, 0, -2), Drain fullAllowance]
    fnCompareDrained extended `shouldBe` []
    -- the knowledge revision is checked like the others.
    let atMax = header {hAuthority = (hAuthority header) {authKnowledge = Revision maxBound}}
    stageRemoval (fnRigEnv known) atMax (fnRigProvider known) fullAllowance (mustTile 0 0 (-2)) `shouldBe` Left AuthorityOverflow
  it "refuses restored runs outside the supported range and accepts the legal limits" $ do
    let header0 = retainedHeader (newRetained (ArenaId 1))
        column = either (error . show) id (mkColumn 0 0)
        restored runs =
          let records = [(KeyRun column lo, RecRun hi) | (lo, hi) ← runs]
           in retainedFromRecords header0 {hBytes = sum [entryBytes k r | (k, r) ← records]} records
        lowest' = negate (2 ^ (62 ∷ Int))
        top = 2 ^ (62 ∷ Int)
    restored [(lowest', 0)] `shouldSatisfy` isRight'
    restored [(top - 1, top)] `shouldSatisfy` isRight'
    restored [(lowest', top)] `shouldSatisfy` isRight'
    restored [(lowest' - 1, 0)] `shouldSatisfy` isLeft'
    restored [(0, top + 1)] `shouldSatisfy` isLeft'
    restored [(top, top + 1)] `shouldSatisfy` isLeft'
    -- discovery and the existing Changes consumers agree on every legal run.
    case restored [(lowest', 0), (5, top)] of
      Right r → length (retainedRemovals r) `shouldBe` 2
      Left e → expectationFailure (show e)
  it "stays identical to an uninterrupted run when the records are rebuilt after every batch, a drain included" $ do
    let scenes =
          [ (newFnRig (limitsWith 2) twoOpenings, [Edit c | c ← openingA <> openingB])
          , (newFnRig (limitsWith 2) twoOpenings, concat [[Edit c, Batch (allowanceOf (limitsWith 2))] | c ← openingA <> openingB])
          , (newFnRig (limitsWith 1) pockets, [Edit c | c ← [(1, 0, 5), (1, 0, 6), (1, 0, 7), (4, 0, 5), (7, 0, 5)]])
          , (newFnRig (limitsWith 3) (rampFamily (2 ^ (60 ∷ Int))), [Edit c | c ← familyEdits (2 ^ (60 ∷ Int))])
          ]
            <> [ (newFnRig (limitsWith 3) scene, [Edit c | c ← removals])
               | origin ← [(0, 0, 8), (-3, -3, 32)]
               , seed ← [1 .. 5 ∷ Int]
               , let (scene, removals) = generatedScene origin seed
               ]
    forM_ scenes $ \(rig, edits) → lockstep rig edits `shouldBe` []
  where
    isRight' = either (const False) (const True)
    isLeft' = either (const True) (const False)

-- | Run the same edits and batches, in order, on two rigs, then drain them batch by batch. One rig
-- is rebuilt from its own records (through a fresh provider) after every edit and every batch; the
-- other is never interrupted. After each the two must hold the same records and header; every
-- operation checks its own state, and the drained end must be the oracle's.
lockstep ∷ FnRig → [Action] → [String]
lockstep start actions = case foldl step (Right (start, start)) actions of
  Left problem → [problem]
  Right pair → go pair (100000 ∷ Int)
  where
    step (Left problem) _ = Left problem
    step (Right (a, b)) action =
      let replayed = apply Replay (apply action a)
          plain = apply action b
       in if sameState replayed plain then Right (replayed, plain) else Left (name <> ": replayed run differs from the uninterrupted one after " <> show action)
    sameState x y = retainedRecords (fnRigRetained x) == retainedRecords (fnRigRetained y) && retainedHeader (fnRigRetained x) == retainedHeader (fnRigRetained y)
    name = fnSceneName (fnRigScene start)
    go (a, b) fuel
      | fuel == 0 = ["lockstep did not finish"]
      | otherwise =
          let (a', ka) = batchFnRig fullAllowance' a
              (b', kb) = batchFnRig fullAllowance' b
              replayed = apply Replay a'
              same = retainedRecords (fnRigRetained replayed) == retainedRecords (fnRigRetained b') && retainedHeader (fnRigRetained replayed) == retainedHeader (fnRigRetained b')
              problems = [name <> ": replayed run differs from the uninterrupted one" | not same]
           in case (ka, kb) of
                (BatchProgress _ _, BatchProgress _ _) → problems <> go (replayed, b') (fuel - 1)
                (BatchIdle, BatchIdle) → problems <> map ((name <> " at the end: ") <>) (fnCompareDrained replayed)
                other → [name <> ": the two runs diverged: " <> show other]
    fullAllowance' = allowanceOf (envLimits (fnRigEnv start))

-- ---------------------------------------------------------------------------
-- The revision rule

-- | A random action sequence over a scene's removals, always ending in a drain.
data WAction = WEdit Cell3 | WBatch | WDrain | WForget | WReplay
  deriving stock (Eq, Show)

genActions ∷ [Cell3] → R [WAction]
genActions cells = go cells (24 ∷ Int)
  where
    go cs 0 = pure (map WEdit cs <> [WDrain])
    go cs n = do
      r ← below 10
      case (r, cs) of
        (_, c : rest) | r < 4 → (WEdit c :) <$> go rest (n - 1)
        _ | r < 7 → (WBatch :) <$> go cs (n - 1)
        _ | r == 7 → (WForget :) <$> go cs (n - 1)
        _ | r == 8 → (WReplay :) <$> go cs (n - 1)
        _ → (WDrain :) <$> go cs (n - 1)

-- | The void and solid cells reported known over the compared cells.
knownFacts ∷ FnRig → (Set.Set Cell3, Set.Set Cell3)
knownFacts rig = (Set.fromList [c | (c, (True, _)) ← answers], Set.fromList [c | (c, (_, True)) ← answers])
  where
    provider = retainedProvider (fnRigRetained rig)
    answers = [(c, r) | c ← fnInnerCells (fnRigScene rig), Right r ← [modelKnowledge (fnRigEnv rig) provider c]]

revisionSpecs ∷ Spec
revisionSpecs = describe "the revision rule" $ do
  it "advances the knowledge revision when a removal bridges runs of one known class, or extends a known run" $ do
    let scene = flatGround "bridge known runs"
        rig0 = newFnRig (limitsWith 64) scene
        known = runTrace rig0 ([Edit c | c ← [(0, 0, -3), (1, 0, -3), (1, 0, -2), (1, 0, -1), (0, 0, -1)]] <> [Drain fullAllowance])
        header = retainedHeader (fnRigRetained known)
        staged tile = stageRemoval (fnRigEnv known) header (fnRigProvider known) fullAllowance tile
    -- the removal at (0,0,-2) bridges two runs already in the same known class.
    case staged (mustTile 0 0 (-2)) of
      Right (Staged c) → do
        candidateKnowledge c `shouldBe` True
        authKnowledge (hAuthority (candidateNext c)) `shouldNotBe` authKnowledge (candidateBase c)
        reportNewlyKnown (candidateReport c) `shouldSatisfy` (not . null)
      other → expectationFailure ("expected a candidate, got " <> show other)
    let atMax = header {hAuthority = (hAuthority header) {authKnowledge = Revision maxBound}}
    stageRemoval (fnRigEnv known) atMax (fnRigProvider known) fullAllowance (mustTile 0 0 (-2)) `shouldBe` Left AuthorityOverflow
    -- a removal in an unrelated sealed place changes no knowledge and no revision of it.
    case staged (mustTile 5 5 (-6)) of
      Right (Staged c) → candidateKnowledge c `shouldBe` False
      other → expectationFailure ("expected a candidate, got " <> show other)
  it "holds over random edit, batch, forget, replay and drain sequences (generated property)" $ do
    forM_ [(0, 0, 8), (-3, -3, 32), (-2, -2, -32)] $ \origin →
      forM_ [1 .. 14 ∷ Int] $ \seed → do
        let (scene, removals) = generatedScene origin seed
            limits = limitsWith (case seed `mod` 4 of 0 → 1; 1 → 2; 2 → 3; _ → 64)
            actions = runR (genActions removals) seed
        revisionProperty (newFnRig limits scene) actions `shouldBe` []

-- | Check the one revision rule over a sequence. After every action: content
-- advances exactly with an applied removal; store with every applied candidate;
-- knowledge never decreases, by at most one per candidate, and advances whenever
-- known void or known solid space appeared in the compared cells; known voids
-- never shrink and a known solid is lost only by removing it; and a candidate
-- staged against the state before the action is refused afterwards if anything
-- was applied.
revisionProperty ∷ FnRig → [WAction] → [String]
revisionProperty rig0 = go rig0
  where
    label rig act = fnSceneName (fnRigScene rig) <> " after " <> show act <> ": "
    go _ [] = []
    go rig (act : rest) =
      let oldHeader = retainedHeader (fnRigRetained rig)
          authBefore = hAuthority oldHeader
          (voidsBefore, solidsBefore) = knownFacts rig
          staleEdit = case stepDiscovery (fnRigEnv rig) oldHeader (fnRigProvider rig) (allowanceOf (envLimits (fnRigEnv rig))) of
            Right (Progress c _) → Just c
            _ → Nothing
          (rig', removedNow) = case act of
            WEdit c → let (r, k) = editFnRigChecked fullAllowance c rig in (r, [c | EditApplied _ ← [k]])
            WBatch → (fst (batchFnRigChecked (allowanceOf (envLimits (fnRigEnv rig))) rig), [])
            WDrain → (drainFnRig (allowanceOf (envLimits (fnRigEnv rig))) rig, [])
            WForget → (rig, [])
            WReplay → (apply Replay rig, [])
          newAuthority = hAuthority (retainedHeader (fnRigRetained rig'))
          (voidsAfter, solidsAfter) = knownFacts rig'
          applied = newAuthority /= authBefore
          grew = not (Set.null (Set.difference voidsAfter voidsBefore)) || not (Set.null (Set.difference solidsAfter solidsBefore))
          kRev (Revision n) = toInteger n
          problems =
            [ label rig act <> "content revision " <> show (authContent authBefore, authContent newAuthority) <> ", removal applied " <> show (not (null removedNow))
            | (authContent newAuthority /= authContent authBefore) /= not (null removedNow)
            ]
              <> [label rig act <> "knowledge revision went backwards" | kRev (authKnowledge newAuthority) < kRev (authKnowledge authBefore)]
              <> [ label rig act <> "knowledge revision advanced by more than one for a single candidate"
                 | act /= WDrain, kRev (authKnowledge newAuthority) - kRev (authKnowledge authBefore) > 1
                 ]
              <> [label rig act <> "known space appeared without a knowledge revision" | grew, authKnowledge newAuthority == authKnowledge authBefore]
              <> [label rig act <> "a known void was lost" | not (Set.null (Set.difference voidsBefore voidsAfter))]
              <> [ label rig act <> "a known solid was lost without being removed"
                 | c ← Set.toList (Set.difference solidsBefore solidsAfter)
                 , c `notElem` removedNow
                 ]
              <> [label rig act <> "the store revision did not advance with an applied candidate" | applied && authStore newAuthority == authStore authBefore]
              <> [ label rig act <> "a candidate staged oldHeader the action was not refused afterwards"
                 | applied
                 , Just c ← [staleEdit]
                 , either (const False) (const True) (applyCandidate c (fnRigRetained rig'))
                 ]
       in problems <> go rig' rest

-- ---------------------------------------------------------------------------
-- Replay through a bounded window

data WStats = WStats {suspensions ∷ !Int, evictions ∷ !Int}

-- | Run the actions with a provider that exposes only the @w@ most recently
-- loaded records. A request outside the window suspends the operation (nothing
-- is lost); the record is then loaded, evicting the oldest, and the operation
-- retried. After every applied candidate the retained value is rebuilt from its
-- own records, and after every batch the state and the oracle bounds are
-- checked. A forget action empties the window.
runWindowed ∷ Int → FnRig → [WAction] → (FnRig, WStats, [String])
runWindowed w rig0 = go rig0 [] (WStats 0 0) []
  where
    full rig = allowanceOf (envLimits (fnRigEnv rig))
    load k window stats =
      let window' = take w (k : filter (/= k) window)
          evicted = if length (k : filter (/= k) window) > w then 1 else 0
       in (window', stats {suspensions = suspensions stats + 1, evictions = evictions stats + evicted})
    windowed rig window = windowProvider window (retainedProvider (fnRigRetained rig))
    go rig _ stats problems [] = (rig, stats, problems)
    go rig window stats problems (act : rest) = case act of
      WForget → go rig [] stats problems rest
      WReplay → go (apply Replay rig) window stats problems rest
      WEdit c → editLoop rig window stats problems c (500 ∷ Int) rest
      WBatch → batchLoop rig window stats problems (500 ∷ Int) False rest
      WDrain → batchLoop rig window stats problems (100000 ∷ Int) True rest
    editLoop rig window stats problems c fuel rest
      | fuel == 0 = (rig, stats, problems <> ["window too small to finish an edit"])
      | otherwise = case editFnRigP (windowed rig window) (full rig) c rig of
          (rig', EditSuspendedOn k) → let (window', stats') = load k window stats in editLoop rig' window' stats' problems c (fuel - 1) rest
          (rig', EditApplied _) → go (apply Replay rig') window stats problems rest
          (rig', EditNoOp) → go rig' window stats problems rest
          (rig', EditRefused r) → (rig', stats, problems <> ["edit refused: " <> show r])
    batchLoop rig window stats problems fuel drain rest
      | fuel == 0 = (rig, stats, problems <> ["window too small to finish a batch"])
      | otherwise = case batchFnRigP (windowed rig window) (full rig) rig of
          (rig', BatchStalled k) → let (window', stats') = load k window stats in batchLoop rig' window' stats' problems (fuel - 1) drain rest
          (rig', BatchProgress _ halt) →
            let replayed = apply Replay rig'
                (window', stats') = case halt of HaltSuspended k → load k window stats; _ → (window, stats)
             in if drain then batchLoop replayed window' stats' problems (fuel - 1) True rest else go replayed window' stats' problems rest
          (rig', BatchIdle) → go rig' window stats (if drain then problems <> map ("drain: " <>) (fnCompareDrained rig') else problems) rest
          (rig', BatchRefused r) → (rig', stats, problems <> ["batch refused: " <> show r])

windowSpecs ∷ Spec
windowSpecs = describe "replay through a bounded window" $ do
  it "matches the uninterrupted run for generated scenes, windows, batch sizes and interleavings" $ do
    results ←
      sequence
        [ do
            let (scene, removals) = generatedScene origin seed
                limits = limitsWith (case seed `mod` 4 of 0 → 1; 1 → 2; 2 → 3; _ → 64)
                window = [16, 24, 40] !! (seed `mod` 3)
                actions = runR (genActions removals) (seed + 1000)
                start = newFnRig limits scene
                (windowedEnd, stats, problems) = runWindowed window start actions
                plainEnd = foldl (\rg act → case act of WEdit c → fst (editFnRigChecked fullAllowance c rg); WBatch → fst (batchFnRigChecked (allowanceOf limits) rg); WDrain → drainFnRig (allowanceOf limits) rg; WReplay → apply Replay rg; WForget → rg) start actions
                runsOf rg = [(k, r) | (k@(KeyRun _ _), r) ← retainedRecords (fnRigRetained rg)]
                headerOf rg = let h = retainedHeader (fnRigRetained rg) in (authArena (hAuthority h), authContent (hAuthority h), hHead h, hTail h)
            (fnSceneName scene `seq` problems) `shouldBe` []
            runsOf windowedEnd `shouldBe` runsOf plainEnd
            headerOf windowedEnd `shouldBe` headerOf plainEnd
            fnCompareDrained windowedEnd `shouldBe` []
            pure stats
        | origin ← [(0, 0, 8), (-3, -3, 32)]
        , seed ← [1 .. 12 ∷ Int]
        ]
    -- the window was small enough that operations really suspended and records
    -- were really replaced.
    sum (map suspensions results) `shouldSatisfy` (> 0)
    sum (map evictions results) `shouldSatisfy` (> 0)
    putStrLn ("windowed replay: " <> show (length results) <> " generated runs, " <> show (sum (map suspensions results)) <> " suspensions, " <> show (sum (map evictions results)) <> " evicted records")

-- ---------------------------------------------------------------------------
-- Bounded boundary queries

boundarySpecs ∷ Spec
boundarySpecs = describe "bounded boundary queries" $ do
  it "refuses a page the scratch cannot hold, at validation and never at the query" $ do
    mkDiscoveryLimits baseSpec {specScratchBytes = toInteger minimumScratchBytes, specBoundaryFaces = 1024}
      `shouldBe` Left (LimitBelowProgress FieldScratchBytes (toInteger minimumScratchBytes) (toInteger (boundaryQueryScratch 1024)))
    -- the lookup of the class is part of the query: a page alone is not enough.
    mkDiscoveryLimits baseSpec {specScratchBytes = toInteger (boundaryPageBytes 1024), specBoundaryFaces = 1024}
      `shouldBe` Left (LimitBelowProgress FieldScratchBytes (toInteger (boundaryPageBytes 1024)) (toInteger (boundaryQueryScratch 1024)))
    mkDiscoveryLimits baseSpec {specScratchBytes = toInteger (boundaryQueryScratch 1024) - 1, specBoundaryFaces = 1024}
      `shouldBe` Left (LimitBelowProgress FieldScratchBytes (toInteger (boundaryQueryScratch 1024) - 1) (toInteger (boundaryQueryScratch 1024)))
    mkDiscoveryLimits baseSpec {specBoundaryFaces = 5} `shouldBe` Left (LimitBelowProgress FieldBoundaryFaces 5 6)
    mkDiscoveryLimits baseSpec {specBoundaryFaces = 65537} `shouldBe` Left (LimitUnrepresentable FieldBoundaryFaces 65537 65536)

-- ---------------------------------------------------------------------------
-- The read set

-- | A provider that answers only from a read set (nothing else is available): the page-resident store keeps a read set when it
-- drops the pages it fetched, and answers the replayed operation from it.
factsProvider ∷ ReadSet → Provider
factsProvider (ReadSet rs fl _ _ _ _) =
  (recordProvider (retainedHeader (newRetained (ArenaId 1))) mempty)
    { fetchRecord = \k → maybe (Unavailable (LookupRecord k)) (maybe Absent Found) (lookup k rs)
    , fetchFloorRun = \c z → case lookup (c, z) fl of
        Just (Just run) → Found run
        Just Nothing → Absent
        Nothing → Unavailable (LookupFloor c z)
    }

readSetSpecs ∷ Spec
readSetSpecs = describe "the read set: what the provider answered, never what the operation staged" $ do
  let rig0 = newFnRig (limitsWith 64) twoOpenings
      queued = runTrace rig0 [Edit c | c ← openingA]
      -- every state of a drain, from the first batch to the last
      states = go (queued ∷ FnRig) (0 ∷ Int)
        where
          go rig n
            | n > 60 = [rig]
            | otherwise = case stepDiscovery (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) (fnRigProvider rig) fullAllowance of
                Right (Progress _ _) → rig : go (fst (batchFnRig fullAllowance rig)) (n + 1)
                _ → [rig]
      answeredBy p (k, v) = case fetchRecord p k of
        Found r → v == Just r
        Absent → v == Nothing
        Unavailable _ → False
      answeredFloorBy p ((c, z), v) = case fetchFloorRun p c z of
        Found run → v == Just run
        Absent → v == Nothing
        Unavailable _ → False
  it "the traced entry points answer exactly what the untraced ones answer: over every state of a drain and over removals" $ do
    length states `shouldSatisfy` (> 1)
    forM_ states $ \rig → do
      let header = retainedHeader (fnRigRetained rig)
          provider = fnRigProvider rig
      fst (stepDiscoveryTraced (fnRigEnv rig) header provider fullAllowance) `shouldBe` stepDiscovery (fnRigEnv rig) header provider fullAllowance
    forM_ [mustTile 9 0 5, mustTile 1 0 5, mustTile 5 3 5, mustTile 3 0 4] $ \tile → do
      let header = retainedHeader (fnRigRetained rig0)
          provider = fnRigProvider rig0
      fst (stageRemovalTraced (fnRigEnv rig0) header provider fullAllowance tile) `shouldBe` stageRemoval (fnRigEnv rig0) header provider fullAllowance tile
  it "every record and floor answer of a read set is what the provider answered, for a batch, a stalled step and a removal" $ do
    forM_ states $ \rig → do
      let provider = fnRigProvider rig
          (_, ReadSet rs fl _ _ _ _) = stepDiscoveryTraced (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) provider fullAllowance
      filter (not . answeredBy provider) rs `shouldBe` []
      filter (not . answeredFloorBy provider) fl `shouldBe` []
    let (_, ReadSet rrs rfl _ _ _ _) = stageRemovalTraced (fnRigEnv rig0) (retainedHeader (fnRigRetained rig0)) (fnRigProvider rig0) fullAllowance (mustTile 9 0 5)
    rrs `shouldSatisfy` (not . null)
    filter (not . answeredBy (fnRigProvider rig0)) rrs `shouldBe` []
    filter (not . answeredFloorBy (fnRigProvider rig0)) rfl `shouldBe` []
  it "a staged write never enters a read set: a record an inspection read and then wrote is in the set with its COMMITTED value" $ do
    -- the round-17 condition: a later inspection of the same batch reads the staged value from the overlay, not from the provider
    let crossings =
          [ (k, committed, staged)
          | rig ← states
          , (Right (Progress c _), ReadSet rs _ _ _ _ _) ← [stepDiscoveryTraced (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) (fnRigProvider rig) fullAllowance]
          , (k, committed) ← rs
          , Just staged ← [lookup k (candidateWrites c)]
          , staged /= committed
          ]
    -- the scenario does read, then write, then (in a later inspection) read again: the example is not vacuous
    crossings `shouldSatisfy` (not . null)
    -- and the set holds the committed value in every one of them
    forM_ states $ \rig →
      case stepDiscoveryTraced (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) (fnRigProvider rig) fullAllowance of
        (Right (Progress _ _), ReadSet rs _ _ _ _ _) → filter (not . answeredBy (fnRigProvider rig)) rs `shouldBe` []
        _ → pure ()
  it "a suspended operation's read set replays it: the same suspension, no new fact, until every record is available" $ do
    -- a removal and a discovery step through a provider that withholds the records it has not been told about
    let loopRemoval window n
          | n > (400 ∷ Int) = expectationFailure "the removal never completed" >> pure 0
          | otherwise = do
              let p = windowProvider window (fnRigProvider rig0)
                  (res, rs) = stageRemovalTraced (fnRigEnv rig0) (retainedHeader (fnRigRetained rig0)) p fullAllowance (mustTile 9 0 5)
              case res of
                Right (EditSuspended k) → do
                  -- replayed from its own read set alone, it suspends on the same record and reads nothing new
                  let (res2, rs2) = stageRemovalTraced (fnRigEnv rig0) (retainedHeader (fnRigRetained rig0)) (factsProvider rs) fullAllowance (mustTile 9 0 5)
                  -- (a floor query a provider cannot answer is labelled by that provider: only that it still suspends is compared)
                  res2 `shouldSatisfy` (\r → case r of Right (EditSuspended _) → True; _ → False)
                  rs2 `shouldBe` rs
                  (+ 1) <$> loopRemoval (k : window) (n + 1)
                Right (Staged _) → pure n
                other → expectationFailure ("unexpected " <> show other) >> pure n
    steps ← loopRemoval [] 0
    steps `shouldSatisfy` (> 0)
    let loopStep window n
          | n > (400 ∷ Int) = expectationFailure "the step never progressed" >> pure 0
          | otherwise = do
              let p = windowProvider window (fnRigProvider queued)
                  (res, rs) = stepDiscoveryTraced (fnRigEnv queued) (retainedHeader (fnRigRetained queued)) p fullAllowance
              case res of
                Right (Stalled k) → do
                  let (res2, rs2) = stepDiscoveryTraced (fnRigEnv queued) (retainedHeader (fnRigRetained queued)) (factsProvider rs) fullAllowance
                  res2 `shouldSatisfy` (\r → case r of Right (Stalled _) → True; _ → False)
                  rs2 `shouldBe` rs
                  (+ 1) <$> loopStep (k : window) (n + 1)
                Right (Progress _ _) → pure n
                other → expectationFailure ("unexpected " <> show other) >> pure n
    stalls ← loopStep [] 0
    stalls `shouldSatisfy` (> 0)
