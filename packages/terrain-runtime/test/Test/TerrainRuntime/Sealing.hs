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
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Shape (mkShapeId)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures hiding (limitsWith)
import Test.TerrainRuntime.Replacements hiding (spec)
import Test.TerrainRuntime.Store.Scenes (Scene (..), envFor, limitsWith)
import qualified Test.TerrainRuntime.Storage.Harness as H

stone ∷ Cell
stone = Solid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkShapeId 0))

-- | Stone below level 8 and sky above it, with corridors at level 5 over the given tiles.
cave ∷ [(Integer, Integer)] → SourceSpec
cave air = SourceSpec ["stone"] [LayerSpec Nothing (Just 8) "stone" 0] [PatchSpec x y 5 6 SpecAir | (x, y) ← air]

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

-- | An extent of sixteen columns by three and eight levels, with the smallest resident bank, in steps of 4 KiB, that is
-- valid for it: a few hundred one-cell reads fill it, so reading other regions evicts the corridor's.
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
        , specQueryRegions = 4
        , specExtentX = 16
        , specExtentY = 3
        , specExtentZ = 8
        , specHoldRegions = 2
        , specCameraRegions = 4
        }

-- | The corridor again, low enough and narrow enough for that extent: x 12 to 20 at row 1 and level 2.
lowCorridor ∷ SourceSpec
lowCorridor = SourceSpec ["stone"] [LayerSpec Nothing (Just 8) "stone" 0] [PatchSpec x 1 2 3 SpecAir | x ← [12 .. 20]]

