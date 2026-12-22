-- | Regional snapshots of an arena whose ground is a function (#962): what a settled copy answers, what it keeps and is charged for,
-- where the game's functions are called for it, how its build shares the hand and the pins, how it ends, and the owner's decisions of
-- a build that lets go and starts over. Over the labelled generator of "Test.TerrainRuntime.FunctionArena.Rig". The examples assert
-- outcomes, never an order, a time or a count of steps, loads, analyses or calls; what is compared with the live service is compared
-- on warm ground, at revisions asserted equal.
module Test.TerrainRuntime.FunctionRegional
  ( family
  , settledCopies
  , exactCopies
  , building
  , settledLimits
  , interrupted

    -- * Shared with the other reads of a function arena
  , exactConfig
  , pressingWorld
  , forgetWhole
  ) where

import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.Monad (forM, forM_, void)
import qualified Data.ByteString.Short as SBS
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeRun (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Discovery (regionKnowledgeAt)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..), heldChunk, heldRegions, packedChunkBytes)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Residency (Limits, LimitsSpec (..), Model, Revision (..), fundExactCorners, mkLimits, modelRegions, modelRequests, regionChunkBytes, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Reads
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy (..), RegionSnapshot (..), generatedReservation)
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (EditBankSpec (..), defaultEditBankSpec)
import Test.Hspec hiding (after, before)
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.FunctionEdits (block)
import Test.TerrainRuntime.FunctionKnowledge (referenceWith)
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedEach, walkOf)
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Regional (Borrows, accountsOf, borrowIn, borrowService, borrowOf, cellsOf, guarded, keep, settlementOf)
import Test.TerrainRuntime.Replacements (answer, asking, replaced)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.RevealChain (chunksGenerated, restIdle, threadOf)

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Regional snapshots of a function arena"

