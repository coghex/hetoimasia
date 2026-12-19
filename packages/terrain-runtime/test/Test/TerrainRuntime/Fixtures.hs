-- | Shared fixtures: a service in a worker group, a source, gates and hosts.
--
-- Nothing here sleeps. A gate is an 'MVar' the owner blocks on at a named
-- point, so an example decides which side of a race wins by what it does, not by
-- how long it waits.
module Test.TerrainRuntime.Fixtures
  ( -- * Services
    withService
  , withServiceUsing
  , withServiceLogged
  , withServiceSeam
  , smallestStore
  , withStoragePort
  , withServicePort
  , quiet
  , soilOverStone
  , tile
  , column
  , range
  , region

    -- * The function ground
  , Ground (..)
  , groundSpec
  , openGround
  , expectedGround
  , tightGroundConfig
  , microGroundConfigSlots
  , groundConfigWith

    -- * Gates
  , Gate
  , newGate
  , newDisarmedGate
  , armGate
  , disarmGate
  , openGate
  , gatedProbe
  , awaitReached
  , withGatedService
  , withGatedServiceUsing

    -- * Hosts
  , Host (..)
  , newHost
  , hostEndpoint
  , grant
  , settledOf
  , seenAtSettle

    -- * Budgets and the independent model
  , tightConfig
  , tightConfigStaging
  , microConfig
  , microConfigSlots
  , microConfigWith
  , layered
  , cellMaterial
  , expectedMaterial
  , localCells

    -- * Doing things
  , openMain
  , readCell
  , readCellPatient
  , removeCell'
  , cellIs
  , refusedWith
  , limitsWith
  , configWith
  , settleChecks

    -- * Holding the owner
  , PreparationHold (..)
  , preparationHold

    -- * Waiting
  , waitFor
  , waitDrain
  , heldStatusSTM
  , expectRight
  , expectSuccess
  , okOf
  ) where

import Control.Concurrent (yield)
import Control.Concurrent.MVar
import Control.Exception (ErrorCall (..), finally)
import Control.Concurrent.STM
import Control.DeepSeq (NFData (..))
import Hetoimasia.Foundation.Log (Logger, callbackSink, defaultLogFilter, mkLogger)
import Hetoimasia.Foundation.Worker (withWorkerGroup)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, ZRange, mkColumn, mkZRange, materialIdString)
import Hetoimasia.Terrain.Shape (cornerMaskValue)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, tileCoord)
import Control.Monad (forM_, void, when)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..), maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency (Bank (..), BusyReason (..), Limits, LimitsSpec (..), RequestId, Revision (..), limitBytes, minimumBytes, mkLimits)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import qualified Data.ByteString.Char8 as BC
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (Seam, productionSeam)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (minHeadroomBytes, mkStorageConfig)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreSpec (..), defaultStoreSpec, minAllowanceBytes)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec (HasCallStack, expectationFailure, shouldBe)
import Test.TerrainRuntime.Storage.Harness (fsNameOf)
import Test.Support.Bounded (bounded)

quiet ∷ Logger
quiet = mkLogger defaultLogFilter (callbackSink (\_ → pure ()))

-- | Run a body with a service in its own worker group, always admitting.
withService ∷ Config → (Service → IO a) → IO a
withService config = withServiceUsing config alwaysAdmitting noProbe

withServiceUsing ∷ Config → SessionAdmission → Probe → (Service → IO a) → IO a
withServiceUsing = withServiceLogged quiet

-- | A service whose logger is the given one.
--
-- Its arenas' private files are real reserved files in a temporary directory, on whatever
-- filesystem that directory is on (qualified for the run, as the storage backend's own suite
-- does), through the production native adapter. A configuration that keeps the default 1 GiB
-- allowance is given the smallest one (64 MiB): every open really reserves its file.
withServiceLogged ∷ Logger → Config → SessionAdmission → Probe → (Service → IO a) → IO a
withServiceLogged logger config admission probe body =
  withServiceSeam logger config admission probe productionSeam body

