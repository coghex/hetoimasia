-- | Surface reads, views and borrowed snapshots over an arena whose ground is the game's generator: a surface read's whole
-- demand and its refusals, its walk down the column and what it gives back once it has its answer, the chunks a view's regions
-- ask for and where their loads run, a view's failed region, and a snapshot's pin over a chunk dropped alone. Over the labelled
-- generator of "Test.TerrainRuntime.FunctionArena.Rig"; the examples assert outcomes and the model's figures, never order or
-- timing.
module Test.TerrainRuntime.FunctionGround
  ( family
  , surfaces
  , refusedSurfaces
  , failedSurface
  , views
  , snapshots
  ) where

import Control.Concurrent (ThreadId, myThreadId)
import Control.Concurrent.STM
import Control.DeepSeq (NFData)
import Control.Monad (forM_, void)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, Occupant (..), cellOccupant, contentsCorners, materialIdString, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Changes (emptyChanges)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisMinValue, axisValue)
import qualified Hetoimasia.Terrain.Generated as G
import Hetoimasia.Terrain.Generated (Below (..), GeneratorSpec (..))
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Residency
  ( ArenaId
  , Bank (..)
  , Coverage
  , InterestInfo (..)
  , JobInfo (..)
  , Ledger (..)
  , LimitsSpec (..)
  , Owner (..)
  , RegionDemand (..)
  , RegionInfo (..)
  , Revision
  , ViewInfo (..)
  , allBanks
  , bankLedger
  , coverageBox
  , coverageSubset
  , mkLimits
  , modelInterests
  , modelJobs
  , modelRegions
  , modelViews
  )
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.FunctionEdits (block, readColumn, readKnowledge)
import Test.TerrainRuntime.FunctionRegional (exactConfig, forgetWhole, pressingWorld)
import Test.TerrainRuntime.RevealChain (restIdle)
import Test.TerrainRuntime.Usage (usageDisagreements)

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Surface reads, views and snapshots over a function arena"

-- ---------------------------------------------------------------------------
-- Surface reads