spec ∷ Spec
spec = describe "A sealing replacement through the live arena" $ do
  it "keeps its closure private until one switch, while discovery is pending, and then every read agrees with the pure result" $ do
    storage ← H.newProbe
    switch ← newDisarmedGate
    opening ← newDisarmedGate
    let openings = shaft <> [wall]
        spec' = cave (corridor <> distant)
        gates = Probe $ \point → case point of
          PointCommitted _ (Revision 3) → pass opening point
          PointCommitted _ (Revision 4) → pass switch point
          _ → pure ()
        pass gate = probePoint (gatedProbe (const True) gate)
    heldAtCheckpoint defaultConfig {configDiscovery = limitsWith 1} storage gates $ \svc checkpoint → flip finally (openGate opening >> openGate switch) $ do
      lease ← open svc spec' (take 1 openings)
      let held = nub (map (fst . decomposeTile . tileOf) [source, destination])
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      -- the last two openings commit back to back, so that what they leave to discover is pending when the pair is asked
      armGate opening
      first ← okOf (removeAt svc lease (tileOf (openings !! 1)) Nothing)
      second ← okOf (removeAt svc lease (tileOf wall) Nothing)
      awaitReached opening
      armGate switch
      host ← newHost True
      _ ← submit svc lease host 1 3
      openGate opening
      void (await svc first >> await svc second)
      awaitReached checkpoint
      -- a private step is published: no cell, revision, receipt or settlement shows it
      revisionOf svc lease >>= (`shouldBe` Revision 3)
      slots svc lease >>= (`shouldBe` Just (1, 1))
      settledOf host >>= (`shouldBe` [])
      pendingThen ← pendingItems svc lease
      pendingThen `shouldSatisfy` (> 0)
      outcome ← withSnapshot svc lease held $ \snapshot → do
        let shown = (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) [source, destination])
        shown `shouldBe` (Revision 3, [Known stone, Known Air])
        openGate checkpoint
        awaitReached switch
        -- held: the old version. What was pending inside the rebuilt corridor is consumed; the distant corridor's is kept
        shown `shouldBe` (Revision 3, [Known stone, Known Air])
        atSwitch ← pendingItems svc lease
        atSwitch `shouldSatisfy` \n → n > 0 && n < pendingThen
        openGate switch
      outcome `shouldBe` Right ()
      settlementOf host >>= (`shouldBe` committedAs 1 4)
      now ← views svc lease (chambers <> remote)
      seenContent now `shouldBe` (Revision 4, [if at `elem` wasAir then Air else stone | at ← chambers <> remote])
      agrees (chambers <> remote) (snd (seenKnowledge now)) (pureKnowledge Pending spec' openings sealing (chambers <> remote))
      slots svc lease >>= (`shouldBe` Just (1, 0))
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
      lease ← open svc spec' (take 1 shaft)
      armGate opening
      last' ← okOf (removeAt svc lease (tileOf (shaft !! 1)) Nothing)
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
      waitFor (statusNow svc lease >>= \status → check (statusDiscovery status == DiscoveryIdle))
      settledOf host >>= (`shouldBe` [])
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      grant host
      settlementOf host >>= (`shouldBe` committedAs 1 3)
      now ← views svc lease chambers
      agrees chambers (snd (seenKnowledge now)) (pureKnowledge Discovered spec' shaft sealing chambers)
      settledOf host >>= (`shouldBe` [committedAs 1 3])
      settleChecks svc

  it "leaves the two chambers connected when a way round that the local test does not see remains" $
    withService defaultConfig $ \svc → do
      let spec' = cave (corridor <> bypass)
      lease ← open svc spec' shaft
      drained svc lease
      replaced svc lease 1 (asking 2 sealing) >>= (`shouldBe` Right (answer 1 3 True))
      now ← views svc lease chambers
      let known = snd (seenKnowledge now)
      agrees chambers known (pureKnowledge Discovered spec' shaft sealing chambers)
      -- the far chamber is still reached from the sky
      known !! 6 `shouldBe` known !! 0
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
          others = [(x, 1, 2) | x ← [64, 80 .. 16 * 2048]]
          resident = any ((`elem` held) . regionCoord) . modelRegions <$> inspectModel svc
      lease ← open svc lowCorridor [opening]
      drained svc lease
      let asked = asking 1 closing
          -- fresh point and resident regional reads, and what is known, are the pure result at the new version
          reads' = do
            drained svc lease
            points ← mapM (readCellPatient svc lease . tileOf) ats
            [(cellRevision c, cellValue c) | c ← points] `shouldBe` [(Revision 2, cell) | cell ← cells]
            regional ← withSnapshot svc lease held (\snapshot → pure (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) ats))
            regional `shouldBe` Right (Revision 2, map Known cells)
            known ← forM ats $ \at → okOf (knowledgeAt svc lease (tileOf at)) >>= await svc >>= expectSuccess
            agrees ats (map knowledgeValue known) (pureKnowledge Discovered lowCorridor [opening] closing ats)
            pure (map knowledgeRevision known)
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
      waitFor (backedAtRestSTM svc >>= check)
      settleChecks svc

  it "settles a failed write during its build as that storage fault, with no reservation left, and commits it after a retry" $ do
    storage ← H.newProbe
    heldAtCheckpoint defaultConfig storage noProbe $ \svc checkpoint → do
      lease ← open svc (cave corridor) []
      host ← newHost True
      _ ← submit svc lease host 1 0
      awaitReached checkpoint
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      openGate checkpoint
      settlementOf host >>= (`shouldSatisfy` \case Failed (StorageFailed _) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellsNow svc lease [source, destination] >>= (`shouldBe` [stone, Air])
      -- what the build made is given back while the arena is still paused for the failure
      waitFor (backedQuiescentSTM svc >>= check)
      atomically (statusPendingReclaimBytes <$> statusNow svc lease) >>= (`shouldBe` 0)
      retried ← retryArena svc lease >>= expectRight >>= await svc
      void (expectRight retried)
      replaced svc lease 1 (asking 0 sealing) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc
  where
    wasAir = [(12, 8, 5), (14, 8, 5), (15, 8, 5), source, (17, 8, 5), (20, 8, 5), (12, 8, 6), (40, 8, 5), (41, 8, 5), wall, (44, 8, 5)]
