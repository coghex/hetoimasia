-- | A replacement the local detour test cannot certify, through the production service: the owner builds its closure over
-- as many publications as that takes, private until one switch settles it. The terrain is a corridor sealed in stone below a
-- sky, a few cells long, with its source and destination on the two sides of a region seam.
--
-- Every race is decided by a gate on the owner or by a host's grant, never by a delay, and every example asserts outcomes:
-- never how many steps a build takes.
module Test.TerrainRuntime.Sealing (spec) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM, forM_, void, when)
import Data.List (nub)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), mkMaterialId)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (decomposeTile)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), Revision (..), mkLimits, modelRegions, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt (Acknowledgment (..))
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Store (CapacityWhy (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures hiding (limitsWith)
import Test.TerrainRuntime.Replacements hiding (spec)
import Test.TerrainRuntime.Store.Scenes (Scene (..), envFor, limitsWith)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Usage (..))
import qualified Test.TerrainRuntime.Storage.Harness as H

stone ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))

-- | Stone below level 8 and sky above it, with corridors at level 5 over the given tiles.
cave ∷ [(Integer, Integer)] → SourceSpec
cave air = SourceSpec ["stone"] [CornerLayerSpec Nothing (Just 8) "stone" 15] [PatchSpec x y 5 6 SpecAir | (x, y) ← air]

-- | One corridor along x from 12 to 20; a second at x 40 to 44, walled at 42, that never reaches the sky.
corridor, distant, bypass ∷ [(Integer, Integer)]
corridor = [(x, 8) | x ← [12 .. 20]]
distant = [(x, 8) | x ← [40, 41, 43, 44]]
-- | A way round the destination, further from it than the detour test looks.
bypass = [(x, 10) | x ← [13 .. 19]] <> [(13, 9), (19, 9)]

-- | The shaft cells that open the corridor to the sky, and the wall of the distant cave.
shaft ∷ [At]
shaft = [(12, 8, 7), (12, 8, 6)]

wall ∷ At
wall = (42, 8, 5)

-- | The stone beside the corridor moves into the one way through it, across the seam at x = 16.
-- | Two cells beside the corridor that open it to nothing: digging them leaves work to discover and teaches nothing.
buried ∷ [At]
buried = [(12, 8, 6), (11, 8, 5)]

source, destination ∷ At
source = (15, 9, 5)
destination = (16, 8, 5)

sealing ∷ [Edit]
sealing = [(source, stone, Air), (destination, Air, stone)]

-- | Cells of both chambers, the solids around them and the way up.
chambers ∷ [At]
chambers = [(12, 8, 5), (14, 8, 5), (15, 8, 5), source, destination, (17, 8, 5), (20, 8, 5), (16, 9, 5), (16, 8, 4), (20, 8, 4), (21, 8, 5), (12, 8, 6)]

remote ∷ [At]
remote = [(40, 8, 5), (41, 8, 5), wall, (44, 8, 5), (45, 8, 5)]

-- | Whether discovery had drained what the openings left when the replacement was published, or it was still pending. What
-- is known behind the closed way depends on it: nothing there is learned afterwards.
data Discovery = Discovered | Pending

