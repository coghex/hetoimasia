-- | Edits of a function arena: removal and narrowing over generated ground. An edit asks for its cell's chunk between the stated
-- levels, is staged from the held chunk, plans in hand over that chunk analysed, and commits; the reads
-- that follow, discovery after an edit, and the hand the edit shares with the knowledge reads. Over the labelled generator of
-- "Test.TerrainRuntime.FunctionArena.Rig" and the worlds the examples state; they assert outcomes against stated values, never
-- order, timing or step counts.
module Test.TerrainRuntime.FunctionEdits
  ( family
  , callingThreads
  , settledReads
  , hands
  , committedReads

    -- * Shared with the replacements of a function arena
  , onThread
  , onThreads
  , openOver
  , editConfig
  , smallConfig
  , configOf
  , readColumn
  , readKnowledge
  , surfaceOf
  , summary
  , runsOf
  , block
  , knownTile
  , leaveMemory
  , solid
  , analysed
  ) where

import Control.Concurrent (ThreadId, myThreadId)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM
import Control.Exception (ErrorCall (..), SomeException, finally, throwIO, try)
import Control.Monad (void, when)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Cell (..), Column, Occupant (..), ZRange, contentsCorners, materialIdString, mkMaterialId, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import qualified Hetoimasia.Terrain.Query as Q
import Data.Either (isRight)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), RegionInfo (..), RequestInfo (..), Revision (..), limitEditChunkCells, mkLimits, modelRegions, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThread)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.Replacements (asking, replaced)
import qualified Test.TerrainRuntime.Replacements as Placed (answer)
import Test.TerrainRuntime.RevealChain (caveWorld, restIdle)
import qualified Test.TerrainRuntime.Storage.Harness as H

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Edits of a function arena"

-- | Which threads an edit calls the game's functions on.
callingThreads ∷ Spec
callingThreads =
  it "removes and narrows cells between the stated levels and removes one below the lowest, answering and advancing the revision, with no function on the owner or the editor's thread" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      (answers, editor) ← onThread $ do
        removed ← okOf (removeAt svc lease (tile 0 0 5) Nothing) >>= await svc
        narrowed ← okOf (narrowAt svc lease (tile 1 0 20) (block "dirt") (mask 14) Nothing) >>= await svc
        under ← okOf (removeAt svc lease (tile 0 0 (-3)) Nothing) >>= await svc
        pure [removed, narrowed, under]
      answers `shouldBe` [Right (RemoveAnswer (ArenaId 0) (Revision n) True) | n ← [1, 2, 3]]
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 5, tile 1 0 20, tile 0 0 (-3)] `shouldReturn` [Air, solid "dirt" 14, Air]
      runsOf <$> readColumn svc lease (column 0 0) (range (-4) 8) `shouldReturn` [(-4, -3, Just "rock"), (-3, -2, Nothing), (-2, 5, Just "rock"), (5, 6, Nothing), (6, 8, Just "rock")]
      owner ← ownerThreads rig
      onThreads rig (Set.insert editor owner) `shouldReturn` []
      chunkCallsOf rig (RegionCoord 0 0 (-1)) `shouldReturn` 0
      settleChecks svc

