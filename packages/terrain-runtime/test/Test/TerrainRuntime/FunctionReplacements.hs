-- | Replacements of a function arena: one, two or three observed cells exchanged over generated ground. A replacement asks for the chunk
-- of each of its cells between the stated levels, is judged from the held chunks, plans in hand over them analysed and commits,
-- never sealing (three cells through a build of their own, which no reader sees before it commits); then the reads that follow it, a knowledge read across a built cell's faces and a surface read
-- above its sky level among them. Over the labelled generator of "Test.TerrainRuntime.FunctionArena.Rig" and the worlds the examples
-- state; they assert outcomes against stated values, never order, timing or step counts.
module Test.TerrainRuntime.FunctionReplacements
  ( family
  , callingThreads
  , settledPlacements
  , heldAndOvertaken
  , settledKnowledge
  , threeSettled
  , threeInterrupted
  ) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM, forM_, unless, void, when)
import qualified Data.Set as Set
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), CornerFill (..), mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisMaxValue, axisMinValue, axisValue)
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), Bank (..), BusyReason (..), LimitsSpec (..), RegionInfo (..), Revision (..), fundExactCorners, limitExactEditChunkCells, modelRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Receipt (Acknowledgment (..), receiptExtensionBytes, receiptSlots)
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (CapacityWhy (..))
import Hetoimasia.Terrain.Shape (Corner (..))
import Hetoimasia.Terrain.Source (LayerSpec (..), SourceSpec (..))
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.FunctionEdits (analysed, block, configOf, editConfig, knownTile, leaveMemory, onThread, onThreads, openOver, readColumn, readKnowledge, runsOf, smallConfig, solid, summary, surfaceOf)
import Test.TerrainRuntime.FunctionKnowledge (referenceWith)
import Test.TerrainRuntime.Replacements (Edit, answer, asking, op, replaced, tileOf)
import Test.TerrainRuntime.RevealChain (chunksGenerated, restIdle)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Usage (usageSTM)

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Replacements of a function arena"

-- | Which threads a replacement calls the game's functions on.
callingThreads ∷ Spec
callingThreads =
  it "replaces a solid into open sky and a cell of the ground in two regions, replays it from its receipt, settles a stale view with no revision, answers one that leaves the ground as it is unchanged, moving no revision, and calls no function on the owner or the submitter's thread" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      let exchange = [((0, 0, 45), Air, block "rock"), ((16, 0, 20), block "dirt", block "rock")]
      (answers, submitter) ← onThread $ do
        first ← replaced svc lease 1 (asking 0 exchange)
        again ← replaced svc lease 1 (asking 0 exchange)
        stale ← replaced svc lease 2 (asking 1 [((16, 0, 20), block "dirt", Air)])
        -- an untouched cell of the ground replaced by what it holds: judged from its chunk, unchanged
        unchanged ← replaced svc lease 3 (asking 1 [((0, 0, 20), block "dirt", block "dirt")])
        pure [first, again, stale, unchanged]
      answers `shouldBe` [Right (answer 1 1 True), Right (answer 1 1 True), Left (Failed StaleView), Right (answer 3 1 False)]
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 45, tile 16 0 20, tile 0 0 20] `shouldReturn` [block "rock", block "rock", block "dirt"]
      statusContentRevision <$> atomically (heldStatusSTM svc lease) `shouldReturn` Revision 1
      owner ← ownerThreads rig
      onThreads rig (Set.insert submitter owner) `shouldReturn` []
      settleChecks svc

