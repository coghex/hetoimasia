-- | An arena over the game's generator: its open, its reads and the loads they need, generation on the service's workers, chunks
-- dropped and generated again, the typed failures, and the workers' lifecycle. Over the labelled generator of
-- "Test.TerrainRuntime.FunctionArena.Rig"; the examples assert outcomes and the model's figures, never order or timing.
module Test.TerrainRuntime.FunctionArena (spec) where

import Control.Concurrent (killThread)
import Control.Concurrent.MVar (isEmptyMVar, newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.STM
import Control.Exception (AsyncException (ThreadKilled), SomeException, finally, throwIO, try)
import Control.Monad (forM_, void, when)
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word64)
import Hetoimasia.Foundation.Worker (awaitCompletion, requestCancel)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord, mkLocalCoord)
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThreadOpening)
import qualified Data.Set as Set
import Control.DeepSeq (NFData (..))
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), ZRange, mkMaterialId, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Generated (ChunkFailure (..), GeneratedError (..), GeneratorSpec (..))
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Residency (ArenaId (..), JobInfo (..), JobPhase (..), Ledger (..), RegionDemand (..), RegionInfo (..), Revision (..), allBanks, bankLedger, coverageSubset, coverageTile, modelInterests, modelJobs, modelRegions, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Source (SourceError (..), SourceLimits (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.Usage (usageDisagreements)

spec ∷ Spec
spec = describe "A function arena" $ do
  opening
  reading
  dropping
  failing
  sharing
  lifecycle
  notYet

-- ---------------------------------------------------------------------------
-- The open

opening ∷ Spec
opening = do
  it "opens with a lease and calls neither function; a refused or throwing specification settles typed and claims no name; the definition bytes are counted as a recipe's" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      _ ← okOf (openGeneratedArena svc client "main" (generator rig)) >>= await svc >>= expectSuccess
      chunkCalls rig `shouldReturn` []
      skyCalls rig `shouldReturn` []
      -- 4,096 materials: refused, and the name is free
      okOf (openGeneratedArena svc client "many" (manySpec rig)) >>= await svc >>= (`shouldBe` Left (Failed (Generator (SpecificationRefused (GeneratedTooManyMaterials 4095))))) . void'
      _ ← okOf (openGeneratedArena svc client "many" (generator rig)) >>= await svc >>= expectSuccess
      -- a mapping that throws: typed, and the name is free
      okOf (openGeneratedArena svc client "thrown" (throwingNames rig)) >>= await svc >>= (`shouldBe` Left (Failed (Generator SpecificationThrew))) . void'
      _ ← okOf (openGeneratedArena svc client "thrown" (generator rig)) >>= await svc >>= expectSuccess
      -- the throw wins over inverted levels, and an invalid specification over a name in use
      okOf (openGeneratedArena svc client "main" (throwingNames rig) {genLowest = 200}) >>= await svc >>= (`shouldBe` Left (Failed (Generator SpecificationThrew))) . void'
      settleChecks svc
    -- the header, two materials' records and the identifiers "rock" and "dirt"
    let count = 64 + 2 * 16 + 4 + 4
    withRigService rig defaultConfig {configSourceLimits = (configSourceLimits defaultConfig) {limitDefinitionBytes = count}} $ \svc → do
      client ← okOf (registerClient svc)
      void (okOf (openGeneratedArena svc client "exact" (generator rig)) >>= await svc >>= expectSuccess)
    withRigService rig defaultConfig {configSourceLimits = (configSourceLimits defaultConfig) {limitDefinitionBytes = count - 1}} $ \svc → do
      client ← okOf (registerClient svc)
      okOf (openGeneratedArena svc client "over" (generator rig)) >>= await svc >>= (`shouldBe` Left (Failed (Definition (DefinitionTooLarge (toInteger count) (count - 1))))) . void'
      okOf (attachArena svc client "over") >>= await svc >>= (`shouldBe` Left (Failed NotFound)) . void'

  it "is refused before admission when the chunk figure is zero, where a recipe arena opens and reads" $ do
    rig ← newRig
    withRigService rig (configWith id) $ \svc → do
      (_, lease) ← openMain svc "recipe"
      void (readCell svc lease (tile 0 0 0))
      client ← okOf (registerClient svc)
      refusedWith <$> openGeneratedArena svc client "generated" (generator rig) >>= (`shouldSatisfy` isInvalid)
      chunkCalls rig `shouldReturn` []

  it "records no call on a generation worker in a service that opens only a recipe arena" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openMain svc "recipe"
      void (readCell svc lease (tile 0 0 0))
      readTVarIO (rigCalls rig) `shouldReturn` []

-- ---------------------------------------------------------------------------
-- Reads

reading ∷ Spec
reading = do
  it "answers a cell from its region's chunk, generated on a worker; a cell at the sky level calls no chunk, and one outside the stated levels calls nothing" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      materialOf . cellValue <$> readCell svc lease (tile 1 2 12) `shouldReturn` expectedCell 1 2 12
      chunkCalls rig `shouldReturn` [region 0 0 0]
      workers ← workerThreads rig
      calls ← readTVarIO (rigCalls rig)
      [t | ChunkCall _ t ← calls, not (Set.member t workers)] `shouldBe` []
      -- at its column's sky level (x = 1: 41): air, and no chunk
      materialOf . cellValue <$> readCell svc lease (tile 1 2 41) `shouldReturn` Nothing
      chunkCalls rig `shouldReturn` [region 0 0 0]
      -- below the lowest level and at the highest, over a sky-level function that throws: no call of either
      atomically (writeTVar (rigSkyAll rig) True)
      callsBefore ← length <$> readTVarIO (rigCalls rig)
      materialOf . cellValue <$> readCell svc lease (tile 3 3 (-5)) `shouldReturn` Just "rock"
      materialOf . cellValue <$> readCell svc lease (tile 3 3 128) `shouldReturn` Nothing
      length <$> readTVarIO (rigCalls rig) `shouldReturn` callsBefore
      -- a range over the limit is refused before the function is called
      refusedWith <$> columnAt svc lease (column 3 3) (range 0 8193) >>= (`shouldSatisfy` isInvalid)
      length <$> readTVarIO (rigCalls rig) `shouldReturn` callsBefore
      noSkyOnOwner rig
      settleChecks svc

  it "answers a column across chunks, asking none above the sky level; the largest column read; returned-run limits as the kernel answers them" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      runsOf <$> readColumn svc lease (column 2 0) (range (-4) 100) `shouldReturn` expectedRuns 2 0 (-4) 100
      Set.fromList <$> chunkCalls rig `shouldReturn` Set.fromList [region 0 0 0, region 0 0 1]
      settleChecks svc
    -- the largest range under the default limits, starting one level into a chunk and wholly below the sky: it generates every
    -- one of the 257 chunks it meets
    rigT ← newRig
    withRigService rigT defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      tall ← okOf (openGeneratedArena svc client "tall" ((generator rigT) {genHighest = 8193, genSkyLevel = \_ → 8193})) >>= await svc >>= expectSuccess
      runsOf <$> readColumn svc tall (column 5 5) (range 1 8193) `shouldReturn` expectedRuns 5 5 1 8193
      Set.fromList <$> chunkCalls rigT `shouldReturn` Set.fromList [region 0 0 z | z ← [0 .. 256]]
      settleChecks svc
    let oneRun = defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitReturnedRuns = 1}}
    rig1 ← newRig
    withRigService rig1 oneRun $ \svc → do
      (_, lease) ← openGenerated svc rig1 "main"
      settledColumn svc lease (column 0 0) (range 0 64) >>= (`shouldSatisfy` isTooLarge)
      setFault rig1 (region 0 1 1) (Just SolidAbove)
      settledColumn svc lease (column 0 16) (range 0 64) >>= (`shouldBe` Left (Failed (Generator (ChunkRefused (region 0 1 1) (SolidAboveSky (column 0 16))))))
      noSkyOnOwner rig1
    let noRuns = defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitReturnedRuns = 0}}
    rig0 ← newRig
    withRigService rig0 noRuns $ \svc → do
      (_, lease) ← openGenerated svc rig0 "main"
      atomically (writeTVar (rigSkyAll rig0) True)
      settledColumn svc lease (column 0 0) (range (-10) 20) >>= (`shouldSatisfy` isTooLarge)
      skyCalls rig0 `shouldReturn` []
      -- it loaded nothing: no level of the read, its stated ones included, became resident
      modelRegions <$> inspectModel svc `shouldReturn` []