surfaces ∷ Spec
surfaces = do
  it "answers a deep column's highest cell from its top region while a lower chunk's call is held, ending its interest; the held job stays charged until its call ends; an empty column and ground ending below the lowest level answer as the kernel's read does" $ do
    -- the stated levels from -64: the column's demand meets the regions from -3 to 1, and its highest solid cell is level 35
    let deep r = (generator r) {genLowest = -64}
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGeneratedWith svc (deep rig)
      holdChunk rig (region 0 0 0)
      walking ← okOf (surfaceAt svc lease (column 0 0))
      top ← summary . surfaceTop <$> (await svc walking >>= expectSuccess)
      oracle ← newRig
      top `shouldBe` kernelSurface (deep oracle) (column 0 0)
      top `shouldBe` Just (35, "dirt")
      m ← inspectModel svc
      -- the surface's interest has ended; the reveal chain's asks for the chunks that arrived are its own
      filter (\i → case interestOwner i of OwnerChain _ → False; _ → True) (modelInterests m) `shouldBe` []
      [j | j ← modelJobs m, jobRegion j == region 0 0 0] `shouldSatisfy` (not . null)
      reserved svc >>= (`shouldSatisfy` (not . null))
      releaseChunk rig (region 0 0 0)
      waitDrain (inspectModelSTM svc >>= check . null . modelJobs)
      reserved svc `shouldReturn` []
      settleChecks svc
    -- every chunk is air: the answer is the named material under the lowest level
    let empty r = (generator r) {genChunk = \_ _ _ → []}
    rigE ← newRig
    withRigService rigE defaultConfig $ \svc → do
      (_, lease) ← openGeneratedWith svc (empty rigE)
      oracle ← newRig
      found ← surfaceOf svc lease (column 0 0)
      found `shouldBe` kernelSurface (empty oracle) (column 0 0)
      found `shouldBe` Just (-1, "rock")
      settleChecks svc
    -- the fixture's ground ends at level 36, below the lowest level, 64; the sky levels are 100 to 102
    let below r = (generator r) {genLowest = 64, genSkyLevel = \c → genSkyLevel (generator r) c + 60}
    rigB ← newRig
    withRigService rigB defaultConfig $ \svc → do
      (_, lease) ← openGeneratedWith svc (below rigB)
      oracle ← newRig
      found ← surfaceOf svc lease (column 0 0)
      found `shouldBe` kernelSurface (below oracle) (column 0 0)
      found `shouldBe` Just (63, "rock")
      settleChecks svc

  it "asks a surface's sky level on the caller's thread only where its answer can depend on it; refuses a demand over the range limit or the region cap, and one with a level under the lowest under a range limit of zero before any call" $ do
    me ← myThreadId
    -- the levels differ and the column's sky level is the lowest level, 40
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rig) {genLowest = 40})
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (39, "rock")
      skyCalls rig `shouldReturn` [(column 0 0, me)]
      chunkCalls rig `shouldReturn` []
      settleChecks svc
    -- equal levels, over a sky-level function that throws
    rigQ ← newRig
    withRigService rigQ defaultConfig $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigQ) {genLowest = 50, genHighest = 50})
      atomically (writeTVar (rigSkyAll rigQ) True)
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (49, "rock")
      readTVarIO (rigCalls rigQ) `shouldReturn` []
      settleChecks svc
    -- the two empty demands, under a negative range limit
    let negative = defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitRangeLevels = -1}}
    rigM ← newRig
    withRigService rigM negative $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigM) {genLowest = axisMinValue, genHighest = axisMinValue})
      atomically (writeTVar (rigSkyAll rigM) True)
      surfaceOf svc lease (column 0 0) `shouldReturn` Nothing
      readTVarIO (rigCalls rigM) `shouldReturn` []
      modelRegions <$> inspectModel svc `shouldReturn` []
      settleChecks svc
    rigS ← newRig
    let lowestSky r c = genSkyLevel (generator r) c - skyAt c + axisMinValue
    withRigService rigS negative $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigS) {genLowest = axisMinValue, genHighest = axisMinValue + 64, genSkyLevel = lowestSky rigS})
      surfaceOf svc lease (column 0 0) `shouldReturn` Nothing
      skyCalls rigS `shouldReturn` [(column 0 0, me)]
      chunkCalls rigS `shouldReturn` []
      modelRegions <$> inspectModel svc `shouldReturn` []
      settleChecks svc
    -- over air the demand of a column whose sky level is the lowest, 40, is empty too: no level under it is held to the limit
    rigA ← newRig
    withRigService rigA negative $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigA) {genBelow = BelowAir, genLowest = 40})
      surfaceOf svc lease (column 0 0) `shouldReturn` Nothing
      modelRegions <$> inspectModel svc `shouldReturn` []
      settleChecks svc
    -- 41 levels, from the one under the lowest to the sky level, over a limit of 20
    rigR ← newRig
    withRigService rigR defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitRangeLevels = 20}} $ \svc → do
      (_, lease) ← openGenerated svc rigR "main"
      refusedWith <$> surfaceAt svc lease (column 0 0) >>= (`shouldSatisfy` isInvalid)
      chunkCalls rigR `shouldReturn` []
      settleChecks svc
    -- levels 31 to 39 meet two regions, under a cap of one region a query
    rigC ← newRig
    withRigService rigC (configOf (\s → s {specQueryRegions = 1})) $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigC) {genLowest = 32})
      refusedWith <$> surfaceAt svc lease (column 0 0) >>= (`shouldSatisfy` isInvalid)
      chunkCalls rigC `shouldReturn` []
      settleChecks svc
    rigZ ← newRig
    withRigService rigZ defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitRangeLevels = 0}} $ \svc → do
      (_, lease) ← openGenerated svc rigZ "main"
      atomically (writeTVar (rigSkyAll rigZ) True)
      refusedWith <$> surfaceAt svc lease (column 0 0) >>= (`shouldSatisfy` isInvalid)
      readTVarIO (rigCalls rigZ) `shouldReturn` []
      settleChecks svc

  it "under a bank that holds one surface's demand and not two, admits a retry and a cell read sharing the surface's held top job, refuses another surface busy, and settles all three once the call is let go" $ do
    -- the lowest level is 1, so a column's surface demand is levels 0 to 39: the chunks of regions 0 and 1, the top one 1
    let shallow r = (generator r) {genLowest = 1}
        heldOf x = [RegionCoord x 0 z | z ← [0, 1]]
    calibration ← newRig
    -- four held calls, so four generation workers
    two ← withRigService calibration (generatedConfig 4 (256 * 1024 * 1024)) {configGenerationWorkers = 4} $ \svc → do
      (_, lease) ← openGeneratedWith svc (shallow calibration)
      forM_ (heldOf 0 <> heldOf 1) (holdChunk calibration)
      forM_ [column 0 0, column 16 0] $ \c → okOf (surfaceAt svc lease c)
      forM_ (heldOf 0 <> heldOf 1) (awaitChunkHeld calibration)
      residentInUse svc
    rig ← newRig
    withRigService rig (generatedConfig 4 (two - 1)) $ \svc → do
      (_, lease) ← openGeneratedWith svc (shallow rig)
      forM_ (heldOf 0) (holdChunk rig)
      surface ← okOf (surfaceAt svc lease (column 0 0))
      forM_ (heldOf 0) (awaitChunkHeld rig)
      jobs ← jobsOf svc (region 0 0 1)
      retried ← okOf (retryArena svc lease)
      cell ← okOf (cellAt svc lease (tile 0 0 35))
      jobsOf svc (region 0 0 1) `shouldReturn` jobs
      held ← footprint svc
      refusedWith <$> surfaceAt svc lease (column 16 0) >>= (`shouldSatisfy` isBusy)
      footprint svc `shouldReturn` held
      forM_ (heldOf 0) (releaseChunk rig)
      summary . surfaceTop <$> (await svc surface >>= expectSuccess) `shouldReturn` Just (35, "dirt")
      void (await svc retried >>= expectSuccess)
      materialOf . cellValue <$> (await svc cell >>= expectSuccess) `shouldReturn` expectedCell 0 0 35
      settleChecks svc