-- | 'withServiceLogged' with a native seam (the storage backend's harness injects faults there).
withServiceSeam ∷ Logger → Config → SessionAdmission → Probe → Seam → (Service → IO a) → IO a
withServiceSeam logger config admission probe seam = withServicePort logger config admission probe (\port → port {spSeam = seam})

-- | 'withServiceSeam' over a port the caller adjusts.
withServicePort ∷ Logger → Config → SessionAdmission → Probe → (StoragePort → StoragePort) → (Service → IO a) → IO a
withServicePort logger config admission probe adjust body =
  withSystemTempDirectory "hetoimasia-terrain-arenas" $ \dir → do
    name ← fsNameOf dir
    storage ← either (fail . show) pure (mkStorageConfig [name] minHeadroomBytes)
    withWorkerGroup $ \group →
      withTerrainService (smallestStore config) (Ports admission (standaloneSupervisor group) logger probe (adjust (storagePort group storage (BC.pack dir)))) $ \svc → do
        result ← body svc
        -- every example: the owner never chose a piece of work again, with nothing performed
        -- between, after a step of it that changed nothing
        atomically (inspectIdleRepeatsSTM svc) >>= (`shouldBe` [])
        pure result

-- | A storage port for a service an example builds itself: a temporary directory on a qualified
-- filesystem and a worker group of its own for the backend's workers.
withStoragePort ∷ (StoragePort → IO a) → IO a
withStoragePort body =
  withSystemTempDirectory "hetoimasia-terrain-arenas" $ \dir → do
    name ← fsNameOf dir
    storage ← either (fail . show) pure (mkStorageConfig [name] minHeadroomBytes)
    withWorkerGroup $ \group → body (storagePort group storage (BC.pack dir))

-- | The smallest allowance an arena may have, unless the configuration names its own.
smallestStore ∷ Config → Config
smallestStore config
  | configStore config == defaultStoreSpec = config {configStore = defaultStoreSpec {specAllowanceBytes = toInteger minAllowanceBytes}}
  | otherwise = config

-- | Stone below level -3, soil from -3 to 40: cells of the first two vertical
-- regions are solid, the rest air.
soilOverStone ∷ SourceSpec
soilOverStone =
  SourceSpec
    { specMaterials = ["soil", "stone"]
    , specLayers =
        [ CornerLayerSpec {layerMin = Nothing, layerMax = Just (-3), layerMaterial = "stone", layerCorner = 15}
        , CornerLayerSpec {layerMin = Just (-3), layerMax = Just 40, layerMaterial = "soil", layerCorner = 15}
        ]
    , specPatches = []
    }

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

column ∷ Integer → Integer → Column
column x y = either (error . show) id (mkColumn x y)

range ∷ Integer → Integer → ZRange
range a b = either (error . show) id (mkZRange a b)

region ∷ Integer → Integer → Integer → RegionCoord
region x y z = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

-- ---------------------------------------------------------------------------
-- The function ground

-- | The materials of the function ground, in the order it declares them.
data Ground = Soil | Stone
  deriving stock (Bounded, Enum, Eq, Show)

instance NFData Ground where
  rnf material = material `seq` ()

-- | The ground of 'soilOverStone', stated by a function: the same in every column, stone below level -3, soil from level -3 to
-- level 39, air from level 40. Level -3 is the lowest stated level, and level 40 the sky level of every column and the highest
-- stated level. So a region's chunk is stated for levels -32 to 63, the stretches below level -3 being the named material's.
groundSpec ∷ GeneratorSpec Ground
groundSpec =
  GeneratorSpec
    { genMaterialName = \case
        Soil → "soil"
        Stone → "stone"
    , genBelowMaterial = Stone
    , genLowest = -3
    , genHighest = 40
    , genSkyLevel = const 40
    , genChunk = \(RegionCoord _ _ z) _ _ → case z of
        -1 → [SolidStretch 29 Stone FullBlock, SolidStretch 3 Soil FullBlock]
        0 → [SolidStretch 32 Soil FullBlock]
        1 → [SolidStretch 8 Soil FullBlock]
        _ → []
    }

-- | A client with a named function arena over 'groundSpec'.
openGround ∷ Service → Text → IO (Client, ArenaLease)
openGround svc name = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client name groundSpec) >>= await svc >>= expectSuccess
  pure (client, lease)