-- ---------------------------------------------------------------------------
-- Dropping and generating again

dropping ∷ Spec
dropping = do
  it "keeps the resident bank within its limit as reads over more regions than fit drop chunks, and generates a dropped chunk again" $ do
    rig ← newRig
    withRigService rig (generatedConfig 1 (smallestResident 1)) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      forM_ [0 .. 19] $ \i → do
        materialOf . cellValue <$> readCellPatient svc lease (tile (16 * i) 0 12) `shouldReturn` expectedCell (16 * i) 0 12
        residentWithinLimit svc
        inspectInvariants svc >>= (`shouldBe` [])
      materialOf . cellValue <$> readCellPatient svc lease (tile 0 0 12) `shouldReturn` expectedCell 0 0 12
      chunkCallsOf rig (region 0 0 0) `shouldReturn` 2
      settleChecks svc

  it "drops a chunk alone and keeps its region's detail; the cell at the sky level above the detail reads no chunk; a read that needs the chunk generates it again" $ do
    rig ← newRig
    withChunkDroppedAlone rig 1 noProbe $ \svc lease → do
      kept ← droppedInfo svc
      regionChunkBytes kept `shouldBe` Nothing
      (regionBytes kept > 0) `shouldBe` True
      inspectInvariants svc >>= (`shouldBe` [])
      calls ← chunkCallsOf rig droppedRegion
      materialOf . cellValue <$> readCellPatient svc lease (tile 0 0 40) `shouldReturn` Nothing
      chunkCallsOf rig droppedRegion `shouldReturn` calls
      merged ← droppedInfo svc
      coverageSubset (regionCoverage kept) (regionCoverage merged) `shouldBe` True
      runsOf <$> readColumn svc lease droppedColumn (range 32 42) `shouldReturn` expectedRuns 0 0 32 42
      chunkCallsOf rig droppedRegion `shouldReturn` calls + 1
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Failures