-- | What the pure model knows of the cells once the openings are removed, the replacement applied and discovery drained.
pureKnowledge ∷ Discovery → SourceSpec → [At] → [Edit] → [At] → [D.CellKnowledge]
pureKnowledge discovery spec' openings edits ats = map known ats
  where
    env = envFor (limitsWith 64) (Scene "sealing" spec')
    allow = D.allowanceOf (D.envLimits env)
    apply r candidate = either (error . show) id (D.applyCandidate candidate r)
    removed r at = case D.stageRemoval env (D.retainedHeader r) (D.retainedProvider r) allow (tileOf at) of
      Right (D.Staged candidate) → apply r candidate
      other → error ("the reference did not remove " <> show (at, other))
    opened = foldl removed (D.newRetained (ArenaId 1)) openings
    replacement = [CellReplacement (tileOf at) observed left | (at, observed, left) ← edits]
    asked = case discovery of
      Discovered → drain opened
      Pending → opened
    sealed = case D.stageClosure env (D.retainedHeader asked) (D.retainedProvider asked) allow replacement of
      Right (D.PlaceStaged candidate) → apply asked candidate
      other → error ("the reference did not stage the closure: " <> take 200 (show other))
    drain r = case D.stepDiscovery env (D.retainedHeader r) (D.retainedProvider r) allow of
      Right D.Idle → r
      Right (D.Progress candidate _) → drain (apply r candidate)
      other → error ("the reference did not drain: " <> take 200 (show other))
    drained' = drain sealed
    known at = either (error . show) id (D.observedValue (D.queryCell env (D.retainedProvider drained') (tileOf at)))

-- | The knowledge read of some cells is the pure result's; a difference names each cell with both.
agrees ∷ [At] → [D.CellKnowledge] → [D.CellKnowledge] → IO ()
agrees ats found expected = [(at, got, wanted) | (at, got, wanted) ← zip3 ats found expected, got /= wanted] `shouldBe` []

open ∷ Service → SourceSpec → [At] → IO ArenaLease
open svc spec' openings = do
  lease ← openWith svc spec'
  forM_ openings (void . removeCell' svc lease . tileOf)
  pure lease

-- | Run a body with a service whose owner is held after its first private step of a build, until the gate opens.
heldAtCheckpoint ∷ Config → H.Probe → Probe → (Service → Gate → IO a) → IO a
heldAtCheckpoint config storage also body = do
  gate ← newGate
  let held = gatedProbe (\case PointCheckpointed _ _ → True; _ → False) gate
  withServiceSeam quiet config alwaysAdmitting (Probe (\point → probePoint also point >> probePoint held point)) (H.seamFor storage) $ \svc →
    body svc gate `finally` openGate gate

-- | Submit the sealing replacement at a revision, under a host's grant.
submit ∷ Service → ArenaLease → Host → Integer → Word64 → IO Request
submit svc lease host operation revision =
  okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op operation) (asking revision sealing))

settlementOf ∷ Host → IO Settlement
settlementOf host = waitFor (readTVar (hostSettled host) >>= \s → case s of
  [one] → pure one
  [] → retry
  more → error ("settled more than once: " <> show more))

committedAs ∷ Integer → Word64 → Settlement
committedAs operation revision = Succeeded (AReplaced (answer operation revision True))

statusNow ∷ Service → ArenaLease → STM ArenaStatus
statusNow svc lease = arenaStatusSTM svc lease >>= either (error . show) pure

pendingItems ∷ Service → ArenaLease → IO Word64
pendingItems svc lease = statusPendingItems <$> atomically (statusNow svc lease)

-- | Open the cells in one request and ask the sealing pair while the owner is held at that commit, so that what they leave
-- to discover is still pending at the pair's first private step: a pair that waits for the writer leaves discovery no turn
-- before it. The body is run at that step, with the gate it holds the owner by and one, not yet armed, for the switch.
atFirstStep ∷ SourceSpec → [At] → (Service → ArenaLease → Host → Gate → Gate → IO a) → IO a
atFirstStep spec' openings body = do
  storage ← H.newProbe
  opening ← newDisarmedGate
  switch ← newDisarmedGate
  let committed = gatedProbe (\case PointCommitted _ _ → True; _ → False)
      gates = Probe (\point → probePoint (committed opening) point >> probePoint (committed switch) point)
  heldAtCheckpoint defaultConfig {configDiscovery = limitsWith 1} storage gates $ \svc checkpoint → flip finally (openGate opening >> openGate switch) $ do
    lease ← openWith svc spec'
    armGate opening
    both ← okOf (replaceAt svc lease (op 100) (asking 0 [(at, stone, Air) | at ← openings]))
    awaitReached opening
    host ← newHost True
    _ ← submit svc lease host 1 1
    openGate opening
    await svc both >>= (`shouldBe` Right (answer 100 1 True))
    awaitReached checkpoint
    body svc lease host checkpoint switch

-- | The bytes of the arena's live pages, a build's private records among them.
liveBytes ∷ Service → ArenaLease → STM Word64
liveBytes svc lease = maybe (error "the arena is gone") (usLiveBytes . viewUsage) <$> inspectArenaSTM svc lease

-- | The whole region extent, which a regional snapshot needs, with one region a query, two holds and no camera, and the
-- smallest resident bank, in steps of 4 KiB, that is valid for them: a few thousand one-cell reads of other regions fill
-- it and evict the corridor's.
smallBank ∷ Config
smallBank = case [limits | bytes ← [4096, 8192 .. 16 * 1024 * 1024], Right limits ← [mkLimits (bank bytes)]] of
  limits : _ → defaultConfig {configLimits = limits}
  [] → error "no resident bank of up to 16 MiB is valid"
  where
    bank bytes =
      LimitsSpec
        { specResidentBytes = bytes
        , specEditBytes = 64 * 1024 * 1024
        , specStagingBytes = 128 * 1024 * 1024
        , specLoadJobs = 4
        , specQueuedCommands = 6
        , specPinsPerView = 2
        , specAgingQuanta = 3
        , specQueryRegions = 1
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 2
        , specCameraRegions = 0
        , specChunkBytes = 0
        }

-- | The corridor again at x 12 to 20, row 1 and level 2.
lowCorridor ∷ SourceSpec
lowCorridor = SourceSpec ["stone"] [CornerLayerSpec Nothing (Just 8) "stone" 15] [PatchSpec x 1 2 3 SpecAir | x ← [12 .. 20]]

spec ∷ Spec
spec = describe "A sealing replacement through the live arena" $ do
  it "keeps its closure private until one switch, which keeps the pending work outside what it rebuilds, and then every read agrees with the pure result" $ do
    let openings = [(12, 8, 6), wall]
        spec' = cave (corridor <> distant)
    atFirstStep spec' openings $ \svc lease host checkpoint switch → do
      let held = nub (map (fst . decomposeTile . tileOf) [source, destination])
      -- a private step is published: no cell, revision, receipt or settlement shows it
      revisionOf svc lease >>= (`shouldBe` Revision 1)
      slots svc lease >>= (`shouldBe` Just (2, 1))
      settledOf host >>= (`shouldBe` [])
      pendingItems svc lease >>= (`shouldSatisfy` (> 0))
      outcome ← withSnapshot svc lease held $ \snapshot → do
        (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) [source, destination]) `shouldBe` (Revision 1, [Known stone, Known Air])
        armGate switch
        openGate checkpoint
        awaitReached switch
        -- switched, with discovery not yet resumed: what the far cave left to discover is still pending
        pendingItems svc lease >>= (`shouldSatisfy` (> 0))
        -- the snapshot held across the switch still answers what it was taken at
        (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) [source, destination]) `shouldBe` (Revision 1, [Known stone, Known Air])
        openGate switch
      outcome `shouldBe` Right ()
      settlementOf host >>= (`shouldBe` committedAs 1 2)
      now ← views svc lease (chambers <> remote)
      seenContent now `shouldBe` (Revision 2, [if at `elem` wasAir then Air else stone | at ← chambers <> remote])
      agrees (chambers <> remote) (snd (seenKnowledge now)) (pureKnowledge Pending spec' openings sealing (chambers <> remote))
      slots svc lease >>= (`shouldBe` Just (2, 0))
      settleChecks svc

  it "consumes at its switch the pending work inside what it rebuilds" $
    atFirstStep (cave corridor) buried $ \svc lease host checkpoint switch → do
      pendingItems svc lease >>= (`shouldSatisfy` (> 0))
      armGate switch
      openGate checkpoint
      awaitReached switch
      -- both openings are beside the corridor the pair rebuilds: nothing of theirs is left for discovery
      pendingItems svc lease >>= (`shouldBe` 0)
      openGate switch
      settlementOf host >>= (`shouldBe` committedAs 1 2)
      settleChecks svc

  it "keeps what was known of the side it severs" $
    withService defaultConfig $ \svc → do
      let spec' = cave corridor
          far = (20, 8, 5)
          voidAt lease' = okOf (knowledgeAt svc lease' (tileOf far)) >>= await svc >>= expectSuccess >>= pure . D.cellVoid . knowledgeValue
      -- the whole tunnel is known from the shaft at its near end before the pair severs its far side from it
      lease ← open svc spec' shaft
      drained svc lease
      voidAt lease >>= (`shouldBe` D.VoidKnown)
      replaced svc lease 1 (asking 2 sealing) >>= (`shouldBe` Right (answer 1 3 True))
      now ← views svc lease chambers
      fst (seenContent now) `shouldBe` Revision 3
      voidAt lease >>= (`shouldBe` D.VoidKnown)
      agrees chambers (snd (seenKnowledge now)) (pureKnowledge Discovered spec' shaft sealing chambers)
      settleChecks svc

  it "starts again when a discovery batch ends its build while its host holds it back, and settles once when granted" $ do
    storage ← H.newProbe
    discovered ← newTVarIO (0 ∷ Int)
    let spec' = cave corridor
        count = Probe $ \case
          PointDiscoveryCommitted _ → atomically (modifyTVar' discovered (+ 1))
          _ → pure ()
    opening ← newDisarmedGate
    let held = gatedProbe (\case PointCommitted _ (Revision 2) → True; _ → False) opening
        both = Probe (\point → probePoint count point >> probePoint held point)
    heldAtCheckpoint defaultConfig {configDiscovery = limitsWith 1} storage both $ \svc checkpoint → flip finally (openGate opening) $ do
      lease ← open svc spec' (take 1 buried)
      armGate opening
      last' ← okOf (removeAt svc lease (tileOf (buried !! 1)) Nothing)
      awaitReached opening
      host ← newHost True
      _ ← submit svc lease host 1 2
      openGate opening
      void (await svc last')
      awaitReached checkpoint
      pendingItems svc lease >>= (`shouldSatisfy` (> 0))
      -- withheld with its build prepared: discovery has the writer, and ends the build
      atomically (writeTVar (hostEligible host) False)
      seen ← readTVarIO discovered
      openGate checkpoint
      waitFor (readTVar discovered >>= check . (> seen))
      waitDrain (statusNow svc lease >>= \status → check (statusDiscovery status == DiscoveryIdle))
      settledOf host >>= (`shouldBe` [])
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      grant host
      settlementOf host >>= (`shouldBe` committedAs 1 3)
      now ← views svc lease chambers
      agrees chambers (snd (seenKnowledge now)) (pureKnowledge Discovered spec' buried sealing chambers)
      settledOf host >>= (`shouldBe` [committedAs 1 3])
      settleChecks svc

  it "keeps the two sides one class when a way round that the local test does not see remains, and two when it was the only way" $
    forM_ [(corridor <> bypass, D.VoidKnown), (corridor, D.VoidUnknown)] $ \(air, beyond) →
      withService defaultConfig $ \svc → do
        -- sealed before anything is known; opening one end to the sky then teaches what is still joined to it
        lease ← open svc (cave air) []
        replaced svc lease 1 (asking 0 sealing) >>= (`shouldBe` Right (answer 1 1 True))
        forM_ shaft (void . removeCell' svc lease . tileOf)
        drained svc lease
        known ← forM [(12, 8, 5), (20, 8, 5)] $ \at → okOf (knowledgeAt svc lease (tileOf at)) >>= await svc >>= expectSuccess
        map (D.cellVoid . knowledgeValue) known `shouldBe` [D.VoidKnown, beyond]
        settleChecks svc

  it "publishes nothing while its host withholds the grant at the switch, and settles once when granted" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
      lease ← open svc (cave corridor) []
      host ← newHost True
      armGate gate
      _ ← submit svc lease host 1 0
      awaitReached gate
      atomically (writeTVar (hostEligible host) False)
      disarmGate gate
      openGate gate
      -- a read the owner answers after the decision it was held before
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      revisionOf svc lease >>= (`shouldBe` Revision 0)
      slots svc lease >>= (`shouldBe` Just (1, 1))
      settledOf host >>= (`shouldBe` [])
      grant host
      settlementOf host >>= (`shouldBe` committedAs 1 1)
      cellsNow svc lease [source, destination] >>= (`shouldBe` [Air, stone])
      settledOf host >>= (`shouldBe` [committedAs 1 1])
      settleChecks svc

  it "commits one entry that seals, and keeps both versions and its receipt through eviction and reload" $
    withService smallBank $ \svc → do
      let opening = (12, 1, 3)
          closed = (16, 1, 2)
          closing = [(closed, Air, stone)]
          ats = [(12, 1, 2), opening, (15, 1, 2), closed, (17, 1, 2), (20, 1, 2), (21, 1, 2), (16, 0, 2), (16, 1, 1), (16, 1, 3)]
          air = [(12, 1, 2), opening, (15, 1, 2), (17, 1, 2), (20, 1, 2)]
          cells = [if at `elem` air then Air else stone | at ← ats]
          held = nub (map (fst . decomposeTile . tileOf) ats)
          others = [(x, 1, 2) | x ← [64, 80 .. 16 * 16384]]
          resident = any ((`elem` held) . regionCoord) . modelRegions <$> inspectModel svc
      lease ← open svc lowCorridor [opening]
      drained svc lease
      let asked = asking 1 closing
          -- fresh point, resident regional and copied regional reads, and what is known, are the pure result at the new
          -- version
          copied knowledge named = do
            let here = [(at, cell) | (at, cell) ← zip ats cells, fst (decomposeTile (tileOf at)) == named]
            outcome ← withRegionSnapshot svc lease [named] $ \case
              Left settlement → fail (show settlement)
              Right snapshot → do
                (regionSnapshotContentRevision snapshot, regionSnapshotKnowledgeRevision snapshot) `shouldBe` (Revision 2, knowledge)
                [regionCell snapshot (tileOf at) | (at, _) ← here] `shouldBe` [PartReady cell | (_, cell) ← here]
                known ← forM here $ \(at, _) → case regionCellKnowledge snapshot (tileOf at) of
                  PartReady found → pure found
                  other → fail ("the knowledge of " <> show at <> " is " <> show other)
                agrees (map fst here) known (pureKnowledge Discovered lowCorridor [opening] closing (map fst here))
            either (fail . show) pure outcome
          reads' = do
            drained svc lease
            points ← mapM (readCellPatient svc lease . tileOf) ats
            [(cellRevision c, cellValue c) | c ← points] `shouldBe` [(Revision 2, cell) | cell ← cells]
            regional ← withSnapshot svc lease held (\snapshot → pure (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) ats))
            regional `shouldBe` Right (Revision 2, map Known cells)
            known ← forM ats $ \at → okOf (knowledgeAt svc lease (tileOf at)) >>= await svc >>= expectSuccess
            agrees ats (map knowledgeValue known) (pureKnowledge Discovered lowCorridor [opening] closing ats)
            knowledge ← case nub (map knowledgeRevision known) of
              [one] → pure one
              several → fail ("the point readings are of several knowledge revisions: " <> show several)
            mapM_ (copied knowledge) held
            pure knowledge
          evict [] = fail "the regions stayed resident"
          evict (here : rest) = do
            _ ← readCellPatient svc lease (tileOf here)
            still ← resident
            when still (evict rest)
      replaced svc lease 1 asked >>= (`shouldBe` Right (answer 1 2 True))
      was ← reads'
      evict others
      reads' >>= (`shouldBe` was)
      replaced svc lease 1 asked >>= (`shouldBe` Right (answer 1 2 True))
      settleChecks svc

  it "ends the build of a cancelled request and releases its reservation, so the same operation asked again commits" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig storage noProbe $ \svc checkpoint → do
      lease ← open svc (cave corridor) []
      host ← newHost True
      request ← submit svc lease host 1 0
      awaitReached checkpoint
      -- reserved, not settled: nothing to replay or acknowledge
      (refusedWith <$> replaceAt svc lease (op 1) (asking 0 sealing)) >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotSettled)
      cancel svc request >>= (`shouldBe` CancelWon)
      openGate checkpoint
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      revisionOf svc lease >>= (`shouldBe` Revision 0)
      replaced svc lease 1 (asking 0 sealing) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "settles stale_view when an edit commits before its switch, leaving that edit whole, and takes the operation again" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig storage noProbe $ \svc checkpoint → do
      lease ← open svc (cave corridor) []
      host ← newHost True
      _ ← submit svc lease host 1 0
      awaitReached checkpoint
      atomically (writeTVar (hostEligible host) False)
      openGate checkpoint
      void (removeCell' svc lease (tileOf (20, 8, 4)))
      grant host
      settlementOf host >>= (`shouldBe` Failed StaleView)
      cellsNow svc lease [source, destination, (20, 8, 4)] >>= (`shouldBe` [stone, Air, Air])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      replaced svc lease 1 (asking 1 sealing) >>= (`shouldBe` Right (answer 1 2 True))
      cellsNow svc lease [source, destination, (20, 8, 4)] >>= (`shouldBe` [Air, stone, Air])
      settleChecks svc

  it "settles arena_closed when its arena closes before the switch, publishing nothing, and drains" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig storage noProbe $ \svc checkpoint → do
      creator ← okOf (registerClient svc)
      _ ← okOf (openArena svc creator "main" (cave corridor)) >>= await svc >>= expectSuccess
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      host ← newHost True
      _ ← submit svc attached host 1 0
      awaitReached checkpoint
      endClient svc creator
      openGate checkpoint
      settlementOf host >>= (`shouldBe` Failed ArenaClosed)
      waitDrain (backedAtRestSTM svc >>= check)
      settleChecks svc

  it "settles a failed write during its build as that storage fault, with no reservation left, and commits it after a retry" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig storage noProbe $ \svc checkpoint → do
      lease ← open svc (cave corridor) []
      host ← newHost True
      _ ← submit svc lease host 1 0
      awaitReached checkpoint
      building ← atomically (liveBytes svc lease)
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      openGate checkpoint
      settlementOf host >>= (`shouldSatisfy` \case Failed (StorageFailed _) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      retried ← retryArena svc lease >>= expectRight >>= await svc
      void (expectRight retried)
      -- the pages of the step it had published are given back
      waitDrain $ do
        live ← liveBytes svc lease
        reclaiming ← statusPendingReclaimBytes <$> statusNow svc lease
        check (live < building && reclaiming == 0)
      replaced svc lease 1 (asking 0 sealing) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "sets aside the cleanup that meets the read fault its build failed on, through a reader's pin, and gives the pages back after a retry" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig {configDiscovery = limitsWith 1} storage noProbe $ \svc checkpoint → do
      -- one committed edit, so that a regional read of the arena has records to read from its backing
      lease ← open svc (cave corridor) [(11, 8, 5)]
      client ← okOf (registerClient svc)
      other ← okOf (openArena svc client "other" (cave corridor)) >>= await svc >>= expectSuccess
      drained svc lease
      host ← newHost True
      _ ← submit svc lease host 1 1
      awaitReached checkpoint
      building ← atomically (liveBytes svc lease)
      -- every read fails from here
      H.addRule storage (-1) (\case OpReadAt {} → True; _ → False) (H.FailWith (Errno 5))
      openGate checkpoint
      settlementOf host >>= (`shouldSatisfy` \case Failed (StorageFailed (FaultIo _)) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      -- the owner comes to rest with the pages still held
      waitDrain (backedQuiescentSTM svc >>= check)
      atomically (liveBytes svc lease) >>= (`shouldBe` building)
      atomically (writeTVar (H.pRules storage) [])
      -- the fault is gone but not retried: a reader's pin changes while another arena's work takes the writer's turns
      nextRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate nextRead) $ do
        snapshot ← okOf (requestRegionSnapshot svc lease [fst (decomposeTile (tileOf source))])
        H.awaitReached nextRead 1
        forM_ [(11, 8, 4), (10, 8, 5)] (void . removeCell' svc other . tileOf)
        waitDrain (statusNow svc other >>= \status → check (statusDiscovery status == DiscoveryIdle))
        atomically (liveBytes svc lease) >>= (`shouldBe` building)
        H.openGate nextRead
        await svc snapshot >>= expectSuccess >>= releaseRegionBorrow svc
      retried ← retryArena svc lease >>= expectRight >>= await svc
      void (expectRight retried)
      waitDrain $ do
        live ← liveBytes svc lease
        reclaiming ← statusPendingReclaimBytes <$> statusNow svc lease
        check (live < building && reclaiming == 0)
      replaced svc lease 1 (asking 1 sealing) >>= (`shouldBe` Right (answer 1 2 True))
      settleChecks svc

  it "settles a build step its backing cannot hold as storage_full, releases its reservation and gives the private pages back while paused" $ do
    refusal ← newTVarIO Nothing
    gate ← newGate
    let held = gatedProbe (\case PointCheckpointed _ _ → True; _ → False) gate
    withServicePort quiet defaultConfig alwaysAdmitting held (\port → port {spBuildRefusal = readTVar refusal}) $ \svc → flip finally (openGate gate) $ do
      lease ← open svc (cave corridor) []
      host ← newHost True
      _ ← submit svc lease host 1 0
      awaitReached gate
      building ← atomically (liveBytes svc lease)
      -- the step after the published one is refused: pages needed, available and protected
      atomically (writeTVar refusal (Just (DiskFull 400 100 2048)))
      openGate gate
      settlementOf host >>= (`shouldBe` Failed (StorageFailed (FaultFull (AllowanceExhausted 400 100 2048))))
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      revisionOf svc lease >>= (`shouldBe` Revision 0)
      -- given back with neither a growth nor a retry
      waitDrain $ do
        live ← liveBytes svc lease
        reclaiming ← statusPendingReclaimBytes <$> statusNow svc lease
        check (live < building && reclaiming == 0)
      statusStorage <$> atomically (statusNow svc lease) >>= (`shouldBe` StoragePaused [CondCapacity])
      atomically (writeTVar refusal Nothing)
      retried ← retryArena svc lease >>= expectRight >>= await svc
      void (expectRight retried)
      replaced svc lease 1 (asking 0 sealing) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "refuses a private step that would leave too few revisions to give its pages back, publishing nothing" $
    withService defaultConfig {configFirstRevision = maxBound - 2} $ \svc → do
      lease ← open svc (cave corridor) []
      let stored = do
            waitDrain (backedQuiescentSTM svc >>= check)
            atomically (maybe (error "the arena is gone") (\view → (viewStoreRevision view, usLiveBytes (viewUsage view))) <$> inspectArenaSTM svc lease)
      atOpen ← stored
      host ← newHost True
      _ ← submit svc lease host 1 (maxBound - 2)
      settlementOf host >>= (`shouldSatisfy` \case Failed (Superseded _) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      revisionOf svc lease >>= (`shouldBe` Revision (maxBound - 2))
      stored >>= (`shouldBe` atOpen)
      settleChecks svc

  it "leaves another arena's discovery running while it, and an edit queued behind it, wait for a reader of the pages a switch replaced" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig {configDiscovery = limitsWith 1} alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      -- one cell removed, so that its store holds records a snapshot has to read
      lease ← open svc (cave corridor) [(11, 8, 5)]
      client ← okOf (registerClient svc)
      other ← okOf (openArena svc client "other" (cave corridor)) >>= await svc >>= expectSuccess
      drained svc lease
      -- a regional snapshot of the version the first pair replaces, held at its first read of the store
      nextRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate nextRead) $ do
        snapshot ← okOf (requestRegionSnapshot svc lease [fst (decomposeTile (tileOf source))])
        H.awaitReached nextRead 1
        replaced svc lease 1 (asking 1 sealing) >>= (`shouldBe` Right (answer 1 2 True))
        -- a second pair that seals, which cannot begin until the replaced pages are given back, and an edit behind it
        host ← newHost True
        _ ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 2) (asking 2 [((13, 9, 5), stone, Air), ((14, 8, 5), Air, stone)]))
        queued ← okOf (removeAt svc lease (tileOf (20, 8, 4)) Nothing)
        forM_ [(11, 8, 5), (11, 8, 4), (10, 8, 5)] (void . removeCell' svc other . tileOf)
        waitDrain (statusNow svc other >>= \status → check (statusDiscovery status == DiscoveryIdle))
        settledOf host >>= (`shouldBe` [])
        H.openGate nextRead
        await svc snapshot >>= expectSuccess >>= releaseRegionBorrow svc
        settlementOf host >>= (`shouldBe` committedAs 2 3)
        await svc queued >>= void . expectSuccess
      settleChecks svc

  it "ends the build of a request cancelled while a reader holds back reclamation, and asked again lets another arena's discovery run" $ do
    storage ← H.newProbe
    internal ← newTVarIO (0 ∷ Int)
    let counting = Probe $ \case
          PointGranted Nothing (ArenaId 0) → atomically (modifyTVar' internal (+ 1))
          _ → pure ()
    heldAtCheckpoint defaultConfig {configDiscovery = limitsWith 1} storage counting $ \svc checkpoint → do
      lease ← open svc (cave corridor) [(11, 8, 5)]
      client ← okOf (registerClient svc)
      other ← okOf (openArena svc client "other" (cave corridor)) >>= await svc >>= expectSuccess
      drained svc lease
      waitDrain (backedQuiescentSTM svc >>= check)
      let storeRevision = maybe (error "the arena is gone") viewStoreRevision <$> inspectArenaSTM svc lease
      nextRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate nextRead) $ do
        snapshot ← okOf (requestRegionSnapshot svc lease [fst (decomposeTile (tileOf source))])
        H.awaitReached nextRead 1
        -- an edit after the reader's pin leaves older pages that only its release gives back
        void (removeCell' svc lease (tileOf (12, 8, 6)))
        waitDrain (statusNow svc lease >>= \status → check (statusDiscovery status == DiscoveryIdle))
        host ← newHost True
        request ← submit svc lease host 1 2
        awaitReached checkpoint
        -- withheld at its first private step: the owner turns to reclaiming, which the reader holds back
        atomically (writeTVar (hostEligible host) False)
        granted ← readTVarIO internal
        openGate checkpoint
        waitFor (readTVar internal >>= check . (> granted))
        -- the one writer taken by another arena: that attempt has ended
        void (removeCell' svc other (tileOf (11, 8, 5)))
        built ← atomically storeRevision
        cancel svc request >>= (`shouldBe` CancelWon)
        -- the build ends while the reader still holds
        waitFor (storeRevision >>= check . (/= built))
        slots svc lease >>= (`shouldBe` Just (0, 0))
        again ← newHost True
        _ ← submit svc lease again 1 2
        forM_ [(11, 8, 4), (10, 8, 5)] (void . removeCell' svc other . tileOf)
        waitDrain (statusNow svc other >>= \status → check (statusDiscovery status == DiscoveryIdle))
        H.openGate nextRead
        await svc snapshot >>= expectSuccess >>= releaseRegionBorrow svc
        settlementOf again >>= (`shouldBe` committedAs 1 3)
      settleChecks svc

  where
    wasAir = [(12, 8, 5), (14, 8, 5), (15, 8, 5), source, (17, 8, 5), (20, 8, 5), (12, 8, 6), (40, 8, 5), (41, 8, 5), wall, (44, 8, 5)]