-- | Copies of untouched and of edited ground, read once delivered.
settledCopies ∷ Spec
settledCopies = do
  it "copies untouched ground inside and outside the stated levels: every cell as the generator's description says, and what is known of it as the kernel and the service answer" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc rig "main"
      let regions = [region 0 0 (-1), region 0 0 0, region 0 0 1, region 0 0 4]
      snapshot ← regionBorrowSnapshot <$> warmCopy taken lease regions
      regionSnapshotRegions snapshot `shouldBe` regions
      forM_ regions $ \r → do
        wrong snapshot r untouched `shouldBe` []
        overGround snapshot r untouched `shouldBe` []
      knownAsKernel rig [] snapshot
      knownAsService svc lease snapshot
      calls ← chunkCalls rig
      [r | r ← calls, r `elem` [region 0 0 (-1), region 0 0 4]] `shouldBe` []
      settleChecks svc

  it "copies edited ground as the service and the kernel answer it at the copy's revisions, and a removal committed after changes no answer of the copy" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc rig "main"
      void (removeCell' svc lease (tile 0 0 35))
      replaced svc lease 1 (asking 1 [((1, 0, 50), Air, block "rock")]) `shouldReturn` Right (answer 1 2 True)
      -- a dig of two cells in a column just beside the second region: it bares the side of (15, 6, 34), and no column of the copy holds it
      mapM_ (void . removeCell' svc lease) [tile 16 6 35, tile 16 6 34]
      let regions = [region 0 0 0, region 0 0 1]
          edited at = case at of
            (0, 0, 35) → Nothing
            (1, 0, 50) → Just "rock"
            _ → untouched at
      snapshot ← regionBorrowSnapshot <$> warmCopy taken lease regions
      regionSnapshotContentRevision snapshot `shouldBe` Revision 4
      forM_ regions $ \r → wrong snapshot r edited `shouldBe` []
      forM_ regions $ \r → do
        let chosen = filter sampled (cellsOf r)
        answers ← answersOf svc [cellAt svc lease (tile x y z) | (x, y, z) ← chosen]
        Set.toList (Set.fromList (map cellRevision answers)) `shouldBe` [regionSnapshotContentRevision snapshot]
        take 5 [(at, cellValue a) | (at@(x, y, z), a) ← zip chosen answers, regionCell snapshot (tile x y z) /= PartReady (cellValue a)] `shouldBe` []
      knownAsKernel rig ([CellReplacement (tile 0 0 35) (block "dirt") Air] : [CellReplacement (tile 1 0 50) Air (block "rock")] : [[CellReplacement (tile 16 6 z) (block "dirt") Air] | z ← [35, 34]]) snapshot
      -- the build reads the 64 columns beside a region too, the dig there among them, and evaluates fewer than all its cells. The dig is two
      -- runs: once an arena has had a cell placed, touching air is one run only where it names one void
      [(workColumnsRead w, workRunsRead w, workEvaluations w < 8192) | Just w ← map (regionSnapshotWork snapshot) regions] `shouldBe` [(320, 0, True), (320, 4, True)]
      knownAsService svc lease snapshot
      let known = map (\(x, y, z) → regionCellKnowledge snapshot (tile x y z)) (concatMap cellsOf regions)
      before ← evaluate (length (show known)) >> pure known
      void (removeCell' svc lease (tile 0 0 34))
      restIdle svc lease
      forM_ regions $ \r → wrong snapshot r edited `shouldBe` []
      (map (\(x, y, z) → regionCellKnowledge snapshot (tile x y z)) (concatMap cellsOf regions) == before) `shouldBe` True
      settleChecks svc

-- | Copies of an arena whose cells may hold exact corner contents, and what they are charged.
exactCopies ∷ Spec
exactCopies = do
  it "copies cells of four materials whole, as terrain, as changes over the held ground and cell by cell, and a change of one fill alone is in the next copy and not in the one before it" $ do
    rig ← newRig
    withRigService rig exactConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openAccepting svc "main" (withMore (generatorOver rig pressingWorld))
      placeCells svc lease 1 [((0, 0, 35), block "dirt", fourCorners 1), ((1, 0, 50), Air, fourCorners 2)]
      let regions = [region 0 0 0, region 0 0 1]
          edited top at = case at of
            (0, 0, 35) → materialOf (fourCorners top)
            (1, 0, 50) → materialOf (fourCorners 2)
            _ → untouched at
          holds snapshot top = do
            regionTerrain snapshot (region 0 0 0) `shouldBe` PartReady []
            regionTerrain snapshot (region 0 0 1) `shouldBe` PartReady [(column 0 0, range 35 36, Exact (fourCorners top)), (column 1 0, range 50 51, Exact (fourCorners 2))]
            forM_ regions $ \r → do
              wrong snapshot r (edited top) `shouldBe` []
              overGround snapshot r (edited top) `shouldBe` []
          placements = [CellReplacement (tile 0 0 35) (block "dirt") (fourCorners 1), CellReplacement (tile 1 0 50) Air (fourCorners 2)]
      snapshot ← regionBorrowSnapshot <$> warmCopy taken lease regions
      holds snapshot 1
      knownAsKernel rig [placements] snapshot
      knownAsService svc lease snapshot
      let known = concatMap (knownAt snapshot) regions
      placeCells svc lease 2 [((0, 0, 35), fourCorners 1, fourCorners 3)]
      restIdle svc lease
      later ← regionBorrowSnapshot <$> warmCopy taken lease regions
      holds later 3
      (concatMap (knownAt later) regions == known) `shouldBe` True
      -- the two copies are charged what each holds, and the older answers as it was taken once its chunks have left memory
      charges ← chargesOf svc
      Set.fromList charges `shouldBe` Set.fromList (map regionSnapshotFootprint [snapshot, later])
      charges `shouldSatisfy` all (<= generatedReservation AcceptExactCorners 2)
      forget svc lease regions
      holds snapshot 1
      settleChecks svc

  it "reserves a region's 8,192 runs at eleven bytes, admits a copy its bank funds to the byte and refuses it one byte short, holding nothing" $ do
    -- a region, its largest chunk and one region's build scratch, beside an ordinary arena's
    (generatedReservation AcceptExactCorners 1, generatedRegionSnapshotReservation 1) `shouldBe` (3459144, 3418184)
    let idleOf svc rig = openAccepting svc "main" (generator rig) >>= \(_, lease) → restIdle svc lease >> pure lease
        serving config body = newRig >>= \rig → withRigService rig (accepting config) (\svc → guarded svc (\taken → idleOf svc rig >>= body svc taken))
        need = pendingRecord + generatedReservation AcceptExactCorners 2
        regions = [region 0 0 0, region 0 0 1]
    base ← serving defaultConfig (\svc _ _ → retained svc)
    serving defaultConfig {configRetainedBytes = base + need} $ \svc taken lease → do
      snapshot ← regionBorrowSnapshot <$> borrowOf taken lease regions
      regionSnapshotRegions snapshot `shouldBe` regions
      settleChecks svc
    serving defaultConfig {configRetainedBytes = base + need - 1} $ \svc _ lease → do
      held ← accountsOf svc
      refusedWith <$> requestRegionSnapshot svc lease regions `shouldReturn` Just (RefusedBusy BusyRetained)
      accountsOf svc `shouldReturn` held
      settleChecks svc

-- | Copies while they build: their threads, charges, shared hand, failed and cancelled calls.
building ∷ Spec
building = do
  it "calls the game's functions on the generation workers alone while it builds from cold ground, and for no read of the settled copy" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc rig "main"
      let regions = [region 0 0 0, region 0 0 1]
      earlier ← length <$> readTVarIO (rigCalls rig)
      snapshot ← regionBorrowSnapshot <$> borrowOf taken lease regions
      restIdle svc lease
      during ← (\calls → take (length calls - earlier) calls) <$> readTVarIO (rigCalls rig)
      workers ← workerThreads rig
      during `shouldNotBe` []
      filter ((`Set.notMember` workers) . threadOf) during `shouldBe` []
      forM_ regions $ \r → do
        wrong snapshot r untouched `shouldBe` []
        overGround snapshot r untouched `shouldBe` []
        knownAt snapshot r `shouldSatisfy` all isReady
      after ← readTVarIO (rigCalls rig)
      length after `shouldBe` earlier + length during
      report rig taken lease ("1 region", [region 8 8 0])
      settleChecks svc

  it "answers as before once the chunk of its region has left memory, calling nothing, its footprint still charged" $ do
    rig ← newRig
    withRigService rig evictingConfig $ \svc → guarded svc $ \taken → do
      lease ← openPressing svc rig
      let copied = region 0 0 1
      borrow ← borrowOf taken lease [copied]
      restIdle svc lease
      let snapshot = regionBorrowSnapshot borrow
      known ← evaluate (knownAt snapshot copied)
      known `shouldSatisfy` all isReady
      forget svc lease [copied]
      restIdle svc lease
      before ← length <$> readTVarIO (rigCalls rig)
      wrong snapshot copied untouched `shouldBe` []
      (knownAt snapshot copied == known) `shouldBe` True
      length <$> readTVarIO (rigCalls rig) `shouldReturn` before
      chargesOf svc `shouldReturn` [regionSnapshotFootprint snapshot]
      settleChecks svc

  it "reserves the most a copy can hold, charges what it holds, chunks and all, until its release, and refuses for the retained bank what does not fit" $ do
    rig ← newRig
    base ← withRigService rig evictingConfig $ \svc → guarded svc $ \taken → do
      lease ← openPressing svc rig
      restIdle svc lease
      idle ← retained svc
      let regions = [region 0 0 0, region 0 0 1, region 1 0 0, region 1 0 1]
      host ← newHost False
      holdChunk rig (region 0 0 0)
      request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease regions)
      awaitChunkHeld rig (region 0 0 0)
      retained svc `shouldReturn` idle + pendingRecord + generatedRegionSnapshotReservation 4
      releaseChunk rig (region 0 0 0)
      grant host
      borrow ← settlementOf host >>= borrowIn >>= keep taken
      atomically (takeSTM svc request) `shouldReturn` Taken
      restIdle svc lease
      snapshot ← evaluate (regionBorrowSnapshot borrow)
      let footprint = regionSnapshotFootprint snapshot
      retained svc `shouldReturn` idle + footprint
      (chunkBytes, holding) ← chunksIn snapshot
      footprint `shouldSatisfy` (>= partBytes snapshot + chunkBytes)
      footprint `shouldSatisfy` (<= generatedRegionSnapshotReservation 4)
      -- nothing of the cache keeps the copy's chunks: what it keeps alive is its own
      forget svc lease regions
      restIdle svc lease
      [walked] ← retainedEach [walkOf ["GeneratedSource", "Palette"] [] snapshot]
      retThunks walked `shouldBe` 0
      fromIntegral (retBytes walked) `shouldSatisfy` (<= footprint)
      printLine ("REGIONS of a function arena: what holds the chunks of a copy of 4 regions is " <> show holding <> " bytes; its heap " <> show (retBytes walked) <> " bytes, its footprint " <> show footprint <> "; the largest copy a bank of 16 MiB admits beside one open arena is " <> show (largestAdmitted idle) <> " regions")
      largestAdmitted idle `shouldBe` 158
      releaseRegionBorrow svc borrow
      retained svc `shouldReturn` idle
      settleChecks svc
      pure idle
    tight ← newRig
    withRigService tight defaultConfig {configRetainedBytes = base + pendingRecord + generatedRegionSnapshotReservation 2} $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc tight "main"
      restIdle svc lease
      held ← accountsOf svc
      refusedWith <$> requestRegionSnapshot svc lease [region 0 0 0, region 0 0 1, region 1 0 0] `shouldReturn` Just (RefusedBusy BusyRetained)
      accountsOf svc `shouldReturn` held
      readTVarIO (rigCalls tight) `shouldReturn` []
      void (borrowOf taken lease [region 0 0 0, region 0 0 1])
      restIdle svc lease
      settleChecks svc

  it "shares the hand and two reader pins: two copies, a knowledge read and a removal asked together all settle, each copy wholly of one version" $ do
    rig ← newRig
    withRigService rig (readersConfig 2) $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc rig "main"
      let regions = [region 0 0 0, region 0 0 1, region 1 0 0, region 1 0 1]
          removed = (3, 4, 20)
      holdChunk rig (region 0 0 0)
      copies ← mapM (const (okOf (requestRegionSnapshot svc lease regions))) [1, 2 ∷ Int]
      awaitChunkHeld rig (region 0 0 0)
      known ← okOf (knowledgeAt svc lease (tile 24 8 20))
      removal ← okOf (removeAt svc lease (tile 3 4 20) Nothing)
      releaseChunk rig (region 0 0 0)
      knowledgeAnswer ← await svc known >>= expectSuccess
      -- a full block inside untouched rock, every cell across its faces solid: alone, the read answers the same
      D.cellSolid (knowledgeValue knowledgeAnswer) `shouldBe` D.SolidUnknown
      (\a → (removeChangedFlag a, removeRevision a)) <$> (await svc removal >>= expectSuccess) `shouldReturn` (True, Revision 1)
      forM_ copies $ \request → do
        snapshot ← regionBorrowSnapshot <$> (await svc request >>= expectSuccess >>= keep taken)
        let ground at
              | at == removed && regionSnapshotContentRevision snapshot >= Revision 1 = Nothing
              | otherwise = untouched at
        forM_ regions $ \r → wrong snapshot r ground `shouldBe` []
      restIdle svc lease
      settleChecks svc

  it "fails with the chunk across a face of the region when the generator throws for it, leaves nothing it owned, and settles when asked again" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openGenerated svc rig "main"
      restIdle svc lease
      owned ← ownedOf svc
      setFault rig (region 1 0 0) (Just ThrowsOnce)
      outcome ← okOf (requestRegionSnapshot svc lease [region 0 0 0]) >>= await svc
      void outcome `shouldBe` Left (Failed (Generator (ChunkThrew (region 1 0 0))))
      restIdle svc lease
      ownedOf svc `shouldReturn` owned
      inspectInvariants svc `shouldReturn` []
      materialOf . cellValue <$> readCell svc lease (tile 0 0 12) `shouldReturn` Just "dirt"
      snapshot ← regionBorrowSnapshot <$> borrowOf taken lease [region 0 0 0]
      wrong snapshot (region 0 0 0) untouched `shouldBe` []
      restIdle svc lease
      settleChecks svc

  it "is cancelled at once while a chunk it waits for is made, and leaves nothing it owned once that call ends" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      restIdle svc lease
      owned ← ownedOf svc
      holdChunk rig (region 1 0 0)
      host ← newHost True
      request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 0 0 0])
      awaitChunkHeld rig (region 1 0 0)
      cancel svc request `shouldReturn` CancelWon
      settledOf host `shouldReturn` [Cancelled]
      releaseChunk rig (region 1 0 0)
      restIdle svc lease
      ownedOf svc `shouldReturn` owned
      settledOf host `shouldReturn` [Cancelled]
      settleChecks svc

