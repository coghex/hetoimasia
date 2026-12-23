{-# OPTIONS_GHC -fno-full-laziness #-}
-- Not -fno-cse as well, which is not needed: each 'unsafePerformIO' here is the body of a NOINLINE function of its arguments,
-- and no expression in this module repeats a call.

-- | The function arenas' fixture: a small labelled generator whose functions record each call and the thread it ran on, and
-- which the test can make fail, throw or hold; a probe that records the owner's and the generation workers' threads; and a
-- supervisor that keeps the workers it starts, so an example can cancel one and observe its completion.
--
-- The generator's world, per column @(x, y)@ with sky level @40 + x mod 3@: rock below level 10 (and below the lowest level, 0,
-- as the below material), dirt from 10 to 36, air above; the highest level is 128. So a column's chunks are those of levels 0 to
-- 63; the two above are wholly above every sky level.
--
-- The functions are the game's and pure in type; the recording is done with 'unsafePerformIO', as a game's instrumented
-- generator would. Each call of the chunk function is one application to a region, which packing makes once per chunk.
module Test.TerrainRuntime.FunctionArena.Rig
  ( -- * The generator
    Mat (..)
  , Rig (..)
  , Fault (..)
  , SkyFault (..)
  , Call (..)
  , newRig
  , generator
  , World (..)
  , uniformWorld
  , generatorOver
  , skyAt
  , expectedCell
  , expectedRuns
  , materialOf

    -- * What ran where
  , chunkCalls
  , chunkCallsOf
  , skyCalls
  , ownerThreads
  , workerThreads
  , rigProbe

    -- * Holding calls
  , holdChunk
  , awaitChunkHeld
  , releaseChunk
  , holdSky
  , awaitSkyHeld
  , releaseSky
  , setFault
  , setSkyFault

    -- * Services
  , chunkFigure
  , generatedSpec
  , generatedConfig
  , smallestResident
  , residentWithinLimit
  , droppedRegion
  , droppedColumn
  , withChunkDroppedAlone
  , withRigService
  , withRigServiceUsing
  , withRigServicePort
  , RecordingSupervisor (..)
  , recordingSupervisor
  , withSupervisedService
  , withSupervisedServiceAt
  , generationWorkers
  , workersEnded
  , banksZero
  , openGenerated
  ) where

import Control.Concurrent (ThreadId, myThreadId)
import Control.Concurrent.STM
import Control.DeepSeq (NFData (..))
import Control.Exception (ErrorCall (..), SomeException, finally, throwIO, try)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.ByteString.Char8 as BC
import Hetoimasia.Foundation.Worker (Startup (..), Worker, WorkerGroup, awaitCompletion, awaitStartup, pollCompletion, requestStop, startWorkerWith, withWorkerGroup, workerLabel)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), contentsCorners, materialIdString)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisValue)
import Data.Word (Word8)
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..), maxPackedChunkBytes)
import Data.Either (isRight)
import Hetoimasia.Terrain.Residency (Bank (..), JobInfo (..), Ledger (..), LimitsSpec (..), RegionInfo (..), allBanks, bankLedger, mkLimits, modelJobs, modelRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (minHeadroomBytes, mkStorageConfig)
import Hetoimasia.Terrain.Shape (cornerMaskValue)
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec (shouldBe)
import Test.Support.Bounded (bounded)
import Control.Monad (forM, forM_, void)
import Test.TerrainRuntime.Fixtures (column, expectSuccess, okOf, quiet, range, smallestStore, tile, waitFor)
import Test.TerrainRuntime.Storage.Harness (fsNameOf)

-- | The generator's materials.
data Mat = Rock | Dirt
  deriving stock (Bounded, Enum, Eq, Show)

instance NFData Mat where
  rnf m = m `seq` ()

-- | How the chunk function answers for a region.
data Fault
  = -- | It throws.
    Throws
  | -- | It throws once, and answers after.
    ThrowsOnce
  | -- | It answers a solid filling the chunk, which is above the sky level where the chunk meets it.
    SolidAbove
  deriving stock (Eq, Show)

-- | How the sky-level function answers for a column.
data SkyFault = SkyThrows | SkyOutside
  deriving stock (Eq, Show)

-- | One call of one of the generator's functions, and the thread it ran on.
data Call = ChunkCall !RegionCoord !ThreadId | SkyCall !Column !ThreadId
  deriving stock (Eq, Show)

data Rig = Rig
  { rigCalls ∷ TVar [Call]
  , rigWorkers ∷ TVar (Set ThreadId)
  , rigOwner ∷ TVar (Set ThreadId)
  , rigFaults ∷ TVar (Map RegionCoord Fault)
  , rigSkyFaults ∷ TVar (Map Column SkyFault)
  , -- | Every sky-level call throws.
    rigSkyAll ∷ TVar Bool
  , rigHolds ∷ TVar (Set RegionCoord)
  , rigHeld ∷ TVar (Set RegionCoord)
  , rigSkyHolds ∷ TVar (Set Column)
  , rigSkyHeld ∷ TVar (Set Column)
  }

newRig ∷ IO Rig
newRig = Rig <$> newTVarIO [] <*> newTVarIO Set.empty <*> newTVarIO Set.empty <*> newTVarIO Map.empty <*> newTVarIO Map.empty <*> newTVarIO False <*> newTVarIO Set.empty <*> newTVarIO Set.empty <*> newTVarIO Set.empty <*> newTVarIO Set.empty

-- | The column's sky level.
skyAt ∷ Column → Integer
skyAt c = 40 + toInteger (axisValue (columnX c)) `mod` 3

-- | The generator over the rig, with the lowest and highest levels given: the uniform world.
generator ∷ Rig → GeneratorSpec Mat
generator rig = generatorOver rig uniformWorld

-- | A world the rig's generator answers: each column's sky level, and the stretches of each column of a chunk, from the chunk's
-- bottom up. The rig records, holds and faults its calls whatever the world.
data World = World
  { worldSky ∷ Column → Integer
  , worldChunk ∷ RegionCoord → Word8 → Word8 → [Stretch Mat]
  }

-- | The world of the module's description, the same in every column of a chunk.
uniformWorld ∷ World
uniformWorld = World skyAt (\region _ _ → stretchesOf region)

-- | The generator over the rig answering a world, between levels 0 and 128.
generatorOver ∷ Rig → World → GeneratorSpec Mat
generatorOver rig world =
  GeneratorSpec
    { genMaterialName = \case
        Rock → "rock"
        Dirt → "dirt"
    , genBelow = BelowBlock Rock
    , genLowest = 0
    , genHighest = 128
    , genSkyLevel = skyOf rig world
    , genChunk = chunkOf rig world
    }

{-# NOINLINE skyOf #-}
skyOf ∷ Rig → World → Column → Integer
skyOf rig world c = unsafePerformIO $ do
  tid ← myThreadId
  atomically (modifyTVar' (rigCalls rig) (SkyCall c tid :))
  waitWhileHeld (rigSkyHolds rig) (rigSkyHeld rig) c
  everywhere ← readTVarIO (rigSkyAll rig)
  fault ← Map.lookup c <$> readTVarIO (rigSkyFaults rig)
  case (everywhere, fault) of
    (True, _) → throwIO (ErrorCall "the sky-level function threw")
    (_, Just SkyThrows) → throwIO (ErrorCall "the sky-level function threw for this column")
    (_, Just SkyOutside) → pure 1000
    _ → pure (worldSky world c)

{-# NOINLINE chunkOf #-}
chunkOf ∷ Rig → World → RegionCoord → Word8 → Word8 → [Stretch Mat]
chunkOf rig world region = let answer = chunkCall rig region in \x y → fromMaybe (worldChunk world region x y) answer

-- | One application of the chunk function to a region, recorded, held and faulted as the rig says: the stretches every column of
-- the chunk has when a fault answers them, and nothing when the world does. The recording returns a value, not a function: the
-- column function closes over it.
{-# NOINLINE chunkCall #-}
chunkCall ∷ Rig → RegionCoord → Maybe [Stretch Mat]
chunkCall rig region = unsafePerformIO $ do
  tid ← myThreadId
  atomically (modifyTVar' (rigCalls rig) (ChunkCall region tid :))
  waitWhileHeld (rigHolds rig) (rigHeld rig) region
  fault ← atomically $ do
    faults ← readTVar (rigFaults rig)
    let fault = Map.lookup region faults
    case fault of
      Just ThrowsOnce → writeTVar (rigFaults rig) (Map.delete region faults)
      _ → pure ()
    pure fault
  case fault of
    Just Throws → throwIO (ErrorCall "the chunk function threw")
    Just ThrowsOnce → throwIO (ErrorCall "the chunk function threw once")
    Just SolidAbove → pure (Just [SolidStretch 32 Dirt FullBlock])
    Nothing → pure Nothing

-- | A chunk's stretches from its bottom up, the same for each of its columns.
stretchesOf ∷ RegionCoord → [Stretch Mat]
stretchesOf (RegionCoord _ _ rz) = case rz of
  0 → [SolidStretch 10 Rock FullBlock, SolidStretch 22 Dirt FullBlock]
  1 → [SolidStretch 4 Dirt FullBlock]
  _ → []

waitWhileHeld ∷ Ord k ⇒ TVar (Set k) → TVar (Set k) → k → IO ()
waitWhileHeld holds held key = do
  holding ← Set.member key <$> readTVarIO holds
  if not holding
    then pure ()
    else do
      atomically (modifyTVar' held (Set.insert key))
      atomically (readTVar holds >>= check . not . Set.member key)
      atomically (modifyTVar' held (Set.delete key))

-- | The fixture's cell, worked out from the world's description alone: the material's name, or nothing for air.
expectedCell ∷ Integer → Integer → Integer → Maybe String
expectedCell x _ z
  | z < 10 = Just "rock"
  | z >= 128 || z >= 40 + x `mod` 3 = Nothing
  | z < 36 = Just "dirt"
  | otherwise = Nothing

-- | The fixture's runs of a column's levels @[lo, hi)@: maximal ranges of one value.
expectedRuns ∷ Integer → Integer → Integer → Integer → [(Integer, Integer, Maybe String)]
expectedRuns x y lo hi = foldr merge [] [(z, z + 1, expectedCell x y z) | z ← boundaries]
  where
    -- the levels where a value can change, and every level of a short range
    boundaries = [lo .. hi - 1]
    merge (a, b, v) ((a', b', v') : rest) | v == v' && b == a' = (a, b', v) : rest
    merge run rest = run : rest

-- | A cell's material name, or nothing for air.
materialOf ∷ Cell → Maybe String
materialOf = \case
  Air → Nothing
  CornerSolid m mask → if cornerMaskValue mask == 15 then Just (materialIdString m) else Just (materialIdString m <> "?")
  CornerExact contents → Just (show (contentsCorners contents))

chunkCalls ∷ Rig → IO [RegionCoord]
chunkCalls rig = (\calls → [r | ChunkCall r _ ← calls]) <$> readTVarIO (rigCalls rig)

chunkCallsOf ∷ Rig → RegionCoord → IO Int
chunkCallsOf rig region = length . filter (== region) <$> chunkCalls rig

skyCalls ∷ Rig → IO [(Column, ThreadId)]
skyCalls rig = (\calls → [(c, t) | SkyCall c t ← calls]) <$> readTVarIO (rigCalls rig)

ownerThreads ∷ Rig → IO (Set ThreadId)
ownerThreads = readTVarIO . rigOwner

workerThreads ∷ Rig → IO (Set ThreadId)
workerThreads = readTVarIO . rigWorkers

-- | A probe that records the generation workers' threads (their startup gate) and every other point's thread (the owner's),
-- then runs the given probe.
rigProbe ∷ Rig → Probe → Probe
rigProbe rig (Probe inner) = Probe $ \point → do
  tid ← myThreadId
  case point of
    PointGenerationStartup _ → atomically (modifyTVar' (rigWorkers rig) (Set.insert tid))
    _ → atomically (modifyTVar' (rigOwner rig) (Set.insert tid))
  inner point

-- | Hold the chunk function's calls for a region from now until 'releaseChunk'.
holdChunk ∷ Rig → RegionCoord → IO ()
holdChunk rig region = atomically (modifyTVar' (rigHolds rig) (Set.insert region))

-- | Wait (bounded) until a call for the region is held.
awaitChunkHeld ∷ Rig → RegionCoord → IO ()
awaitChunkHeld rig region = bounded (atomically (readTVar (rigHeld rig) >>= check . Set.member region))

releaseChunk ∷ Rig → RegionCoord → IO ()
releaseChunk rig region = atomically (modifyTVar' (rigHolds rig) (Set.delete region))

holdSky ∷ Rig → Column → IO ()
holdSky rig c = atomically (modifyTVar' (rigSkyHolds rig) (Set.insert c))

awaitSkyHeld ∷ Rig → Column → IO ()
awaitSkyHeld rig c = bounded (atomically (readTVar (rigSkyHeld rig) >>= check . Set.member c))

releaseSky ∷ Rig → Column → IO ()
releaseSky rig c = atomically (modifyTVar' (rigSkyHolds rig) (Set.delete c))

setFault ∷ Rig → RegionCoord → Maybe Fault → IO ()
setFault rig region fault = atomically (modifyTVar' (rigFaults rig) (Map.alter (const fault) region))

setSkyFault ∷ Rig → Column → Maybe SkyFault → IO ()
setSkyFault rig c fault = atomically (modifyTVar' (rigSkyFaults rig) (Map.alter (const fault) c))

-- | The largest packed chunk, as the chunk figure a service needs to open a generator.
chunkFigure ∷ Integer
chunkFigure = toInteger maxPackedChunkBytes

-- | Small limits for a function arena: the chunk figure, the given load-job slots and resident bank, queries of at most two
-- regions, and an extent of the columns @(0, 0)@ and @(1, 0)@ of each region, which the examples under these limits read.
generatedSpec ∷ Integer → Integer → LimitsSpec
generatedSpec slots resident =
  LimitsSpec
    { specResidentBytes = resident
    , specEditBytes = 4096
    , specStagingBytes = 128 * 1024 * 1024
    , specLoadJobs = slots
    , specQueuedCommands = 6
    , specPinsPerView = 2
    , specAgingQuanta = 3
    , specQueryRegions = 2
    , specExtentX = 2
    , specExtentY = 1
    , specExtentZ = 32
    , specHoldRegions = 2
    , specCameraRegions = 4
    , specChunkBytes = chunkFigure
    }

generatedConfig ∷ Integer → Integer → Config
generatedConfig slots resident = defaultConfig {configLimits = either (error . show) id (mkLimits (generatedSpec slots resident))}

-- | The smallest resident bank, to the hundred bytes, the model accepts with the given load-job slots and the chunk figure.
smallestResident ∷ Integer → Integer
smallestResident slots = case [r | r ← [1000, 1100 ..], isRight (mkLimits (generatedSpec slots r))] of
  r : _ → r
  [] → error "no resident bank is accepted"

-- | The resident bank's bytes in use are within its limit.
residentWithinLimit ∷ Service → IO ()
residentWithinLimit svc = do
  l ← (`bankLedger` ResidentBank) <$> inspectModel svc
  (ledgerOccupied l + ledgerReserved l <= ledgerLimit l) `shouldBe` True

-- | The region 'withChunkDroppedAlone' drops the chunk of, and the column of its detail.
droppedRegion ∷ RegionCoord
droppedRegion = RegionCoord 0 0 1

droppedColumn ∷ Column
droppedColumn = column 0 0

-- | A service with the given load-job slots in which 'droppedRegion' has detail and its chunk was dropped alone, handed to the
-- body with the arena's lease once every read of the setup has answered. The detail is levels 32 to 39 of 'droppedColumn',
-- which ends at its sky level (40), and level 41.
--
-- The setup reads those levels below the sky level, which generates the chunk; then, with the calls of four other regions held,
-- reads a cell of each, so that every load-job slot is taken; then reads level 41, which names the region and asks for no
-- chunk. The resident bank is one byte short of what that last admission needs, so it takes the one victim it may: the chunk,
-- alone, since the admission names the region and the regions with jobs are kept. The bank is sized from a first service that
-- does the same over a large bank, and measures what that admission brings the bank's bytes in use to. Every hold is then let
-- go, so the four other regions and level 41 are answered, and their reservations return.
withChunkDroppedAlone ∷ Rig → Integer → Probe → (Service → ArenaLease → IO a) → IO a
withChunkDroppedAlone rig slots probe body = do
  calibration ← newRig
  needed ← withRigService calibration (generatedConfig slots (256 * 1024 * 1024)) $ \svc → do
    (_, lease) ← openGenerated svc calibration "main"
    void (setUp calibration svc lease)
    l ← (`bankLedger` ResidentBank) <$> inspectModel svc
    pure (toInteger (ledgerOccupied l + ledgerReserved l))
  withRigServiceUsing rig (generatedConfig slots (needed - 1)) probe $ \svc → do
    (_, lease) ← openGenerated svc rig "main"
    finish ← setUp rig svc lease
    waitFor $ do
      m ← inspectModelSTM svc
      check (or [regionChunkBytes i == Nothing | i ← modelRegions m, regionCoord i == droppedRegion])
    finish
    body svc lease
  where
    others = [RegionCoord (1 + i) 0 0 | i ← [0 .. 3]]
    setUp r svc lease = do
      void (okOf (columnAt svc lease droppedColumn (range 32 40)) >>= await svc >>= expectSuccess)
      forM_ others (holdChunk r)
      pending ← forM others $ \o → okOf (cellAt svc lease (tile (16 * toInteger (regionX o)) 0 12))
      above ← okOf (cellAt svc lease (tile 0 0 41))
      waitFor (inspectModelSTM svc >>= \m → check (or [jobRegion j == droppedRegion | j ← modelJobs m]))
      pure $ do
        forM_ others (releaseChunk r)
        forM_ pending (\p → void (await svc p >>= expectSuccess))
        void (await svc above >>= expectSuccess)

-- | A service built with the rig's probe over the given one, on the standalone supervisor; every hold is let go on every exit
-- from the body, before the service drains.
withRigService ∷ Rig → Config → (Service → IO a) → IO a
withRigService rig config = withRigServiceUsing rig config noProbe

withRigServiceUsing ∷ Rig → Config → Probe → (Service → IO a) → IO a
withRigServiceUsing rig config probe = withRigServicePort rig config probe id

-- | 'withRigServiceUsing' over a storage port the caller adjusts (its seam, say).
withRigServicePort ∷ Rig → Config → Probe → (StoragePort → StoragePort) → (Service → IO a) → IO a
withRigServicePort rig config probe adjust body = do
  supervisor ← recordingSupervisor
  withSupervisedServiceWith supervisor config (rigProbe rig probe) adjust (const (pure ())) (\svc → body svc `finallyRelease` rig)

-- | Let go of every hold, whatever the body did.
finallyRelease ∷ IO a → Rig → IO a
finallyRelease action rig = action `finally` atomically (writeTVar (rigHolds rig) Set.empty >> writeTVar (rigSkyHolds rig) Set.empty)

-- | The workers a supervisor started, by label, for an example to cancel and observe.
data RecordingSupervisor = RecordingSupervisor
  { recSupervisor ∷ WorkerGroup → Supervisor
  , recWorkers ∷ TVar [Worker ()]
  }

recordingSupervisor ∷ IO RecordingSupervisor
recordingSupervisor = do
  seen ← newTVarIO []
  pure $
    RecordingSupervisor
      { recSupervisor = \group → Supervisor $ \definition → do
          started ← startWorkerWith group definition (\worker → atomically (modifyTVar' seen (worker :))) awaitStartup
          case started of
            Right (worker, Acknowledged) → pure (OwnerControl (atomically (requestStop worker)) (() <$ awaitCompletion worker))
            _ → throwIO (ErrorCall "a worker was not started")
      , recWorkers = seen
      }

-- | The generation workers the supervisor started, in the order they were started.
generationWorkers ∷ RecordingSupervisor → IO [Worker ()]
generationWorkers rec = reverse . filter (("terrain.runtime.generation" `Text.isPrefixOf`) . workerLabel) <$> readTVarIO (recWorkers rec)

-- | Whether every worker the supervisor started has completed.
workersEnded ∷ RecordingSupervisor → IO Bool
workersEnded rec = atomically (readTVar (recWorkers rec) >>= fmap (all isJust) . mapM pollCompletion)

-- | A service on the given recording supervisor, with real files in a temporary directory, as the suite's own services are.
withSupervisedService ∷ RecordingSupervisor → Config → Probe → (Service → IO a) → IO a
withSupervisedService rec config probe = withSupervisedServiceAt rec config probe (const (pure ()))

-- | 'withSupervisedService', giving @atBoundary@ how the service's scope ended where it ends: inside the worker group's scope,
-- before the group joins anything, so what it sees is what the service's own end did.
withSupervisedServiceAt ∷ RecordingSupervisor → Config → Probe → (Either SomeException a → IO ()) → (Service → IO a) → IO a
withSupervisedServiceAt rec config probe = withSupervisedServiceWith rec config probe id

withSupervisedServiceWith ∷ RecordingSupervisor → Config → Probe → (StoragePort → StoragePort) → (Either SomeException a → IO ()) → (Service → IO a) → IO a
withSupervisedServiceWith rec config probe adjust atBoundary body =
  withSystemTempDirectory "hetoimasia-terrain-arenas" $ \dir → do
    name ← fsNameOf dir
    storage ← either (fail . show) pure (mkStorageConfig [name] minHeadroomBytes)
    withWorkerGroup $ \group → do
      outcome ← try (withTerrainService (smallestStore config) (Ports alwaysAdmitting (recSupervisor rec group) quiet probe (adjust (storagePort group storage (BC.pack dir)))) body)
      atBoundary outcome
      either throwIO pure outcome

-- | Every bank of the model holds nothing.
banksZero ∷ Service → IO ()
banksZero svc = do
  m ← inspectModel svc
  [(b, ledgerOccupied l, ledgerReserved l) | b ← allBanks, let l = bankLedger m b, ledgerOccupied l /= 0 || ledgerReserved l /= 0] `shouldBe` []

-- | A client with a named arena over the rig's generator.
openGenerated ∷ Service → Rig → Text → IO (Client, ArenaLease)
openGenerated svc rig name = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client name (generator rig)) >>= await svc >>= expectSuccess
  pure (client, lease)