-- | A surface the extent or the limits refuse, before any call.
refusedSurfaces ∷ Spec
refusedSurfaces =
  it "refuses a surface of a column outside the extent before any call, and one whose demand meets a level outside a 16-level extent as the column read of its levels is" $ do
    rig ← newRig
    withRigService rig (generatedConfig 1 (256 * 1024 * 1024)) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      atomically (writeTVar (rigSkyAll rig) True)
      refusedWith <$> surfaceAt svc lease (column 2 0) >>= (`shouldSatisfy` isInvalid)
      readTVarIO (rigCalls rig) `shouldReturn` []
      settleChecks svc
    -- the lowest level is 1 and the column's sky level 17: the surface's levels are 0 to 16
    rigH ← newRig
    withRigService rigH (configOf (\s → s {specExtentZ = 16})) $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigH) {genLowest = 1, genSkyLevel = \c → genSkyLevel (generator rigH) c - skyAt c + 17})
      surface ← refusedWith <$> surfaceAt svc lease (column 0 0)
      surface `shouldSatisfy` isInvalid
      columnRead ← refusedWith <$> columnAt svc lease (column 0 0) (range 0 17)
      surface `shouldBe` columnRead
      settleChecks svc
    -- over air the levels are 32 to 47, inside that extent, and the one under the lowest, outside it, is not demanded
    rigA ← newRig
    withRigService rigA (configOf (\s → s {specExtentZ = 16})) $ \svc → do
      (_, lease) ← openGeneratedWith svc ((generator rigA) {genBelow = BelowAir, genLowest = 32, genSkyLevel = \c → genSkyLevel (generator rigA) c - skyAt c + 48})
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (35, "dirt")
      settleChecks svc

-- | A surface whose walk meets a failed call on a worker.
failedSurface ∷ Spec
failedSurface =
  it "fails a surface whose walk meets a chunk that fails, naming the region" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      setFault rig (region 0 0 1) (Just Throws)
      void' <$> (okOf (surfaceAt svc lease (column 0 0)) >>= await svc) `shouldReturn` Left (Failed (Generator (ChunkThrew (region 0 0 1))))
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Views

views ∷ Spec
views = do
  it "loads a view's regions, the chunk function called on a worker for each region between the stated levels and none above or below them, neither function while the demand is set, and nothing of the game on the owner" $ do
    rig ← newRig
    me ← myThreadId
    withRigService rig defaultConfig $ \svc → do
      -- the stated levels are 0 to 63: regions -1 and 2 of a column are wholly below and above them
      (client, lease) ← openGeneratedWith svc ((generator rig) {genHighest = 64})
      -- region (1, 0, 0)'s chunk is held, and the cells of it the view asks for are not resident
      materialOf . cellValue <$> readCell svc lease (tile 16 0 12) `shouldReturn` expectedCell 16 0 12
      view ← okOf (openView svc client)
      earlier ← length <$> readTVarIO (rigCalls rig)
      let demanded = [(region 0 0 z, cover 0 2) | z ← [-1 .. 2]] <> [(region 1 0 0, cover 1 2)]
      void $ okOf (setViewDemand svc view lease [RegionDemand r c False | (r, c) ← demanded])
      during ← readTVarIO (rigCalls rig)
      [() | call ← take (length during - earlier) during, threadOf call == me] `shouldBe` []
      waitDrain (inspectModelSTM svc >>= \m → check (null (modelJobs m) && all (null . viewPending) (modelViews m)))
      calls ← readTVarIO (rigCalls rig)
      workers ← workerThreads rig
      [call | call ← take (length calls - earlier) calls, not (Set.member (threadOf call) workers)] `shouldBe` []
      Set.fromList <$> chunkCalls rig `shouldReturn` Set.fromList [region 0 0 0, region 0 0 1, region 1 0 0]
      chunkCallsOf rig (region 1 0 0) `shouldReturn` 1
      owner ← ownerThreads rig
      [call | call ← calls, Set.member (threadOf call) owner] `shouldBe` []
      m ← inspectModel svc
      [r | (r, c) ← demanded, not (or [coverageSubset c (regionCoverage i) | i ← modelRegions m, regionCoord i == r])] `shouldBe` []
      -- the cells the loads made are the fixture's, over chunks generated for the view and over the one already held
      let loaded = [(x, z) | x ← [0, 1], z ← [-5, 5, 20, 35, 38, 41, 70]] <> [(17, z) | z ← [3, 12, 31]]
      void . okOf $ withSnapshot svc lease (map fst demanded) $ \snapshot →
        [materialOfSnapshot (snapshotCell snapshot (tile x 0 z)) | (x, z) ← loaded] `shouldBe` [Just (expectedCell x 0 z) | (x, z) ← loaded]
      settleChecks svc

  it "keeps the resident bank within its limit, its invariants and its held chunks the charged ones, at every settled step of a view moved over more regions than it holds, giving up earlier ones" $ do
    rig ← newRig
    withRigService rig (generatedConfig 1 (smallestResident 1)) $ \svc → do
      (client, lease) ← openGenerated svc rig "main"
      view ← okOf (openView svc client)
      -- 33 regions in all, whose chunks and detail are more than the bank holds
      let window step = [region (step + i) 0 0 | i ← [0 .. 3]]
      forM_ [0 .. 29] $ \step → do
        void $ okOf (setViewDemand svc view lease [RegionDemand r (cover 0 1) False | r ← window step])
        waitDrain (inspectModelSTM svc >>= \m → check (null (modelJobs m) && all (null . viewPending) (modelViews m)))
        residentWithinLimit svc
        inspectInvariants svc >>= (`shouldBe` [])
        atomically ((,) <$> inspectCensusSTM svc <*> inspectModelSTM svc) >>= (`shouldBe` []) . uncurry usageDisagreements
        resident ← map regionCoord . modelRegions <$> inspectModel svc
        filter (`notElem` resident) (window step) `shouldBe` []
      -- earlier regions were given up for later ones
      length . modelRegions <$> inspectModel svc >>= (`shouldSatisfy` (< 33))
      settleChecks svc

  it "reports a view's region whose chunk fails as failed, and loads its other regions; a tracked demand keeps each failed region's original failure, its incarnation and revision, through rereads and after the fault is gone, and a fresh demand starts clean" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      -- the lowest level is 1: a chunk filled with dirt from level 0 contradicts it
      (client, lease) ← openGeneratedWith svc ((generator rig) {genLowest = 1})
      (arena, revision) ← identityOf svc lease
      setFault rig (region 1 0 0) (Just SolidAbove)
      setFault rig (region 3 0 0) (Just Throws)
      view ← okOf (openView svc client)
      let failures handle = atomically (viewLoadFailuresSTM svc handle)
          tracked demand = okOf (setViewDemandTracked svc view lease demand) >>= maybe (fail "no handle for a stored description") pure . snd
          failedOnce = waitDrain $ do
            m ← inspectModelSTM svc
            check (null (modelJobs m) && and [not (null (viewFailed v)) && all (`elem` viewFailed v) (viewPending v) | v ← modelViews m])
          one = [RegionDemand (region 1 0 0) (cover 0 1) False]
      first ← tracked [RegionDemand (region x 0 0) (cover 0 1) False | x ← [0 .. 3]]
      failedOnce
      m ← inspectModel svc
      map viewFailed (modelViews m) `shouldBe` [[region 1 0 0, region 3 0 0]]
      [regionCoord i | i ← modelRegions m, coverageSubset (cover 0 1) (regionCoverage i)] `shouldMatchList` [region 0 0 0, region 2 0 0]
      -- the view's demand alone tells the generator's refusal, at its column, from a throw at the same region below; both of its
      -- failed regions keep their own cause together
      let refused = Generator (ChunkRefused (region 1 0 0) (G.ContradictsLevels (column 16 0)))
          both = Map.fromList [(region 1 0 0, (revision, refused)), (region 3 0 0, (revision, Generator (ChunkThrew (region 3 0 0))))]
      failures first `shouldReturn` Right (arena, both)
      failures first `shouldReturn` Right (arena, both)
      -- a separate demand at the same region, whose chunk throws once: the fault is gone, the failure stays observable
      setFault rig (region 1 0 0) (Just ThrowsOnce)
      second ← tracked one
      failures first `shouldReturn` Left RefusedAuthority
      failedOnce
      Map.lookup (region 1 0 0) <$> readTVarIO (rigFaults rig) `shouldReturn` Nothing
      failures second `shouldReturn` Right (arena, Map.singleton (region 1 0 0) (revision, Generator (ChunkThrew (region 1 0 0))))
      map viewFailed <$> (modelViews <$> inspectModel svc) `shouldReturn` [[region 1 0 0]]
      -- the identical demand again: a fresh handle, the region loads, and nothing is recorded
      third ← tracked one
      (third == second) `shouldBe` False
      failures second `shouldReturn` Left RefusedAuthority
      waitDrain (inspectModelSTM svc >>= \m' → check (null (modelJobs m') && all (null . viewPending) (modelViews m')))
      map viewFailed <$> (modelViews <$> inspectModel svc) `shouldReturn` [[]]
      failures third `shouldReturn` Right (arena, Map.empty)
      settleChecks svc

  it "ends a view cleared while a call for its region is held with nothing reserved for it once the call is let go; the views still sharing the held load that fails each keep its failure, one withdrawn or replaced meanwhile keeps none, and a refused replacement keeps it while a clear, a close, the arena's close and the service's end it" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (client, lease) ← openGenerated svc rig "main"
      [view, other, cleared, replaced] ← mapM (const (okOf (openView svc client))) [1 .. 4 ∷ Int]
      let held = [RegionDemand (region 0 0 0) (cover 0 1) False]
          failures handle = atomically (viewLoadFailuresSTM svc handle)
          tracked v l demand = okOf (setViewDemandTracked svc v l demand) >>= maybe (fail "no handle for a stored description") pure . snd
      -- the view that alone claims a held load, cleared while it is held: the load ends with nothing reserved and no fault
      holdChunk rig (region 1 0 0)
      alone ← tracked cleared lease [RegionDemand (region 1 0 0) (cover 0 1) False]
      awaitChunkHeld rig (region 1 0 0)
      okOf (clearViewDemand svc cleared)
      failures alone `shouldReturn` Left RefusedAuthority
      releaseChunk rig (region 1 0 0)
      waitDrain (inspectModelSTM svc >>= check . null . modelJobs)
      reserved svc `shouldReturn` []
      inspectInvariants svc `shouldReturn` []
      -- one held load that fails, with four claimants
      holdChunk rig (region 0 0 0)
      setFault rig (region 0 0 0) (Just Throws)
      mine ← tracked view lease held
      awaitChunkHeld rig (region 0 0 0)
      -- three more claimants of the one held load
      theirs ← tracked other lease held
      gone ← tracked cleared lease held
      earlier ← tracked replaced lease held
      okOf (clearViewDemand svc cleared)
      void $ okOf (setViewDemand svc replaced lease [RegionDemand (region 2 0 0) (cover 0 1) False])
      failures gone `shouldReturn` Left RefusedAuthority
      failures earlier `shouldReturn` Left RefusedAuthority
      releaseChunk rig (region 0 0 0)
      waitDrain (inspectModelSTM svc >>= \m → check (null (modelJobs m) && and [all (`elem` viewFailed v) (viewPending v) | v ← modelViews m]))
      reserved svc `shouldReturn` []
      (arena, revision) ← identityOf svc lease
      let thrown = Right (arena, Map.singleton (region 0 0 0) (revision, Generator (ChunkThrew (region 0 0 0))))
      failures mine `shouldReturn` thrown
      failures theirs `shouldReturn` thrown
      inspectModel svc >>= \m → [viewFailed v | v ← modelViews m] `shouldMatchList` [[region 0 0 0], [region 0 0 0], []]
      -- a replacement refused (another client's lease) leaves the demand and its failure
      (_, otherLease) ← openGenerated svc rig "second"
      refusedWith <$> setViewDemandTracked svc view otherLease held `shouldReturn` Just RefusedAuthority
      failures mine `shouldReturn` thrown
      -- another service's handle is no authority here, nor this one's there, even under the same view and identity
      rigO ← newRig
      withRigService rigO defaultConfig $ \svcO → do
        (clientO, leaseO) ← openGenerated svcO rigO "main"
        viewO ← okOf (openView svcO clientO)
        -- two tracked demands there, so the second has this one's view and identity: only the service tells them apart
        _ ← okOf (setViewDemandTracked svcO viewO leaseO held)
        abroad ← okOf (setViewDemandTracked svcO viewO leaseO held) >>= maybe (fail "no handle") pure . snd
        show abroad `shouldBe` show mine
        atomically (viewLoadFailuresSTM svcO mine) `shouldReturn` Left RefusedAuthority
        failures abroad `shouldReturn` Left RefusedAuthority
        settleChecks svcO
      -- closing a view ends its handle; closing the arena ends the other
      closeView svc other
      failures theirs `shouldReturn` Left RefusedAuthority
      okOf (releaseLease svc lease)
      failures mine `shouldReturn` Left RefusedAuthority
      inspectInvariants svc `shouldReturn` []
      -- the name again: a new incarnation, whose demand fails afresh and records nothing of the closed one
      again ← okOf (openGeneratedArena svc client "main" (generator rig)) >>= await svc >>= expectSuccess
      (arena', revision') ← identityOf svc again
      (arena' == arena) `shouldBe` False
      fresh ← tracked view again held
      waitDrain (inspectModelSTM svc >>= \m → check (null (modelJobs m) && and [all (`elem` viewFailed v) (viewPending v) | v ← modelViews m]))
      failures fresh `shouldReturn` Right (arena', Map.singleton (region 0 0 0) (revision', Generator (ChunkThrew (region 0 0 0))))
      failures mine `shouldReturn` Left RefusedAuthority
      settleChecks svc
      closeService svc
      failures fresh `shouldReturn` Left RefusedClosed

-- ---------------------------------------------------------------------------
-- Snapshots

snapshots ∷ Spec
snapshots = do
  it "gives a snapshot's loaded cells; under a full bank a pinned region's chunk is dropped alone, the snapshot still gives them and the detail stays charged, and a later read generates the chunk again" $ do
    rig ← newRig
    withRigService rig (generatedConfig 1 (smallestResident 1)) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      void (okOf (columnAt svc lease droppedColumn (range 32 40)) >>= await svc >>= expectSuccess)
      let cells snapshot = [materialOfSnapshot (snapshotCell snapshot (tile 0 0 z)) | z ← [32 .. 39]]
          expected = [Just (expectedCell 0 0 z) | z ← [32 .. 39]]
      kept ← okOf $ withSnapshot svc lease [droppedRegion] $ \snapshot → do
        cells snapshot `shouldBe` expected
        -- reads of other regions fill the bank: the pinned region keeps its detail and may give up only its chunk
        info ← fillUntilDropped svc lease 1
        cells snapshot `shouldBe` expected
        pure info
      regionChunkBytes kept `shouldBe` Nothing
      (regionBytes kept > 0) `shouldBe` True
      calls ← chunkCallsOf rig droppedRegion
      materialOf . cellValue <$> readCellPatient svc lease (tile 1 0 33) `shouldReturn` expectedCell 1 0 33
      chunkCallsOf rig droppedRegion `shouldReturn` calls + 1
      settleChecks svc

  it "answers cells of four materials whole in every read, over the generator's ground and in the air above it, tells one from another of the same shape by a fill alone, keeps a held snapshot's, and answers them again once their region has left memory" $ do
    rig ← newRig
    withRigService rig exactConfig $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore (generatorOver rig pressingWorld))
      let home = region 0 0 1
          dirt = block "dirt"
          readsAs replacedAt33 = do
            forM_ [(33, fourCorners replacedAt33), (34, dirt), (45, fourCorners 2), (44, Air), (46, Air)] $ \(z, expected) →
              (z,) . cellValue <$> readCell svc lease (tile 0 0 z) `shouldReturn` (z, expected)
            runs ← columnAnswerRuns <$> readColumn svc lease (column 0 0) (range 30 48)
            [(zRangeLo (Q.runRange r), zRangeHi (Q.runRange r), Q.runCell r) | r ← runs]
              `shouldBe` [(30, 33, dirt), (33, 34, fourCorners replacedAt33), (34, 36, dirt), (36, 45, Air), (45, 46, fourCorners 2), (46, 48, Air)]
            top ← surfaceTop <$> (okOf (surfaceAt svc lease (column 0 0)) >>= await svc >>= expectSuccess)
            fmap (\o → (toInteger (axisValue (Q.occupiedLevel o)), Just (Q.occupiedOccupant o))) top `shouldBe` Just (45, fst <$> cellOccupant (fourCorners 2))
          known = mapM (readKnowledge svc lease . tile 0 0) [32 .. 46]
      placeCells svc lease 1 [((0, 0, 33), dirt, fourCorners 1), ((0, 0, 45), Air, fourCorners 2)]
      readsAs 1
      restIdle svc lease
      knownBefore ← known
      okOf . withSnapshot svc lease [home] $ \snapshot → do
        [snapshotCell snapshot (tile 0 0 z) | z ← [33, 45]] `shouldBe` map (Known . fourCorners) [1, 2]
        -- one corner's fill alone changes: every live read tells it, the held snapshot answers as it was taken
        placeCells svc lease 2 [((0, 0, 33), fourCorners 1, fourCorners 3)]
        readsAs 3
        [snapshotCell snapshot (tile 0 0 z) | z ← [33, 45]] `shouldBe` map (Known . fourCorners) [1, 2]
      restIdle svc lease
      -- and no opening moved: what is known of the cells around them is what it was
      known `shouldReturn` knownBefore
      forgetWhole svc lease [home]
      readsAs 3
      -- equal complete cells join, and only those
      placeCells svc lease 3 [((0, 0, 34), dirt, fourCorners 3)]
      joined ← columnAnswerRuns <$> readColumn svc lease (column 0 0) (range 33 36)
      [(zRangeLo (Q.runRange r), zRangeHi (Q.runRange r), Q.runCell r) | r ← joined] `shouldBe` [(33, 35, fourCorners 3), (35, 36, dirt)]
      settleChecks svc

  it "charges a region whose cells of four materials were loaded apart and then joined no more than it has held, through a later replacement and removal" $ do
    rig ← newRig
    let limits = either (error . show) id (mkLimits (generatedSpec 4 (256 * 1024 * 1024)) {specExtentX = 1, specExtentY = 1, specExtentZ = 3})
        ground z = maybe Air block (expectedCell 0 0 z)
    withRigService rig (accepting defaultConfig {configLimits = limits}) $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore (generatorOver rig uniformWorld))
      let place n z = placeCells svc lease n [((0, 0, z), ground z, fourCorners (fromIntegral n))]
          charged = restIdle svc lease >> (\m → [regionBytes i | i ← modelRegions m, regionCoord i == region 0 0 0]) <$> inspectModel svc
      place 1 0
      place 2 2
      apart ← charged
      place 3 1
      charged `shouldReturn` apart
      void (removeCell' svc lease (tile 0 0 1))
      charged `shouldReturn` apart
      forM_ [(0, fourCorners 1), (1, Air), (2, fourCorners 2)] $ \(z, expected) → cellValue <$> readCell svc lease (tile 0 0 z) `shouldReturn` expected
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Helpers

-- | A client with an arena named "main" over the given generator.
openGeneratedWith ∷ (Bounded m, Enum m, NFData m) ⇒ Service → GeneratorSpec m → IO (Client, ArenaLease)
openGeneratedWith svc spec' = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client "main" spec') >>= await svc >>= expectSuccess
  pure (client, lease)