-- | A closed shaft and solids above the sky, read once settled.
settledPlacements ∷ Spec
settledPlacements = do
  it "commits a solid placed in the one way out of a shaft as any other, sealing nothing" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      lease ← openOver svc rig "main" shaftWorld
      replaced svc lease 1 (asking 0 [((0, 0, 39), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      cellValue <$> readCell svc lease (tile 0 0 39) `shouldReturn` block "rock"
      settleChecks svc

  it "admits a pair of cells of several materials in two regions with both its chunks up to the largest chunk figure whose reserve holds it, and one byte past it refuses the pair whole and still takes either cell" $
    -- a query's one region, 299,264 stored, a job of 421,888 and the chunk, against two regions at 299,264 with a column's 48, an
    -- interval's 128, 94 of growth and a chunk each
    forM_ [(122084, 2), (122085, 1)] $ \(figure, most) → do
      let config = accepting (configOf ((generatedSpec 2 0) {specQueryRegions = 1, specExtentX = 16, specExtentY = 16, specChunkBytes = figure}) (16 * 1024 * 1024))
          pair = [((0, 0, 20), block "dirt", fourCorners 1), ((16, 0, 20), block "dirt", fourCorners 2)]
      either (error . show) limitExactEditChunkCells (fundExactCorners (configLimits config)) `shouldBe` most
      rig ← newRig
      withRigService rig config $ \svc → do
        (_, lease) ← openAccepting svc "main" (withMore (generator rig))
        if most == 2
          then replaced svc lease 1 (asking 0 pair) >>= (`shouldBe` Right (answer 1 1 True))
          else do
            refusedWith <$> replaceAt svc lease (op 1) (asking 0 pair) >>= (`shouldSatisfy` \case Just (RefusedInvalid why) → "EditTooLarge 2 1" `Text.isInfixOf` why; _ → False)
            atomically (inspectReceiptsSTM svc lease) `shouldReturn` Just (0, 0)
            censusRequests <$> atomically (inspectCensusSTM svc) >>= (`shouldSatisfy` null)
            chunkCalls rig `shouldReturn` []
            forM_ (zip [1 ..] pair) $ \(n, one) → replaced svc lease n (asking (fromIntegral n - 1) [one]) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
        map cellValue <$> mapM (readCell svc lease) [tile 0 0 20, tile 16 0 20] `shouldReturn` [fourCorners 1, fourCorners 2]
        settleChecks svc

  it "answers what was built from a column's sky level up and above the highest stated level by cell, column and surface reads" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "rock"), ((0, 0, 41), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((1, 0, 128), Air, block "dirt")]) >>= (`shouldBe` Right (answer 2 2 True))
      built svc lease `shouldReturn` ([block "rock", block "rock", block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 42, Just "rock"), (42, 44, Nothing)], [Just (41, "rock"), Just (128, "dirt")])
      -- the top of the built column taken away
      replaced svc lease 3 (asking 2 [((0, 0, 41), block "rock", Air)]) >>= (`shouldBe` Right (answer 3 3 True))
      built svc lease `shouldReturn` ([block "rock", Air, block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 41, Just "rock"), (41, 44, Nothing)], [Just (40, "rock"), Just (128, "dirt")])
      settleChecks svc
    -- both stated levels the lowest supported: a surface read's demand is empty, and it still finds the solid placed above them
    low ← newRig
    withRigService low smallConfig $ \svc → do
      lease ← openSpec svc ((generator low) {genLowest = axisMinValue, genHighest = axisMinValue})
      replaced svc lease 1 (asking 0 [((0, 0, 5), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (5, "rock")
      readTVarIO (rigCalls low) `shouldReturn` []
      settleChecks svc
    -- both the highest supported: the sky level is too, and the solid placed at it is found by the look's second read, not taken for
    -- its first
    high ← newRig
    withRigService high smallConfig $ \svc → do
      lease ← openSpec svc ((generator high) {genLowest = axisMaxValue, genHighest = axisMaxValue})
      replaced svc lease 1 (asking 0 [((0, 0, axisMaxValue), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (axisMaxValue, "rock")
      readTVarIO (rigCalls high) `shouldReturn` []
      settleChecks svc

  it "answers a surface over air stated below the lowest level with the block placed deep under a column that has no ground, or none left, and with no cell once it is gone" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc (generatorOver rig thinWorld) {genBelow = BelowAir}
      -- a surface read leaves the model the regions below the lowest level it found there: those the edits themselves brought in
      let surfaceBeside c = do
            brought ← regionsBelow svc
            surfaceOf svc lease c <* (regionsBelow svc >>= (`shouldBe` brought))
      surfaceBeside (column 0 0) `shouldReturn` Nothing
      replaced svc lease 1 (asking 0 [((0, 0, -1000), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceBeside (column 0 0) `shouldReturn` Just (-1000, "rock")
      replaced svc lease 2 (asking 1 [((0, 0, -1000), block "rock", Air)]) >>= (`shouldBe` Right (answer 2 2 True))
      surfaceBeside (column 0 0) `shouldReturn` Nothing
      -- a column of one ground cell: dug away, and a block placed under it across a gap
      surfaceBeside (column 1 0) `shouldReturn` Just (5, "dirt")
      replaced svc lease 3 (asking 2 [((1, 0, 5), block "dirt", Air)]) >>= (`shouldBe` Right (answer 3 3 True))
      surfaceBeside (column 1 0) `shouldReturn` Nothing
      replaced svc lease 4 (asking 3 [((1, 0, -100), Air, block "rock")]) >>= (`shouldBe` Right (answer 4 4 True))
      surfaceBeside (column 1 0) `shouldReturn` Just (-100, "rock")
      -- that answer staged, its demand given up, and overtaken before its host takes it by a block placed above the one it found
      host ← newHost False
      void (okOf (surfaceWith svc (hostEndpoint svc Nothing host) lease (column 1 0)))
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      replaced svc lease 5 (asking 4 [((1, 0, -50), Air, block "dirt")]) >>= (`shouldBe` Right (answer 5 5 True))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      let surfacesOf = \case Succeeded (ASurface found) → Just (surfaceRevision found, summary (surfaceTop found)); _ → Nothing
      map surfacesOf <$> settledOf host `shouldReturn` [Just (Revision 5, Just (-50, "dirt"))]
      settleChecks svc

-- | A cancelled read whose preparation is held, and a replacement overtaken while its analysis is on a worker.
heldAndOvertaken ∷ Spec
heldAndOvertaken = do
  it "keeps what a surface read with no demand holds, cancelled while it looks above its sky level or in the air below the lowest level, until its preparation ends" $ do
    -- both stated levels the lowest supported: held at its first look, above
    cancelledLooking (\given → given {genLowest = axisMinValue, genHighest = axisMinValue}) 5 0
    -- both 32 over air: held at its second look, below
    cancelledLooking (\given → given {genBelow = BelowAir, genLowest = 32, genHighest = 32}) (-1000) 1

  it "gives up the hand of a replacement a commit overtakes while its analysis is on a worker and its host withholds its outcome" $ do
    rig ← newRig
    storage ← H.newProbe
    -- the replacement's host is not yet eligible, so a later removal asking for no chunk takes the slot; once granted, it withholds
    -- the replacement's outcome from the publication of the removal's commit on, which overtakes it, before any outcome is announced
    first ← newHost False
    let withholds = Probe $ \case
          PointCommitted {} → atomically (writeTVar (hostEligible first) False)
          _ → pure ()
    withRigServicePort rig editConfig withholds (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      (_, other) ← openGenerated svc rig "other"
      -- the replacement's chunk and the other arena's loaded first and their reveal chains done, so that only requests in hand
      -- analyse them again
      void (readCell svc lease (tile 0 0 20))
      void (readKnowledge svc other knownTile)
      restIdle svc lease
      restIdle svc other
      void (okOf (replaceWith svc (hostEndpoint svc Nothing first) lease (op 1) (asking 0 [((0, 0, 20), block "dirt", block "rock")])))
      -- the removal held at its first write
      writes ← H.addGateOnce storage (\case OpWriteAt {} → True; _ → False)
      flip finally (H.openGate writes >> releaseSky rig (column 0 0)) $ do
        later ← newHost True
        void (okOf (removeWith svc (hostEndpoint svc Nothing later) lease (tile 0 0 (-3)) Nothing))
        H.awaitReached writes 1
        -- while that commit is held, the replacement takes the hand: its analysis held on its worker
        holdSky rig (column 0 0)
        grant first
        awaitSkyHeld rig (column 0 0)
        analysed svc `shouldReturn` [1]
        -- the removal commits and overtakes it
        H.openGate writes
        void (waitFor (readTVar (hostSettled later) >>= check . not . null))
        settledOf later `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
        -- its hand is given up: once its analysis reports, a knowledge read of the other arena takes the hand and answers
        releaseSky rig (column 0 0)
        void (bounded (readKnowledge svc other knownTile))
        restIdle svc other
        analysed svc `shouldReturn` [0]
        settledOf first `shouldReturn` []
        grant first
        void (waitFor (readTVar (hostSettled first) >>= check . not . null))
        settledOf first `shouldReturn` [Failed StaleView]
        settleChecks svc

-- | Knowledge of a closed solid, and the ground restored, read once settled.
settledKnowledge ∷ Spec
settledKnowledge = do
  it "answers a knowledge read of a solid built and closed in at the highest stated level as the kernel does, recording no defect" $ do
    rig ← newRig
    withRigService rig closedConfig $ \svc → do
      lease ← openOver svc rig "main" flatWorld
      forM_ (zip [1 ..] closing) $ \(n, edits) →
        replaced svc lease n (asking (fromIntegral n - 1) edits) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
      -- the first read loads what it asks for and reveals; the second is compared
      void (readKnowledge svc lease middle)
      restIdle svc lease
      known ← readKnowledge svc lease middle
      generated ← chunksGenerated rig
      referenceWith flatWorld [[CellReplacement (tileOf at) observed final | (at, observed, final) ← edits] | edits ← closing] generated [middle] `shouldReturn` [known]
      settleChecks svc

  it "answers the ground again where a solid placed at a column's sky level is replaced by air, and the region stays edited" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "dirt")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((0, 0, 40), block "dirt", Air)]) >>= (`shouldBe` Right (answer 2 2 True))
      cellValue <$> readCell svc lease (tile 0 0 40) `shouldReturn` Air
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (35, "dirt")
      edited ← okOf (editedIn svc lease [RegionCoord 0 0 1]) >>= await svc >>= expectSuccess
      regionEdited edited (RegionCoord 0 0 1) `shouldBe` Just True
      settleChecks svc

-- | Three cells of an arena opened to accept exact corner contents: what is admitted, committed, replayed and refused.
threeSettled ∷ Spec
threeSettled = do
  forM_ [("by its lease", False), ("by a host's endpoint", True)] $ \(path, hosted) →
    it ("commits a strike across three regions " <> path <> " at one revision with one receipt, which a snapshot held before it does not see and every region reads the same after leaving memory") $ do
      rig ← newRig
      withRigService rig threeConfig $ \svc → do
        lease ← openStrike svc rig
        restIdle svc lease
        ground ← cellsAt svc lease strikeAt
        ground `shouldBe` [granite 15, Air, Air]
        held ← withSnapshot svc lease strikeRegions $ \old → do
          answered ←
            if hosted
              then do
                host ← newHost True
                void (okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike)))
                void (waitFor (readTVar (hostSettled host) >>= check . not . null))
                settledOf host
              else (\r → [either id (Succeeded . AReplaced) r]) <$> replaced svc lease 1 (asking 0 strike)
          answered `shouldBe` [Succeeded (AReplaced (answer 1 1 True))]
          pure [snapshotCell old (tileOf at) | at ← strikeAt]
        held `shouldBe` Right (map Known ground)
        slotsOf svc lease `shouldReturn` Just (1, 0)
        contentOf svc lease `shouldReturn` Revision 1
        cellsAt svc lease strikeAt `shouldReturn` map leftBy strike
        forM_ strikeRegions $ (leaveMemory svc lease)
        found ← mapM (readCell svc lease . tileOf) strikeAt
        map cellValue found `shouldBe` map leftBy strike
        map cellRevision found `shouldBe` replicate 3 (Revision 1)
        edited ← okOf (editedIn svc lease strikeRegions) >>= await svc >>= expectSuccess
        map (regionEdited edited) strikeRegions `shouldBe` replicate 3 (Just True)
        settleChecks svc

  it "commits three cells of one segment beside its other cells, one of three with two left as they are, and three left as they are with a receipt at the same revision" $ do
    rig ← newRig
    withRigService rig threeConfig $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore (generator rig))
      let dirt = block "dirt"
      replaced svc lease 1 (asking 0 [((0, 0, 20), dirt, block "rock"), ((0, 0, 21), dirt, Air), ((0, 0, 23), dirt, fourCorners 1)]) >>= (`shouldBe` Right (answer 1 1 True))
      cellsAt svc lease [(0, 0, z) | z ← [19 .. 24]] `shouldReturn` [dirt, block "rock", Air, dirt, fourCorners 1, dirt]
      replaced svc lease 2 (asking 1 [((0, 0, 20), block "rock", block "rock"), ((0, 0, 23), fourCorners 1, fourCorners 2), ((0, 0, 24), dirt, dirt)]) >>= (`shouldBe` Right (answer 2 2 True))
      cellsAt svc lease [(0, 0, z) | z ← [19 .. 24]] `shouldReturn` [dirt, block "rock", Air, dirt, fourCorners 2, dirt]
      let same = [((0, 0, 20), block "rock", block "rock"), ((16, 0, 20), dirt, dirt), ((0, 0, 60), Air, Air)]
      replaced svc lease 3 (asking 2 same) >>= (`shouldBe` Right (answer 3 2 False))
      contentOf svc lease `shouldReturn` Revision 2
      replaced svc lease 3 (asking 2 (reverse same)) >>= (`shouldBe` Right (answer 3 2 False))
      -- cells above the stated levels ask for no chunk, and commit the same way
      replaced svc lease 4 (asking 2 [((x, 0, 200), Air, block "rock") | x ← [0, 16, 32]]) >>= (`shouldBe` Right (answer 4 3 True))
      cellsAt svc lease [(x, 0, 200) | x ← [0, 16, 32]] `shouldReturn` replicate 3 (block "rock")
      settleChecks svc

  it "answers a strike whose reply was lost again, asked in another order through another lease after a later edit, tells a third cell that differs by one fill, and gives its identity up once acknowledged" $ do
    rig ← newRig
    withRigService rig threeConfig $ \svc → do
      lease ← openStrike svc rig
      host ← newHost False
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike))
      -- in flight: the same request is told so, a different one that it is different, and its receipt cannot be given up
      refusedWith <$> replaceAt svc lease (op 1) (asking 0 strike) `shouldReturn` Just (RefusedBusy BusyReceipts)
      replaced svc lease 1 (asking 0 otherThird) >>= (`shouldBe` Left (Failed IdentityConflict))
      acknowledgeReceipt svc lease (op 1) `shouldReturn` Right NotSettled
      grant host
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      -- the reply goes unread
      atomically (retireSTM svc request)
      void (removeCell' svc lease (tile 0 0 0))
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      replaced svc attached 1 (asking 0 [strike !! 2, strike !! 0, strike !! 1]) >>= (`shouldBe` Right (answer 1 1 True))
      contentOf svc lease `shouldReturn` Revision 2
      replaced svc attached 1 (asking 0 otherThird) >>= (`shouldBe` Left (Failed IdentityConflict))
      replaced svc attached 1 (asking 0 (take 2 strike)) >>= (`shouldBe` Left (Failed IdentityConflict))
      acknowledgeReceipt svc attached (op 1) `shouldReturn` Right Acknowledged
      acknowledgeReceipt svc attached (op 1) `shouldReturn` Right NotRetained
      -- the identity is free, and names another request
      replaced svc lease 1 (asking 2 [(at, leftBy e, Air) | e@(at, _, _) ← strike]) >>= (`shouldBe` Right (answer 1 3 True))
      cellsAt svc lease strikeAt `shouldReturn` [Air, Air, Air]
      settleChecks svc

  it "refuses three cells an arena or a profile can never take before it says anything is busy, as the read-only query and the ceilings say, and leaves nothing behind" $ do
    let three = [((x, 0, 20), block "dirt", fourCorners 1) | x ← [0, 16, 32]]
        plain = [((x, 0, 20), block "dirt", block "rock") | x ← [0, 16, 32]]
        smaller = accepting (configOf ((generatedSpec 2 0) {specQueryRegions = 1, specExtentX = 16, specExtentY = 16, specChunkBytes = 122084}) (16 * 1024 * 1024))
        bank bytes = threeConfig {configRetainedBytes = bytes}
        opted rig svc = snd <$> openAccepting svc "main" (withMore (generator rig))
        unopted rig svc = snd <$> openGenerated svc rig "main"
        needsThree = "a replacement of three cells needs an arena over a function"
    forM_
      [ (threeConfig, unopted, plain, ReplacementCeilings 2 2, needsThree)
      , (smaller, opted, three, ReplacementCeilings 2 2, "EditTooLarge 3 2")
      , (bank (receiptTableBytes + 192 + receiptExtensionBytes - 1), opted, three, ReplacementCeilings 2 2, "EditTooLarge 3 2")
      ]
      $ \(config, open, asked, ceilings, why) → do
        rig ← newRig
        withRigService rig config $ \svc → do
          lease ← open rig svc
          atomically (inspectReplacementCeilingsSTM svc lease) `shouldReturn` Just ceilings
          let refused = \case Just (RefusedInvalid said) → why `Text.isInfixOf` said; _ → False
              refusedAlike n = do
                atomically (replacementRefusalSTM svc lease (op n) (asking 0 asked)) >>= (`shouldSatisfy` refused)
                refusedWith <$> replaceAt svc lease (op n) (asking 0 asked) >>= (`shouldSatisfy` refused)
          refusedAlike 1
          slotsOf svc lease `shouldReturn` Just (0, 0)
          censusRequests <$> atomically (inspectCensusSTM svc) >>= (`shouldSatisfy` null)
          chunkCalls rig `shouldReturn` []
          -- the same with no slot free: never a busy answer
          forM_ [1 .. toInteger receiptSlots] $ \n → replaced svc lease n (asking 0 [((0, 0, 60), Air, Air)]) >>= (`shouldBe` Right (answer n 0 False))
          refusedAlike 20
          slotsOf svc lease `shouldReturn` Just (receiptSlots, 0)
          -- and two of the three are taken as they always were
          acknowledgeReceipt svc lease (op 1) `shouldReturn` Right Acknowledged
          replaced svc lease 21 (asking 0 (take 2 asked)) >>= (`shouldBe` Right (answer 21 1 True))
          settleChecks svc
    recipe ← newRig
    withRigService recipe threeConfig $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openArena svc client "main" (SourceSpec ["soil"] [CornerLayerSpec Nothing (Just 40) "soil" 15] [])) >>= await svc >>= expectSuccess
      atomically (inspectReplacementCeilingsSTM svc lease) `shouldReturn` Just (ReplacementCeilings 2 0)
      refusedWith <$> replaceAt svc lease (op 1) (asking 0 [((x, 0, 60), Air, Air) | x ← [0, 1, 2]]) >>= (`shouldSatisfy` \case Just (RefusedInvalid said) → needsThree `Text.isInfixOf` said; _ → False)
      slotsOf svc lease `shouldReturn` Just (0, 0)
      settleChecks svc

  it "admits three cells where their record and the 56 bytes of their receipt fit beside what is held, answers for the record first, and keeps room to answer them again" $ do
    let three = [((x, 0, 20), block "dirt", fourCorners 1) | x ← [0, 16, 32]]
        table = receiptTableBytes
        -- beside a pair that waits for its host, whose record is 192
        boundary spare expected = do
          rig ← newRig
          withRigService rig threeConfig {configRetainedBytes = table + 192 + spare} $ \svc → do
            (_, lease) ← openAccepting svc "main" (withMore (generator rig))
            atomically (inspectReplacementCeilingsSTM svc lease) `shouldReturn` Just (ReplacementCeilings 3 3)
            host ← newHost False
            waiting ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 [((0, 0, 60), Air, Air)]))
            query ← atomically (replacementRefusalSTM svc lease (op 2) (asking 0 three))
            query `shouldSatisfy` expected
            -- its host withheld too, so that its slot is still reserved where the table is read
            own ← newHost False
            asked ← replaceWith svc (hostEndpoint svc Nothing own) lease (op 2) (asking 0 three)
            refusedWith asked `shouldBe` query
            slotsOf svc lease `shouldReturn` Just (case query of Nothing → (2, 2); Just _ → (1, 1))
            cancel svc waiting `shouldReturn` CancelWon
            forM_ asked $ \_ → grant own >> settlesAs own [Succeeded (AReplaced (answer 2 1 True))]
            settleChecks svc
        recordRefused = \case Just (RefusedBusy (BusyModel (BankFull StagingBank _ _ _))) → True; _ → False
    boundary 191 recordRefused
    boundary 192 (== Just (RefusedBusy BusyRetained))
    boundary 247 (== Just (RefusedBusy BusyRetained))
    boundary 248 (== Nothing)
    -- the least bank that takes three: they commit, are answered again, and hold the 56 until acknowledged, once
    rig ← newRig
    withRigService rig threeConfig {configRetainedBytes = table + 192 + receiptExtensionBytes} $ \svc → do
      (client, lease) ← openAccepting svc "main" (withMore (generator rig))
      let charged = fst <$> atomically (inspectRetainedChargesSTM svc)
      charged `shouldReturn` table
      replaced svc lease 1 (asking 0 three) >>= (`shouldBe` Right (answer 1 1 True))
      charged `shouldReturn` table + receiptExtensionBytes
      refusedWith <$> openGeneratedArena svc client "second" (generator rig) `shouldReturn` Just (RefusedBusy BusyRetained)
      replaced svc lease 1 (asking 0 three) >>= (`shouldBe` Right (answer 1 1 True))
      acknowledgeReceipt svc lease (op 1) `shouldReturn` Right Acknowledged
      charged `shouldReturn` table
      acknowledgeReceipt svc lease (op 1) `shouldReturn` Right NotRetained
      charged `shouldReturn` table
      settleChecks svc

  it "settles three cells whose third is not the cell observed, or whose ground cannot be generated, changing none of them" $ do
    rig ← newRig
    withRigService rig threeConfig $ \svc → do
      lease ← openStrike svc rig
      let wrong = take 2 strike <> [((15, 16, 1), gravel 15, Air)]
      replaced svc lease 1 (asking 0 wrong) >>= (`shouldBe` Left (Failed StaleView))
      setFault rig (RegionCoord 0 1 0) (Just Throws)
      -- the chunk the first request loaded leaves, so that the next asks the generator again
      leaveMemory svc lease (RegionCoord 0 1 0)
      replaced svc lease 2 (asking 0 strike) >>= (`shouldSatisfy` \case Left (Failed (Generator _)) → True; _ → False)
      slotsOf svc lease `shouldReturn` Just (0, 0)
      setFault rig (RegionCoord 0 1 0) Nothing
      cellsAt svc lease strikeAt `shouldReturn` [granite 15, Air, Air]
      contentOf svc lease `shouldReturn` Revision 0
      replaced svc lease 2 (asking 0 strike) >>= (`shouldBe` Right (answer 2 1 True))
      settleChecks svc

-- | Three cells whose private work is interrupted: held by its host between two steps, crossed by other work, cancelled, refused, failed
-- and closed.
threeInterrupted ∷ Spec
threeInterrupted = do
  it "keeps the chunks of three cells through eviction pressure between two of their steps, while another arena's request takes the hand, and then commits them, generating no chunk of theirs again" $ do
    rig ← newRig
    betweenSteps rig id $ \svc lease host _ → do
      (_, other) ← openGenerated svc rig "other"
      calls ← mapM (chunkCallsOf rig) strikeRegions
      cellsAt svc lease strikeAt `shouldReturn` [granite 15, Air, Air]
      analysed svc `shouldReturn` [0]
      void (readKnowledge svc other knownTile)
      -- a region the pressure would take before theirs, were theirs free to go: it was read after them
      void (readCell svc lease (tile 160 160 0))
      leaveMemory svc lease (RegionCoord 10 10 0)
      chunksHeld svc strikeRegions `shouldReturn` True
      inspectInvariants svc `shouldReturn` []
      grant host
      settlesAs host [Succeeded (AReplaced (answer 1 1 True))]
      mapM (chunkCallsOf rig) strikeRegions `shouldReturn` calls
      cellsAt svc lease strikeAt `shouldReturn` map leftBy strike
      settleChecks svc

  it "keeps the 56 bytes of three cells cancelled while they are staged until the owner is done with them, so another three are refused for them meanwhile and admitted after, under the same identity" $ do
    gate ← newDisarmedGate
    rig ← newRig
    -- one byte short of two triples, a record and an extension each
    withRigServiceUsing rig threeConfig {configRetainedBytes = receiptTableBytes + 2 * (192 + receiptExtensionBytes) - 1} (gatedProbe (\case PointStaging _ → True; _ → False) gate) $ \svc → (`finally` openGate gate) $ do
      lease ← openStrike svc rig
      let charged = fst <$> inspectRetainedChargesSTM svc
      armGate gate
      host ← newHost True
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike))
      bounded (awaitReached gate)
      cancel svc request `shouldReturn` CancelWon
      slotsOf svc lease `shouldReturn` Just (0, 0)
      refusedWith <$> replaceAt svc lease (op 1) (asking 0 strike) `shouldReturn` Just (RefusedBusy BusyRetained)
      atomically charged `shouldReturn` receiptTableBytes + 192 + receiptExtensionBytes
      atomically (usageSTM svc) `shouldReturn` []
      filter (\limit → limitRowCounted limit /= limitRowHeld limit) <$> inspectLimits svc `shouldReturn` []
      disarmGate gate
      openGate gate
      waitFor (charged >>= check . (== receiptTableBytes))
      replaced svc lease 1 (asking 0 strike) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "gives up three cells cancelled between two of their steps: no cell, revision or receipt is left, the chunk another edit asked for stays and the others may go, and a cancellation after the commit is too late" $ do
    rig ← newRig
    betweenSteps rig id $ \svc lease host request → do
      sharing ← newHost False
      void (okOf (removeWith svc (hostEndpoint svc Nothing sharing) lease (tile 0 0 0) Nothing))
      cancel svc request `shouldReturn` CancelWon
      settledOf host `shouldReturn` [Cancelled]
      slotsOf svc lease `shouldReturn` Just (0, 0)
      inspectInvariants svc `shouldReturn` []
      leaveMemory svc lease (RegionCoord 1 0 0)
      chunksHeld svc [RegionCoord 0 0 0] `shouldReturn` True
      cellsAt svc lease strikeAt `shouldReturn` [granite 15, Air, Air]
      contentOf svc lease `shouldReturn` Revision 0
      fst <$> atomically (inspectRetainedChargesSTM svc) `shouldReturn` receiptTableBytes + 160
      grant sharing
      settlesAs sharing [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
      late ← newHost True
      again ← okOf (replaceWith svc (hostEndpoint svc Nothing late) lease (op 1) (asking 1 strike))
      settlesAs late [Succeeded (AReplaced (answer 1 2 True))]
      cancel svc again `shouldReturn` AlreadySettled
      replaced svc lease 1 (asking 1 strike) >>= (`shouldBe` Right (answer 1 2 True))
      settleChecks svc

  it "keeps three cells' analysis charged on a delayed worker after they are cancelled, returns it when the worker reports, and takes the same three again" $ do
    rig ← newRig
    withRigService rig threeConfig $ \svc → (`finally` releaseSky rig (column 0 0)) $ do
      lease ← openStrike svc rig
      -- the chunks loaded and the reveal chain done with them, so that only the three in hand analyse them again
      void (cellsAt svc lease strikeAt)
      restIdle svc lease
      holdSky rig (column 0 0)
      host ← newHost True
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike))
      awaitSkyHeld rig (column 0 0)
      let consistent = do
            inspectInvariants svc `shouldReturn` []
            atomically (usageSTM svc) `shouldReturn` []
      consistent
      cancel svc request `shouldReturn` CancelWon
      slotsOf svc lease `shouldReturn` Just (0, 0)
      analysed svc `shouldReturn` [1]
      consistent
      releaseSky rig (column 0 0)
      restIdle svc lease
      analysed svc `shouldReturn` [0]
      consistent
      replaced svc lease 1 (asking 0 strike) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "settles one cell, two or three planned without the ground analysed for them as the service's own failure, records the defect and commits nothing" $
    forM_ [1, 2, 3] $ \width → do
      rig ← newRig
      host ← newHost True
      withRigServicePort rig threeConfig noProbe (\port → port {spGroundWithheld = pure True}) $ \svc → do
        lease ← openStrike svc rig
        request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 (take width strike)))
        awaitOwnerStopped svc
        settledOf host >>= (`shouldSatisfy` \case [Failed (HostFailure _)] → True; _ → False)
        inspectDefects svc >>= (`shouldSatisfy` \case OwnerDefect why : _ → "named a chunk it was not given" `Text.isInfixOf` why; _ → False)
        atomically (takeSTM svc request) `shouldReturn` TakeReleased

  it "settles three cells held between two of their steps stale once a later request of three commits, and commits them where the later one changes nothing" $
    forM_ [True, False] $ \changes → do
      rig ← newRig
      betweenSteps rig id $ \svc lease host _ → do
        let later = [((x, 48, 0), granite 15, if changes then Air else granite 15) | x ← [0, 16, 32]]
        replaced svc lease 2 (asking 0 later) >>= (`shouldBe` Right (answer 2 (if changes then 1 else 0) changes))
        grant host
        settlesAs host [if changes then Failed StaleView else Succeeded (AReplaced (answer 1 1 True))]
        slotsOf svc lease `shouldReturn` Just (if changes then (1, 0) else (2, 0))
        cellsAt svc lease strikeAt `shouldReturn` (if changes then [granite 15, Air, Air] else map leftBy strike)
        settleChecks svc

  it "closes an arena with the build of three cells live: the request is cancelled with its lease, and no page, chunk or byte of it is left" $ do
    rig ← newRig
    betweenSteps rig id $ \svc lease host _ → do
      -- a snapshot borrowed from it keeps the closed arena retiring, and of its receipts nothing
      kept ← withSnapshot svc lease [RegionCoord 0 0 0] $ \_ → do
        okOf (releaseLease svc lease)
        settlesAs host [Cancelled]
        waitDrain (inspectRetainedChargesSTM svc >>= \(total, borrowed) → check (total == sum (map snd borrowed)))
        atomically (inspectRetiringReceiptSlotsSTM svc) `shouldReturn` 0
        atomically (usageSTM svc) `shouldReturn` []
      kept `shouldBe` Right ()
      waitDrain (inspectRetainedChargesSTM svc >>= check . (== 0) . fst)
      waitDrain (backedAtRestSTM svc >>= check)
      waitDrain (inspectModelSTM svc >>= check . null . modelRegions)
      banksZero svc
      atomically (inspectStorageJobsSTM svc) `shouldReturn` 0
      settleChecks svc

  it "settles three cells whose backing has no room for a step with the storage full, changing nothing, and takes the same three once the arena has grown" $ do
    rig ← newRig
    full ← newTVarIO Nothing
    betweenSteps rig (\port → port {spBuildRefusal = readTVar full}) $ \svc lease host _ → do
      atomically (writeTVar full (Just (DiskFull 2 1 0)))
      grant host
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      settledOf host >>= (`shouldSatisfy` \case [Failed (StorageFailed (FaultFull _))] → True; _ → False)
      slotsOf svc lease `shouldReturn` Just (0, 0)
      cellsAt svc lease strikeAt `shouldReturn` [granite 15, Air, Air]
      atomically (writeTVar full Nothing)
      grownChanged <$> (okOf (growArena svc lease (128 * 1024 * 1024)) >>= await svc >>= expectSuccess) `shouldReturn` True
      replaced svc lease 1 (asking 0 strike) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "commits none of three cells when a write fails while their build is live, and takes them once the arena is retried" $ do
    rig ← newRig
    storage ← H.newProbe
    betweenSteps rig (\port → port {spSeam = H.seamFor storage}) $ \svc lease host _ → do
      restIdle svc lease
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      grant host
      void (waitFor (readTVar (hostSettled host) >>= check . not . null))
      settledOf host >>= (`shouldSatisfy` \case [Failed (StorageFailed _)] → True; _ → False)
      slotsOf svc lease `shouldReturn` Just (0, 0)
      contentOf svc lease `shouldReturn` Revision 0
      void (okOf (retryArena svc lease) >>= await svc >>= expectSuccess)
      cellsAt svc lease strikeAt `shouldReturn` [granite 15, Air, Air]
      replaced svc lease 1 (asking 0 strike) >>= (`shouldBe` Right (answer 1 1 True))
      settleChecks svc

  it "goes on revealing while three cells wait for a reader's release, whatever waits behind them, and commits them once it lets go" $ do
    rig ← newRig
    storage ← H.newProbe
    withRigServicePort rig threeConfig noProbe (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      lease ← openStrike svc rig
      replaced svc lease 1 (asking 0 strike) >>= (`shouldBe` Right (answer 1 1 True))
      restIdle svc lease
      firstRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate firstRead) $ do
        -- a read that keeps its version from here on: the pages the next commit replaces wait for it, and three more cells for them
        reading ← okOf (editedIn svc lease strikeRegions)
        H.awaitReached firstRead 1
        replaced svc lease 2 (asking 1 (row 40 Air)) >>= (`shouldBe` Right (answer 2 2 True))
        waiting ← newHost True
        void (okOf (replaceWith svc (hostEndpoint svc Nothing waiting) lease (op 3) (asking 2 (row 0 Air))))
        behind ← newHost True
        last' ← okOf (replaceWith svc (hostEndpoint svc Nothing behind) lease (op 4) (asking 2 (row 48 (granite 15))))
        -- each chunk read has a pocket the chain publishes, the second past both requests as the first was; the reads themselves settle
        -- in their turn, after the requests before them
        later ← forM [0, 16] $ \x → do
          void $ waitFor (stagedEditEffect svc last' >>= check . (== Just StagedUnchanged) >> heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery)
          published ← fmap viewStoreRevision <$> inspectArena svc lease
          asked ← okOf (cellAt svc lease (tile x 64 0))
          void (waitFor (inspectArenaSTM svc lease >>= check . (> published) . fmap viewStoreRevision))
          pure asked
        ((,) <$> settledOf waiting <*> settledOf behind) `shouldReturn` ([], [])
        H.openGate firstRead
        void (await svc reading >>= expectSuccess)
        settlesAs waiting [Succeeded (AReplaced (answer 3 3 True))]
        settlesAs behind [Failed StaleView]
        forM_ later $ \asked → (cellValue <$> (await svc asked >>= expectSuccess)) `shouldReturn` granite 15
      settleChecks svc

  it "lets the reveal chain publish past three staged cells once, holds what else it has until they commit, and goes on after them" $ do
    rig ← newRig
    storage ← H.newProbe
    host ← newHost False
    passes ← newTVarIO Unwatched
    -- on the owner's thread, as each publication commits: the first past the three makes their host eligible before the owner goes on
    let watches = Probe $ \case
          PointDiscoveryCommitted _ → atomically $ readTVar passes >>= \case
            Unwatched → pure ()
            Unpassed → writeTVar passes (Passed 0) >> writeTVar (hostEligible host) True
            Passed n → writeTVar passes (Passed (n + 1))
            Over n later → writeTVar passes (Over n (later + 1))
          PointCommitted {} → atomically (modifyTVar' passes (\case Passed n → Over n 0; other → other))
          _ → pure ()
        -- far enough apart that each is a piece of the chain's own, and each with a pocket it publishes
        pocketed = [0, 3, 6, 9]
    withRigServicePort rig threeConfig watches (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      lease ← openStrike svc rig
      void (cellsAt svc lease strikeAt)
      restIdle svc lease
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike))
      void (waitFor (stagedEditEffect svc request >>= check . (== Just StagedAdvances)))
      atomically (writeTVar passes Unpassed)
      -- nothing is published until every chunk is loaded, so the chain has the others left when it has passed the three
      firstWrite ← H.addGateOnce storage (\case OpWriteAt {} → True; _ → False)
      flip finally (H.openGate firstWrite) $ do
        reads' ← forM pocketed $ \x → okOf (cellAt svc lease (tile (16 * x) 64 0))
        waitFor (inspectModelSTM svc >>= \model → check (and [or [regionCoord i == RegionCoord (fromInteger x) 4 0 && regionChunkBytes i /= Nothing | i ← modelRegions model] | x ← pocketed]))
        H.awaitReached firstWrite 1
        H.openGate firstWrite
        settlesAs host [Succeeded (AReplaced (answer 1 1 True))]
        forM_ reads' $ \asked → (cellValue <$> (await svc asked >>= expectSuccess)) `shouldReturn` granite 15
      restIdle svc lease
      readTVarIO passes >>= (`shouldSatisfy` \case Over 0 later → later > 0; _ → False)
      settleChecks svc

-- | The discovery publications an example has seen since it began to watch.
data Passes
  = Unwatched
  | -- | None yet.
    Unpassed
  | -- | One, and this many after it, the watched edit not committed.
    Passed !Int
  | -- | As many again before the edit's commit, and this many after it.
    Over !Int !Int
  deriving stock (Eq, Show)

-- | A strike whose host stops being eligible once its first private step is published, handed over there: its build is live and its next step
-- waits for the host. The chunks of its regions are loaded.
betweenSteps ∷ Rig → (StoragePort → StoragePort) → (Service → ArenaLease → Host → Request → IO ()) → IO ()
betweenSteps rig adjust body = do
  host ← newHost False
  stepped ← newTVarIO False
  let withholds = Probe $ \case
        PointCheckpointed {} → atomically $ do
          already ← readTVar stepped
          unless already (writeTVar stepped True >> writeTVar (hostEligible host) False)
        _ → pure ()
  withRigServicePort rig threeConfig withholds adjust $ \svc → do
    lease ← openStrike svc rig
    void (cellsAt svc lease strikeAt)
    restIdle svc lease
    request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 strike))
    grant host
    void (waitFor (readTVar stepped >>= check))
    settledOf host `shouldReturn` []
    body svc lease host request

-- | Wait until a host has been told of an outcome, and compare all it has been told.
settlesAs ∷ Host → [Settlement] → IO ()
settlesAs host expected = do
  void (waitFor (readTVar (hostSettled host) >>= check . not . null))
  settledOf host `shouldReturn` expected

-- ---------------------------------------------------------------------------
-- Worlds and cells

-- | Granite up to level 1 in the columns of region @(0, 0)@ and up to level 0 elsewhere, open sky above: the ground of the strike. From
-- the region 4 north, up to level 2, with one hidden pocket of air at level 1 in each, open on its east face,
-- so that staging the chunk is published. From the region 20 east, 32 levels of granite
-- and gravel in turn, whose chunks are large: a few dozen fill the bank ('leaveMemory').
strikeWorld ∷ World
strikeWorld = World (\c → if axisValue (columnX c) >= 320 then 32 else if inFirst c then 2 else if axisValue (columnY c) >= 64 then 3 else 1) $ \(RegionCoord x y z) lx ly → case z of
  0 | x >= 20 → concat (replicate 16 [SolidStretch 1 Rock FullBlock, SolidStretch 1 Dirt FullBlock])
  0 | y >= 4 → if (lx, ly) == (15, 8) then [SolidStretch 1 Rock FullBlock, AirStretch 1, SolidStretch 1 Rock FullBlock] else [SolidStretch 3 Rock FullBlock]
  0 → [SolidStretch (if (x, y) == (0, 0) then 2 else 1) Rock FullBlock]
  _ → []
  where
    inFirst c = c `Set.member` Set.fromList [column i j | i ← [0 .. 15], j ← [0 .. 15]]

-- | One cell of the ground in each of the first three regions along a row north, replaced by this.
row ∷ Integer → Cell → [Edit]
row north final = [((x, north, 0), granite 15, final) | x ← [0, 16, 32]]

-- | An arena over it, opened to accept exact corner contents, of granite and gravel.
openStrike ∷ Service → Rig → IO ArenaLease
openStrike svc rig = snd <$> openAccepting svc "main" (generatorOver rig strikeWorld) {genMaterialName = \case Rock → "granite"; Dirt → "gravel"}

granite, gravel ∷ Int → Cell
granite = solid "granite"
gravel = solid "gravel"

-- | One corner struck off a granite cell where three regions meet, and gravel in the open cells of the two beside it.
strike ∷ [Edit]
strike = [((15, 15, 1), granite 15, granite 14), ((16, 15, 1), Air, gravel 8), ((15, 16, 1), Air, chip 1)]

-- | The same with one more sixteenth of gravel in the third.
otherThird ∷ [Edit]
otherThird = take 2 strike <> [((15, 16, 1), Air, chip 2)]

-- | A corner of gravel, filled this far.
chip ∷ Int → Cell
chip fill = either (error . show) id (mkMaterialId "gravel" >>= \m → either (error . show) Right (mkCornerCell [(NorthEast, m, PartialCorner fill)]))

leftBy ∷ Edit → Cell
leftBy (_, _, left) = left

strikeAt ∷ [(Integer, Integer, Integer)]
strikeAt = [at | (at, _, _) ← strike]

strikeRegions ∷ [RegionCoord]
strikeRegions = [RegionCoord 0 0 0, RegionCoord 1 0 0, RegionCoord 0 1 0]

-- | Rock to level 40 under a sky at level 40, but for the column @(0, 0)@: a shaft of air from level 30 up, whose one way out is
-- its cell at level 39.
shaftWorld ∷ World
shaftWorld = World (const 40) $ \(RegionCoord x y z) lx ly → case z of
  0 | (x, y, lx, ly) == (0, 0, 0, 0) → [SolidStretch 30 Rock FullBlock]
  0 → [SolidStretch 32 Rock FullBlock]
  1 | (x, y, lx, ly) == (0, 0, 0, 0) → []
  1 → [SolidStretch 8 Rock FullBlock]
  _ → []

-- | Rock up to the highest stated level, 128, which is every column's sky level.
flatWorld ∷ World
flatWorld = World (const 128) (\_ _ _ → [SolidStretch 32 Rock FullBlock])

-- | A cell at the highest stated level of 'flatWorld', over its ground.
middle ∷ TileCoord
middle = tile 5 5 128

-- | Solids placed at 'middle', on its four sides and on top of it, two to a replacement.
closing ∷ [[Edit]]
closing =
  [ [((5, 5, 128), Air, block "rock"), ((4, 5, 128), Air, block "rock")]
  , [((6, 5, 128), Air, block "rock"), ((5, 4, 128), Air, block "rock")]
  , [((5, 6, 128), Air, block "rock"), ((5, 5, 129), Air, block "rock")]
  ]

-- ---------------------------------------------------------------------------
-- Limits and readings

-- | Limits three cells fit with their chunks, set aside for an arena opened to accept exact corner contents: queries and holds of up to four
-- regions, whole regions in the extent, and a resident bank that far chunks can fill.
threeConfig ∷ Config
threeConfig = accepting (configOf ((generatedSpec 2 0) {specQueryRegions = 4, specHoldRegions = 4, specExtentX = 16, specExtentY = 16}) 5000000)

cellsAt ∷ Service → ArenaLease → [(Integer, Integer, Integer)] → IO [Cell]
cellsAt svc lease = mapM (fmap cellValue . readCell svc lease . tileOf)

slotsOf ∷ Service → ArenaLease → IO (Maybe (Int, Int))
slotsOf svc lease = atomically (inspectReceiptsSTM svc lease)

contentOf ∷ Service → ArenaLease → IO Revision
contentOf svc lease = statusContentRevision <$> atomically (heldStatusSTM svc lease)

-- | Whether the first arena holds the packed chunk of every one of these regions.
chunksHeld ∷ Service → [RegionCoord] → IO Bool
chunksHeld svc regions = do
  held ← modelRegions <$> inspectModel svc
  pure (and [or [regionChunkBytes i /= Nothing | i ← held, regionCoord i == r, regionArena i == ArenaId 0] | r ← regions])

-- | The rig's limits ('generatedSpec') with an extent of whole regions, which the cells around 'middle' lie in, over a resident bank
-- that holds every chunk the example loads.
closedConfig ∷ Config
closedConfig = configOf ((generatedSpec 2 0) {specExtentX = 16, specExtentY = 16}) (16 * 1024 * 1024)

-- | An arena over a generator: the built-by-hand and restored examples state the lowest level 32, so that a surface read's demand,
-- from the level under it to the sky level, is two regions, as the rig's queries are ('smallConfig').
openSpec ∷ Service → GeneratorSpec Mat → IO ArenaLease
openSpec svc given = do
  client ← okOf (registerClient svc)
  okOf (openGeneratedArena svc client "main" given) >>= await svc >>= expectSuccess

-- | A surface read cancelled while it is held in a look, over a generator that gives it an empty demand, so that it holds no model
-- record, only its command slot and record charge: the level a solid was placed at, and how many looks go by before the one held.
cancelledLooking ∷ (GeneratorSpec Mat → GeneratorSpec Mat) → Integer → Int → IO ()
cancelledLooking over level passed = do
  rig ← newRig
  gate ← newGate
  -- the looks let by before one is held; 'Nothing' lets every one by
  passing ← newTVarIO Nothing
  let Probe hold = gatedProbe (const True) gate
      looks = Probe $ \point → case point of
        PointCaptured {} → do
          held ← atomically (stateTVar passing (\case Just 0 → (True, Nothing); left → (False, subtract 1 <$> left)))
          when held (hold point)
        _ → pure ()
  withRigServiceUsing rig smallConfig looks $ \svc → (`finally` openGate gate) $ do
    lease ← openSpec svc (over (generator rig))
    replaced svc lease 1 (asking 0 [((0, 0, level), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
    restIdle svc lease
    let held = (\rows → [(limitRowName r, limitRowCounted r) | r ← rows, limitRowName r `elem` ["command slots", "retained bank"]]) <$> inspectLimits svc
    idle ← held
    atomically (writeTVar passing (Just passed))
    surface ← okOf (surfaceAt svc lease (column 0 0))
    -- held in its look's preparation
    awaitReached gate
    inspectInvariants svc `shouldReturn` []
    reading ← held
    reading `shouldNotBe` idle
    cancel svc (pendingRequest surface) `shouldReturn` CancelWon
    inspectInvariants svc `shouldReturn` []
    held `shouldReturn` reading
    -- its preparation ends: what it held goes at the owner's safe point
    openGate gate
    restIdle svc lease
    held `shouldReturn` idle
    settleChecks svc

-- | No ground, every column's sky at the lowest stated level, 0, but for the column @(1, 0)@: one cell of dirt at level 5, its sky
-- just above it.
thinWorld ∷ World
thinWorld = World (\c → if c == column 1 0 then 6 else 0) $ \r lx ly →
  if (r, lx, ly) == (RegionCoord 0 0 0, 1, 0) then [AirStretch 5, SolidStretch 1 Dirt FullBlock] else []

-- | The regions below level 0 in the model.
regionsBelow ∷ Service → IO (Set.Set RegionCoord)
regionsBelow svc = Set.fromList . filter (\(RegionCoord _ _ rz) → rz < 0) . map regionCoord . modelRegions <$> inspectModel svc

-- | What the built-by-hand example reads: the cells it placed, the built column's levels 34 to 43, and the surfaces of both columns.
built ∷ Service → ArenaLease → IO ([Cell], [(Integer, Integer, Maybe String)], [Maybe (Integer, String)])
built svc lease = do
  cells ← mapM (fmap cellValue . readCell svc lease) [tile 0 0 40, tile 0 0 41, tile 1 0 128]
  runs ← runsOf <$> readColumn svc lease (column 0 0) (range 34 44)
  surfaces ← mapM (surfaceOf svc lease) [column 0 0, column 1 0]
  pure (cells, runs, surfaces)