-- | What a cell of the function ground should hold after the removals listed, worked out from the ground's description alone:
-- nothing here is read from 'groundSpec'.
expectedGround ∷ [(Integer, Integer, Integer)] → (Integer, Integer, Integer) → Maybe (String, Int)
expectedGround removed at'@(_, _, z)
  | at' `elem` removed || z >= 40 = Nothing
  | z < -3 = Just ("stone", 15)
  | otherwise = Just ("soil", 15)

-- | 'tightConfig' for a function arena: its limits with the chunk figure, and the smallest resident bank the minimum budgets
-- accept with it, plus room for @spare@ one-cell regions of 'groundSpec', each with its chunk. The staging bank and the retained
-- allowance are the default configuration's, since the analysed chunks' fixed reservations come out of the staging bank.
tightGroundConfig ∷ (Integer, Integer, Integer) → Integer → Integer → Config
tightGroundConfig extent spare edit = defaultConfig {configLimits = either (error . show) id (mkLimits (spec residentBank))}
  where
    spec bytes = tightSpec extent edit chunkFigure bytes (toInteger (limitBytes (configLimits defaultConfig) StagingBank))
    residentBank = minimumBytes (spec 0) ResidentBank + spare * (404 + chunkCharge)
    -- the largest chunk of 'groundSpec', two runs in each of its 256 columns
    chunkCharge = 2648

-- | 'microConfigSlots' for a function arena: its limits with the chunk figure, queries of two regions (the fewest at which a
-- one-cell edit that asks for its chunk is admitted), and the smallest resident bank the minimum budgets accept with them, plus the
-- same 100 bytes. The staging bank is the default configuration's, as 'tightGroundConfig's is.
microGroundConfigSlots ∷ Int → Config
microGroundConfigSlots slots = defaultConfig {configLimits = either (error . show) id (mkLimits (spec residentBank)), configRetainedBytes = microRetainedBytes}
  where
    spec bytes = microSpec slots 2 chunkFigure bytes (toInteger (limitBytes (configLimits defaultConfig) StagingBank))
    residentBank = minimumBytes (spec 0) ResidentBank + 100

-- | 'configWith' for a function arena: the approved profile with the chunk figure, with some figures changed.
groundConfigWith ∷ (LimitsSpec → LimitsSpec) → Config
groundConfigWith change = configWith (\limits → change limits {specChunkBytes = chunkFigure})

-- | The chunk figure a service needs to open a function arena.
chunkFigure ∷ Integer
chunkFigure = toInteger maxPackedChunkBytes

-- ---------------------------------------------------------------------------
-- Gates

-- | A point the owner can be held at, with a signal that it arrived.
data Gate = Gate
  { gateArrived ∷ MVar ()
  , gateOpen ∷ MVar ()
  , gateArmed ∷ TVar Bool
  }

-- | A gate, armed from the start; 'disarmedGate' starts it open to nothing.
newGate ∷ IO Gate
newGate = Gate <$> newEmptyMVar <*> newEmptyMVar <*> newTVarIO True

-- | A gate that holds nothing until it is armed.
newDisarmedGate ∷ IO Gate
newDisarmedGate = Gate <$> newEmptyMVar <*> newEmptyMVar <*> newTVarIO False

armGate ∷ Gate → IO ()
armGate gate = atomically (writeTVar (gateArmed gate) True)

-- | Stop holding the owner at the gate's point (one already held stays held until the
-- gate opens).
disarmGate ∷ Gate → IO ()
disarmGate gate = atomically (writeTVar (gateArmed gate) False)