-- | A surface's answer: the level and material name of its top, or nothing.
surfaceOf ∷ Service → ArenaLease → Column → IO (Maybe (Integer, String))
surfaceOf svc lease c = summary . surfaceTop <$> (okOf (surfaceAt svc lease c) >>= await svc >>= expectSuccess)

summary ∷ Maybe Q.Occupied → Maybe (Integer, String)
summary = fmap (\o → (toInteger (axisValue (Q.occupiedLevel o)), occupantText (Q.occupiedOccupant o)))

-- | A uniform occupant's material text; exact contents show every corner.
occupantText ∷ Occupant → String
occupantText = \case
  UniformMaterial material → materialIdString material
  PerCornerMaterials contents → show (contentsCorners contents)

-- | The incarnation and content revision of an arena the lease holds.
identityOf ∷ Service → ArenaLease → IO (ArenaId, Revision)
identityOf svc lease = inspectArena svc lease >>= maybe (fail "the arena is not live") (\a → pure (viewIncarnation a, viewRevision a))

-- | What the kernel's own read answers for a column's surface, over every chunk of the stated levels, packed by the kernel.
kernelSurface ∷ GeneratorSpec Mat → Column → Maybe (Integer, String)
kernelSurface spec' c = G.withGenerated spec' (error . show) $ \source →
  let lowest = G.generatedLowest source
      highest = G.generatedHighest source
      regions = [RegionCoord 0 0 (fromInteger rz) | lowest < highest, rz ← [lowest `div` 32 .. (highest - 1) `div` 32]]
      held = foldr (\r chunks → either (error . show) (`G.holdChunk` chunks) (G.packChunk source r)) G.noChunks regions
   in either (error . show) summary (Q.highestOccupied (G.holding source held) emptyChanges c)

-- | The columns @[x0, x1)@ of a region's row 0, all 32 levels.
cover ∷ Int → Int → Coverage
cover x0 x1 = either (error . show) id (coverageBox x0 x1 0 1 0 32)

-- | The function-arena limits with some figures changed, and a resident bank large enough for every example.
configOf ∷ (LimitsSpec → LimitsSpec) → Config
configOf change = defaultConfig {configLimits = either (error . show) id (mkLimits (change (generatedSpec 2 (256 * 1024 * 1024))))}

-- | Every bank's reserved bytes that are not zero.
reserved ∷ Service → IO [Word64]
reserved svc = (\m → [r | b ← allBanks, let r = ledgerReserved (bankLedger m b), r /= 0]) <$> inspectModel svc

-- | The resident bank's bytes in use: held and reserved.
residentInUse ∷ Service → IO Integer
residentInUse svc = (\m → let l = bankLedger m ResidentBank in toInteger (ledgerOccupied l + ledgerReserved l)) <$> inspectModel svc

-- | What the model holds: its regions' charges, every bank's bytes and its jobs.
footprint ∷ Service → IO ([(RegionCoord, Word64, Maybe Word64)], [(Word64, Word64)], [JobInfo])
footprint svc = do
  m ← inspectModel svc
  pure
    ( [(regionCoord i, regionBytes i, regionChunkBytes i) | i ← modelRegions m]
    , [(ledgerOccupied l, ledgerReserved l) | b ← allBanks, let l = bankLedger m b]
    , modelJobs m
    )

jobsOf ∷ Service → RegionCoord → IO [JobInfo]
jobsOf svc r = (\m → [j | j ← modelJobs m, jobRegion j == r]) <$> inspectModel svc

-- | Read a cell of each region along the row from the one given, until the pinned region's chunk is dropped or 64 regions
-- were read; what the model has of the pinned region then.
fillUntilDropped ∷ Service → ArenaLease → Integer → IO RegionInfo
fillUntilDropped svc lease i = do
  materialOf . cellValue <$> readCellPatient svc lease (tile (16 * i) 0 12) `shouldReturn` expectedCell (16 * i) 0 12
  info ← pinnedInfo svc
  if regionChunkBytes info == Nothing || i >= 64 then pure info else fillUntilDropped svc lease (i + 1)

pinnedInfo ∷ Service → IO RegionInfo
pinnedInfo svc = do
  m ← inspectModel svc
  case [i | i ← modelRegions m, regionCoord i == droppedRegion] of
    i : _ → pure i
    [] → expectationFailure "the pinned region is not resident" >> fail "unreachable"

threadOf ∷ Call → ThreadId
threadOf = \case
  ChunkCall _ t → t
  SkyCall _ t → t

materialOfSnapshot ∷ SnapshotCell → Maybe (Maybe String)
materialOfSnapshot = \case
  Known cell → Just (materialOf cell)
  _ → Nothing

void' ∷ Either Settlement a → Either Settlement ()
void' = fmap (const ())

isInvalid ∷ Maybe Refused → Bool
isInvalid = \case
  Just (RefusedInvalid _) → True
  _ → False

isBusy ∷ Maybe Refused → Bool
isBusy = \case
  Just (RefusedBusy _) → True
  _ → False