failing ∷ Spec
failing = do
  it "fails a read whose chunk is refused or whose chunk function throws, naming the region; the arena stays readable and the owner running" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      setFault rig (region 0 0 1) (Just SolidAbove)
      settledCell svc lease (tile 0 0 35) >>= (`shouldBe` Left (Failed (Generator (ChunkRefused (region 0 0 1) (SolidAboveSky (column 0 0))))))
      materialOf . cellValue <$> readCell svc lease (tile 16 0 12) `shouldReturn` expectedCell 16 0 12
      setFault rig (region 2 0 0) (Just Throws)
      settledCell svc lease (tile 32 0 12) >>= (`shouldBe` Left (Failed (Generator (ChunkThrew (region 2 0 0)))))
      materialOf . cellValue <$> readCell svc lease (tile 48 0 12) `shouldReturn` expectedCell 48 0 12
      settleChecks svc

  it "under one load-job slot fails the read whose job took a failed call, and the reads that waited on another job answer; under two, both jobs that shared it fail" $ do
    rig ← newRig
    withChunkDroppedAlone rig 1 noProbe $ \svc lease → do
      setFault rig droppedRegion (Just ThrowsOnce)
      holdChunk rig droppedRegion
      a ← okOf (cellAt svc lease (tile 1 0 33))
      awaitChunkHeld rig droppedRegion
      b ← okOf (cellAt svc lease (tile 1 0 35))
      c ← okOf (cellAt svc lease (tile 0 0 33))
      runningOf svc droppedRegion `shouldReturn` 1
      releaseChunk rig droppedRegion
      void' <$> await svc a `shouldReturn` Left (Failed (Generator (ChunkThrew droppedRegion)))
      materialOf . cellValue <$> (await svc b >>= expectSuccess) `shouldReturn` expectedCell 1 0 35
      materialOf . cellValue <$> (await svc c >>= expectSuccess) `shouldReturn` expectedCell 0 0 33
      settleChecks svc
    rig2 ← newRig
    withChunkDroppedAlone rig2 2 noProbe $ \svc lease → do
      setFault rig2 droppedRegion (Just ThrowsOnce)
      holdChunk rig2 droppedRegion
      a ← okOf (cellAt svc lease (tile 1 0 33))
      b ← okOf (cellAt svc lease (tile 1 0 35))
      awaitChunkHeld rig2 droppedRegion
      waitFor (runningJobsSTM svc droppedRegion >>= check . (== 2))
      releaseChunk rig2 droppedRegion
      void' <$> await svc a `shouldReturn` Left (Failed (Generator (ChunkThrew droppedRegion)))
      void' <$> await svc b `shouldReturn` Left (Failed (Generator (ChunkThrew droppedRegion)))
      settleChecks svc

  it "fails a read whose own column's sky level throws, creating nothing; a sky level that throws or is outside the levels for another column fails the chunk" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      setSkyFault rig (column 3 3) (Just SkyThrows)
      held0 ← footprint svc
      settledCell svc lease (tile 3 3 12) >>= (`shouldBe` Left (Failed (Generator (ColumnSkyFailed (column 3 3)))))
      footprint svc `shouldReturn` held0
      chunkCalls rig `shouldReturn` []
      settledCell svc lease (tile 4 4 12) >>= (`shouldBe` Left (Failed (Generator (ChunkThrew (region 0 0 0)))))
      setSkyFault rig (column 20 3) (Just SkyOutside)
      settledCell svc lease (tile 21 3 12) >>= (`shouldBe` Left (Failed (Generator (ChunkRefused (region 1 0 0) (SkyOutsideLevels (column 20 3))))))
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Generation alongside other work

sharing ∷ Spec
sharing = do
  it "answers a read that needs another chunk, and one that needs no chunk, while a call is held under two workers; everything settles once it is let go" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      -- the other reads are of a second arena: the reads of one arena are answered in the order they were admitted
      (_, other) ← openGenerated svc rig "other"
      holdChunk rig (region 0 0 0)
      held ← okOf (cellAt svc lease (tile 0 0 12))
      awaitChunkHeld rig (region 0 0 0)
      materialOf . cellValue <$> readCell svc other (tile 16 0 12) `shouldReturn` expectedCell 16 0 12
      materialOf . cellValue <$> readCell svc other (tile 0 0 50) `shouldReturn` Nothing
      releaseChunk rig (region 0 0 0)
      materialOf . cellValue <$> (await svc held >>= expectSuccess) `shouldReturn` expectedCell 0 0 12
      settleChecks svc

  it "shares one call among the reads that need its chunk: a cancelled one leaves the other its answer, a read dispatched after the chunk was taken and before it is held takes it too, and a second job is charged its grant less the returned chunk reservation" $ do
    rig ← newRig
    gate ← newDisarmedGate
    let taken = \case
          PointChunkTaken _ r → r == region 0 0 0
          _ → False
    withRigServiceUsing rig defaultConfig (gatedProbe taken gate) $ \svc → flip finally (openGate gate) $ do
      (_, lease) ← openGenerated svc rig "main"
      holdChunk rig (region 0 0 0)
      first ← okOf (cellAt svc lease (tile 0 0 12))
      second ← okOf (cellAt svc lease (tile 1 0 12))
      awaitChunkHeld rig (region 0 0 0)
      waitFor (runningJobsSTM svc (region 0 0 0) >>= check . (== 2))
      void (cancelPending svc first)
      armGate gate
      releaseChunk rig (region 0 0 0)
      awaitReached gate
      third ← okOf (cellAt svc lease (tile 2 0 12))
      openGate gate
      materialOf . cellValue <$> (await svc second >>= expectSuccess) `shouldReturn` expectedCell 1 0 12
      materialOf . cellValue <$> (await svc third >>= expectSuccess) `shouldReturn` expectedCell 2 0 12
      chunkCallsOf rig (region 0 0 0) `shouldReturn` 1
      settleChecks svc
    rig2 ← newRig
    gate2 ← newGate
    (probe, arm) ← heldAtSecond (\case PointLoadGathered _ r _ _ → r == droppedRegion; _ → False) gate2
    withChunkDroppedAlone rig2 2 probe $ \svc lease → flip finally (openGate gate2) $ do
      holdChunk rig2 droppedRegion
      first ← okOf (cellAt svc lease (tile 1 0 33))
      second ← okOf (cellAt svc lease (tile 1 0 35))
      awaitChunkHeld rig2 droppedRegion
      waitFor (runningJobsSTM svc droppedRegion >>= check . (== 2))
      reserved ← jobsOf svc droppedRegion
      map jobChunkReserved reserved `shouldBe` [toEnum (fromInteger chunkFigure), toEnum (fromInteger chunkFigure)]
      arm
      releaseChunk rig2 droppedRegion
      awaitReached gate2
      [outstanding] ← jobsOf svc droppedRegion
      jobChunkReserved outstanding `shouldBe` 0
      [jobActive j + jobDeferred j - jobChunkReserved j | j ← reserved, jobId j == jobId outstanding] `shouldBe` [jobActive outstanding + jobDeferred outstanding]
      inspectInvariants svc >>= (`shouldBe` [])
      -- what the service holds for the outstanding job is what the model charges it, read in one transaction
      atomically ((,) <$> inspectCensusSTM svc <*> inspectModelSTM svc) >>= (`shouldBe` []) . uncurry usageDisagreements
      openGate gate2
      materialOf . cellValue <$> (await svc first >>= expectSuccess) `shouldReturn` expectedCell 1 0 33
      materialOf . cellValue <$> (await svc second >>= expectSuccess) `shouldReturn` expectedCell 1 0 35
      settleChecks svc

  it "returns a read's credits when it is cancelled while its call is held, keeping nothing of the chunk; a read admitted meanwhile answers from the call's chunk; a resident cell's read answers when the read that started the call is cancelled" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      held0 ← footprint svc
      holdChunk rig (region 0 0 0)
      alone ← okOf (cellAt svc lease (tile 0 0 12))
      awaitChunkHeld rig (region 0 0 0)
      void (cancelPending svc alone)
      releaseChunk rig (region 0 0 0)
      waitFor (inspectModelSTM svc >>= check . null . modelJobs)
      footprint svc `shouldReturn` held0
      chunked ← (\m → [regionChunkBytes i | i ← modelRegions m, regionCoord i == region 0 0 0, isJust (regionChunkBytes i)]) <$> inspectModel svc
      chunked `shouldBe` []
      settleChecks svc
      holdChunk rig (region 1 0 0)
      cancelled ← okOf (cellAt svc lease (tile 16 0 12))
      awaitChunkHeld rig (region 1 0 0)
      void (cancelPending svc cancelled)
      joined ← okOf (cellAt svc lease (tile 17 0 12))
      waitFor (runningJobsSTM svc (region 1 0 0) >>= check . (>= 1))
      releaseChunk rig (region 1 0 0)
      materialOf . cellValue <$> (await svc joined >>= expectSuccess) `shouldReturn` expectedCell 17 0 12
      chunkCallsOf rig (region 1 0 0) `shouldReturn` 1
      settleChecks svc
    rig2 ← newRig
    withChunkDroppedAlone rig2 2 noProbe $ \svc lease → do
      holdChunk rig2 droppedRegion
      starter ← okOf (cellAt svc lease (tile 1 0 33))
      awaitChunkHeld rig2 droppedRegion
      resident ← okOf (cellAt svc lease (tile 0 0 33))
      void (cancelPending svc starter)
      releaseChunk rig2 droppedRegion
      materialOf . cellValue <$> (await svc resident >>= expectSuccess) `shouldReturn` expectedCell 0 0 33
      materialOf . cellValue <$> readCellPatient svc lease (tile 1 0 33) `shouldReturn` expectedCell 1 0 33
      noSkyOnOwner rig2
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Lifecycle

lifecycle ∷ Spec
lifecycle = do
  it "ends a scope whose end begins while a call is held once the call is let go, and one with no call in flight; every bank is zero after each" $ do
    rig ← newRig
    rec ← recordingSupervisor
    box ← newEmptyMVar
    ended ← newEmptyMVar
    boundary ← newEmptyMVar
    let scope = do
          outcome ← try @SomeException $ withSupervisedServiceAt rec defaultConfig (rigProbe rig noProbe) (const (workersEnded rec >>= putMVar boundary)) $ \svc → do
            (_, lease) ← openGenerated svc rig "main"
            _ ← okOf (cellAt svc lease (tile 0 0 12))
            awaitChunkHeld rig (region 0 0 0)
            putMVar box svc
            pure svc
          putMVar ended outcome
    -- held before the helper starts, so the release's opening always finds the hold and nothing can install it after
    holdChunk rig (region 0 0 0)
    withOwnedThreadOpening (releaseChunk rig (region 0 0 0)) scope $ \_ _ → do
      svc ← bounded (readMVar box)
      bounded (awaitClosed svc)
      -- the service's scope stays pending while the worker is held, and its own end joins every worker it started
      isEmptyMVar boundary `shouldReturn` True
      releaseChunk rig (region 0 0 0)
      bounded (readMVar boundary) `shouldReturn` True
      bounded (readMVar ended) >>= either throwIO banksZero
    rig' ← newRig
    withRigService rig' defaultConfig (\svc → openGenerated svc rig' "main" >> pure svc) >>= banksZero

  it "ends the scope and closes without waiting for a caller's held sky-level call, which is then refused closed and creates nothing; a cancelled caller gets its cancellation" $ do
    rig ← newRig
    rec ← recordingSupervisor
    outcome ← newEmptyMVar
    -- the caller outlives the service's scope, so its thread is owned outside it and given the lease once it is open
    handoff ← newEmptyMVar
    let refused = do
          (svc, lease) ← readMVar handoff
          try @SomeException (refusedWith <$> cellAt svc lease (tile 0 0 12)) >>= putMVar outcome
    withOwnedThreadOpening (releaseSky rig (column 0 0)) refused $ \_ _ → do
      svc ← withSupervisedService rec defaultConfig (rigProbe rig noProbe) $ \svc → do
        (_, lease) ← openGenerated svc rig "main"
        holdSky rig (column 0 0)
        putMVar handoff (svc, lease)
        awaitSkyHeld rig (column 0 0)
        pure svc
      releaseSky rig (column 0 0)
      bounded (readMVar outcome) >>= \case
        Right (Just RefusedClosed) → pure ()
        other → expectationFailure ("expected a refusal for a closed service, got " <> show other)
      footprintCounts svc `shouldReturn` (0, 0, 0)
      banksZero svc
    rig' ← newRig
    withRigService rig' defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig' "main"
      held0 ← footprint svc
      holdSky rig' (column 0 0)
      cancelled ← newEmptyMVar
      let call = try @SomeException (cellAt svc lease (tile 0 0 12)) >>= putMVar cancelled . either (Just . show) (const Nothing)
      withOwnedThreadOpening (releaseSky rig' (column 0 0)) call $ \caller _ → do
        awaitSkyHeld rig' (column 0 0)
        killThread caller
        bounded (readMVar cancelled) `shouldReturn` Just (show ThreadKilled)
      releaseSky rig' (column 0 0)
      footprint svc `shouldReturn` held0
      materialOf . cellValue <$> readCell svc lease (tile 0 0 12) `shouldReturn` expectedCell 0 0 12
      settleChecks svc

  it "settles the reads of a generation worker cancelled through its supervisor as a close does; cancelled before any call, it closes the service; cancelled in its startup, construction fails and joins the worker started before it" $ do
    let one = defaultConfig {configGenerationWorkers = 1}
    rig ← newRig
    rec ← recordingSupervisor
    -- the chunk is let go inside the service's scope, before its end waits for the workers
    ended ← withSupervisedService rec one (rigProbe rig noProbe) $ \svc → flip finally (releaseChunk rig (region 0 0 0)) $ do
      (_, lease) ← openGenerated svc rig "main"
      holdChunk rig (region 0 0 0)
      a ← okOf (cellAt svc lease (tile 0 0 12))
      awaitChunkHeld rig (region 0 0 0)
      b ← okOf (cellAt svc lease (tile 16 0 12))
      waitFor (runningJobsSTM svc (region 1 0 0) >>= check . (== 1))
      [worker] ← generationWorkers rec
      requestCancel worker
      void' <$> await svc a `shouldReturn` Left (Failed ArenaClosed)
      void' <$> await svc b `shouldReturn` Left (Failed ArenaClosed)
      refusedWith <$> cellAt svc lease (tile 32 0 12) `shouldReturn` Just RefusedClosed
      void (waitFor (awaitCompletion worker))
      pure svc
    banksZero ended
    rec' ← recordingSupervisor
    withSupervisedService rec' one (rigProbe rig noProbe) $ \svc → do
      [worker] ← generationWorkers rec'
      requestCancel worker
      void (waitFor (awaitCompletion worker))
      bounded (awaitClosed svc)
    rec'' ← recordingSupervisor
    gate ← newGate
    constructed ← newEmptyMVar
    joined ← newEmptyMVar
    -- the second worker is held in its startup, after the first has acknowledged: the failed construction stops and joins it
    let startup = \case
          PointGenerationStartup 1 → True
          _ → False
        construct = try @SomeException (withSupervisedServiceAt rec'' defaultConfig (rigProbe rig (gatedProbe startup gate)) (const (workersEnded rec'' >>= putMVar joined)) (\_ → pure ())) >>= putMVar constructed
    withOwnedThreadOpening (openGate gate) construct $ \_ _ → do
      awaitReached gate
      started ← generationWorkers rec''
      length started `shouldBe` 2
      -- only the worker in its startup is cancelled: the first ends because the failed construction stops it
      mapM_ requestCancel (drop 1 started)
      bounded (readMVar constructed) >>= (`shouldSatisfy` either (const True) (const False))
      -- the failed construction's own end joined every worker it started
      bounded (readMVar joined) `shouldReturn` True

-- ---------------------------------------------------------------------------
-- Not yet over a function arena

notYet ∷ Spec
notYet =
  it "refuses each operation of a later slice through a function arena's lease as invalid, creating nothing" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (client, lease) ← openGenerated svc rig "main"
      held0 ← footprint svc
      view ← okOf (openView svc client)
      let solid = CornerSolid (either (error . show) id (mkMaterialId "rock")) (either (error . show) id (mkCornerMask 15))
          request = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) [ReceiptEntry (tile 0 0 5) solid Air])
          identity = fromMaybe (error "identity") (mkOperationId 1)
      refusedWith <$> surfaceAt svc lease (column 0 0) >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> setViewDemand svc view lease [RegionDemand (region 0 0 0) (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False] >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> withSnapshot svc lease [region 0 0 0] (\_ → pure ()) >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> removeAt svc lease (tile 0 0 5) Nothing >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> narrowAt svc lease (tile 0 0 5) solid (either (error . show) id (mkCornerMask 14)) Nothing >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> replaceAt svc lease identity request >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> knowledgeAt svc lease (tile 0 0 5) >>= (`shouldSatisfy` isInvalid)
      refusedWith <$> requestRegionSnapshot svc lease [region 0 0 0] >>= (`shouldSatisfy` isInvalid)
      footprint svc `shouldReturn` held0
      chunkCalls rig `shouldReturn` []
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Helpers

-- | The generator with 4,096 materials.
manySpec ∷ Rig → GeneratorSpec Many
manySpec rig =
  GeneratorSpec
    { genMaterialName = \(Many n) → "m" <> show n
    , genBelowMaterial = Many 0
    , genLowest = 0
    , genHighest = 128
    , genSkyLevel = genSkyLevel (generator rig)
    , genChunk = \_ _ _ → []
    }

newtype Many = Many Int
  deriving stock (Eq, Show)

instance Bounded Many where
  minBound = Many 0
  maxBound = Many 4095

instance Enum Many where
  fromEnum (Many n) = n
  toEnum = Many

instance NFData Many where
  rnf (Many n) = n `seq` ()

-- | The rig's generator whose material-name mapping throws.
throwingNames ∷ Rig → GeneratorSpec Mat
throwingNames rig = (generator rig) {genMaterialName = \_ → throwErrorCall "the material-name mapping threw"}
  where
    throwErrorCall = errorWithoutStackTrace

void' ∷ Either Settlement a → Either Settlement ()
void' = fmap (const ())

isInvalid ∷ Maybe Refused → Bool
isInvalid = \case
  Just (RefusedInvalid _) → True
  _ → False

isTooLarge ∷ Either Settlement a → Bool
isTooLarge = \case
  Left (Failed (TooLarge _)) → True
  _ → False

readColumn ∷ Service → ArenaLease → Column → ZRange' → IO ColumnAnswer
readColumn svc lease c r = okOf (columnAt svc lease c r) >>= await svc >>= expectSuccess

settledColumn ∷ Service → ArenaLease → Column → ZRange' → IO (Either Settlement ())
settledColumn svc lease c r = void' <$> (okOf (columnAt svc lease c r) >>= await svc)

type ZRange' = ZRange

runsOf ∷ ColumnAnswer → [(Integer, Integer, Maybe String)]
runsOf answer = [(zRangeLo (Q.runRange r), zRangeHi (Q.runRange r), materialOf (Q.runCell r)) | r ← columnAnswerRuns answer]

settledCell ∷ Service → ArenaLease → TileCoord → IO (Either Settlement ())
settledCell svc lease t = void' <$> (okOf (cellAt svc lease t) >>= await svc)

-- | The jobs of a region the model has running.
runningJobsSTM ∷ Service → RegionCoord → STM Int
runningJobsSTM svc r = (\m → length [j | j ← modelJobs m, jobRegion j == r, jobPhase j == JobRunningPhase]) <$> inspectModelSTM svc

runningOf ∷ Service → RegionCoord → IO Int
runningOf svc = atomically . runningJobsSTM svc

-- | What the model holds: its requests, jobs and interests, and every bank's bytes.
footprint ∷ Service → IO ((Int, Int, Int), [(Word64, Word64)])
footprint svc = do
  counts ← footprintCounts svc
  m ← inspectModel svc
  pure (counts, [(ledgerOccupied l, ledgerReserved l) | b ← allBanks, let l = bankLedger m b])

footprintCounts ∷ Service → IO (Int, Int, Int)
footprintCounts svc = (\m → (length (modelRequests m), length (modelJobs m), length (modelInterests m))) <$> inspectModel svc

-- | The jobs of a region the model has.
jobsOf ∷ Service → RegionCoord → IO [JobInfo]
jobsOf svc r = (\m → [j | j ← modelJobs m, jobRegion j == r]) <$> inspectModel svc

-- | A probe that, once armed, holds the owner at the second point the predicate selects, until the gate opens.
heldAtSecond ∷ (Point → Bool) → Gate → IO (Probe, IO ())
heldAtSecond selects gate = do
  armed ← newTVarIO False
  seen ← newTVarIO (0 ∷ Int)
  let Probe hold = gatedProbe (const True) gate
  pure
    ( Probe $ \point → do
        n ← atomically $ do
          on ← readTVar armed
          if on && selects point then stateTVar seen (\k → (k + 1, k + 1)) else pure 0
        when (n == 2) (hold point)
    , atomically (writeTVar armed True)
    )

-- | What the model has of 'droppedRegion'.
droppedInfo ∷ Service → IO RegionInfo
droppedInfo svc = do
  m ← inspectModel svc
  case [i | i ← modelRegions m, regionCoord i == droppedRegion] of
    i : _ → pure i
    [] → expectationFailure "the dropped region is not resident" >> fail "unreachable"

-- | No call of the sky-level function ran on the owner thread.
noSkyOnOwner ∷ Rig → IO ()
noSkyOnOwner rig = do
  owner ← ownerThreads rig
  calls ← skyCalls rig
  [c | (c, t) ← calls, Set.member t owner] `shouldBe` []