-- | Sky, refusals and a pocket made known, read once settled.
settledReads ∷ Spec
settledReads = do
  it "asks for its cell's chunk for open sky between the stated levels and for none at the highest, and is refused where the limits hold no asking cell" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      okOf (removeAt svc lease (tile 0 0 45) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 0) False))
      okOf (removeAt svc lease (tile 0 0 128) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 0) False))
      chunkCalls rig `shouldReturn` [RegionCoord 0 0 1]
      settleChecks svc
    -- one region a query and a one-cell extent, as the kernel's own case has it: the explicit reserves hold no cell with its chunk
    let noAsking = configOf ((generatedSpec 2 0) {specQueryRegions = 1, specExtentX = 1, specExtentY = 1, specExtentZ = 1}) (16 * 1024 * 1024)
    limitEditChunkCells (configLimits noAsking) `shouldBe` 0
    other ← newRig
    withRigService other noAsking $ \svc → do
      (_, lease) ← openGenerated svc other "main"
      refusedWith <$> removeAt svc lease (tile 0 0 0) Nothing >>= (`shouldSatisfy` \case Just (RefusedInvalid why) → "EditTooLarge" `Text.isInfixOf` why; _ → False)
      okOf (removeAt svc lease (tile 0 0 (-32)) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      chunkCalls other `shouldReturn` []
      settleChecks svc

  it "makes a pocket of covered air known once the cell between it and known air is removed" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      lease ← openOver svc rig "main" pocketWorld
      D.cellVoid <$> readKnowledge svc lease pocket `shouldReturn` D.VoidUnknown
      okOf (removeAt svc lease between Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      restIdle svc lease
      D.cellVoid <$> readKnowledge svc lease pocket `shouldReturn` D.VoidKnown
      settleChecks svc

-- | The one request in hand: held analyses, cancellation, the owner's end, withheld grants, a failed analysis and overtaken reads.
hands ∷ Spec
hands = do
  it "keeps one request in hand: a knowledge read waits while an edit's analysis is held, and a read of another arena answers" $ do
    rig ← newRig
    withRigService rig editConfig {configGenerationWorkers = 3} $ \svc → do
      (_, first) ← openGenerated svc rig "first"
      (_, second) ← openGenerated svc rig "second"
      (_, third) ← openGenerated svc rig "third"
      void (readKnowledge svc second knownTile)
      -- the read does not wait for the reveal chain: rested here, so that after the mark only a request in hand analyses its chunks
      restIdle svc second
      since ← length <$> skyCalls rig
      holdSky rig (column 16 0)
      -- the edit's settlement is left untaken: its commit alone ends its hand
      editHost ← newHost True
      edit ← okOf (removeWith svc (hostEndpoint svc Nothing editHost) first (tile 0 0 20) Nothing)
      awaitSkyHeld rig (column 16 0)
      host ← newHost True
      waiting ← okOf (knowledgeWith svc (hostEndpoint svc Nothing host) second knownTile)
      materialOf . cellValue <$> readCell svc third (tile 128 0 20) `shouldReturn` Just "dirt"
      settledOf host `shouldReturn` []
      analysed svc `shouldReturn` [1]
      workers ← workerThreads rig
      later ← drop since . reverse <$> skyCalls rig
      [c | (c, t) ← later, t `Set.member` workers, inChunk (RegionCoord 4 0 0) c] `shouldBe` []
      releaseSky rig (column 16 0)
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      settledOf editHost `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
      settledOf host >>= \case
        [Succeeded (AKnowledge _)] → pure ()
        other → expectationFailure ("the knowledge read settled as " <> show other)
      atomically (takeSTM svc waiting) `shouldReturn` Taken
      atomically (takeSTM svc edit) `shouldReturn` Taken
      settleChecks svc

  it "keeps a cancelled edit's hand until the plan the slot runs for it lets go of its chunk, and then answers the knowledge read that waited" $ do
    rig ← newRig
    gate ← newGate
    withRigServiceUsing rig editConfig (gatedProbe (\case PointGranted (Just _) _ → True; _ → False) gate) $ \svc → (`finally` openGate gate) $ do
      (_, first) ← openGenerated svc rig "first"
      (_, second) ← openGenerated svc rig "second"
      edit ← okOf (removeAt svc first (tile 0 0 20) Nothing)
      awaitReached gate
      disarmGate gate
      cancel svc (pendingRequest edit) `shouldReturn` CancelWon
      analysed svc `shouldReturn` [1]
      inspectInvariants svc `shouldReturn` []
      waiting ← okOf (knowledgeAt svc second knownTile)
      openGate gate
      void (await svc waiting >>= expectSuccess)
      restIdle svc first
      analysed svc `shouldReturn` [0]
      statusContentRevision <$> atomically (heldStatusSTM svc first) `shouldReturn` Revision 0
      settleChecks svc

  it "ends an edit's hand with the owner when the owner ends while the edit's plan holds its chunk" $ do
    rig ← newRig
    let ends = Probe $ \case
          PointGranted (Just _) _ → throwIO (ErrorCall "the owner ends at the edit's grant")
          _ → pure ()
    withRigServiceUsing rig editConfig ends $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      edit ← okOf (removeAt svc lease (tile 0 0 20) Nothing)
      awaitOwnerStopped svc
      void (await svc edit)
      analysed svc `shouldReturn` [0]
      inspectInvariants svc `shouldReturn` []

  it "gives an edit the hand only while it is ready: one whose host turns ineligible after the choice queues no analysis" $ do
    rig ← newRig
    arrived ← newEmptyMVar
    release ← newEmptyMVar
    armed ← newTVarIO False
    seen ← newTVarIO (0 ∷ Int)
    -- after arming, the edit's first preparation is its staging and its second the step that takes the hand: held there
    let held = Probe $ \case
          PointPreparing _ → do
            on ← readTVarIO armed
            when on $ do
              n ← atomically (modifyTVar' seen (+ 1) >> readTVar seen)
              when (n == 2) (putMVar arrived () >> readMVar release)
          _ → pure ()
    withRigServiceUsing rig editConfig held $ \svc → (`finally` tryPutMVar release ()) $ do
      (_, lease) ← openGenerated svc rig "main"
      (_, other) ← openGenerated svc rig "other"
      -- the edit's chunk loaded first and the reveal chain done with it, so that only the hand would analyse it again
      void (readCell svc lease (tile 0 0 20))
      restIdle svc lease
      host ← newHost True
      atomically (writeTVar armed True)
      edit ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 0 0 20) Nothing)
      bounded (takeMVar arrived)
      -- an edit ready to take the hand is work the owner would do: the service is not quiescent
      atomically (backedQuiescentSTM svc) `shouldReturn` False
      atomically (writeTVar (hostEligible host) False)
      since ← length <$> skyCalls rig
      void (tryPutMVar release ())
      -- a read of another arena answered once the owner has passed the take
      materialOf . cellValue <$> readCell svc other (tile 128 0 20) `shouldReturn` Just "dirt"
      workers ← workerThreads rig
      later ← drop since . reverse <$> skyCalls rig
      [c | (c, t) ← later, t `Set.member` workers, inChunk (RegionCoord 0 0 0) c] `shouldBe` []
      analysed svc `shouldReturn` [0]
      settledOf host `shouldReturn` []
      grant host
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      settledOf host `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
      atomically (takeSTM svc edit) `shouldReturn` Taken
      settleChecks svc

  it "ends the hand of an edit that lost its standing before its own analysis was queued, queueing none" $ do
    rig ← newRig
    (takeArrived, takeRelease, stepArrived, stepRelease) ← (,,,) <$> newEmptyMVar <*> newEmptyMVar <*> newEmptyMVar <*> newEmptyMVar
    armed ← newTVarIO False
    edit ← newTVarIO Nothing
    seen ← newTVarIO (0 ∷ Int)
    -- once armed, the first request prepared is the edit; its preparations are its staging, the step that takes the hand while an
    -- ended read's analysis is still on its worker, and the step that would queue its own analysis once that one has reported: the
    -- last two held
    let held = Probe $ \case
          PointPreparing rid → do
            on ← readTVarIO armed
            when on $ do
              n ← atomically $ do
                watched ← readTVar edit
                case watched of
                  Nothing → writeTVar edit (Just rid) >> modifyTVar' seen (+ 1)
                  Just w | w == rid → modifyTVar' seen (+ 1)
                  _ → pure ()
                (\w → if w == Just rid then id else const 0) <$> readTVar edit <*> readTVar seen
              when (n == 2) (putMVar takeArrived () >> readMVar takeRelease)
              when (n == 3) (putMVar stepArrived () >> readMVar stepRelease)
          _ → pure ()
    withRigServiceUsing rig editConfig held $ \svc → (`finally` (mapM_ (`tryPutMVar` ()) [takeRelease, stepRelease] >> releaseSky rig (column 80 0))) $ do
      (_, lease) ← openGenerated svc rig "main"
      (_, other) ← openGenerated svc rig "other"
      -- both chunks loaded and the reveal chains done with them, so that only requests in hand analyse them again
      void (readCell svc lease (tile 0 0 20))
      void (readKnowledge svc other knownTile)
      restIdle svc lease
      restIdle svc other
      -- a knowledge read's analysis held on its worker at a column across its chunk's side, and the read cancelled
      holdSky rig (column 80 0)
      readHost ← newHost True
      reading ← okOf (knowledgeWith svc (hostEndpoint svc Nothing readHost) other knownTile)
      awaitSkyHeld rig (column 80 0)
      cancel svc reading `shouldReturn` CancelWon
      host ← newHost True
      atomically (writeTVar armed True)
      submitted ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 0 0 20) Nothing)
      -- the edit takes the hand, its own analysis waiting for the ended read's; a read of another arena answered after shows it
      bounded (takeMVar takeArrived)
      void (tryPutMVar takeRelease ())
      materialOf . cellValue <$> readCell svc other (tile 128 0 20) `shouldReturn` Just "dirt"
      analysed svc `shouldReturn` [1]
      -- the ended read's analysis reports; at the edit's next step its host is no longer eligible
      releaseSky rig (column 80 0)
      bounded (takeMVar stepArrived)
      atomically (writeTVar (hostEligible host) False)
      since ← length <$> skyCalls rig
      void (tryPutMVar stepRelease ())
      materialOf . cellValue <$> readCell svc other (tile 144 0 20) `shouldReturn` Just "dirt"
      workers ← workerThreads rig
      later ← drop since . reverse <$> skyCalls rig
      [c | (c, t) ← later, t `Set.member` workers, inChunk (RegionCoord 0 0 0) c] `shouldBe` []
      analysed svc `shouldReturn` [0]
      settledOf host `shouldReturn` []
      grant host
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      settledOf host `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
      atomically (takeSTM svc submitted) `shouldReturn` Taken
      settleChecks svc

  it "keeps an edit's hand when a commit stages it again, and commits it with its chunk analysed once" $ do
    rig ← newRig
    storage ← H.newProbe
    withRigServicePort rig editConfig noProbe (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      -- the edit's chunk loaded first and the reveal chain done with it, so that only the hand would analyse it again
      void (readCell svc lease (tile 0 0 20))
      restIdle svc lease
      -- the first edit's host is not yet eligible, so a later edit asking for no chunk takes the slot, held at its first write
      first ← newHost False
      edit ← okOf (removeWith svc (hostEndpoint svc Nothing first) lease (tile 0 0 20) Nothing)
      writes ← H.addGateOnce storage (\case OpWriteAt {} → True; _ → False)
      -- the gate opened whatever the example does, so that a failure reports rather than holding the store's workers
      flip finally (H.openGate writes) $ do
        later ← newHost True
        laterEdit ← okOf (removeWith svc (hostEndpoint svc Nothing later) lease (tile 0 0 (-3)) Nothing)
        H.awaitReached writes 1
        -- while that commit is held, the first edit takes the hand: its analysis held on its worker
        since ← length <$> skyCalls rig
        holdSky rig (column 0 0)
        grant first
        awaitSkyHeld rig (column 0 0)
        analysed svc `shouldReturn` [1]
        -- the later edit commits, and the first is staged again at its revision, keeping its hand
        H.openGate writes
        void (waitFor (readTVar (hostSettled later) >>= check . not . null))
        settledOf later `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
        releaseSky rig (column 0 0)
        void (waitFor (readTVar (hostSettled first) >>= check . not . null))
        settledOf first `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 2) True))]
        -- its chunk analysed once: no column of it asked of the workers twice
        workers ← workerThreads rig
        asked ← drop since . reverse <$> skyCalls rig
        let columns = [c | (c, t) ← asked, t `Set.member` workers, inChunk (RegionCoord 0 0 0) c]
        columns `shouldNotBe` []
        length columns `shouldBe` Set.size (Set.fromList columns)
        mapM_ (\r → atomically (takeSTM svc r) `shouldReturn` Taken) [edit, laterEdit]
        restIdle svc lease
        analysed svc `shouldReturn` [0]
        settleChecks svc

  it "lines up for the hand only a request whose next step could run: an edit behind the slot keeps no read of another arena waiting" $ do
    rig ← newRig
    storage ← H.newProbe
    staged ← newTVarIO Set.empty
    let stagings = Probe $ \case
          PointStaging r → atomically (modifyTVar' staged (Set.insert r))
          _ → pure ()
    withRigServicePort rig editConfig stagings (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      (_, other) ← openGenerated svc rig "other"
      -- both chunks loaded and the reveal chains done with them
      void (readCell svc lease (tile 0 0 20))
      known ← readKnowledge svc other knownTile
      restIdle svc lease
      restIdle svc other
      -- two edits of one arena, both staged while neither host is eligible: the earlier asks for no chunk, the later for its own
      atomically (writeTVar staged Set.empty)
      earlier ← newHost False
      later ← newHost False
      earlierEdit ← okOf (removeWith svc (hostEndpoint svc Nothing earlier) lease (tile 0 0 (-3)) Nothing)
      laterEdit ← okOf (removeWith svc (hostEndpoint svc Nothing later) lease (tile 0 0 20) Nothing)
      void (waitFor (readTVar staged >>= check . (>= 2) . Set.size))
      -- the earlier takes the slot and is held at its first write; then its host turns ineligible and the later's is granted, so
      -- the later stands for the hand but, behind the slot, could not take it
      writes ← H.addGateOnce storage (\case OpWriteAt {} → True; _ → False)
      flip finally (H.openGate writes) $ do
        grant earlier
        H.awaitReached writes 1
        atomically (writeTVar (hostEligible earlier) False)
        grant later
        -- a knowledge read of the other arena takes the free hand and answers while that commit is held
        bounded (readKnowledge svc other knownTile) `shouldReturn` known
        H.openGate writes
        grant earlier
        void (waitFor (readTVar (hostSettled earlier) >>= check . not . null))
        void (waitFor (readTVar (hostSettled later) >>= check . not . null))
        settledOf earlier `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
        settledOf later `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 2) True))]
        mapM_ (\r → atomically (takeSTM svc r) `shouldReturn` Taken) [earlierEdit, laterEdit]
        restIdle svc lease
        analysed svc `shouldReturn` [0]
        settleChecks svc

  it "fails an edit whose analysis fails, moving no revision, and then answers a knowledge read and commits a removal elsewhere" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      setSkyFault rig (column 16 0) (Just SkyThrows)
      okOf (removeAt svc lease (tile 0 0 20) Nothing) >>= await svc >>= (`shouldBe` Left (Failed (Generator (ChunkThrew (RegionCoord 0 0 0)))))
      statusContentRevision <$> atomically (heldStatusSTM svc lease) `shouldReturn` Revision 0
      void (readKnowledge svc lease knownTile)
      okOf (removeAt svc lease (tile 128 0 20) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      settleChecks svc

  it "answers a surface read whose walk found the cell a removal then removed with the highest solid cell at its answer's revision" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      holdSky rig (column 16 0)
      edit ← okOf (removeAt svc lease (tile 0 0 35) Nothing)
      awaitSkyHeld rig (column 16 0)
      surface ← okOf (surfaceAt svc lease (column 0 0))
      -- found, the walk asks for the one region of the cell it found
      waitFor (inspectModelSTM svc >>= \m → check (any (\r → not (requestRemoval r) && requestRegions r == [RegionCoord 0 0 1]) (modelRequests m)))
      releaseSky rig (column 16 0)
      await svc edit >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      answer ← await svc surface >>= expectSuccess
      (surfaceRevision answer, summary (surfaceTop answer)) `shouldBe` (Revision 1, Just (34, "dirt"))
      settleChecks svc
    -- over air stated below the lowest level, the cell the only ground of its column: the block placed below it
    over ← newRig
    withRigService over editConfig $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" (generatorOver over loneWorld) {genBelow = BelowAir}) >>= await svc >>= expectSuccess
      replaced svc lease 1 (asking 0 [((0, 0, -40), Air, block "rock")]) >>= (`shouldBe` Right (Placed.answer 1 1 True))
      holdSky over (column 16 0)
      edit ← okOf (removeAt svc lease (tile 0 0 35) Nothing)
      awaitSkyHeld over (column 16 0)
      surface ← okOf (surfaceAt svc lease (column 0 0))
      waitFor (inspectModelSTM svc >>= \m → check (any (\r → not (requestRemoval r) && requestRegions r == [RegionCoord 0 0 1]) (modelRequests m)))
      releaseSky over (column 16 0)
      await svc edit >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      answer ← await svc surface >>= expectSuccess
      (surfaceRevision answer, summary (surfaceTop answer)) `shouldBe` (Revision 2, Just (-40, "rock"))
      settleChecks svc

-- | What settled edits leave, under the lowest stated level and after a reload.
committedReads ∷ Spec
committedReads = do
  it "answers a surface read under ground removed below the lowest stated level with the named material under it" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      lease ← openOver svc rig "main" lowWorld
      okOf (removeAt svc lease (tile 32 0 (-1)) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      surfaceOf svc lease (column 32 0) `shouldReturn` Just (-2, "rock")
      okOf (removeAt svc lease (tile 32 0 (-2)) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      surfaceOf svc lease (column 32 0) `shouldReturn` Just (-3, "rock")
      settleChecks svc

  it "reads the edited cells the same once their region left memory, and names only the edited region as edited" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openOver svc rig "main" caveWorld
      okOf (removeAt svc lease (tile 0 0 5) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      okOf (narrowAt svc lease (tile 1 0 20) (block "rock") (mask 14) Nothing) >>= await svc >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      let edited = [Air, solid "rock" 14]
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 5, tile 1 0 20] `shouldReturn` edited
      materialOf . cellValue <$> readCell svc lease (tile 16 0 5) `shouldReturn` Just "rock"
      leaveMemory svc lease (RegionCoord 0 0 0)
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 5, tile 1 0 20] `shouldReturn` edited
      answer ← okOf (editedIn svc lease [RegionCoord 0 0 0, RegionCoord 1 0 0]) >>= await svc >>= expectSuccess
      map (regionEdited answer) [RegionCoord 0 0 0, RegionCoord 1 0 0] `shouldBe` [Just True, Just False]
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Worlds

-- | A column whose sky is at level 33 over rock to level 32, with a pocket of covered air at level 31 under it: the pocket is in
-- the chunk of levels 0 to 31, the cell between it and the open sky in the chunk above. Rock up to level 40 elsewhere, under a sky
-- at level 40.
pocketWorld ∷ World
pocketWorld = World (\c → if c == column 0 0 then 33 else 40) $ \(RegionCoord x y z) lx ly → case z of
  0 | (x, y, lx, ly) == (0, 0, 0, 0) → [SolidStretch 31 Rock FullBlock, AirStretch 1]
  0 → [SolidStretch 32 Rock FullBlock]
  1 | (x, y, lx, ly) == (0, 0, 0, 0) → [SolidStretch 1 Rock FullBlock]
  1 → [SolidStretch 8 Rock FullBlock]
  _ → []

pocket, between ∷ TileCoord
pocket = tile 0 0 31
between = tile 0 0 32

-- | The rig's world, but for the column @(32, 0)@, whose sky is at the lowest stated level, 0, over no ground between the stated
-- levels: under level 0 it is the named material, rock.
lowWorld ∷ World
lowWorld = World (\c → if c == column 32 0 then 0 else skyAt c) $ \r lx ly →
  if (regionX r, regionY r, lx, ly) == (2, 0, 0, 0) then [] else worldChunk uniformWorld r lx ly

-- | One cell of dirt at level 35 of the column @(0, 0)@, its sky just above it, and no other ground: every other column's sky is at the
-- lowest stated level, 0.
loneWorld ∷ World
loneWorld = World (\c → if c == column 0 0 then 36 else 0) $ \r lx ly →
  if (r, lx, ly) == (RegionCoord 0 0 1, 0, 0) then [AirStretch 3, SolidStretch 1 Dirt FullBlock] else []

-- | A dirt cell of the chunk of levels 0 to 31 of region @(4, 0)@: a knowledge read of it asks for that chunk.
knownTile ∷ TileCoord
knownTile = tile 64 0 20

-- | Whether a column is one of a chunk's.
inChunk ∷ RegionCoord → Column → Bool
inChunk (RegionCoord x y _) c = Set.member c (Set.fromList [column (16 * toInteger x + i) (16 * toInteger y + j) | i ← [0 .. 15], j ← [0 .. 15]])

-- ---------------------------------------------------------------------------
-- Limits

-- | The rig's limits ('generatedSpec') for queries of up to four regions, as a knowledge read's and a surface read's demands are,
-- over a resident bank that holds every chunk the examples load.
editConfig ∷ Config
editConfig = configOf ((generatedSpec 2 0) {specQueryRegions = 4}) (16 * 1024 * 1024)

-- | The rig's limits with an extent of whole regions, as a read of which regions were edited asks, over a resident bank of the
-- smallest accepted and four chunks, which far chunks can fill.
smallConfig ∷ Config
smallConfig = configOf whole (smallestOf whole + 4 * chunkFigure)
  where
    whole = (generatedSpec 2 0) {specExtentX = 16, specExtentY = 16}

configOf ∷ LimitsSpec → Integer → Config
configOf given resident = defaultConfig {configLimits = either (error . show) id (mkLimits given {specResidentBytes = resident})}

-- | The smallest resident bank, to the hundred bytes, the model accepts with the given limits.
smallestOf ∷ LimitsSpec → Integer
smallestOf given = case [r | r ← [1000, 1100 ..], isRight (mkLimits given {specResidentBytes = r})] of
  r : _ → r
  [] → error "no resident bank is accepted"

-- ---------------------------------------------------------------------------
-- Readings

-- | An arena over the rig's generator answering a world.
openOver ∷ Service → Rig → Text → World → IO ArenaLease
openOver svc rig name world = do
  client ← okOf (registerClient svc)
  okOf (openGeneratedArena svc client name (generatorOver rig world)) >>= await svc >>= expectSuccess

-- | Run an action on a thread of its own, owned by this scope: its result and the thread.
onThread ∷ IO a → IO (a, ThreadId)
onThread action = do
  done ← newEmptyMVar
  (result, tid) ← withOwnedThread (myThreadId >>= \tid → try action >>= \result → putMVar done (result, tid)) $ \_ _ →
    bounded (takeMVar done)
  either (\e → fail ("the editor's thread failed: " <> show (e ∷ SomeException))) (\r → pure (r, tid)) result

-- | The calls of either function that ran on one of the given threads.
onThreads ∷ Rig → Set.Set ThreadId → IO [Call]
onThreads rig threads = filter ((`Set.member` threads) . callThread) <$> readTVarIO (rigCalls rig)

callThread ∷ Call → ThreadId
callThread = \case
  ChunkCall _ t → t
  SkyCall _ t → t

readColumn ∷ Service → ArenaLease → Column → ZRange → IO ColumnAnswer
readColumn svc lease c r = okOf (columnAt svc lease c r) >>= await svc >>= expectSuccess

readKnowledge ∷ Service → ArenaLease → TileCoord → IO D.CellKnowledge
readKnowledge svc lease at = knowledgeValue <$> (okOf (knowledgeAt svc lease at) >>= await svc >>= expectSuccess)

surfaceOf ∷ Service → ArenaLease → Column → IO (Maybe (Integer, String))
surfaceOf svc lease c = summary . surfaceTop <$> (okOf (surfaceAt svc lease c) >>= await svc >>= expectSuccess)

summary ∷ Maybe Q.Occupied → Maybe (Integer, String)
summary = fmap (\o → (toInteger (axisValue (Q.occupiedLevel o)), occupantText (Q.occupiedOccupant o)))

-- | A uniform occupant's material text; exact contents show every corner.
occupantText ∷ Occupant → String
occupantText = \case
  UniformMaterial material → materialIdString material
  PerCornerMaterials contents → show (contentsCorners contents)

runsOf ∷ ColumnAnswer → [(Integer, Integer, Maybe String)]
runsOf answer = [(zRangeLo (Q.runRange r), zRangeHi (Q.runRange r), materialOf (Q.runCell r)) | r ← columnAnswerRuns answer]

-- | The analysed chunks counted in hand.
analysed ∷ Service → IO [Integer]
analysed svc = (\rows → [toInteger (limitRowCounted r) | r ← rows, limitRowName r == "knowledge reads' analysed chunks"]) <$> inspectLimits svc

-- | Read cells of the cave world's far chunks, one chunk after another and each once the owner is at rest, until a region has
-- left the model: its detail and its chunk. Under an extent of whole regions the reads' share of the bank holds some 140 of them.
leaveMemory ∷ Service → ArenaLease → RegionCoord → IO ()
leaveMemory svc lease target = go (0 ∷ Integer)
  where
    go i
      | i >= 512 = expectationFailure "the region did not leave memory"
      | otherwise = do
          present ← any ((== target) . regionCoord) . modelRegions <$> inspectModel svc
          if not present
            then pure ()
            else readCell svc lease (tile (16 * (20 + i)) 320 4) >> restIdle svc lease >> go (i + 1)

-- | A full block of a material.
block ∷ String → Cell
block name = solid name 15

-- | A solid of a material with the given corner mask.
solid ∷ String → Int → Cell
solid name = CornerSolid (either (error . show) id (mkMaterialId name)) . mask

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask
