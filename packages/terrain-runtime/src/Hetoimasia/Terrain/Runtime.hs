-- | The scoped, transactional terrain service (TRA-4).
--
-- One dedicated owner thread is the sole writer of arena contents: the resident
-- detail, the retained changes, the content revision. The public port below is
-- bookkeeping: it admits requests without blocking, cancels, releases and closes,
-- and it never mutates terrain. Every accepted request reaches exactly one
-- terminal outcome ('Settlement'), and a removal commits its content change, its
-- revision and its successful settlement in one transaction that also decides
-- cancellation, the parent session's admission and the arena's closure.
--
-- == Using it
--
-- 'withTerrainService' builds the service inside the caller's scopes, starts its
-- owner through the injected 'Supervisor', runs the body, and on every exit
-- closes admission, settles what is pending, and waits until the owner and every
-- outstanding borrow have ended before it returns. A client is registered with
-- 'registerClient'; 'openArena' and 'attachArena' yield leases; 'cellAt',
-- 'columnAt', 'surfaceAt' and 'removeAt' are requests through a lease, each
-- admitted at once or refused with a reason ('Refused'), never blocked.
--
-- See the package README for the state ownership table, the invariants and the
-- bounds.
module Hetoimasia.Terrain.Runtime
  ( -- * The service
    Service
  , Config (..)
  , ConfigError (..)
  , defaultConfig
  , Ports (..)
  , StoragePort
  , storagePort
  , SessionAdmission (..)
  , alwaysAdmitting
  , Supervisor (..)
  , OwnerControl (..)
  , standaloneSupervisor
  , withTerrainService
  , closeService
  , awaitOwnerStopped
  , awaitClosed

    -- * Diagnostics seam
  , Probe (..)
  , Point (..)
  , noProbe
  , Defect (..)

    -- * Authority
  , Client
  , ArenaLease
  , Request
  , registerClient
  , endClient
  , releaseLease

    -- * Requests
  , Pending
  , pendingRequest
  , Settlement (..)
  , Answer (..)
  , CellAnswer (..)
  , ColumnAnswer (..)
  , SurfaceAnswer (..)
  , RemoveAnswer (..)
  , ReplaceAnswer (..)
  , GrowAnswer (..)
  , RetryAnswer (..)
  , StorageFault (..)
  , FullWhy (..)
  , IntegritySource (..)
  , faultCode
  , Failure (..)
  , GeneratorFailure (..)
  , Refused (..)
  , BusyWhy (..)
  , Precondition (..)
  , CancelResult (..)
  , openArena
  , OpenOptions (..)
  , defaultOpenOptions
  , openArenaOptions
  , openGeneratedArena
  , openGeneratedArenaOptions
  , ExactCorners (..)
  , openGeneratedArenaCorners
  , exactCornersSTM
  , attachArena
  , attachArenaFrom
  , creatorLeaseSTM
  , cellAt
  , columnAt
  , surfaceAt
  , removeAt
  , narrowAt
  , replaceAt
  , acknowledgeReceipt
  , acknowledgeReceiptSTM
  , inspectReceiptsSTM
  , ReplacementCeilings (..)
  , inspectReplacementCeilingsSTM
  , inspectRetiringReceiptSlotsSTM
  , ReceiptTable
  , receiptTableBytes
  , inspectReceiptTableSTM
  , Cmd
  , Req
  , inspectRequestSTM
  , inspectRequestEntrySTM
  , knowledgeAt
  , KnowledgeAnswer (..)
  , editedIn
  , EditedAnswer
  , editedIncarnation
  , editedContent
  , editedRegions
  , regionEdited
  , growArena
  , retryArena
  , arenaStatus
  , arenaStatusSTM
  , ArenaStatus (..)
  , StorageState (..)
  , DiscoveryState (..)
  , inspectEditBankSTM
  , inspectStorageQueuedSTM
  , inspectStoragePressedSTM
  , markOf
  , PressureMark
  , perArenaBound
  , compileAccountFor
  , Condition (..)
  , await
  , cancelPending

    -- * View demand
  , View
  , DemandReceipt (..)
  , openView
  , setViewDemand
  , ViewDemand
  , setViewDemandTracked
  , viewLoadFailuresSTM
  , clearViewDemand
  , closeView

    -- * Snapshots
  , Snapshot
  , SnapshotCell (..)
  , snapshotCell
  , snapshotIncarnation
  , snapshotRevision
  , snapshotGeneration
  , withSnapshot

    -- * Regional snapshots
  , RegionBorrow
  , RegionSnapshot
  , RegionPart (..)
  , requestRegionSnapshot
  , regionBorrowSnapshot
  , releaseRegionBorrow
  , releaseRegionBorrowSTM
  , withRegionSnapshot
  , regionSnapshotIncarnation
  , regionSnapshotContentRevision
  , regionSnapshotKnowledgeRevision
  , regionSnapshotGeneration
  , RegionGround (..)
  , regionSnapshotGround
  , regionSnapshotRegions
  , regionTerrain
  , regionKnowledge
  , regionChanges
  , regionCell
  , regionCellKnowledge
  , regionSnapshotFootprint
  , regionSnapshotReservation
  , generatedRegionSnapshotReservation
  , RegionWork
  , regionSnapshotWork
  , workColumnsRead
  , workRunsRead
  , workClasses
  , workPieces
  , workEvaluations
  , workPerLevelEvaluations

    -- * Inspection
  , inspectInvariants
  , inspectBacked
  , inspectBackedAssumingSTM
  , inspectCompileSTM
  , backedAtRestSTM
  , backedQuiescentSTM
  , inspectIdleRepeatsSTM
  , inspectRequestScratchSTM
  , inspectStorageJobsSTM
  , inspectPreparedGrowthJobSTM
  , inspectMaintenanceFirstSTM
  , inspectPendingExtraSTM
  , inspectSurfaceWindowsSTM
  , inspectModel
  , inspectModelSTM
  , inspectDefects
  , inspectSnapshotBytes
  , inspectRetainedChargesSTM
  , inspectRegionalSTM
  , RegionalCharge
  , regionalChargeHold
  , regionalChargeRegions
  , regionalChargeReserved
  , regionalChargeFootprint
  , regionalChargeTaken
  , inspectStagedReadSTM
  , StagedReadKept
  , stagedKeptAnswer
  , stagedKeptPrepared
  , stagedKeptDemands
  , stagedKeptRegionsNamed
  , inspectLimits
  , analysedChunkBytes
  , inspectConfig
  , LimitRow (..)
  , inspectCensusSTM
  , Census
  , censusArenas
  , censusRequests
  , censusBorrows
  , censusRunning
  , ArenaCensus
  , censusArena
  , censusRetiring
  , censusRegionBytes
  , censusRetainedBytes
  , censusWideReceipts
  , RequestCensus
  , censusRegions
  , censusRemoval
  , censusCells
  , censusKind
  , censusOpenings
  , RecordKind (..)
  , censusModelRecord
  , censusSettled
  , censusGhost
  , RunningWork
  , runningJobs
  , runningPreparation
  , runningHolds
  , runningViews
  , runningRegional
  , JobWork
  , jobWorkJob
  , jobWorkArena
  , jobWorkRegion
  , jobWorkGrantedResident
  , jobWorkGrantedScratch
  , jobWorkResident
  , jobWorkScratch
  , jobWorkSlots
  , PreparationWork
  , preparationRequest
  , preparationArena
  , preparationRemoval
  , preparationRecordBytes
  , preparationResident
  , preparationStaging
  , preparationEdit
  , inspectReadmissionWaits
  , inspectReadmissionWaitsSTM
  , inspectArena
  , inspectArenaSTM
  , stagedRemovalChanges
  , stagedEditEffect
  , StagedEffect (..)
  , serviceAdmitting
  , ArenaView (..)
  ) where

import Control.Concurrent.STM
import Control.Exception (Exception, ExceptionWithContext, SomeException, mask, rethrowIO, throwIO, try, tryWithContext)
import Control.Monad (forM, void, when)
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Unique (newUnique)
import Hetoimasia.Foundation.Log (Logger)
import Hetoimasia.Foundation.Resource (withResource)
import Hetoimasia.Foundation.Worker (StartOutcome (..), WorkerGroup, awaitCompletion, requestStop, startWorker)
import Hetoimasia.Terrain.Cell (Cell, Column (..), ZRange)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord (..), decomposeTile)
import Hetoimasia.Terrain.Query (defaultQueryLimits)
import qualified Hetoimasia.Terrain.Residency as R
import Data.Word (Word64)
import Hetoimasia.Terrain.Residency (ArenaId, Model, RegionDemand, Revision)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Resident (Resident, columnIndexBytes, residentColumns, residentSegments)
import Hetoimasia.Terrain.Segment (segmentMetadataBytes, segmentPayloadBytes, segmentStart)
import Hetoimasia.Terrain.Runtime.Internal.Chain (chainSteps)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Runtime.Internal.Owner (handWork, ownerDefinition)
import Hetoimasia.Terrain.Runtime.Internal.Generation (generationDefinition)
import Hetoimasia.Terrain.Runtime.Internal.Receipts (ReceiptTable, packedTiles, slotWidths, slotsHeld, slotsReserved)
import Hetoimasia.Terrain.Runtime.Receipt (Acknowledgment, OperationId, ReceiptRequest, receiptSlotEntries, receiptTableBytes)
import Hetoimasia.Terrain.Runtime.Internal.Snapshot
import Hetoimasia.Terrain.Runtime.Internal.Types
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Generated (GeneratorSpec, heldRegions)
import Control.DeepSeq (NFData)
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..), storagePort)
import Hetoimasia.Terrain.Runtime.Backed.Fault (FullWhy (..), IntegritySource (..), StorageFault (..), faultCode)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy
  ( RegionGround (..)
  , RegionPart (..)
  , RegionSnapshot
  , RegionWork
  , regionCell
  , regionChanges
  , regionCellKnowledge
  , regionKnowledge
  , generatedReservation
  , regionReservation
  , regionSnapshotContentRevision
  , regionSnapshotGeneration
  , regionSnapshotIncarnation
  , regionSnapshotKnowledgeRevision
  , regionSnapshotRegions
  , regionSnapshotGround
  , regionSnapshotWork
  , regionTerrain
  , snapshotFootprint
  , workClasses
  , workColumnsRead
  , workEvaluations
  , workPerLevelEvaluations
  , workPieces
  , workRunsRead
  )
import Hetoimasia.Terrain.Runtime.Internal.Backed (contenders, backedInvariants, editBankChecked, markOf, pressureMark, removalStagingChecked, queryKeepChecked)
import qualified Hetoimasia.Terrain.Runtime.Storage.Internal.Service as Storage
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (EditBankSpec (..), Ledger (..), defaultEditBankSpec, ledgers, newAdmission)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition (..), GrowthView (..), Usage (..), conditions, growthView, storeHeader, usage)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (defaultStoreSpec, mkStoreConfig)
import Hetoimasia.Terrain.Connectivity (defaultConnectivityLimits)
import qualified Hetoimasia.Terrain.Connectivity as C
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Discovery (defaultDiscoveryLimits)
import Hetoimasia.Terrain.Source (SourceSpec, defaultSourceLimits)

-- | The approved host profile: four arenas, 64 leases and eight views, with
-- the residency model's default banks.
defaultConfig ∷ Config
defaultConfig =
  Config
    { configLimits = R.defaultLimits
    , configMaxArenas = 4
    , configMaxLeases = 64
    , configMaxViews = 8
    , configMaxClients = 256
    , configSourceLimits = defaultSourceLimits
    , configQueryLimits = defaultQueryLimits
    , configFirstIdentity = 0
    , configFirstRevision = 0
    , configRetainedBytes = 16 * 1024 * 1024
    , configStore = defaultStoreSpec
    , configEditBank = defaultEditBankSpec
    , configConnectivity = defaultConnectivityLimits
    , configDiscovery = defaultDiscoveryLimits
    , configGenerationWorkers = 2
    , configFundExactCorners = False
    }

-- | What the service borrows. Each is narrow: the parent session's admission as
-- a transaction the service can read inside its arbitration, the supervision
-- capability that starts the owner, a logger, and a diagnostics seam.
data Ports = Ports
  { portAdmission ∷ !SessionAdmission
  , portSupervisor ∷ !Supervisor
  , portLogger ∷ !Logger
  , portProbe ∷ !Probe
  , -- | Where and how the arenas' private files are kept: the storage backend runs inside
    -- the service's own scope, its two workers in this port's group.
    portStorage ∷ !StoragePort
  }

-- | A session that is always open.
alwaysAdmitting ∷ SessionAdmission
alwaysAdmitting = SessionAdmission (pure True)

-- | The owner could not be started.
data OwnerNotStarted = OwnerNotStarted
  deriving stock (Show)

instance Exception OwnerNotStarted

-- | A supervisor that starts the owner in a worker group the caller owns and
-- drains. The application supplies its own through the runtime's supervision
-- ("Hetoimasia.Terrain.Runtime.Supervised").
standaloneSupervisor ∷ WorkerGroup → Supervisor
standaloneSupervisor group = Supervisor $ \definition →
  startWorker group definition >>= \case
    Started worker → pure (OwnerControl (atomically (requestStop worker)) (() <$ awaitCompletion worker))
    StartupFailed _ _ → throwIO OwnerNotStarted
    StartRejected _ → throwIO OwnerNotStarted

-- | Run a body with a terrain service.
--
-- The service is built in a 'withResource' scope whose release is non-blocking
-- bookkeeping (closing admission and settling what is pending). The wait for
-- the owner and for every borrower to end is in the protected boundary around
-- the body, outside any uninterruptible release, and it has no deadline: a
-- borrower that never returns keeps the service, and so its dependencies, alive.
withTerrainService ∷ Config → Ports → (Service → IO a) → IO a
withTerrainService config ports body = do
  -- Everything the configuration says is validated before anything starts: the store's
  -- allowance, the edit bank's division (for the configured arenas), the model's banks, and the
  -- compile account beside them (owner decision 2026-11-13, option B).
  storeConfig <- either (throwIO . ConfigStore) pure (mkStoreConfig (configStore config))
  editBank <- either throwIO pure (editBankChecked (configEditBank config) {ebsArenas = toInteger (configMaxArenas config)})
  either throwIO pure removalStagingChecked
  either throwIO pure (queryKeepChecked config)
  limits <- either throwIO pure (modelLimitsChecked config)
  when (configGenerationWorkers config < 1) (throwIO (ConfigGenerationWorkers (configGenerationWorkers config)))
  compileBank <- either throwIO pure (compileBankChecked (configMaxArenas config) (configConnectivity config))
  bank <- newTVarIO (newAdmission editBank)
  -- The storage backend's scope encloses the service's: the owner drains and closes its
  -- arenas' files first, then the backend closes whatever is left, joins its workers and
  -- composes its kept failures into this scope's end.
  Storage.withStorageService (Storage.StoragePorts bank (spGroup sp) (portLogger ports) (spSeam sp) (spConfig sp)) $ \storage →
   withResource (acquire limits storage bank storeConfig compileBank) (\svc → atomically (closeServiceSTM svc)) $ \svc →
    -- Everything from the owner's start to the end of the drain is masked, so
    -- there is no window between a started owner and the drain that will join it:
    -- the start's own wait is interruptible, and the foundation's start drains a
    -- worker it could not acknowledge before it propagates.
    mask $ \restore → do
      -- THE OWNER STARTS FIRST, then the generation workers, each under the owner's supervision and policy and through its
      -- startup to its acknowledgement (its guard is registered by then). A worker that exits before it acknowledges fails the
      -- construction: the service is closed, and the owner and every worker started are stopped and joined.
      started <- try (superviseOwner (portSupervisor ports) (ownerDefinition svc))
      owner <- case started of
        Left (failure ∷ SomeException) → do
          atomically (modifySt svc (\st → st {stateOwner = OwnerStopped}))
          throwIO failure
        Right control → pure control
      workers <- startWorkers svc owner [0 .. configGenerationWorkers config - 1] []
      -- The body runs to its end or its failure; the drain then runs whatever
      -- happened. The body's own failure, with its context, is the one that
      -- propagates; an interruption received while draining is delivered after it.
      outcome <- tryWithContext (restore (body svc))
      late <- drain svc owner workers
      case outcome of
        Right result → maybe (pure result) rethrowIO late
        Left primary → rethrowIO (primary ∷ ExceptionWithContext SomeException)
  where
    sp = portStorage ports
    acquire limits storage bank storeConfig compileBank = do
      tag <- newUnique
      var <- newTVarIO (initialState config limits)
      pure (Service tag var config (portAdmission ports) (portLogger ports) (portProbe ports) storage bank (spDirectory sp) storeConfig compileBank (spBuildRefusal sp) (spGroundWithheld sp))
    -- Close admission, ask the owner to stop, and wait for both proofs: the
    -- owner's worker has published its terminal outcome, and no borrower is
    -- outstanding. There is no deadline and no detach. Any exception received
    -- while waiting, of whatever type (a cancellation can deliver any), is
    -- remembered with its context, not obeyed, and returned.
    startWorkers _ _ [] started = pure (reverse started)
    startWorkers svc owner (index : rest) started =
      try (superviseOwner (portSupervisor ports) (generationDefinition svc index)) >>= \case
        Left (failure ∷ SomeException) → do
          abandon svc owner started
          throwIO failure
        Right control → startWorkers svc owner rest (control : started)
    -- A construction that fails after the owner started closes the service, and stops and joins the owner and the workers it
    -- started. The join is the drain's: an exception received while it waits is not obeyed, so the construction's failure
    -- propagates only once they have ended.
    abandon svc owner workers = do
      atomically (closeServiceSTM svc)
      stopOwner owner
      mapM_ stopOwner workers
      void (protectedWait (awaitOwnerEnd owner >> mapM_ awaitOwnerEnd workers) Nothing)
    -- The scope's end waits for the generation workers, each of which ends after the call it runs returns, but never for a
    -- caller's own sky-level call: that runs on the caller's thread.
    drain svc owner workers = do
      atomically (closeServiceSTM svc)
      stopOwner owner
      mapM_ stopOwner workers
      protectedWait retired Nothing
      where
        retired = do
          awaitOwnerEnd owner
          mapM_ awaitOwnerEnd workers
          st <- readSt svc
          check (stateBorrowers st == 0)
    -- Wait for a condition with no deadline. Any exception received while waiting is remembered with its context, the first one
    -- kept, and returned once the condition holds.
    protectedWait condition late =
      tryWithContext (atomically condition) >>= \case
        Right () → pure late
        Left (interruption ∷ ExceptionWithContext SomeException) → protectedWait condition (maybe (Just interruption) Just late)

-- | Wait until the owner has ended, however it ended. There is no deadline.
awaitOwnerStopped ∷ Service → IO ()
awaitOwnerStopped svc = atomically $ do
  st <- readSt svc
  check (stateOwner st == OwnerStopped)

-- | Wait until the service is closed and every accepted request has reached its
-- terminal outcome. The owner may still be running, waiting to be asked to stop.
awaitClosed ∷ Service → IO ()
awaitClosed svc = atomically $ do
  st <- readSt svc
  check (statePhase st == Closing && Map.null (stateRequests st))

-- | Close admission, settle everything pending and end every arena. Idempotent.
-- It does not wait for borrowers; the end of 'withTerrainService' does.
closeService ∷ Service → IO ()
closeService svc = atomically (closeServiceSTM svc)

-- ---------------------------------------------------------------------------
-- Authority

registerClient ∷ Service → IO (Either Refused Client)
registerClient svc = atomically (registerClientSTM svc)

-- | End a client: its leases and views are released, and releasing the creator's
-- final owner lease closes the arena.
endClient ∷ Service → Client → IO ()
endClient svc (Client tag cid) = when (tag == serviceTag svc) (atomically (endClientSTM svc cid))

-- | Release a lease. Idempotent. The creator's final owner lease closes the
-- arena, even if attached leases remain.
releaseLease ∷ Service → ArenaLease → IO (Either Refused ())
releaseLease svc (ArenaLease tag lid)
  | tag /= serviceTag svc = pure (Left RefusedAuthority)
  | otherwise = Right <$> atomically (releaseLeaseSTM svc lid)

-- ---------------------------------------------------------------------------
-- Requests

-- | An admitted request with the box its outcome is delivered to.
data Pending a = Pending !Request !(TMVar Settlement) (Answer → Maybe a)

pendingRequest ∷ Pending a → Request
pendingRequest (Pending request _ _) = request

arrival ∷ (Answer → Maybe a) → (Endpoint → IO (Either Refused Request)) → IO (Either Refused (Pending a))
arrival project submit = do
  (endpoint, box) <- arrivalEndpoint
  fmap (\request → Pending request box project) <$> submit endpoint

openArena ∷ Service → Client → Text → SourceSpec → IO (Either Refused (Pending ArenaLease))
openArena svc client name spec = arrival (\case AOpened lease → Just lease; _ → Nothing) (\ep → openArenaWith svc ep client name spec)

-- | 'openArena' with options: an allowance of the arena's own, validated by the service's rules before admission.
openArenaOptions ∷ Service → Client → Text → SourceSpec → OpenOptions → IO (Either Refused (Pending ArenaLease))
openArenaOptions svc client name spec options = arrival (\case AOpened lease → Just lease; _ → Nothing) (\ep → openArenaWithOptions svc ep client name spec options)

-- | Open a named arena over the game's generator ('openGeneratedArenaWithOptions'): its ground is made by the game's chunk and
-- sky-level functions. Opening the arena calls neither, and neither ever runs on the service's owner.
--
-- * The service's generation workers alone call the chunk function. They also evaluate sky levels, when they pack a chunk and when
--   they analyse one the arena holds.
-- * A read can evaluate sky levels too, on its caller's thread and outside STM, after the preliminary checks and before admission:
--   only when admission would take the read and its answer can depend on the sky level. A cell, column or surface read can ask for its
--   own column; a knowledge read for its own and up to four horizontally adjacent columns, those within the supported coordinates.
--   The caller asks at most once for each such column.
--
-- See [Function arenas in the package README](https://github.com/coghex/hetoimasia/blob/master/packages/terrain-runtime/README.md#function-arenas).
openGeneratedArena ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Client → Text → GeneratorSpec m → IO (Either Refused (Pending ArenaLease))
openGeneratedArena svc client name spec = arrival (\case AOpened lease → Just lease; _ → Nothing) (\ep → openGeneratedArenaWith svc ep client name spec)

-- | 'openGeneratedArena' with options, as 'openArenaOptions'.
openGeneratedArenaOptions ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Client → Text → GeneratorSpec m → OpenOptions → IO (Either Refused (Pending ArenaLease))
openGeneratedArenaOptions svc client name spec options = arrival (\case AOpened lease → Just lease; _ → Nothing) (\ep → openGeneratedArenaWithOptions svc ep client name spec options)

-- | 'openGeneratedArenaOptions', saying whether edits of the arena may name exact corner contents ('openGeneratedArenaWithCorners').
openGeneratedArenaCorners ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Client → Text → GeneratorSpec m → ExactCorners → OpenOptions → IO (Either Refused (Pending ArenaLease))
openGeneratedArenaCorners svc client name spec exact options = arrival (\case AOpened lease → Just lease; _ → Nothing) (\ep → openGeneratedArenaWithCorners svc ep client name spec exact options)

-- | Whether the arena of a live lease, a creator's or an attached one, was opened to accept exact corner contents
-- ('RefusedAuthority' for any other lease). It is fixed for the arena's incarnation, reads the service's state alone, and makes no
-- request and no reservation.
exactCornersSTM ∷ Service → ArenaLease → STM (Either Refused ExactCorners)
exactCornersSTM svc lease = do
  st ← readSt svc
  pure $ case leaseOf svc lease st of
    Left refused → Left refused
    Right (_, ls)
      | leaseLive ls, Just arena ← Map.lookup (leaseArena ls) (stateArenas st) → Right (arenaExactCorners arena)
      | otherwise → Left RefusedAuthority

attachArena ∷ Service → Client → Text → IO (Either Refused (Pending ArenaLease))
attachArena svc client name = arrival (\case AAttached lease → Just lease; _ → Nothing) (\ep → attachArenaWith svc ep client name)

-- | 'attachArenaWith' for 'attachArenaFromWith': a lease for this client through a live creator lease, never an owner lease.
attachArenaFrom ∷ Service → Client → ArenaLease → IO (Either Refused (Pending ArenaLease))
attachArenaFrom svc client source = arrival (\case AAttached lease → Just lease; _ → Nothing) (\ep → attachArenaFromWith svc ep client source)

-- | Whether a lease is, now, a live creator (owner) lease of a live arena of this service: 'RefusedClosed' for a service that no longer
-- admits, 'RefusedAuthority' for anything else (another service's lease, a released or ended one, an attachment, a closed arena).
creatorLeaseSTM ∷ Service → ArenaLease → STM (Either Refused ())
creatorLeaseSTM svc lease =
  fmap
    ( \case
        Left refused → Left refused
        Right st → case leaseOf svc lease st of
          Right (_, ls)
            | leaseLive ls && leaseOwner ls && Map.member (leaseArena ls) (stateArenas st) → Right ()
          _ → Left RefusedAuthority
    )
    (admitting svc)

cellAt ∷ Service → ArenaLease → TileCoord → IO (Either Refused (Pending CellAnswer))
cellAt svc lease tile = arrival (\case ACell a → Just a; _ → Nothing) (\ep → cellWith svc ep lease tile)

columnAt ∷ Service → ArenaLease → Column → ZRange → IO (Either Refused (Pending ColumnAnswer))
columnAt svc lease column range = arrival (\case AColumn a → Just a; _ → Nothing) (\ep → columnWith svc ep lease column range)

surfaceAt ∷ Service → ArenaLease → Column → IO (Either Refused (Pending SurfaceAnswer))
surfaceAt svc lease column = arrival (\case ASurface a → Just a; _ → Nothing) (\ep → surfaceWith svc ep lease column)

removeAt ∷ Service → ArenaLease → TileCoord → Maybe Precondition → IO (Either Refused (Pending RemoveAnswer))
removeAt svc lease tile precondition = arrival (\case ARemoved a → Just a; _ → Nothing) (\ep → removeWith svc ep lease tile precondition)

-- | Narrow the solid the caller observed at a tile to a strict subset of its high corners ('narrowWith'). The answer is a removal's:
-- the incarnation, the committed content revision and @changed = True@ (a narrowing that wins always changes the cell).
narrowAt ∷ Service → ArenaLease → TileCoord → Cell → CornerMask → Maybe Precondition → IO (Either Refused (Pending RemoveAnswer))
narrowAt svc lease tile expected target precondition = arrival (\case ANarrowed a → Just a; _ → Nothing) (\ep → narrowWith svc ep lease tile expected target precondition)

-- | Replace one to three observed cells under an operation identity ('replaceWith') with the ordinary arrival box. The answer
-- names the operation, the incarnation, the committed content revision and whether terrain changed; a retained receipt's
-- replay is the original answer.
replaceAt ∷ Service → ArenaLease → OperationId → ReceiptRequest → IO (Either Refused (Pending ReplaceAnswer))
replaceAt svc lease op request = arrival (\case AReplaced a → Just a; _ → Nothing) (\ep → replaceWith svc ep lease op request)

-- | Acknowledge an operation's receipt through a lease, freeing its slot ('acknowledgeReceiptSTM'). It is separate from retiring a
-- pending request: the receipt outlives the request that produced it.
acknowledgeReceipt ∷ Service → ArenaLease → OperationId → IO (Either Refused Acknowledgment)
acknowledgeReceipt svc lease op = atomically (acknowledgeReceiptSTM svc lease op)

-- | The most cells one replacement through a lease may name, and the most when one of them asks for a chunk. Admission and
-- 'replacementRefusalSTM' refuse more by these same figures: three only over a function arena opened to accept exact corner contents, under
-- limits and a retained bank that hold them. A replacement within them can still be refused for a cell or for room. Read-only; nothing when the
-- lease is no lease of this service or its arena is closed.
inspectReplacementCeilingsSTM ∷ Service → ArenaLease → STM (Maybe ReplacementCeilings)
inspectReplacementCeilingsSTM svc lease = do
  st <- readSt svc
  pure $ case leaseOf svc lease st of
    Right (_, ls) → replacementCeilingsOf (serviceConfig svc) (R.modelLimits (stateModel st)) <$> Map.lookup (leaseArena ls) (stateArenas st)
    Left _ → Nothing

-- | The slots a lease's arena table holds and the ones of them reserved and not yet settled. Read-only, for verification; nothing when
-- the lease is no lease of this service or its arena is closed.
inspectReceiptsSTM ∷ Service → ArenaLease → STM (Maybe (Int, Int))
inspectReceiptsSTM svc lease = do
  st <- readSt svc
  pure $ case leaseOf svc lease st of
    Right (_, ls) → (\a → (slotsHeld (arenaReceipts a), slotsReserved (arenaReceipts a))) <$> Map.lookup (leaseArena ls) (stateArenas st)
    Left _ → Nothing

-- | A lease's arena table itself, for a suite to measure what it keeps on the heap beside what it is charged. Read-only, for verification;
-- nothing when the lease is no lease of this service or its arena is closed.
inspectReceiptTableSTM ∷ Service → ArenaLease → STM (Maybe ReceiptTable)
inspectReceiptTableSTM svc lease = do
  st <- readSt svc
  pure $ case leaseOf svc lease st of
    Right (_, ls) → arenaReceipts <$> Map.lookup (leaseArena ls) (stateArenas st)
    Left _ → Nothing

-- | The command a request's record holds, and the whole record, for a suite to measure what they keep on the heap beside what
-- they are charged. Read-only, for verification, and opaque outside the package; nothing when the request is not one of this
-- service's table.
inspectRequestSTM ∷ Service → Request → STM (Maybe (Cmd, Req))
inspectRequestSTM svc (Request tag rid)
  | tag /= serviceTag svc = pure Nothing
  | otherwise = fmap (\req → (reqCmd req, req)) . Map.lookup rid . stateRequests <$> readSt svc

-- | What the service holds for a request, waiting or withdrawn behind its running preparation (a ghost, until the owner's safe point):
-- its table's own key and record, in a map of that entry alone, empty when the service holds none. For a suite to measure on the heap.
-- Read-only, for verification, and opaque outside the package.
inspectRequestEntrySTM ∷ Service → Request → STM (Map.Map R.RequestId Req)
inspectRequestEntrySTM svc (Request tag rid)
  | tag /= serviceTag svc = pure Map.empty
  | otherwise = (\st → Map.filterWithKey (\r _ → r == rid) (Map.union (stateRequests st) (stateGhosts st))) <$> readSt svc

-- | The receipt slots the arenas that have closed but still retire hold: none, since a table ends with its arena's closure. Read-only,
-- for verification.
inspectRetiringReceiptSlotsSTM ∷ Service → STM Int
inspectRetiringReceiptSlotsSTM svc = sum . map (slotsHeld . arenaReceipts) . Map.elems . stateRetiring <$> readSt svc

-- | What is known of a cell (a Haskell seam for later consumers; no Lua schema in this slice).
knowledgeAt ∷ Service → ArenaLease → TileCoord → IO (Either Refused (Pending KnowledgeAnswer))
knowledgeAt svc lease tile = arrival (\case AKnowledge a → Just a; _ → Nothing) (\ep → knowledgeWith svc ep lease tile)

-- | The creator's growth of the arena's allowance (a Haskell seam; the Lua schema is TRA-23).
growArena ∷ Service → ArenaLease → Integer → IO (Either Refused (Pending GrowAnswer))
growArena svc lease bytes = arrival (\case AGrown a → Just a; _ → Nothing) (\ep → growWith svc ep lease bytes)

-- | The creator's explicit retry of a paused arena (a Haskell seam; the Lua schema is TRA-23).
retryArena ∷ Service → ArenaLease → IO (Either Refused (Pending RetryAnswer))
retryArena svc lease = arrival (\case ARetried a → Just a; _ → Nothing) (\ep → retryWith svc ep lease)

-- | Whether new history of an arena is ready or paused, and why.
data StorageState = StorageReady | StoragePaused ![Condition]
  deriving stock (Eq, Show)

-- | Whether discovery of an arena has unfinished obligations, and whether it may advance.
data DiscoveryState = DiscoveryIdle | DiscoveryPending | DiscoveryPaused
  deriving stock (Eq, Show)

-- | A bounded, coherent, advisory status of an arena (requirement 9), read in one transaction
-- through any valid own lease. It enumerates no history and reserves nothing: every figure is
-- the store's own counters. Used bytes are live, retired, loose and staged pages and overhead,
-- never free preallocated capacity; pending reclaim (the retired pages) is a subset of used.
-- Pending reserved bytes are the arena's own extra reservations not yet spendable: a growth
-- prepared and not committed, and an extra whose release failed.
data ArenaStatus = ArenaStatus
  { statusStorage ∷ !StorageState
  , statusReservedBytes ∷ !Word64
  , statusUsedBytes ∷ !Word64
  , statusPendingReclaimBytes ∷ !Word64
  , statusPendingReservedBytes ∷ !Word64
  , statusDiscovery ∷ !DiscoveryState
  , statusPendingItems ∷ !Word64
  , statusContentRevision ∷ !Revision
  , statusKnowledgeRevision ∷ !Revision
  }
  deriving stock (Eq, Show)

-- | The arena's status, through any of its live leases ('RefusedAuthority' otherwise).
arenaStatus ∷ Service → ArenaLease → IO (Either Refused ArenaStatus)
arenaStatus svc lease = atomically (arenaStatusSTM svc lease)

-- | The same as a transaction, so a wait can be on the status itself.
arenaStatusSTM ∷ Service → ArenaLease → STM (Either Refused ArenaStatus)
arenaStatusSTM svc lease = do
  st <- readSt svc
  case leaseOf svc lease st of
    Left refused → pure (Left refused)
    Right (_, ls)
      | not (leaseLive ls) → pure (Left RefusedAuthority)
      | otherwise → case Map.lookup (leaseArena ls) (stateArenas st) of
          Nothing → pure (Left RefusedAuthority)
          Just arena → do
            view <- Storage.backingView (serviceStorage svc) (arenaBacking arena)
            let store = arenaStore arena
                use = usage store
                growth = growthView store
                paused = conditions store
                pending = D.pendingObligations (storeHeader store)
                backend = maybe 0 id (view >>= Storage.bvPendingReservation)
                chain = chainOf st (leaseArena ls)
                owes n = case arenaGenerator arena of
                  Nothing → n /= 0
                  Just _ → n /= 0 || not (Set.null (chainUnstaged chain)) || chainWantedCount chain /= 0
            pure . Right $
              ArenaStatus
                { statusStorage = if null paused then StorageReady else StoragePaused paused
                , statusReservedBytes = usAllowanceBytes use
                , statusUsedBytes = usUsedBytes use
                , statusPendingReclaimBytes = usRetiredBytes use
                -- ONE OWNER OF A PENDING EXTRA: the backend's pending reservation, counted once (the store
                -- mirrors it once a run has ended); a growth still executing adds the extra it obtained
                -- and has not committed, which the backend holds in its growth slot, not as pending
                , statusPendingReservedBytes = backend + (if gvExecuting growth then gvPendingBytes growth else 0)
                -- over a function arena the chain owes nothing exactly when no obligation is queued, no chunk is recorded as
                -- wanted and every held chunk is staged
                , statusDiscovery = if not (owes pending) then DiscoveryIdle else if null paused then DiscoveryPending else DiscoveryPaused
                , statusPendingItems = pending
                , statusContentRevision = D.authContent (arenaAuthority arena)
                , statusKnowledgeRevision = D.authKnowledge (arenaAuthority arena)
                }

-- | The per-arena bound of the compile account at given compiler limits: what one compiled arena
-- may keep for its life (its connectivity's result bound and #661's member index over the node bound).
perArenaBound ∷ C.ConnectivityLimits → Word64
perArenaBound = perArenaShared

-- | The compile account's size for an arena cap at given compiler limits: every other arena's bound
-- and one compilation's peak.
compileAccountFor ∷ Int → C.ConnectivityLimits → Word64
compileAccountFor = compileBankFor

-- | The compile account: what the arenas, closing files and opens hold of it, and its size
-- (read-only, for verification).
inspectCompileSTM ∷ Service → STM (Word64, Word64)
inspectCompileSTM svc = (\st -> (stateCompileUse st, serviceCompileBank svc)) <$> readSt svc

-- | The edit bank's ledgers (read-only, for verification).
inspectEditBankSTM ∷ Service → STM Ledger
inspectEditBankSTM svc = ledgers <$> readTVar (serviceEditBank svc)

-- | Wait for a request's terminal outcome and retire its result: the credits an
-- accepted result holds return when it is taken. A regional snapshot's borrow is taken in the same
-- transaction that reads the settlement: it is the caller's from then on, charged until
-- 'releaseRegionBorrow'. A regional result given up before it was taken (retired, its lease or client
-- ended, its arena or the service closed) answers 'Cancelled': its borrow was released and is never
-- returned.
await ∷ Service → Pending a → IO (Either Settlement a)
await svc pending = atomically (awaitTake svc pending)

-- | The settlement and the take in one transaction (it waits until the request settles).
awaitTake ∷ Service → Pending a → STM (Either Settlement a)
awaitTake svc (Pending request box project) = do
  settlement <- readTMVar box
  outcome <- takeSTM svc request
  pure $ case settlement of
    Succeeded (ARegions _) | outcome == TakeReleased → Left Cancelled
    Succeeded answer → maybe (Left (Failed (HostFailure "answer of an unexpected kind"))) Right (project answer)
    other → Left other

cancelPending ∷ Service → Pending a → IO CancelResult
cancelPending svc (Pending request _ _) = cancel svc request

-- ---------------------------------------------------------------------------
-- Views

openView ∷ Service → Client → IO (Either Refused View)
openView svc client = atomically (openViewSTM svc client)

-- | Replace a view's latest-value demand: withdraw the old demand, admit the new
-- one best effort. The producer supplies visibility; nothing here creates a
-- window, view or GPU resource. A caller never says which chunks: whatever a
-- demand's chunk flag says, over a recipe no chunk is asked for, and over a
-- function arena a region's chunk is asked for exactly when one of its levels
-- lies between the stated lowest and highest. Neither function of the game is
-- called here.
setViewDemand ∷ Service → View → ArenaLease → [RegionDemand] → IO (Either Refused DemandReceipt)
setViewDemand svc view lease demands = atomically (setViewDemandSTM svc view lease demands)

-- | 'setViewDemand', opting in to the failures of the demand it stores (#982). The same replacement, in the same transaction,
-- with the same admissions, refusals and receipt; it also gives a fresh 'ViewDemand' exactly when the model stores a nonempty
-- description (pending regions included), even when the description is the one already set. A description left empty by
-- normalization and truncation withdraws the view's demand and gives no handle. A refusal leaves the current demand, its handle
-- and its recorded failures as they were. Any successful replacement, through this or 'setViewDemand', ends the previous
-- handle. Its one refusal beyond 'setViewDemand''s is 'RefusedExhausted', for a description the model would store once the
-- service has issued its last handle identity; a description that withdraws the demand needs none and is never refused so.
setViewDemandTracked ∷ Service → View → ArenaLease → [RegionDemand] → IO (Either Refused (DemandReceipt, Maybe ViewDemand))
setViewDemandTracked svc view lease demands = atomically (setViewDemandTrackedSTM svc view lease demands)

clearViewDemand ∷ Service → View → IO (Either Refused ())
clearViewDemand svc view = atomically (clearViewDemandSTM svc view)

closeView ∷ Service → View → IO ()
closeView svc view = atomically (closeViewSTM svc view)

-- ---------------------------------------------------------------------------
-- Snapshots

-- | Borrow an immutable snapshot of resident regions for the body. The borrow
-- is released on every exit, and while it is held the regions stay resident and
-- charged. The snapshot is coherent through later edits, eviction and the
-- arena's closure, and it grants no authority.
withSnapshot ∷ Service → ArenaLease → [RegionCoord] → (Snapshot → IO a) → IO (Either Refused a)
withSnapshot svc lease regions body =
  withResource (atomically (acquireSnapshotSTM svc lease regions)) release $ \case
    Left refused → pure (Left refused)
    Right (_, snapshot) → Right <$> body snapshot
  where
    release = \case
      Left _ → pure ()
      Right (hid, _) → atomically (releaseSnapshotSTM svc hid)

-- ---------------------------------------------------------------------------
-- Regional snapshots

-- | Request an immutable terrain-and-knowledge snapshot of some regions (#690): admitted at once or
-- refused, never blocked. An empty set, a duplicate region, a region outside the supported coordinates
-- or the configured extent, or more regions than a hold may name ('R.limitHoldRegions') is
-- 'RefusedInvalid', and so is any copy of a function arena under a query limit of fewer than four regions or fewer than two reader
-- pins an arena, which could never serve it; a reservation the retained bank cannot make is 'RefusedBusy'; nothing is created by
-- a refusal. The request settles once: with the borrow, a typed failure, or cancelled. 'await' takes the
-- borrow: from then on it is the caller's, charged until 'releaseRegionBorrow'.
requestRegionSnapshot ∷ Service → ArenaLease → [RegionCoord] → IO (Either Refused (Pending RegionBorrow))
requestRegionSnapshot svc lease regions = arrival (\case ARegions b → Just b; _ → Nothing) (\ep → regionsWith svc ep lease regions)

-- | Whether each of some whole regions (16 × 16 columns, 32 levels) was edited: whether an explicit edit (a removal, a narrowing, a
-- placement or a replacement) has changed a cell of it at any time since the arena opened. A region stays edited for the rest of the
-- session, even once its cells are restored to their source; discovery, closures and maintenance change no cell and edit no region. It is
-- read from the store's mark of each region, at one committed version, and answers the same whether a region is resident, was evicted or was
-- never loaded. It loads no region, reads no run, discovers nothing, changes no residency and advances no revision, and charges a command
-- slot and a record, never the retained bank's copied content. The set is bounded and refused as a regional snapshot's is
-- ('RefusedInvalid'), and so are the authority and closure refusals; a page that cannot be read fails the request typed, never answering a
-- region no.
editedIn ∷ Service → ArenaLease → [RegionCoord] → IO (Either Refused (Pending EditedAnswer))
editedIn svc lease regions = arrival (\case AEdited a → Just a; _ → Nothing) (\ep → editedWith svc ep lease regions)

-- | Whether the answer says a region was edited; 'Nothing' for a region the request did not name.
regionEdited ∷ EditedAnswer → RegionCoord → Maybe Bool
regionEdited answer region = lookup region (editedRegions answer)

-- | The snapshot a borrow holds.
regionBorrowSnapshot ∷ RegionBorrow → RegionSnapshot
regionBorrowSnapshot (RegionBorrow _ _ snapshot) = snapshot

-- | Release a borrow: its charge returns. Idempotent; each borrow is released exactly once, whichever
-- path finds it first. A borrow released here can still be read (it is an immutable value) but is no
-- longer charged, so a caller releases it only after its last use.
releaseRegionBorrow ∷ Service → RegionBorrow → IO ()
releaseRegionBorrow svc borrow = atomically (releaseRegionBorrowSTM svc borrow)

-- | Borrow a regional snapshot for the body: the request is admitted, its settlement awaited, the borrow
-- taken and, on every exit of the body, released. An exit while the settlement is awaited cancels the
-- request, so nothing is left reserved behind it. The body is given the snapshot, or the settlement
-- the request ended with instead ('Cancelled' for a result given up before it was taken, as 'await').
withRegionSnapshot ∷ Service → ArenaLease → [RegionCoord] → (Either Settlement RegionSnapshot → IO a) → IO (Either Refused a)
withRegionSnapshot svc lease regions body = mask $ \restore →
  requestRegionSnapshot svc lease regions >>= \case
    Left refused → pure (Left refused)
    Right pending@(Pending request box _) → do
      -- the wait is interruptible; the take is not: it re-reads the settlement and checks that the request
      -- still owns the borrow in the one masked transaction that moves it to this scope
      settled ← tryWithContext (restore (atomically (void (readTMVar box))))
      case settled of
        Left (interruption ∷ ExceptionWithContext SomeException) → do
          -- cancellation wins if the request is still unsettled; a result already settled is retired,
          -- which releases a borrow nobody took
          _ ← cancelPending svc pending
          atomically (retireSTM svc request)
          rethrowIO interruption
        Right () →
          atomically (awaitTake svc pending) >>= \case
            Right borrow → do
              outcome ← tryWithContext (restore (body (Right (regionBorrowSnapshot borrow))))
              releaseRegionBorrow svc borrow
              either (\(failure ∷ ExceptionWithContext SomeException) → rethrowIO failure) (pure . Right) outcome
            Left other → Right <$> restore (body (Left other))

-- | What admission reserves for a regional snapshot of this many regions: its record, the most each
-- region can hold and one region's build scratch. The charge becomes the snapshot's exact footprint at
-- settlement.
regionSnapshotReservation ∷ Int → Word64
regionSnapshotReservation = regionReservation

-- | The same for a regional snapshot of this many regions of an arena whose ground is a function: its record, the most each region can
-- hold with its packed chunk and what holds the chunk, and one region's build scratch.
generatedRegionSnapshotReservation ∷ Int → Word64
generatedRegionSnapshotReservation = generatedReservation RefuseExactCorners

-- | The accounted bytes a regional snapshot holds, measured on the value: its charge from its settlement
-- to its release.
regionSnapshotFootprint ∷ RegionSnapshot → Word64
regionSnapshotFootprint = snapshotFootprint

-- | One regional borrow's charge as the service holds it (read-only, for verification): its hold, its
-- regions, what its admission reserved, the footprint it settled with, and whether its holder took it.
data RegionalCharge = RegionalCharge !R.HoldId !Int !Word64 !(Maybe Word64) !Bool
  deriving stock (Eq, Show)

regionalChargeHold ∷ RegionalCharge → R.HoldId
regionalChargeHold (RegionalCharge h _ _ _ _) = h

regionalChargeRegions ∷ RegionalCharge → Int
regionalChargeRegions (RegionalCharge _ n _ _ _) = n

regionalChargeReserved ∷ RegionalCharge → Word64
regionalChargeReserved (RegionalCharge _ _ n _ _) = n

regionalChargeFootprint ∷ RegionalCharge → Maybe Word64
regionalChargeFootprint (RegionalCharge _ _ _ n _) = n

regionalChargeTaken ∷ RegionalCharge → Bool
regionalChargeTaken (RegionalCharge _ _ _ _ t) = t

-- | Every regional borrow the service holds, from its admission to its release (read-only, for
-- verification): its reservation and its actual footprint, reported apart.
inspectRegionalSTM ∷ Service → STM [RegionalCharge]
inspectRegionalSTM svc = do
  st <- readSt svc
  pure
    [ RegionalCharge hid (regionalRegions rec) (regionalReserved rec) (regionalFootprint rec) (regionalOwner rec == OwnedByHolder)
    | (hid, rec) ← Map.toList (stateRegional st)
    ]

-- | What the service's record of a read keeps while its staged answer waits for its host's grant, apart from its size (read-only, for
-- verification): whether it holds the answer, whether it holds a prepared settlement, how many region demands it keeps, and how many
-- regions its command names.
data StagedReadKept = StagedReadKept !Bool !Bool !Int !Int
  deriving stock (Eq, Show)

stagedKeptAnswer ∷ StagedReadKept → Bool
stagedKeptAnswer (StagedReadKept a _ _ _) = a

stagedKeptPrepared ∷ StagedReadKept → Bool
stagedKeptPrepared (StagedReadKept _ p _ _) = p

stagedKeptDemands ∷ StagedReadKept → Int
stagedKeptDemands (StagedReadKept _ _ n _) = n

stagedKeptRegionsNamed ∷ StagedReadKept → Int
stagedKeptRegionsNamed (StagedReadKept _ _ _ n) = n

-- | What the service's record of a read keeps while its answer is staged ('StagedReadKept'); nothing for a request whose answer is not
-- staged, or that is not a read.
inspectStagedReadSTM ∷ Service → Request → STM (Maybe StagedReadKept)
inspectStagedReadSTM svc (Request tag rid)
  | tag /= serviceTag svc = pure Nothing
  | otherwise = do
      st <- readSt svc
      pure $ do
        req ← Map.lookup rid (stateRequests st)
        staged ← stagedReadOf (reqPhase req)
        let named = case reqCmd req of CRegions regions _ → length regions; _ → 0
        pure (StagedReadKept (either (const False) (const True) (readDelivery staged)) (either (const True) (const False) (readDelivery staged)) (length (reqDemand req)) named)

-- ---------------------------------------------------------------------------
-- Inspection

-- | Every structural rule tying the request table, leases, names, arenas and
-- holds to the accounting model; empty when coherent.
--
-- For each arena over a function, the chunks it holds are exactly those the model charges it for: no held chunk is uncharged
-- and no charged chunk is missing. A chunk that has arrived is with a job that took it, or with the ended call that made it,
-- whose result the owner has yet to give; and every job a call or an arrival is with is a job the model holds. Its reveal chain
-- owes staging only to chunks it holds, holds at most three asks, and keeps an analysed chunk only of a chunk its plan named and
-- whose analysis was made. The chains hold at most two analyses. The knowledge read in hand is an admitted read that asks for the
-- chunks it names, keeps an analysed chunk only of one of them whose analysis it made, and the reads hold at most four analyses, one
-- of them at most being made. One read of the state and of every such arena's chunks, in
-- one transaction.
inspectInvariants ∷ Service → IO [String]
inspectInvariants svc = atomically $ do
  st <- readTVar (serviceState svc)
  chunks <- forM (Map.toList (stateArenas st) <> Map.toList (stateRetiring st)) $ \(aid, arena) → case arenaGenerator arena of
    Nothing → pure []
    Just (GenSource _ _ var) → do
      gen <- readTVar var
      let held = Set.fromList (heldRegions (genHeld gen))
          charged = Set.fromList [R.regionCoord r | r <- R.modelRegions (stateModel st), R.regionArena r == aid, isJust (R.regionChunkBytes r)]
          ended region = case Map.lookup (aid, region) (stateCalls st) of
            Just call | CallEnded _ <- callPhase call → True
            _ → False
          chain = chainOf st aid
      pure $
        [ "arena " <> show aid <> " holds chunks " <> show (Set.toList held) <> " but is charged for " <> show (Set.toList charged)
        | held /= charged
        ]
          <> [ "arena " <> show aid <> " keeps an arrived chunk of " <> show region <> " that no job took and no ended call made"
             | region <- Map.keys (genArrived gen)
             , Map.notMember (aid, region) (stateTakers st)
             , not (ended region)
             ]
          <> [ "arena " <> show aid <> "'s chain owes the staging of chunks " <> show (Set.toList unstaged) <> " it does not hold"
             | let unstaged = chainUnstaged chain Set.\\ held
             , not (Set.null unstaged)
             ]

  let jobs = Set.fromList (map R.jobId (R.modelJobs (stateModel st)))
      stale = Set.toList (callJobs st `Set.difference` jobs)
  -- the piece in hand holds at most three asks, and its ground only chunks its plan named whose analysis it made
  piece <- case statePiece st of
    Nothing → pure []
    Just p@Piece {pieceGround = PieceGround _ _ analysedVar} → do
      analysed <- readTVar analysedVar
      pure $
        [ "the piece in hand holds " <> show (length (pieceAsks p)) <> " asks, more than three"
        | length (pieceAsks p) > 3
        ]
          <> [ "the piece in hand keeps an analysed chunk of " <> show region <> " that its plan does not name, or whose analysis it did not make"
             | region <- Map.keys analysed
             , region `notElem` pieceNamed p
                 || fmap (\rec → (analysisAttempt rec, analysisPhase rec)) (Map.lookup (pieceArena p, region) (stateAnalyses st)) /= Just (pieceAttempt p, AnalysisEnded AnalysisMade)
             ]
  -- the request in hand, a knowledge read, an edit or a regional copy, is a live request of the table, admitted, that asks for the chunks it names (or
  -- an edit whose plan the slot still runs, whatever has become of the request: its hand ends with the slot), and its ground holds
  -- only those of them whose analysis it made
  let slotRunsRemoval rid = maybe False ((== SlotRemoval rid) . slotWork) (stateSlot st)
  hand <- case stateReadHand st of
    Nothing → pure []
    Just h@ReadHand {handGround = PieceGround _ _ analysedVar} → do
      analysed <- readTVar analysedVar
      let asks = maybe [] (\req → if reqModel req then knowledgeChunks st req <> editChunksOf st req <> copyChunks st (handRequest h) else []) (Map.lookup (handRequest h) (stateRequests st))
      pure $
        [ "the request in hand, " <> show (handRequest h) <> ", names chunks " <> show (handChunks h) <> " but its request asks for " <> show asks
        | not (slotRunsRemoval (handRequest h))
        , null asks || handChunks h /= asks
        ]
          <> [ "the request in hand keeps an analysed chunk of " <> show region <> " that it does not ask for, or whose analysis it did not make"
             | region <- Map.keys analysed
             , region `notElem` handChunks h
                 || fmap (\rec → (analysisAttempt rec, analysisPhase rec)) (Map.lookup (handArena h, region) (stateReadAnalyses st)) /= Just (handAttempt h, AnalysisEnded AnalysisMade)
             ]
  let readAnalyses = Map.elems (stateReadAnalyses st)
      making = length [() | rec <- readAnalyses, case analysisPhase rec of AnalysisEnded _ → False; _ → True]
  pure
    ( invariants (serviceConfig svc) st
        <> concat chunks
        <> piece
        <> hand
        <> ["the knowledge reads hold " <> show (length readAnalyses) <> " analysed chunks, more than " <> show readAnalysedChunkLimit | length readAnalyses > readAnalysedChunkLimit]
        <> ["the knowledge reads have " <> show making <> " analyses being made, more than one" | making > 1]
        <> ["jobs " <> show stale <> " wait for a call or hold an arrival but have ended" | not (null stale)]
        <> ["the service holds " <> show (Map.size (stateAnalyses st)) <> " analysed chunks, more than " <> show analysedChunkLimit | Map.size (stateAnalyses st) > analysedChunkLimit]
    )

-- | The backed state's physical truth beside what the service counts (the owner's tasks, the
-- stores' pins and transactions, the compile account, the storage service's backings and the
-- edit bank): empty when they agree. Read-only, for verification; see
-- 'Hetoimasia.Terrain.Runtime.Internal.Backed.backedInvariants'.
inspectBacked ∷ Service → IO [String]
inspectBacked svc = atomically (inspectBackedSTM svc)

-- | How many jobs wait in the storage service's queue (it takes at most eight). Read-only, for
-- verification.
inspectStorageQueuedSTM ∷ Service → STM Int
inspectStorageQueuedSTM svc = Storage.snQueued <$> Storage.snapshotOf (serviceStorage svc)

-- | The extra reservation the storage backend keeps pending for this arena's file, as the backend
-- counts it (it may exceed the nominal extra). Read-only, for verification.
inspectPendingExtraSTM ∷ Service → ArenaLease → STM (Maybe Word64)
inspectPendingExtraSTM svc (ArenaLease tag lid)
  | tag /= serviceTag svc = pure Nothing
  | otherwise = do
      st <- readSt svc
      case Map.lookup lid (stateLeases st) >>= \ls → Map.lookup (leaseArena ls) (stateArenas st) of
        Nothing → pure Nothing
        Just arena → (>>= Storage.bvPendingReservation) <$> Storage.backingView (serviceStorage svc) (arenaBacking arena)

-- | How many arenas wait for a maintenance transaction before any other slot work of theirs (their
-- work answered that maintenance must run first). Read-only, for verification.
inspectMaintenanceFirstSTM ∷ Service → STM Int
inspectMaintenanceFirstSTM svc = Set.size . stateNeedsMaintenance <$> readSt svc

-- | The windows the surface reads in progress go on with, as the owner stores them (not copied, so a suite can walk what they retain). Read-only.
inspectSurfaceWindowsSTM ∷ Service → STM (Map.Map R.RequestId (Revision, (Int64, Int64)))
inspectSurfaceWindowsSTM svc = stateSurfaceWindow <$> readSt svc

-- | How many jobs the storage service holds (queued, running, or finished and not yet taken).
-- Read-only, for verification.
inspectStorageJobsSTM ∷ Service → STM Int
inspectStorageJobsSTM svc = length . Storage.snJobs <$> Storage.snapshotOf (serviceStorage svc)

-- | Whether the storage service holds a finished growth whose prepared extra nobody has taken yet. Read-only, for verification.
inspectPreparedGrowthJobSTM ∷ Service → STM Bool
inspectPreparedGrowthJobSTM svc = any (isJust . Storage.jsPrepared) . Storage.snJobs <$> Storage.snapshotOf (serviceStorage svc)

-- | Whether a caller of the storage service was refused for temporary pressure and nothing the
-- service or the edit bank holds has changed since: the owner starts no new storage work until it
-- does. Read-only, for verification.
inspectStoragePressedSTM ∷ Service → STM Bool
inspectStoragePressedSTM svc = do
  st <- readSt svc
  case stateStoragePressure st of
    Nothing → pure False
    Just mark → (== mark) <$> pressureMark svc

-- | Whether the owner's backed work is at rest: no open, pinned read, read whose delivery still holds its credit, mutating transaction or
-- closing file of the owner's, no job of the storage service, and every row of 'inspectBacked'
-- holds (so the edit bank holds only the storage service's own records). Read-only, for
-- verification: a test waits on it instead of on a figure of the bank.
backedAtRestSTM ∷ Service → STM Bool
backedAtRestSTM svc = do
  st <- readSt svc
  sn <- Storage.snapshotOf (serviceStorage svc)
  problems <- inspectBackedSTM svc
  pure $
    Map.null (stateOpens st) && Map.null (stateGathers st) && stateDeliveryGrants st == 0 && isNothing (stateSlot st) && Map.null (stateClosing st)
      && null (Storage.snJobs sn)
      && null problems

-- | Whether the owner is quiescent: at rest ('backedAtRestSTM') and holding nothing it could still choose. At rest is
-- only momentary idleness: between two steps the owner may have an internal transaction (reclamation of retired
-- pages, discovery), an eligible explicit removal, a growth or a retry's probe still to be granted the slot, and a
-- native call of that work reads or writes a page the moment it is granted. This is true only when the owner's own
-- chooser ('contenders', the one the slot's grants are made from) offers no work, read in the same snapshot as the
-- at-rest predicate, whose meaning is unchanged; when the owner has no step in hand it would take ('handWork': a knowledge read or
-- an edit ready for the hand, or the request in hand with a step to take); and when no arena's reveal chain has a step it would
-- take and no analysis is waiting for a worker or being made.
--
-- A SNAPSHOT, NOT A BARRIER. It says nothing about work admitted afterwards: a request, a growth or a retry made by a caller,
-- or a host whose eligibility changes (the owner reads eligibility dynamically). A caller that arms a fault or counts native
-- operations after it must itself hold every other producer of work (no request in flight, hosts' eligibility fixed), so that
-- nothing can start between its wait and what it arms.
--
-- READ-ONLY, FOR VERIFICATION. It commits nothing: the reading is made inside 'catchSTM', whose rollback discards any write
-- made on the way, and the chooser's one callback is a host's 'endpointEligible'. An exception of the chooser or of that
-- callback propagates to the caller; it is never read as quiescence.
backedQuiescentSTM ∷ Service → STM Bool
backedQuiescentSTM svc = (reading >>= throwSTM . QuiescenceReading) `catchSTM` \(QuiescenceReading quiescent) → pure quiescent
  where
    -- the chooser's eligibility is asked first, and the reading made on the state after it ('hostFirst'), as the owner's own
    reading = hostFirst svc (\host st _ → void (contenders host st) >> void (handWork svc host st)) $ \host st _ → do
      rest <- backedAtRestSTM svc
      offered <- contenders host st
      -- nor a step in hand the owner would take, by its own predicates
      handing <- handWork svc host st
      -- and no reveal chain has a step to take or an analysis being made
      let stepping = not (null (chainSteps st))
      let analysing = or [True | rec <- Map.elems (stateAnalyses st) <> Map.elems (stateReadAnalyses st), not (ended (analysisPhase rec))]
          ended = \case
            AnalysisEnded _ → True
            _ → False
      pure (rest && null offered && not handing && not stepping && not analysing)

-- | The reading of 'backedQuiescentSTM', thrown to roll the transaction that made it back.
newtype QuiescenceReading = QuiescenceReading Bool
  deriving stock (Show)

instance Exception QuiescenceReading

-- | The owner's work that was chosen again, with nothing performed between, after a step of it that
-- changed nothing (newest first; empty while the chooser and every step agree). Read-only, for
-- verification.
inspectIdleRepeatsSTM ∷ Service → STM [Text]
inspectIdleRepeatsSTM svc = stateIdleRepeats <$> readSt svc

-- | What the owner keeps for requests between their reads: the requests with a surface window, and
-- those with a write-probe result. Read-only, for verification.
inspectRequestScratchSTM ∷ Service → STM ([R.RequestId], [R.RequestId])
inspectRequestScratchSTM svc = (\st → (Map.keys (stateSurfaceWindow st), Map.keys (stateWriteProbed st))) <$> readSt svc

inspectBackedSTM ∷ Service → STM [String]
inspectBackedSTM svc = do
  st <- readSt svc
  adm <- readTVar (serviceEditBank svc)
  sn <- Storage.snapshotOf (serviceStorage svc)
  pure (backedInvariants st adm (serviceCompileBank svc) sn)

-- | 'inspectBackedSTM' as it would answer if this many deliveries held a read's credit: for a suite to show the bank check tells a held credit from a
-- missing or an extra one. Read-only.
inspectBackedAssumingSTM ∷ Int → Service → STM [String]
inspectBackedAssumingSTM grants svc = do
  st <- readSt svc
  adm <- readTVar (serviceEditBank svc)
  sn <- Storage.snapshotOf (serviceStorage svc)
  pure (backedInvariants st {stateDeliveryGrants = grants} adm (serviceCompileBank svc) sn)

-- | What a staged edit will do at its commit.
data StagedEffect
  = -- | It advances the arena's content revision by one (a removal of a cell, a narrowing that wins, or a replacement that changes a cell,
    -- whether the detour test certifies it or the store builds its closure first).
    StagedAdvances
  | -- | It commits as unchanged at the revision it finds, as a success: a removal of air, a replacement whose cells are final already.
    StagedUnchanged
  | -- | It settles as a failure that carries no revision, whatever the cell is now: @stale_view@ for a narrowing whose observed cell is not
    -- the cell now, a replacement whose observation differs or an edit whose revision precondition the arena has moved past, and
    -- @IdentityConflict@ for an operation identity held for another request. To a host's eligibility they are one answer: there is no revision to withhold it for.
    StagedStale
  | -- | It delivers the original receipt of a retained operation and advances nothing: the replay of a replacement.
    StagedReplay
  deriving stock (Eq, Show)

-- | What the edit this request has staged will do at its commit ('StagedEffect'), or @Nothing@ for a request that has staged no edit
-- (a read, an open, an attach, one not yet staged, one settled, or another service's). It is the answer of the one function the commit
-- itself decides by ('editEffect'), applied to the arena as it is now: an edit whose precondition the arena has moved past reports
-- 'StagedStale' because the commit will settle it stale, and a replacement whose outcome the table fixed (a replay, an identity
-- conflict) answers as such. Read-only, and a transaction so that a host's eligibility callback can use it inside the arbitration: it
-- decides before the commit whether an edit needs a revision the host cannot publish. It stages, admits and commits nothing.
stagedEditEffect ∷ Service → Request → STM (Maybe StagedEffect)
stagedEditEffect svc (Request tag rid)
  | tag /= serviceTag svc = pure Nothing
  | otherwise = do
      st <- readSt svc
      pure $ case Map.lookup rid (stateRequests st) of
        Just req
          -- a read of whether regions were edited is announced with its answer and stages no edit
          | Announced <- reqPhase req → case reqCmd req of CReplayed {} → Just StagedReplay; CEditedRead {} → Nothing; _ → Just StagedStale
          | StagedPhase sg <- reqPhase req, Just effect <- stagedEditEffectOf st rid req sg →
              Just $ case effect of
                EditAdvances → StagedAdvances
                EditUnchanged → StagedUnchanged
                EditStale → StagedStale
                EditSeals → StagedAdvances
                EditBuilds → StagedAdvances
        _ → Nothing

-- | Whether the edit this request has staged would advance the arena's revision: @Just True@ for a staged removal that changes a cell
-- and for a narrowing that wins, @Just False@ for an edit that settles at the revision it finds (a removal of air, a narrowing found
-- stale: 'stagedEditEffect' tells them apart), and @Nothing@ for a request that has staged no edit.
stagedRemovalChanges ∷ Service → Request → STM (Maybe Bool)
stagedRemovalChanges svc request = fmap (== StagedAdvances) <$> stagedEditEffect svc request

-- | Whether the service is admitting new work: it is running (not closing or closed) and its parent session is still open. Read-only,
-- and a transaction, so that a host can ask it where a permanent refusal is decided, before it reserves anything of its own; it is
-- only a precheck. Every admission asks the same question again, atomically with its own effect, so a service that closes between
-- the host's check and the hand-off still refuses it ('RefusedClosed') and leaves nothing behind.
serviceAdmitting ∷ Service → STM Bool
serviceAdmitting svc = either (const False) (const True) <$> admitting svc

-- | The accounting model as it is now.
inspectModel ∷ Service → IO Model
inspectModel svc = atomically (inspectModelSTM svc)

-- | The same as a transaction, so a wait can be on the accounting itself.
inspectModelSTM ∷ Service → STM Model
inspectModelSTM svc = stateModel <$> readSt svc

-- | The unexpected defects recorded, newest first.
inspectDefects ∷ Service → IO [Defect]
inspectDefects svc = map defectOf . stateDefects <$> readTVarIO (serviceState svc)

-- | How many requests are waiting to be admitted again after a commit superseded their
-- revision (each stays charged until it is readmitted or ends).
inspectReadmissionWaits ∷ Service → IO Int
inspectReadmissionWaits svc = atomically (inspectReadmissionWaitsSTM svc)

-- | The same as a transaction, so a wait can be on the count itself.
inspectReadmissionWaitsSTM ∷ Service → STM Int
inspectReadmissionWaitsSTM svc = do
  st <- readSt svc
  -- an overtaken replacement holds its slot like one, and is never admitted again
  pure (Map.size (Map.filter (\req → waitingReadmission req && not (isOvertaken (reqCmd req))) (stateRequests st)))

-- | The accounted bytes the retained bank holds (outstanding snapshots' backing and
-- untaken removal results), and the bank.
-- | The configuration the service was built with. A pure read of the service's own immutable field: a host that composes over a service
-- asks it, rather than being told a configuration that might differ from the one the service enforces. It reads no state and changes no
-- behaviour.
inspectConfig ∷ Service → Config
inspectConfig = serviceConfig

-- | Every service-wide limit with what admission counts against it and what an
-- independent enumeration of the entities holding the resource finds. The two
-- agree and never exceed the limit (an invariant); a closed arena whose snapshot
-- is still borrowed counts against the arena limit until its retirement completes.
inspectLimits ∷ Service → IO [LimitRow]
inspectLimits svc = limitRows (serviceConfig svc) <$> readTVarIO (serviceState svc)

-- | What the service itself holds, read from its own data structures and not from the
-- accounting model: for every arena it keeps (live, and retiring while a borrowed
-- snapshot or an unfinished release keeps it) the size of its resident detail, its
-- retained changes and the regions that detail covers; every request it holds, in the
-- table or withdrawn behind a running preparation; its outstanding snapshots; and the
-- record of the work its owner is running (each load job with its reservation, scratch
-- and slot, the preparation, each handoff duplicate), written by the owner where that
-- work starts and ends.
--
-- A diagnostic for verification: read-only, it changes nothing, takes no hold, interest
-- or reservation, and no production caller or decision uses it or the record (owner
-- rulings on the issue: a read-only test inspector and a read-only record of the running
-- work are allowed). It returns plain observational data only: counts, byte figures,
-- states and inert identities, never a client, lease or arena authority, a request or
-- settlement handle, an endpoint or a snapshot. Its types are abstract: a client cannot
-- construct, forge or update one. A transaction, so it can be read in one look with the
-- model.
inspectCensusSTM ∷ Service → STM Census
inspectCensusSTM svc = do
  st <- readSt svc
  let arenaRows retiring arenas =
        [ ArenaCensus aid retiring (regionBytesOf (arenaResident a)) 0 (if retiring then 0 else length (filter (> receiptSlotEntries) (slotWidths (arenaReceipts a))))
        | (aid, a) ← Map.toList arenas
        ]
      -- What the detail itself holds in each vertical region: the fixed metadata of a
      -- region, an index entry for each column it has segments in, and each segment's
      -- metadata and payload. Segments never cross a region boundary.
      regionBytesOf resident =
        Map.map (+ R.regionMetadataBytes) . Map.fromListWith (+) $
          [ (fst (decomposeTile (TileCoord x y (segmentStart segment))), columnShare + fromIntegral (segmentMetadataBytes segment + segmentPayloadBytes segment))
          | column@(Column x y) ← residentColumns resident
          , (index, segment) ← zip [0 ∷ Int ..] (residentSegments resident column)
          , let region' = fst (decomposeTile (TileCoord x y (segmentStart segment)))
                -- An index entry once per column and region: charge it to the first
                -- segment of the column in that region.
                firstInRegion = null [() | earlier ← take index (residentSegments resident column), fst (decomposeTile (TileCoord x y (segmentStart earlier))) == region']
                columnShare = if firstInRegion then fromIntegral columnIndexBytes else 0
          ]
      requestRows ghost reqs =
        [ RequestCensus
            (demandedRegions req)
            (isEdit req)
            (reqModel req)
            (case reqPhase req of Done → True; _ → False)
            ghost
            (case reqCmd req of CRemove {} → 1; CNarrow {} → 1; CReplace request → length (packedTiles request); _ → 0)
            (case reqCmd req of CReplace {} → RecordReplacement; CSettledReplace → RecordReplacement; COvertaken → RecordReplacement; CReplayed {} → RecordReplay; CConflicted → RecordConflict; CAnswered → RecordDelivered; CEdited units _ → edited req units; CEditedRead units _ → edited req units; CEditedSettled units → edited req units; CCell {} → RecordRead; CColumn _ range _ exact → (case exact of RefuseExactCorners → RecordColumn; AcceptExactCorners → RecordExactColumn) (columnRunsCharged (configQueryLimits (serviceConfig svc)) range); CSurface {} → RecordRead; CGeneratedSurface {} → RecordRead; CKnowledge {} → RecordRead; CGeneratedKnowledge {} → RecordRead; CRegions {} → RecordRead; CSettledRead {} → RecordRead; _ → RecordOther)
        | req ← Map.elems reqs
        ]
      -- an edited read is charged for its regions and a unit more when its host prepares its settlement ('editedUnits')
      edited req units =
        let prepares = isJust (endpointPrepare (reqEndpoint req))
         in RecordEdited (units - fromEnum prepares) prepares
      -- a cancelled edited read stays charged while its build or delivery is outstanding: a row with no model record, for its bytes;
      -- it is no ghost, which names a request withdrawn behind a running preparation
      editedRows = [RequestCensus 0 False False False False 0 (RecordEdited regions prepares) | (regions, prepares) ← Map.elems (editedOutstanding st)]
  pure
    ( Census
        (arenaRows False (stateArenas st) <> arenaRows True (stateRetiring st))
        (requestRows False (stateRequests st) <> requestRows True (stateGhosts st) <> editedRows)
        (Map.size (stateSnapshots st))
        (stateWork st)
        (length [() | ClaimPending _ ← Map.elems (stateNames st)] + orphanOpens st)
    )

-- | The retained bank's charge as the service accounts it: the total, and the bytes charged for
-- each outstanding borrow's snapshot. Plain numbers, read-only, for verification: the charged side
-- of a comparison with the backing recorded when each snapshot was handed out.
inspectRetainedChargesSTM ∷ Service → STM (Word64, [(R.HoldId, Word64)])
inspectRetainedChargesSTM svc = do
  st <- readSt svc
  pure (retainedBankUse (serviceConfig svc) st, Map.toList (stateSnapshots st))

inspectSnapshotBytes ∷ Service → IO (Word64, Word64)
inspectSnapshotBytes svc = do
  st <- readTVarIO (serviceState svc)
  pure (retainedBankUse (serviceConfig svc) st, configRetainedBytes (serviceConfig svc))

-- | A read-only view of an arena's contents: its committed authority (content, knowledge and
-- store revisions), its residency generation, its resident detail and palette, and its store's
-- usage. No history: every removal is in the arena's store, not in RAM.
data ArenaView = ArenaView
  { viewIncarnation ∷ !ArenaId
  , viewRevision ∷ !Revision
  , viewKnowledgeRevision ∷ !Revision
  , viewStoreRevision ∷ !Revision
  , viewGeneration ∷ !Word
  , viewResident ∷ !Resident
  , viewPalette ∷ !Palette
  , viewUsage ∷ !Usage
  , -- | The conditions that pause the arena's new history.
    viewPaused ∷ ![Condition]
  }

inspectArena ∷ Service → ArenaLease → IO (Maybe ArenaView)
inspectArena svc lease = atomically (inspectArenaSTM svc lease)

-- | The same as a transaction, so a host's settlement callback can see the
-- arena as the arbitration leaves it.
inspectArenaSTM ∷ Service → ArenaLease → STM (Maybe ArenaView)
inspectArenaSTM svc lease = do
  st <- readSt svc
  pure $ case leaseOf svc lease st of
    Right (_, ls) →
      (\a → let auth = arenaAuthority a in ArenaView (leaseArena ls) (D.authContent auth) (D.authKnowledge auth) (D.authStore auth) (fromIntegral (arenaGeneration a)) (arenaResident a) (arenaPalette a) (usage (arenaStore a)) (conditions (arenaStore a)))
        <$> Map.lookup (leaseArena ls) (stateArenas st)
    Left _ → Nothing