-- | Idempotent and non-blocking.
openGate ∷ Gate → IO ()
openGate gate = () <$ tryPutMVar (gateOpen gate) ()

-- | A probe that holds the owner at every point the predicate selects, until the
-- gate opens, and says it arrived.
gatedProbe ∷ (Point → Bool) → Gate → Probe
gatedProbe selects gate = Probe $ \point → do
  armed <- readTVarIO (gateArmed gate)
  if selects point && armed
    then do
      _ <- tryPutMVar (gateArrived gate) ()
      readMVar (gateOpen gate)
    else pure ()

-- | A service with the given probe whose gate is opened on every exit from the
-- body, before the service drains its owner.
withGatedServiceUsing ∷ Probe → Gate → (Service → IO a) → IO a
withGatedServiceUsing probe gate body =
  withServiceUsing defaultConfig alwaysAdmitting probe (\svc → body svc `finally` openGate gate)

-- | A service whose owner is held at the points a predicate selects, until the
-- gate opens. The gate is opened on every exit from the body, before the
-- service drains its owner, so a failed example fails instead of deadlocking
-- behind its own gate.
withGatedService ∷ Config → SessionAdmission → (Point → Bool) → Gate → (Service → IO a) → IO a
withGatedService config admission selects gate body =
  withServiceUsing config admission (gatedProbe selects gate) (\svc → body svc `finally` openGate gate)

awaitReached ∷ Gate → IO ()
awaitReached gate = bounded (readMVar (gateArrived gate))

-- ---------------------------------------------------------------------------
-- Hosts

-- | A fixture host: it can delay its eligibility, and it records what it saw.
data Host = Host
  { hostEligible ∷ TVar Bool
  , hostReady ∷ TVar Int
  , hostSettled ∷ TVar [Settlement]
  , hostSeen ∷ TVar [Maybe (Integer, Bool)]
  }

newHost ∷ Bool → IO Host
newHost eligible = Host <$> newTVarIO eligible <*> newTVarIO 0 <*> newTVarIO [] <*> newTVarIO []

-- | The endpoint of a host. When given an arena to watch, each settlement
-- records the content revision and removal state the arbitration had published
-- by the time the settlement was delivered, inside the same transaction.
hostEndpoint ∷ Service → Maybe ArenaLease → Host → Endpoint
hostEndpoint svc watch host =
  Endpoint
    { endpointReady = modifyTVar' (hostReady host) (+ 1)
    , endpointEligible = readTVar (hostEligible host)
    , endpointSettle = \settlement → do
        modifyTVar' (hostSettled host) (settlement :)
        seen <- case watch of
          Nothing → pure Nothing
          Just lease → fmap (\v → (revisionNumber (viewRevision v), False)) <$> inspectArenaSTM svc lease
        modifyTVar' (hostSeen host) (seen :)
    , endpointPrepare = Nothing
    }
  where
    revisionNumber (Revision n) = toInteger n

grant ∷ Host → IO ()
grant host = atomically (writeTVar (hostEligible host) True)

settledOf ∷ Host → IO [Settlement]
settledOf host = reverse <$> readTVarIO (hostSettled host)

seenAtSettle ∷ Host → IO [Maybe (Integer, Bool)]
seenAtSettle host = reverse <$> readTVarIO (hostSeen host)

-- ---------------------------------------------------------------------------
-- Budgets and the independent model

-- | Validated tight limits for a small extent: the smallest resident bank the
-- approved minimum-budget rule accepts, plus room for @spare@ one-cell regions,
-- and a staging bank three times its minimum (rounded up to a thousand). The edit
-- bank is a parameter. Queries name at most four regions, holds two and camera
-- descriptions four.
tightConfig ∷ (Integer, Integer, Integer) → Integer → Integer → Config
tightConfig = tightConfigStaging 3