-- | Requests refused before admission, and a copy that needs no chunk.
settledLimits ∷ Spec
settledLimits = do
  it "refuses as invalid, creating nothing and calling nothing, a copy its limits can never serve, and the lease still reads" $
    forM_ [defaultConfig {configLimits = limitsOf regionalSpec {specQueryRegions = 3}}, readersConfig 1] $ \config → do
      rig ← newRig
      withRigService rig config $ \svc → do
        (_, lease) ← openGenerated svc rig "main"
        restIdle svc lease
        held ← accountsOf svc
        refusedWith <$> requestRegionSnapshot svc lease [region 0 0 0] >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
        accountsOf svc `shouldReturn` held
        chunkCalls rig `shouldReturn` []
        materialOf . cellValue <$> readCell svc lease (tile 0 0 12) `shouldReturn` Just "dirt"
        restIdle svc lease
        settleChecks svc

  it "copies ground whose lowest and highest stated levels are one level inside a region, holding no chunk and calling nothing" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" (generatorOver rig (World (const 40) (\_ _ _ → []))) {genLowest = 40, genHighest = 40}) >>= await svc >>= expectSuccess
      snapshot ← regionBorrowSnapshot <$> borrowOf taken lease [region 0 0 1]
      let level at@(_, _, z) = if z < 40 then Just "rock" else at `seq` Nothing
      wrong snapshot (region 0 0 1) level `shouldBe` []
      knownAsService svc lease snapshot
      heldIn snapshot `shouldBe` []
      chunkCalls rig `shouldReturn` []
      settleChecks svc

  it "copies ground whose lowest and highest stated levels lie inside the copied regions, the cells beyond them that read no chunk included" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → guarded svc $ \taken → do
      client ← okOf (registerClient svc)
      -- the same ground as untouched: rock lies below level 5 as above it, and level 50 is over every sky level
      lease ← okOf (openGeneratedArena svc client "main" (generator rig) {genLowest = 5, genHighest = 50}) >>= await svc >>= expectSuccess
      let regions = [region 0 0 0, region 0 0 1]
      snapshot ← regionBorrowSnapshot <$> borrowOf taken lease regions
      forM_ regions $ \r → wrong snapshot r untouched `shouldBe` []
      knownAsService svc lease snapshot
      settleChecks svc

-- | A copy whose load another read was bringing, and the pins it gives up.
interrupted ∷ Spec
interrupted = do
  it "makes its parts unavailable, and settles, when the load of another read that was bringing its chunk fails on a page" $ do
    rig ← newRig
    storage ← H.newProbe
    withRigServicePort rig evictingConfig noProbe (\port → port {spSeam = H.seamFor storage}) $ \svc → guarded svc $ \taken → do
      lease ← openPressing svc rig
      void (removeCell' svc lease (tile 0 0 20))
      restIdle svc lease
      forget svc lease [region 0 0 0]
      restIdle svc lease
      holdChunk rig (region 0 0 0)
      cell ← okOf (cellAt svc lease (tile 0 0 20))
      awaitChunkHeld rig (region 0 0 0)
      copy ← okOf (requestRegionSnapshot svc lease [region 0 0 0])
      -- the copy's ask for the chunk is in the model, beside the read whose load is bringing it
      waitFor (inspectModelSTM svc >>= \m → check (length (modelRequests m) == 2))
      H.addRule storage (-1) (\case OpReadAt {} → True; _ → False) (H.FailWith (Errno 5))
      releaseChunk rig (region 0 0 0)
      await svc cell >>= (`shouldSatisfy` \case Left (Failed (StorageFailed _)) → True; _ → False)
      borrow ← await svc copy >>= expectSuccess >>= keep taken
      let snapshot = regionBorrowSnapshot borrow
      case (regionTerrain snapshot (region 0 0 0), regionKnowledge snapshot (region 0 0 0)) of
        (PartUnavailable, PartUnavailable) → pure ()
        _ → expectationFailure "a part that needed the failed page is there"
      releaseRegionBorrow svc borrow
      waitFor (backedAtRestSTM svc >>= check)
      (_, regional, _, holds) ← accountsOf svc
      (regional, holds) `shouldBe` ([], 0)
      settleChecks svc

  lettingGo

-- ---------------------------------------------------------------------------
-- The owner's decisions of a build that lets go and starts over

-- | The decisions are the owner's own ('copyMove', 'readStartOf', 'pinToSpare'); what each should answer is written here.
lettingGo ∷ Spec
lettingGo =
  it "lets go of an older pin exactly where room is refused and its arena owes maintenance, and starts over as any read, whatever still holds the maintenance up" $ do
    -- (the part's room, this arena's maintenance owed first, the pinned and the committed store versions, what the build does)
    let release =
          [ (PartRefused, True, 6, 7, CopyLetsGo)
          , (PartRefused, True, 7, 7, CopyWaits)
          , -- another arena's mark is not this one's
            (PartRefused, False, 6, 7, CopyWaits)
          , (PartRefused, False, 7, 7, CopyWaits)
          , (PartServed, True, 6, 7, CopyGoesOn)
          , (PartServed, True, 7, 7, CopyGoesOn)
          , (PartServed, False, 6, 7, CopyGoesOn)
          , (PartServed, False, 7, 7, CopyGoesOn)
          , -- one that waits for chunks on their way, or for the hand, keeps its pin
            (PartWaits, True, 6, 7, CopyWaits)
          ]
    forM_ release $ \(part, owed, pinned, committed, expected) →
      (part, owed, pinned, committed, copyMove (CopyStanding True (Just (pinned, part)) owed committed)) `shouldBe` (part, owed, pinned, committed, expected)
    -- a build already waiting for room, at each state that follows its refusal: a commit after its pin, then the mark
    let waiting = [CopyStanding True (Just (6, PartRefused)) owed committed | (owed, committed) ← [(False, 6), (False, 7), (True, 7)]]
    map copyMove waiting `shouldBe` [CopyWaits, CopyWaits, CopyLetsGo]

    -- MAINTENANCE DONE OR BLOCKED: the released request, with no build. Its mark is all the decision sees of its arena's maintenance:
    -- cleared once maintenance published; set while it is pending, while integrity bars it, and while its own I/O failure sets it aside
    let released owed = CopyStanding True Nothing owed 7
        turn standing pin ahead = readStartOf False (ReadFacts (copyMayStart standing) pin True) ahead
        -- sixteen pins of which three are taken, two by builds of copies
        eligible = pinToSpare 16 3 (Just 2)
        maintenance = [("published, the mark cleared", False), ("pending", True), ("barred by integrity", True), ("set aside after its own I/O failure", True)] ∷ [(String, Bool)]
    forM_ maintenance $ \(label, owed) → do
      (label, copyMove (released owed), turn (released owed) eligible []) `shouldBe` (label, CopyStarts, StartNow)
      -- no pin for it: every one taken, or the one left is the last no build of a copy holds
      forM_ [pinToSpare 2 2 (Just 1), pinToSpare 2 1 (Just 1), pinToSpare 1 0 (Just 0)] $ \pin →
        (label, turn (released owed) pin []) `shouldBe` (label, StartWait)
    -- any other read may take that last pin, so the waiting copy holds it back from none
    readStartOf False (ReadFacts True (pinToSpare 2 1 Nothing) True) [ReadFacts (copyMayStart (released True)) (pinToSpare 2 1 (Just 1)) True] `shouldBe` StartNow

    -- ROOM RESTORED: the start above asked nothing of room. At the current version, the mark still set, a refusal waits on that pin,
    -- and an ask that room then serves goes on with it
    forM_ [label | (label, True) ← maintenance] $ \label →
      (label, [copyMove (CopyStanding True (Just (7, part)) True 7) | part ← [PartRefused, PartWaits, PartServed]]) `shouldBe` (label, [CopyWaits, CopyWaits, CopyGoesOn])

    -- CANCELLED while it waits to start again: gone, with a pin, credit and room there, and no read waits behind it
    let cancelled = CopyStanding False Nothing True 7
    copyMove cancelled `shouldBe` CopyGone
    turn cancelled eligible [] `shouldBe` StartGone
    readStartOf False (ReadFacts True True True) [ReadFacts (copyMayStart cancelled) True True] `shouldBe` StartNow

-- ---------------------------------------------------------------------------
-- What a copy answers

type Cell3 = (Integer, Integer, Integer)

-- | The rig's untouched ground, from its description alone.
untouched ∷ Cell3 → Maybe String
untouched (x, y, z) = expectedCell x y z

-- | The first cells of a region a copy answers otherwise than expected.
wrong ∷ RegionSnapshot → RegionCoord → (Cell3 → Maybe String) → [(Cell3, RegionPart (Maybe String))]
wrong snapshot r expected =
  take 5 [(at, found) | at@(x, y, z) ← cellsOf r, let found = materialOf <$> regionCell snapshot (tile x y z), found /= PartReady (expected at)]

-- | The same, each read as a consumer does: the copy's changes over its held ground.
overGround ∷ RegionSnapshot → RegionCoord → (Cell3 → Maybe String) → [(Cell3, Maybe (Maybe String))]
overGround snapshot r expected = case (regionSnapshotGround snapshot, regionChanges snapshot r) of
  (RegionHeld held, PartReady changes) →
    take 5 [(at, found) | at@(x, y, z) ← cellsOf r, let found = either (const Nothing) (Just . materialOf) (Q.cellAt held changes (tile x y z)), found /= Just (expected at)]
  _ → [((0, 0, 0), Nothing)]

-- | What a copy knows of each cell of a region.
knownAt ∷ RegionSnapshot → RegionCoord → [RegionPart D.CellKnowledge]
knownAt snapshot r = case regionKnowledge snapshot r of
  PartReady known → [maybe PartNotHeld PartReady (regionKnowledgeAt known (tile x y z)) | (x, y, z) ← cellsOf r]
  _ → [PartUnavailable]

isReady ∷ RegionPart a → Bool
isReady = \case PartReady _ → True; _ → False

-- | What the copy knows of every cell is what the kernel answers over a store built here: these replacements, then every chunk the
-- generator was asked for, all obligations worked to the end.
knownAsKernel ∷ Rig → [[CellReplacement]] → RegionSnapshot → IO ()
knownAsKernel rig placed snapshot = do
  generated ← chunksGenerated rig
  let cells = concatMap cellsOf (regionSnapshotRegions snapshot)
  answers ← referenceWith uniformWorld placed generated [tile x y z | (x, y, z) ← cells]
  take 5 [(at, got, answer') | (at, got, answer') ← zip3 cells (concatMap (knownAt snapshot) (regionSnapshotRegions snapshot)) answers, got /= PartReady answer'] `shouldBe` []

-- | The service's knowledge reads answer what the copy knows, at the copy's revisions, for the sampled columns of each region.
knownAsService ∷ Service → ArenaLease → RegionSnapshot → IO ()
knownAsService svc lease snapshot = forM_ (regionSnapshotRegions snapshot) $ \r → do
  let chosen = [(at, got) | (at, got) ← zip (cellsOf r) (knownAt snapshot r), sampled at]
  answers ← answersOf svc [knowledgeAt svc lease (tile x y z) | ((x, y, z), _) ← chosen]
  Set.toList (Set.fromList [(knowledgeContent a, knowledgeRevision a) | a ← answers]) `shouldBe` [(regionSnapshotContentRevision snapshot, regionSnapshotKnowledgeRevision snapshot)]
  take 5 [(at, got, knowledgeValue a) | ((at, got), a) ← zip chosen answers, got /= PartReady (knowledgeValue a)] `shouldBe` []

-- | Whether a cell is of one of the eight whole columns of its region that are read through the service: the two the edits are in, one of
-- them a corner's, the corner across from it, one on each side face, and two inside. Every column crosses the faces below and above.
sampled ∷ Cell3 → Bool
sampled (x, y, _) = (x `mod` 16, y `mod` 16) `elem` [(0, 0), (1, 0), (15, 15), (0, 9), (15, 6), (8, 15), (5, 10), (8, 3)]

-- | The answers of many reads, asked for a batch at a time.
answersOf ∷ Show a ⇒ Service → [IO (Either Refused (Pending a))] → IO [a]
answersOf svc reads' = fmap concat . forM (chunked 64 reads') $ \batch → do
  requests ← mapM okOf batch
  forM requests (\request → await svc request >>= expectSuccess)

chunked ∷ Int → [a] → [[a]]
chunked n = \case
  [] → []
  xs → let (some, rest) = splitAt n xs in some : chunked n rest

-- | A copy on warm ground: one of the same regions built and released first, and the arena at rest before it is built again.
warmCopy ∷ Borrows → ArenaLease → [RegionCoord] → IO RegionBorrow
warmCopy taken lease regions = do
  let svc = borrowService taken
  first ← borrowOf taken lease regions
  releaseRegionBorrow svc first
  restIdle svc lease
  borrowOf taken lease regions <* restIdle svc lease

-- | Print the time a copy took from cold ground and on warm ground, and the analyses the warm one made: every analysis asks the sky level
-- of its chunk's 256 columns and the 64 beside them, and nothing else asks any once the arena rests. A report, not a condition.
report ∷ Rig → Borrows → ArenaLease → (String, [RegionCoord]) → IO ()
report rig taken lease (label, regions) = do
  let svc = borrowService taken
      timed = do
        began ← getMonotonicTime
        borrow ← borrowOf taken lease regions
        ended ← getMonotonicTime
        releaseRegionBorrow svc borrow
        restIdle svc lease
        pure (round ((ended - began) * 1000) ∷ Int)
  cold ← timed
  before ← length <$> skyCalls rig
  warm ← timed
  asked ← subtract before . length <$> skyCalls rig
  printLine ("REGIONS of a function arena: a copy of " <> label <> " took " <> show cold <> " ms from cold ground and " <> show warm <> " ms on warm ground, with " <> show (fromIntegral asked / 320 ∷ Double) <> " analyses")

-- ---------------------------------------------------------------------------
-- What the service holds

-- | What the retained bank holds.
retained ∷ Service → IO Word64
retained svc = (\(use, _, _, _) → use) <$> accountsOf svc

-- | What each regional borrow that has settled is charged.
chargesOf ∷ Service → IO [Word64]
chargesOf svc = (\charges → [bytes | Just bytes ← map regionalChargeFootprint charges]) <$> atomically (inspectRegionalSTM svc)

-- | The rig's world but for the chunks 'forget' loads: those of level zero from region ('farFrom', 'farFrom') outwards are the largest a chunk
-- packs to, 32 stretches of one level in every column, so few of them fill the resident bank. All their levels are solid, below every sky
-- level, and every other chunk, the ground the examples observe and its face neighbours among them, is the uniform world's.
pressingWorld ∷ World
pressingWorld = uniformWorld {worldChunk = \r x y → if far r then concat (replicate 16 [SolidStretch 1 Rock FullBlock, SolidStretch 1 Dirt FullBlock]) else worldChunk uniformWorld r x y}
  where
    far (RegionCoord rx ry rz) = rx >= fromInteger farFrom && ry >= fromInteger farFrom && rz == 0

-- | The first region, along each horizontal axis, of the ground 'forget' reads.
farFrom ∷ Integer
farFrom = 20

-- | An arena of the pressing world over the rig, as 'openGenerated' opens one of the uniform world.
openPressing ∷ Service → Rig → IO ArenaLease
openPressing svc rig = do
  client ← okOf (registerClient svc)
  okOf (openGeneratedArena svc client "main" (generatorOver rig pressingWorld)) >>= await svc >>= expectSuccess

-- | Read cells of chunks far away, each chunk once and each as large as a chunk can be ('pressingWorld'), until none of the given ones is in
-- memory. Their number bounds the wait.
forget ∷ Service → ArenaLease → [RegionCoord] → IO ()
forget svc lease = pressUntil svc lease . chunksGone
  where
    chunksGone regions m = null [() | i ← modelRegions m, regionCoord i `elem` regions, regionChunkBytes i /= Nothing]

-- | The same until nothing of the given regions is resident: neither a chunk nor detail.
forgetWhole ∷ Service → ArenaLease → [RegionCoord] → IO ()
forgetWhole svc lease regions = pressUntil svc lease (null . filter ((`elem` regions) . regionCoord) . modelRegions)

pressUntil ∷ Service → ArenaLease → (Model → Bool) → IO ()
pressUntil svc lease gone = go [tile (16 * (farFrom + x)) (16 * (farFrom + y)) 4 | y ← [0 .. 31], x ← [0 .. 63]]
  where
    go = \case
      [] → expectationFailure "the chunks did not leave memory"
      far : rest → do
        m ← inspectModel svc
        if gone m
          then pure ()
          else readCellPatient svc lease far >> go rest

-- | Everything a copy's request can own, at rest (no pinned read is in flight then): the retained bank's use, the regional borrows, the
-- model's holds, the requests of the service and the queries of the model, and the analysed chunks of the request in hand.
ownedOf ∷ Service → IO (Word64, [RegionalCharge], Int, Int, Int, [Word64])
ownedOf svc = do
  (use, regional, limits, holds) ← accountsOf svc
  requests ← length . censusRequests <$> atomically (inspectCensusSTM svc)
  queries ← length . modelRequests <$> inspectModel svc
  pure (use, regional, holds, requests, queries, [counted | (name, counted, _) ← limits, name == "knowledge reads' analysed chunks"])

-- | What a pending request's record is charged: a read's.
pendingRecord ∷ Word64
pendingRecord = 384

-- | The most regions a copy can name under the default retained bank, beside what an idle service with one arena open holds of it.
largestAdmitted ∷ Word64 → Int
largestAdmitted idle = length (takeWhile fits [1 ..])
  where
    fits n = idle + pendingRecord + generatedRegionSnapshotReservation n <= configRetainedBytes defaultConfig

-- | The least a copy's parts can hold, its chunks apart, stated here from the heap objects of the value and not read from the library: 128
-- bytes of the copy's own, 200 for each region's entry, and for each part it has 32 and its bytes rounded up to a word. A part it lacks is
-- nothing.
partBytes ∷ RegionSnapshot → Word64
partBytes snapshot = 128 + sum [200 + part (rcTerrain c) + part (rcKnowledge c) | c ← Map.elems (rsRegions snapshot)]
  where
    part = maybe 0 (\bytes → 32 + 8 * ((fromIntegral (SBS.length bytes) + 7) `div` 8))

-- | Of a copy of a function arena: the accounted bytes of its chunks, and the bytes measured on the heap of what holds them, the chunks
-- apart.
chunksIn ∷ RegionSnapshot → IO (Word64, Int)
chunksIn = \case
  GeneratedSnapshot {rsChunks = chunks} → do
    let each = [chunk | r ← heldRegions chunks, Just chunk ← [heldChunk r chunks]]
    whole ← retBytes <$> retainedBy [] [] chunks
    apart ← sum <$> mapM (fmap retBytes . retainedBy [] []) each
    pure (sum (map (fromIntegral . packedChunkBytes) each), whole - apart)
  RegionSnapshot {} → expectationFailure "the copy holds no ground of a function arena" >> fail "unreachable"

-- | The regions whose chunk a copy holds.
heldIn ∷ RegionSnapshot → [RegionCoord]
heldIn = \case
  GeneratedSnapshot {rsChunks = chunks} → heldRegions chunks
  RegionSnapshot {} → []

-- ---------------------------------------------------------------------------
-- Limits

-- | Limits of whole regions, with a query cap of four regions.
regionalSpec ∷ LimitsSpec
regionalSpec = (generatedSpec 4 (256 * 1024 * 1024)) {specQueryRegions = 4, specQueuedCommands = 16, specExtentX = 16, specExtentY = 16, specHoldRegions = 8}

limitsOf ∷ LimitsSpec → Limits
limitsOf = either (error . show) id . mkLimits

-- | The same over the smallest resident bank accepted and eight chunks, which the far chunks 'forget' reads can fill.
evictingConfig ∷ Config
evictingConfig = defaultConfig {configLimits = limitsOf (over (smallest + 8 * chunkFigure))}
  where
    over bytes = regionalSpec {specResidentBytes = bytes}
    smallest = until (\bytes → either (const False) (const True) (mkLimits (over bytes))) (+ 100) 1000

-- | 'evictingConfig' for a service that funds exact corner contents, with the command slots and the room beside its smallest bank that
-- the batches of 'answersOf' take.
exactConfig ∷ Config
exactConfig = accepting defaultConfig {configLimits = limitsOf (over (smallest + 64 * chunkFigure))}
  where
    over bytes = regionalSpec {specResidentBytes = bytes, specQueuedCommands = 128}
    smallest = until (\bytes → either (const False) (const True) (mkLimits (over bytes) >>= fundExactCorners)) (+ 100) 1000

-- | The default configuration with this many reader pins an arena.
readersConfig ∷ Integer → Config
readersConfig pins = defaultConfig {configEditBank = defaultEditBankSpec {ebsReadersPerArena = pins}}