-- | 'tightConfig' with a staging bank of the given multiple of its minimum.
tightConfigStaging ∷ Integer → (Integer, Integer, Integer) → Integer → Integer → Config
tightConfigStaging factor extent spare edit = defaultConfig {configLimits = limits, configRetainedBytes = fromInteger (stagingFor residentBank) + receiptTableBytes}
  where
    spec = tightSpec extent edit 0
    valid bytes staging = either (const Nothing) Just (mkLimits (spec bytes staging))
    smallest = fromMaybe (error "no resident bank satisfies the minimum budgets") (listToMaybe [r | r <- [100, 200 .. 4000000], Just _ <- [valid r 1000000]])
    stagingFor bytes = fromMaybe (error "no staging bank satisfies the minimum budgets") (listToMaybe [t | t <- [1000, 2000 .. 4000000], Just _ <- [valid bytes t]])
    residentBank = smallest + spare * 404
    -- the receipt table is charged in the retained bank, which the staging bank carries: both grow by it, so the rest is as it was
    limits = fromMaybe (error "tight limits are invalid") (valid residentBank (factor * stagingFor residentBank + toInteger receiptTableBytes))

-- | The limits of a tight configuration: an extent, an edit bank, a chunk figure, a resident bank and a staging bank.
tightSpec ∷ (Integer, Integer, Integer) → Integer → Integer → Integer → Integer → LimitsSpec
tightSpec (ex, ey, ez) edit chunk resident staging =
  LimitsSpec
    { specResidentBytes = resident
    , specEditBytes = edit
    , specStagingBytes = staging
    , specLoadJobs = 4
    , specQueuedCommands = 6
    , specPinsPerView = 2
    , specAgingQuanta = 3
    , specQueryRegions = 4
    , specExtentX = ex
    , specExtentY = ey
    , specExtentZ = ez
    , specHoldRegions = 2
    , specCameraRegions = 4
    , specChunkBytes = chunk
    }

-- | The smallest validated limits for a single-cell-wide extent of two levels, one
-- region per query, two commands and no holds or camera: a resident bank that
-- holds about one region, so a region that cannot be evicted leaves no room for
-- another.
microConfig ∷ Config
microConfig = microConfigSlots 2

-- | The same with a given number of command slots.
microConfigSlots ∷ Int → Config
microConfigSlots slots = microConfigWith slots 4000

-- | The same with a given number of command slots and bytes of staging above the
-- smallest valid bank.
microConfigWith ∷ Int → Integer → Config
microConfigWith slots headroom = defaultConfig {configLimits = limits, configRetainedBytes = microRetainedBytes}
  where
    spec = microSpec slots 1 0
    valid resident staging = either (const Nothing) Just (mkLimits (spec resident staging))
    smallest = fromMaybe (error "no micro bank") (listToMaybe [r | r <- [100, 150 .. 100000], Just _ <- [valid r 1000000]])
    stagingFor resident = fromMaybe (error "no micro staging") (listToMaybe [t | t <- [500, 1000 .. 1000000], Just _ <- [valid resident t]])
    -- the receipt table is charged in the retained bank, which the staging bank carries: both grow by it, so the rest is as it was
    limits = fromMaybe (error "micro limits are invalid") (valid (smallest + 100) (stagingFor smallest + headroom + toInteger receiptTableBytes))

-- | The retained allowance of a micro configuration.
microRetainedBytes ∷ Word64
microRetainedBytes = 2000 + receiptTableBytes

-- | The limits of a micro configuration: command slots, the regions of a query, a chunk figure, a resident bank and a staging bank.
microSpec ∷ Int → Integer → Integer → Integer → Integer → LimitsSpec
microSpec slots query chunk resident staging =
  LimitsSpec
    { specResidentBytes = resident
    , specEditBytes = 4096
    , specStagingBytes = staging
    , specLoadJobs = 1
    , specQueuedCommands = fromIntegral slots
    , specPinsPerView = 1
    , specAgingQuanta = 3
    , specQueryRegions = query
    , specExtentX = 1
    , specExtentY = 1
    , specExtentZ = 2
    , specHoldRegions = 0
    , specCameraRegions = 0
    , specChunkBytes = chunk
    }

-- | A source from layers @(min, max, material, shape)@ and patches, for an
-- independent expectation.
layered ∷ [(Maybe Integer, Maybe Integer, String, Int)] → [PatchSpec] → SourceSpec
layered layers patches =
  SourceSpec
    { specMaterials = foldr (\m acc → if m `elem` acc then acc else m : acc) [] [m | (_, _, m, _) ← layers]
    , specLayers = [CornerLayerSpec lo hi m shape | (lo, hi, m, shape) ← layers]
    , specPatches = patches
    }

-- | The material and corner mask of a cell, or nothing for air.
cellMaterial ∷ Cell → Maybe (String, Int)
cellMaterial = \case
  Air → Nothing
  CornerSolid m mask → Just (materialIdString m, cornerMaskValue mask)

-- | What a cell should hold, worked out from the definition and the removed
-- cells alone, sharing no code with the library.
expectedMaterial ∷ SourceSpec → [(Integer, Integer, Integer)] → (Integer, Integer, Integer) → Maybe (String, Int)
expectedMaterial spec removed at'@(x, y, z)
  | at' `elem` removed = Nothing
  | otherwise = case [value | PatchSpec px py lo hi value ← specPatches spec, px == x, py == y, lo <= z, z < hi] of
      (SpecAir : _) → Nothing
      (SpecCorner m mask : _) → if mask == 0 then Nothing else Just (m, mask)
      [] → case [layerValue l | l ← specLayers spec, maybe True (<= z) (layerMin l), maybe True (z <) (layerMax l)] of
        (found : _) → found
        [] → Nothing
  where
    layerValue l = if layerCorner l == 0 then Nothing else Just (layerMaterial l, layerCorner l)

-- | The four cells a tight extent of 2 x 1 x 2 allows in a region, as world tiles.
localCells ∷ RegionCoord → [(Integer, Integer, Integer)]
localCells (RegionCoord rx ry rz) =
  [(toInteger rx * 16 + lx, toInteger ry * 16, toInteger rz * 32 + lz) | lx ← [0, 1], lz ← [0, 1]]

-- ---------------------------------------------------------------------------
-- Doing things

-- | A client with a named arena over the soil-over-stone source.
openMain ∷ Service → Text → IO (Client, ArenaLease)
openMain svc name = do
  client <- okOf (registerClient svc)
  lease <- okOf (openArena svc client name soilOverStone) >>= await svc >>= expectSuccess
  pure (client, lease)

readCell ∷ Service → ArenaLease → TileCoord → IO CellAnswer
readCell svc lease at = okOf (cellAt svc lease at) >>= await svc >>= expectSuccess

-- | A read that waits out a refusal for a region the owner has not finished
-- evicting: that is temporary pressure, not a verdict, and it clears once the owner
-- has released the victim. Only the admitted request's reply is bounded.
readCellPatient ∷ Service → ArenaLease → TileCoord → IO CellAnswer
readCellPatient svc lease at = go
  where
    go =
      cellAt svc lease at >>= \case
        Right request → bounded (await svc request) >>= expectSuccess
        Left (RefusedBusy (BusyModel (RegionEvicting _))) → yield >> go
        Left refusal → expectationFailure ("expected success, got " <> show refusal) >> fail "unreachable"

removeCell' ∷ Service → ArenaLease → TileCoord → IO RemoveAnswer
removeCell' svc lease at = okOf (removeAt svc lease at Nothing) >>= await svc >>= expectSuccess

-- | Whether a cell answer is air.
cellIs ∷ CellAnswer → Bool
cellIs answer = cellValue answer == Air

-- | The reason an admission was refused, or nothing if it was admitted.
refusedWith ∷ Either Refused a → Maybe Refused
refusedWith = either Just (const Nothing)

-- | Validated limits: the approved profile with some figures changed.
limitsWith ∷ (LimitsSpec → LimitsSpec) → Limits
limitsWith change = either (error . show) id (mkLimits (change approved))
  where
    mib = 1024 * 1024
    approved =
      LimitsSpec
        { specResidentBytes = 256 * mib
        , specEditBytes = 64 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 128
        , specQueuedCommands = 256
        , specPinsPerView = 2
        , specAgingQuanta = 8
        , specQueryRegions = 257
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 256
        , specCameraRegions = 16384
        , specChunkBytes = 0
        }

configWith ∷ (LimitsSpec → LimitsSpec) → Config
configWith change = defaultConfig {configLimits = limitsWith change}

-- | After an example: the state is coherent, nothing is left reserved, and no
-- defect was recorded.
settleChecks ∷ Service → IO ()
settleChecks svc = do
  inspectInvariants svc >>= (`shouldBe` [])
  inspectBacked svc >>= (`shouldBe` [])
  inspectDefects svc >>= (`shouldBe` [])

-- ---------------------------------------------------------------------------
-- Waiting

-- | Wait, without a timer, for one thing: a host told, a request settled, a gate reached, one state
-- change an example's own action produces. Bounded, so a state that never arrives fails the example
-- instead of hanging the run.
--
-- The suite's rule for every bound: it covers one such wait, never a body, a synchronous call, a retry
-- loop or a drain ('waitDrain'), whose lengths follow the work to be done and the runner's load.
waitFor ∷ STM a → IO a
waitFor = bounded . atomically

-- | Wait, with no bound, for work to run out: every job or pending demand, a queue, records, banks,
-- builds or arenas given back, a history settled, and the owner's rest, quiescence, discovery and
-- reclamation. A drain that never ends is stopped by the validation group's command timeout.
waitDrain ∷ STM a → IO a
waitDrain = atomically

-- | The status of an arena the example holds the lease of, for a wait on it. A refusal is permanent,
-- so it fails the example at once instead of being retried.
heldStatusSTM ∷ Service → ArenaLease → STM ArenaStatus
heldStatusSTM svc lease =
  arenaStatusSTM svc lease
    >>= either (\refused → throwSTM (ErrorCall ("the held arena's status was refused: " <> show refused))) pure

expectRight ∷ (HasCallStack, Show e) ⇒ Either e a → IO a
expectRight = either (\e → expectationFailure ("expected success, got " <> show e) >> fail "unreachable") pure

expectSuccess ∷ (HasCallStack, Show a) ⇒ Either Settlement a → IO a
expectSuccess = either (\e → expectationFailure ("expected success, got " <> show e) >> fail "unreachable") pure

okOf ∷ (HasCallStack, Show e) ⇒ IO (Either e a) → IO a
okOf action = action >>= expectRight

-- | A hold of the owner, once, as it begins preparing a request for which the service keeps something
-- between reads (picked from 'inspectRequestScratchSTM' by the selector given): a surface after its
-- window slid, a retry after its write probe. The service is named once built.
data PreparationHold = PreparationHold
  { holdProbe ∷ Probe
  -- ^ The probe to build the service with.
  , holdService ∷ Service → IO ()
  -- ^ Name the service the probe inspects.
  , holdReached ∷ IO ()
  -- ^ Wait (bounded) until the owner is held.
  , holdRelease ∷ IO ()
  -- ^ Let the owner go on (idempotent).
  }

preparationHold ∷ (([RequestId], [RequestId]) → [RequestId]) → IO PreparationHold
preparationHold select = do
  named ← newTVarIO Nothing
  held ← newEmptyTMVarIO
  release ← newEmptyTMVarIO
  let probe = Probe $ \case
        PointPreparing rid → readTVarIO named >>= \service → forM_ service $ \svc → do
          scratch ← atomically (inspectRequestScratchSTM svc)
          when (rid `elem` select scratch) $ do
            first ← atomically (tryPutTMVar held ())
            when first (atomically (readTMVar release))
        _ → pure ()
  pure
    PreparationHold
      { holdProbe = probe
      , holdService = atomically . writeTVar named . Just
      , holdReached = bounded (atomically (readTMVar held))
      , holdRelease = atomically (void (tryPutTMVar release ()))
      }
