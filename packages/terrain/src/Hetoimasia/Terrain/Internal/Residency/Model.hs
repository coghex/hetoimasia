-- | The pure residency and admission model. See "Hetoimasia.Terrain.Residency"
-- for the contract; this module is its implementation and keeps every
-- constructor private to the package.
module Hetoimasia.Terrain.Internal.Residency.Model
  ( -- * Identities
    ArenaId (..)
  , Revision (..)
  , RequestId (..)
  , ViewId (..)
  , HoldId (..)
  , JobId (..)
  , RegionKey
  , Owner (..)
  , HoldKind (..)
  , RegionDemand (..)

    -- * Events and outcomes
  , Event (..)
  , Refusal (..)
  , BusyReason (..)
  , Blockers (..)
  , InvalidReason (..)
  , StaleReason (..)
  , ContractReason (..)
  , ChargeViolation (..)
  , chargeCheck
  , Report (..)
  , Decision (..)
  , Admission (..)
  , Model
  , newModel
  , step

    -- * Observation
  , Ledger (..)
  , bankLedger
  , slotInUse
  , loadSlotFree
  , viewPins
  , modelLimits
  , modelClock
  , ArenaPhase (..)
  , ArenaInfo (..)
  , modelArenas
  , RegionInfo (..)
  , modelRegions
  , modelRegion
  , JobPhase (..)
  , JobInfo (..)
  , modelJobs
  , noteJobSky
  , jobSky
  , InterestInfo (..)
  , modelInterests
  , ViewInfo (..)
  , modelViews
  , RequestInfo (..)
  , modelRequests
  , modelRequestRecord
  , modelHolds
  , CameraCount (..)
  , modelCameraCount
  , modelInvariants
  ) where

import Control.Monad (forM)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Either (isRight)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Int (Int64)
import Data.Word (Word64)
import Hetoimasia.Terrain.Changes (maxReplacedCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord, composeTile, decomposeTile, mkLocalCoord)
import Hetoimasia.Terrain.Internal.Residency.Coverage
import Hetoimasia.Terrain.Internal.Residency.Limits

-- ---------------------------------------------------------------------------
-- Identities (supplied by the owner; this model allocates only job numbers)

newtype ArenaId = ArenaId Word64 deriving stock (Eq, Ord, Show)

newtype Revision = Revision Word64 deriving stock (Eq, Ord, Show)

newtype RequestId = RequestId Word64 deriving stock (Eq, Ord, Show)

newtype ViewId = ViewId Word64 deriving stock (Eq, Ord, Show)

newtype HoldId = HoldId Word64 deriving stock (Eq, Ord, Show)

newtype JobId = JobId Word64 deriving stock (Eq, Ord, Show)

-- | One region of one arena incarnation.
type RegionKey = (ArenaId, RegionCoord)

-- | Who holds an interest: an explicit request, a view's camera demand, or an arena incarnation's reveal chain asking
-- for chunks alone ('AskChunk'). A chain holds at most one interest in a region; it covers no cell and asks for the
-- region's chunk. Every rule treats a chain's interest as it treats a view's ('cameraOwner'): best effort, camera work.
data Owner = OwnerRequest !RequestId | OwnerView !ViewId | OwnerChain !ArenaId
  deriving stock (Eq, Ord, Show)

-- | What a hold protects its regions for.
data HoldKind
  = -- | A reader borrowing resident data.
    Borrow
  | -- | A pinned CPU view revision or reserved publication dependency of a view.
    Pin !ViewId
  | -- | A borrow of data copied out of the arena's store (a regional snapshot): it
    -- holds the arena incarnation and charges its hold records, but it holds no
    -- residency. Its regions need not be resident, it never protects resident detail
    -- from eviction and it never touches recency.
    Copied
  deriving stock (Eq, Ord, Show)

-- | A bounded demand: part of one region, and whether it asks for the region's generated chunk. The service decides
-- the ask; the model never looks at ground. A demand that asks for no chunk reserves, is charged and reads its region's
-- detail exactly as one without the field would.
data RegionDemand = RegionDemand
  { demandRegion ∷ !RegionCoord
  , demandCoverage ∷ !Coverage
  , demandChunk ∷ !Bool
  }
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Events

-- | Everything that can happen to the model. The owner sequences events; the
-- model never acts by itself.
data Event
  = -- | Register an arena incarnation at a content revision. Incarnations must
    -- increase.
    OpenArena !ArenaId !Revision
  | -- | The same for an arena whose cells may hold exact corner contents. Its loads reserve, and its regions may hold, what such
    -- cells take ('exactReserveCost', 'exactScratchBytes', 'limitExactRegionStoredBytes'), and limits that do not fund them
    -- ('fundExactCorners') refuse it. Every other arena's charges are the ordinary ones, whatever the limits fund.
    OpenExactArena !ArenaId !Revision
  | -- | Begin an arena's end: withdraw its demand, release when acknowledged.
    RetireArena !ArenaId
  | -- | Accept an explicit query for regions at a revision, atomically.
    SubmitQuery !RequestId !ArenaId !Revision [RegionDemand]
  | -- | Accept a whole-cell removal: its cell's demand and its worst-case
    -- reservations, atomically. The flag says whether it asks for the generated chunk of the cell's region: the edit's
    -- interest then keeps the chunk, and the commit needs it held.
    SubmitRemoval !RequestId !ArenaId !Revision !TileCoord !Bool
  | -- | Accept a replacement of one to three distinct cells ('maxReplacedCells'): the demand of every region they lie in and, for each
    -- cell, a removal's worst-case reservations, all or nothing. Each cell says whether it asks for its region's
    -- chunk; a region's demand asks when any of its cells does.
    SubmitReplacement !RequestId !ArenaId !Revision ![(TileCoord, Bool)]
  | -- | Replace a view's latest-value camera demand.
    SetCameraDemand !ViewId !ArenaId [RegionDemand]
  | -- | Withdraw a view's camera demand.
    ClearCameraDemand !ViewId
  | -- | The arena incarnation's reveal chain asks for one region's chunk alone: one admission unit, decided at once, as
    -- a view's demand for the region would be whose cells are all resident and which asks for the chunk. It gains its
    -- interest, and no job, where the chunk is held or a live job loads it; a loader it shares becomes camera work,
    -- charged to the camera's shares, as one a view's demand shares does. Only where the chunk is absent and no live
    -- job loads it does it get a job that loads the chunk and no cell. Nothing is kept pending: an ask that does not fit now is busy, for what a camera region's admission would
    -- be busy for. Asking again while the chain holds that interest changes nothing but the event clock.
    AskChunk !ArenaId !RegionCoord
  | -- | Drop the chain's ask for one region and the jobs that leaves unneeded. Releasing an ask the chain does not hold
    -- changes nothing but the event clock.
    ReleaseChunkAsk !ArenaId !RegionCoord
  | -- | Cancel or settle a request (a query's reply was delivered, a removal
    -- abandoned before commit). Releases its interests and reservations.
    Withdraw !RequestId
  | -- | A service quantum for pending camera demand.
    Service
  | -- | Choose the next queued job.
    Dispatch
  | -- | A running job finished; the cost of the detail it stored and the packed bytes of the chunk it made (zero when
    -- it made none). The chunk report changes a charge only when the job loads the chunk and the chunk is not held.
    JobCompleted !JobId !Cost !Word64
  | -- | A running job failed; nothing was stored.
    JobFailed !JobId
  | -- | A running job whose interests are gone acknowledged its cancellation.
    JobAcknowledged !JobId
  | -- | A removal committed at a new revision, retaining this many edit bytes and
    -- growing the edited region's resident detail by this many bytes (what the
    -- rebuilt segment now accounts beyond the old one, never above the reservation).
    RemovalCommitted !RequestId !Revision !Word64 !Word64
  | -- | A replacement committed at a new revision, retaining this many edit bytes and growing each of its regions'
    -- resident detail by the bytes given for it (together never above the reservation). Every region it was
    -- accepted for changes, once each, at that one revision.
    ReplacementCommitted !RequestId !Revision !Word64 ![(RegionCoord, Word64)]
  | -- | Acquire a hold on resident regions.
    AcquireHold !HoldId !ArenaId !HoldKind [RegionCoord]
  | ReleaseHold !HoldId
  | -- | Begin transferring a changed region's detail to the retained store;
    -- the argument is the temporary duplicate's bytes.
    BeginHandoff !ArenaId !RegionCoord !Word64
  | HandoffConfirmed !ArenaId !RegionCoord
  | HandoffFailed !ArenaId !RegionCoord
  | -- | The owner finished discarding a committed victim's detail.
    VictimReleased !ArenaId !RegionCoord
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Refusals

-- | A refusal never changes the model.
data Refusal
  = -- | Temporary pressure: nothing was started or reserved.
    Busy !BusyReason
  | -- | The retained-edit bank (named, always 'EditBank') cannot take this edit
    -- even with every outstanding reservation returned: the bank, its limit, the
    -- committed bytes and the bytes asked. It persists until an arena's teardown
    -- frees retained bytes; it is neither a validation error nor pressure that is
    -- expected to clear.
    RetainedEditsExhausted !Bank !Word64 !Word64 !Word64
  | -- | Permanently invalid: it cannot succeed however long it waits.
    Invalid !InvalidReason
  | -- | Refers to an arena, revision, request, job, hold or region that is not
    -- (or no longer) current; the late event changes nothing.
    Stale !StaleReason
  | -- | The owner broke the protocol or reported impossible accounting.
    ContractFailure !ContractReason
  deriving stock (Eq, Show)

data BusyReason
  = -- | The bank, its limit, the bytes in use (occupied plus reserved) and the
    -- bytes requested.
    BankFull !Bank !Word64 !Word64 !Word64
  | -- | The slot, its limit, the slots in use and the slots requested.
    SlotFull !Slot !Word64 !Word64 !Word64
  | -- | The resident shortfall, the bytes of eligible victims and why the rest
    -- are not eligible.
    NoEligibleEviction !Word64 !Word64 !Blockers
  | -- | The region's detail is being released; retry after its release.
    RegionEvicting !RegionCoord
  | -- | The region's chunk alone is being released; a demand that asks for it retries after the release. Its detail
    -- stays reachable meanwhile.
    ChunkEvicting !RegionCoord
  deriving stock (Eq, Show)

-- | How many resident regions each condition keeps out of eviction (first
-- matching condition, in this field order).
data Blockers = Blockers
  { blockedEvicting ∷ !Int
  , blockedHandoff ∷ !Int
  , blockedDirty ∷ !Int
  , blockedHeld ∷ !Int
  , blockedInterest ∷ !Int
  , blockedJob ∷ !Int
  , blockedByRequest ∷ !Int
  }
  deriving stock (Eq, Show)

data InvalidReason
  = EmptyDemand
  | -- | Regions named, and the most the request kind allows.
    DemandTooLarge !Int !Word64
  | -- | An edit writes more cells than the limits hold: the cells and the most they admit ('limitEditCells', or
    -- 'limitEditChunkCells' for an edit that asks for a chunk).
    EditTooLarge !Int !Word64
  | -- | A region naming a cell outside the configured extent.
    OutsideExtent !RegionCoord
  | -- | A handoff duplicate larger than a region can ever be, and that maximum.
    HandoffTooLarge !Word64 !Word64
  | DuplicateRegion !RegionCoord
  | DuplicateRequest !RequestId
  | DuplicateHold !HoldId
  | -- | A region key naming cells outside the supported coordinate range.
    UnsupportedRegion !RegionCoord
  | ArenaNotIncreasing !ArenaId
  | -- | An arena whose cells may hold exact corner contents, under limits that set nothing aside for them.
    ExactCornersUnfunded !ArenaId
  | CostArithmetic
  | -- | A demand, or an entry of a camera description as submitted, asks for the region's chunk under limits whose
    -- chunk figure is zero.
    ChunksDisabled !RegionCoord
  deriving stock (Eq, Show)

data StaleReason
  = UnknownArena !ArenaId
  | ArenaRetiring !ArenaId
  | -- | The arena's current revision and the revision given.
    RevisionMismatch !Revision !Revision
  | UnknownRequest !RequestId
  | UnknownJob !JobId
  | UnknownHold !HoldId
  | UnknownView !ViewId
  | NotResident !RegionCoord
  | NotEvicting !RegionCoord
  deriving stock (Eq, Show)

data ContractReason
  = -- | A transition that would have broken the charge rules (a defect, never a
    -- result of valid events).
    ChargeBreached !ChargeViolation
  | -- | The bytes a region would occupy and the most the configured extent allows.
    RegionExceedsMaximum !Word64 !Word64
  | -- | Reserved bytes and the larger actual bytes the data layer reported.
    CostExceedsReservation !Word64 !Word64
  | CostOverflow
  | JobNotRunning !JobId
  | JobNotCancelling !JobId
  | NotAnEdit !RequestId
  | -- | A commit named other regions than the edit was accepted for.
    EditRegionsMismatch !RequestId
  | EditBeforeResident !RequestId
  | RevisionNotAdvancing !Revision !Revision
  | CommitExceedsReservation !Word64 !Word64
  | -- | The removal's resident growth is still waiting for its victims to be released.
    EditNotFunded !RequestId
  | -- | Reserved and reported resident growth.
    ResidentGrowthExceedsReservation !Word64 !Word64
  | HandoffNotNeeded !RegionCoord
  | HandoffNotPending !RegionCoord
  | JobIdsExhausted
  | ClockExhausted
  | -- | A used result reported a chunk above the chunk limit: the bytes reported and the limit.
    ChunkExceedsLimit !Word64 !Word64
  | -- | A completion that makes the region's chunk held reported a chunk of no bytes.
    ChunkReportedEmpty !JobId
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Reports

-- | The result of one accepted event.
data Report = Report
  { reportDecision ∷ !Decision
  , -- | Retiring arenas that became fully released by this event.
    reportSettled ∷ ![ArenaId]
  , -- | Jobs whose committed victims were all released by this event.
    reportFunded ∷ ![JobId]
  , -- | Every reveal chain's ask this event dropped, by its arena and region, in key order, whatever dropped it: an
    -- explicit admission that took the chunk (alone or with its region), a failure, a commit. An ask dropped by
    -- 'ReleaseChunkAsk' and the asks of an arena 'RetireArena' withdraws are not listed.
    reportChainDropped ∷ ![RegionKey]
  }
  deriving stock (Eq, Show)

-- | What the owner must now do or know.
data Admission = Admission
  { -- | The jobs created, each with its region.
    admissionJobs ∷ ![(JobId, RegionCoord)]
  , -- | Regions served by resident data or by work already accepted.
    admissionShared ∷ ![RegionCoord]
  , -- | Regions committed as victims of this admission, in LRU order; the
    -- owner discards each and reports 'VictimReleased'.
    admissionVictims ∷ ![RegionKey]
  , -- | The resident bytes whose funding waits for those releases.
    admissionDeferred ∷ !Word64
  , -- | Regions whose chunk alone this admission takes, in LRU order: the detail stays. The owner discards each chunk
    -- and reports 'VictimReleased'. A region is in at most one of the two victim lists.
    admissionChunkVictims ∷ ![RegionKey]
  , -- | The jobs left unneeded when this admission dropped a view's interest (an explicit admission taking a chunk a
    -- view asked for): those dropped at once, their reservations returned, and those running, now cancelling and
    -- awaiting their acknowledgement.
    admissionDropped ∷ ![JobId]
  , admissionCancelling ∷ ![JobId]
  }
  deriving stock (Eq, Show)

data Decision
  = ArenaOpened
  | ArenaRetirement ![JobId] ![JobId]
  | Accepted !Admission
  | CameraSet
      { cameraAdmitted ∷ ![Admission]
      , cameraPending ∷ ![RegionCoord]
      , cameraWithdrawn ∷ ![RegionCoord]
      , cameraCancelled ∷ ![JobId]
      , cameraAwaitingAck ∷ ![JobId]
      , -- | Regions of the description left out as unsupported or wholly outside the extent.
        cameraExcluded ∷ ![RegionCoord]
      , -- | Regions cut from the end of the description (the lowest priority) because
        -- it exceeds the structural maximum or the staging the camera may use.
        cameraTruncated ∷ ![RegionCoord]
      }
  | CameraCleared ![RegionCoord] ![JobId] ![JobId]
  | -- | A reveal chain's ask was admitted: its interest, and its job if it got one.
    ChunkAsked !Admission
  | -- | The chain already holds that ask: nothing changed but the event clock.
    ChunkAskHeld
  | -- | A chain's ask was released (or was not held): the jobs that left unneeded, dropped at once and now cancelling.
    ChunkAskReleased ![JobId] ![JobId]
  | Withdrawn ![JobId] ![JobId]
  | Serviced ![(ViewId, Admission)]
  | -- | The job, its region, the cells it loads and whether it is to load the region's chunk (it was created to and
    -- the chunk is still not held).
    Dispatched !JobId !RegionKey !Coverage !Bool
  | NothingToDispatch
  | -- | The job, the owners whose interests are now satisfied, and the jobs the completion left unneeded (a completion
    -- that makes a chunk held can): those dropped at once and those running, awaiting their acknowledgement.
    Published !JobId ![Owner] ![JobId] ![JobId]
  | -- | A late, withdrawn or superseded job's result was dropped; its
    -- reservations were released.
    Discarded !JobId
  | -- | The failed job, the owners it failed (their interests dropped; a view's region is in 'viewFailed'), and the
    -- jobs that dropping interests left unneeded: those dropped at once and those running, awaiting their
    -- acknowledgement. A view or a reveal chain the failure leaves with only explicit work loading its chunk is not
    -- failed and not listed: its interest is dropped (a view's region is pending).
    JobFailedFor !JobId ![Owner] ![JobId] ![JobId]
  | -- | The new revision, the retained bytes returned, the owners whose demand
    -- lost its work to the commit, the queued jobs of the changed region that were
    -- dropped, and the running jobs of it now superseded: they are cancelling, so
    -- their results are discarded and the owner's acknowledgement releases them.
    Committed !Revision !Word64 ![Owner] ![JobId] ![JobId]
  | HoldAcquired
  | HoldReleased
  | HandoffStarted
  | HandoffSettled
  | HandoffAbandoned
  | VictimFreed
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- State

data ArenaPhase = ArenaLive | ArenaRetiringPhase
  deriving stock (Eq, Show)

data Arena = Arena
  { arPhase ∷ !ArenaPhase
  , arRevision ∷ !Revision
  , arRetained ∷ !Word64
  , arExact ∷ !Bool
  }
  deriving stock (Eq, Show)

data Residence = Residence
  { rsCoverage ∷ !Coverage
  , rsBytes ∷ !Word64
  , rsLastUse ∷ !Word64
  , rsDirty ∷ !Bool
  , -- | Counts the removals committed in this region; a handoff records the
    -- count it transfers, so an older handoff cannot clear a newer change.
    rsGeneration ∷ !Word64
  , -- | A handoff in flight: its duplicate bytes and the generation it transfers.
    rsHandoff ∷ !(Maybe (Word64, Word64))
  , rsEvicting ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | A held chunk: its packed bytes (charged to the resident bank beside the region's detail), its last use when the
-- region holds no detail (otherwise the region's), and whether it alone is being released.
data Chunk = Chunk
  { chBytes ∷ !Word64
  , chLastUse ∷ !Word64
  , chEvicting ∷ !Bool
  }
  deriving stock (Eq, Show)

data Interest = Interest
  { inCoverage ∷ !Coverage
  , inServed ∷ !Word64
  , -- | Whether the demand asked for the region's chunk.
    inChunk ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | A region: its resident detail, the interests in it and its held chunk. A region with a chunk and no detail stays
-- while the chunk is held.
data Target = Target
  { tgResident ∷ !(Maybe Residence)
  , tgInterests ∷ !(Map Owner Interest)
  , tgChunk ∷ !(Maybe Chunk)
  }
  deriving stock (Eq, Show)

data JobState = JobPending | JobRunning | JobCancelling
  deriving stock (Eq, Show)

data Job = Job
  { jbArena ∷ !ArenaId
  , jbRevision ∷ !Revision
  , jbRegion ∷ !RegionCoord
  , jbCoverage ∷ !Coverage
  , jbState ∷ !JobState
  , jbActive ∷ !Word64
  , jbDeferred ∷ !Word64
  , jbAwaiting ∷ !(Map RegionKey Word64)
  , jbScratch ∷ !Word64
  , jbSkips ∷ !Word64
  , jbStale ∷ !Bool
  , -- | Camera work: created by a camera admission or shared by one. Its reservation is charged to the camera share
    -- from then until it ends, whoever else shares it.
    jbCamera ∷ !Bool
  , -- | Created for a demand that asked for the region's chunk.
    jbAsks ∷ !Bool
  , -- | Created to load the chunk with its cells (it was not held). Its dispatch loads it while it is still not held.
    jbLoadsChunk ∷ !Bool
  , -- | The resident reservation for the chunk, part of 'jbActive' and 'jbDeferred': the chunk figure until the chunk is
    -- held, then nothing.
    jbChunkReserve ∷ !Word64
  , -- | The chunk figure in staging, beside the scratch, kept until the job ends.
    jbChunkStaging ∷ !Word64
  , -- | The resident reservation for the region's record ('regionMetadataBytes'), part of 'jbActive' and 'jbDeferred':
    -- reserved by a job that loads cells into a region with no detail, until the region gets its first detail.
    jbRecordReserve ∷ !Word64
  , -- | The resident bytes the model has returned to the job since its admission: its record and chunk reservations.
    jbReturned ∷ !Word64
  , -- | The sky level a function arena's read asked for the column of the job's cells, kept from the job's creation to its end
    -- ('noteJobSky'); 'noJobSky' for a job created for a read that needed none. One word of the record; no figure counts it.
    jbSky ∷ {-# UNPACK #-} !Int64
  }
  deriving stock (Eq, Show)

-- | A job's sky level when it has none: below every level a source can state.
noJobSky ∷ Int64
noJobSky = minBound

data EditReservation = EditReservation
  { -- | The demand the edit was submitted with: the regions it changes, each with the cells it writes there and whether
    -- it asked for the chunk. The commit goes by this, not by the interests, which a failure may have dropped.
    erParts ∷ ![RegionDemand]
  , erRevision ∷ !Revision
  , -- | Whether a removal was submitted, rather than a replacement.
    erRemoval ∷ !Bool
  }
  deriving stock (Eq, Show)

data Request = Request
  { rqArena ∷ !ArenaId
  , -- | The regions a read demands. Empty for an edit, whose demand names them ('erParts'): 'demandedRegions' answers for both.
    rqRegions ∷ ![RegionCoord]
  , rqBytes ∷ !Word64
  , rqEdit ∷ !(Maybe EditReservation)
  , -- | A removal's reserved resident growth, funded like a job's: the bytes
    -- reserved now, the bytes waiting for victims and the victims awaited.
    rqActive ∷ !Word64
  , rqDeferred ∷ !Word64
  , rqAwaiting ∷ !(Map RegionKey Word64)
  }
  deriving stock (Eq, Show)

-- | The regions a request demands, in the order it was submitted with.
demandedRegions ∷ Request → [RegionCoord]
demandedRegions q = maybe (rqRegions q) (map demandRegion . erParts) (rqEdit q)

-- | The cells an edit writes: its demand covers those and no others, each once.
editCells ∷ EditReservation → Word64
editCells = sum . map (coverageCells . demandCoverage) . erParts

-- | The retained bytes an edit reserves: the figure of each cell it writes.
editRetained ∷ EditReservation → Word64
editRetained e = editCells e * removalRetainedBytes

-- | What each cell an edit writes reserves of staging, in an arena whose cells may hold exact corner contents or in an ordinary one.
cellStaging ∷ Bool → Word64
cellStaging exact = if exact then exactRemovalStagingBytes else removalStagingBytes

data View = View
  { vwArena ∷ !ArenaId
  , vwDemand ∷ ![RegionDemand]
  , vwFailed ∷ !(Set RegionCoord)
  }
  deriving stock (Eq, Show)

data Hold = Hold
  { hdArena ∷ !ArenaId
  , hdKind ∷ !HoldKind
  , hdRegions ∷ ![RegionCoord]
  }
  deriving stock (Eq, Show)

-- | The model value. Its constructor is private.
data Model = Model
  { mLimits ∷ !Limits
  , mClock ∷ !Word64
  , mNextJob ∷ !Word64
  , mArenaHigh ∷ !(Maybe ArenaId)
  , mArenas ∷ !(Map ArenaId Arena)
  , mTargets ∷ !(Map RegionKey Target)
  , mJobs ∷ !(Map JobId Job)
  , mRequests ∷ !(Map RequestId Request)
  , mViews ∷ !(Map ViewId View)
  , mHolds ∷ !(Map HoldId Hold)
  }
  deriving stock (Eq, Show)

-- | A model with nothing resident, accepted or reserved.
newModel ∷ Limits → Model
newModel limits =
  Model
    { mLimits = limits
    , mClock = 0
    , mNextJob = 0
    , mArenaHigh = Nothing
    , mArenas = Map.empty
    , mTargets = Map.empty
    , mJobs = Map.empty
    , mRequests = Map.empty
    , mViews = Map.empty
    , mHolds = Map.empty
    }

modelLimits ∷ Model → Limits
modelLimits = mLimits

modelClock ∷ Model → Word64
modelClock = mClock

-- ---------------------------------------------------------------------------
-- Ledgers

-- | One bank's separate figures. Occupied bytes are physically held; reserved
-- bytes are promised to accepted work and not yet occupied; the rest is free.
data Ledger = Ledger
  { ledgerLimit ∷ !Word64
  , ledgerOccupied ∷ !Word64
  , ledgerReserved ∷ !Word64
  }
  deriving stock (Eq, Show)

residentTargets ∷ Model → [(RegionKey, Residence)]
residentTargets m = [(k, r) | (k, Target (Just r) _ _) ← Map.toAscList (mTargets m)]

interestCount ∷ Model → Word64
interestCount m = fromIntegral (sum [Map.size (tgInterests t) | t ← Map.elems (mTargets m)])

bankLedger ∷ Model → Bank → Ledger
bankLedger m bank = case bank of
  ResidentBank →
    Ledger
      limit
      (sum [rsBytes r | (_, r) ← residentTargets m] + sum [chBytes c | Target {tgChunk = Just c} ← Map.elems (mTargets m)])
      (sum [jbActive j | j ← Map.elems (mJobs m)] + sum [rqActive r | r ← Map.elems (mRequests m)])
  EditBank →
    Ledger
      limit
      (sum [arRetained a | a ← Map.elems (mArenas m)])
      (sum [editRetained e | Request {rqEdit = Just e} ← Map.elems (mRequests m)])
  StagingBank →
    Ledger
      limit
      ( sum [rqBytes r | r ← Map.elems (mRequests m)]
          + interestCount m * interestRecordBytes
          + sum [fromIntegral (length (hdRegions h)) * holdRecordBytes | h ← Map.elems (mHolds m)]
          + sum [descriptionBytes (fromIntegral (length (vwDemand v))) | v ← Map.elems (mViews m)]
          + sum [d | (_, Residence {rsHandoff = Just (d, _)}) ← residentTargets m]
      )
      (sum [jobStaging j | j ← Map.elems (mJobs m)] + sum [editCells e * cellStaging (arenaExact m (rqArena r)) | r@Request {rqEdit = Just e} ← Map.elems (mRequests m)])
  where
    limit = limitBytes (mLimits m) bank

-- | A job's staging: its scratch and, if it was created to load the chunk, the chunk figure.
jobStaging ∷ Job → Word64
jobStaging j = jbScratch j + jbChunkStaging j

freeBytes ∷ Ledger → Word64
freeBytes (Ledger l o r) = l - min l (o + r)

-- | Slots in use. 'ViewPinSlot' is counted per view by 'viewPins'; here it is
-- the largest count over views.
slotInUse ∷ Model → Slot → Word64
-- A load-job slot is taken when a job is dispatched and held until it completes or
-- its cancellation is acknowledged; an admitted job waiting its turn holds only its
-- reservation.
slotInUse m LoadJobSlot = fromIntegral (Map.size (Map.filter (\j → jbState j /= JobPending) (mJobs m)))
slotInUse m CommandSlot = fromIntegral (Map.size (mRequests m))
slotInUse m ViewPinSlot = maximum (0 : [viewPins m v | v ← Set.toList (Set.fromList [v' | Hold {hdKind = Pin v'} ← Map.elems (mHolds m)])])

-- | Whether a load-job slot is free. While none is, 'dispatch' dispatches nothing, whatever waits; a job being cancelled holds its
-- slot until it is acknowledged.
loadSlotFree ∷ Model → Bool
loadSlotFree m = slotInUse m LoadJobSlot < limitSlot (mLimits m) LoadJobSlot

-- | The pinned view revisions of one view.
viewPins ∷ Model → ViewId → Word64
viewPins m v = fromIntegral (length [() | Hold {hdKind = Pin v'} ← Map.elems (mHolds m), v' == v])

-- ---------------------------------------------------------------------------
-- Observation

data ArenaInfo = ArenaInfo
  { arenaId ∷ !ArenaId
  , arenaPhase ∷ !ArenaPhase
  , arenaRevision ∷ !Revision
  , arenaRetainedBytes ∷ !Word64
  , -- | Whether its cells may hold exact corner contents ('OpenExactArena').
    arenaMayHoldExact ∷ !Bool
  }
  deriving stock (Eq, Show)

modelArenas ∷ Model → [ArenaInfo]
modelArenas m = [ArenaInfo a (arPhase x) (arRevision x) (arRetained x) (arExact x) | (a, x) ← Map.toAscList (mArenas m)]

data RegionInfo = RegionInfo
  { regionArena ∷ !ArenaId
  , regionCoord ∷ !RegionCoord
  , regionCoverage ∷ !Coverage
  , regionBytes ∷ !Word64
  , regionLastUse ∷ !Word64
  , regionDirty ∷ !Bool
  , -- | The removals committed in this region so far.
    regionGeneration ∷ !Word64
  , regionHandoff ∷ !(Maybe Word64)
  , -- | The whole region is being released: its detail and its chunk.
    regionEvicting ∷ !Bool
  , -- | The packed bytes of its held chunk, charged beside its detail.
    regionChunkBytes ∷ !(Maybe Word64)
  , -- | Its chunk alone is being released.
    regionChunkEvicting ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | Every region that holds detail or a chunk. A region with a chunk and no detail is listed with no coverage and no
-- detail bytes. This goes over them all: 'modelRegion' looks a single one up.
modelRegions ∷ Model → [RegionInfo]
modelRegions m = [info | (key, target) ← Map.toAscList (mTargets m), Just info ← [regionInfoOf key target]]

-- | One region of one arena, looked up by its key: exactly the entry 'modelRegions' lists for it, and 'Nothing' where it lists none.
modelRegion ∷ Model → ArenaId → RegionCoord → Maybe RegionInfo
modelRegion m a r = Map.lookup (a, r) (mTargets m) >>= regionInfoOf (a, r)

-- | What a target is listed as: 'Nothing' for one that holds neither detail nor a chunk, which the model knows only by its work.
regionInfoOf ∷ RegionKey → Target → Maybe RegionInfo
regionInfoOf (a, r) t = case (tgResident t, tgChunk t) of
  (Nothing, Nothing) → Nothing
  (Just x, _) → Just (RegionInfo a r (rsCoverage x) (rsBytes x) (rsLastUse x) (rsDirty x) (rsGeneration x) (fmap fst (rsHandoff x)) (rsEvicting x) chunkBytes chunkEvicting)
  (Nothing, Just chunk) → Just (RegionInfo a r emptyCover 0 (chLastUse chunk) False 0 Nothing False chunkBytes chunkEvicting)
  where
    chunkBytes = fmap chBytes (tgChunk t)
    chunkEvicting = maybe False chEvicting (tgChunk t)

data JobPhase = JobWaiting | JobQueued | JobRunningPhase | JobCancellingPhase
  deriving stock (Eq, Show)

data JobInfo = JobInfo
  { jobId ∷ !JobId
  , jobArena ∷ !ArenaId
  , jobRevision ∷ !Revision
  , jobRegion ∷ !RegionCoord
  , jobCoverage ∷ !Coverage
  , jobPhase ∷ !JobPhase
  , jobStale ∷ !Bool
  , jobActive ∷ !Word64
  , jobDeferred ∷ !Word64
  , -- | Its staging: the scratch and, for a job created to load the chunk, the chunk figure.
    jobScratch ∷ !Word64
  , jobSkips ∷ !Word64
  , -- | Created for a demand that asked for the region's chunk.
    jobAsksChunk ∷ !Bool
  , -- | Created to load the chunk; its dispatch loads it while the chunk is still not held.
    jobLoadsChunk ∷ !Bool
  , -- | The part of its resident reservation that is for the chunk.
    jobChunkReserved ∷ !Word64
  , -- | Camera work: created or shared by a camera admission.
    jobCamera ∷ !Bool
  , -- | The resident bytes the model has returned to the job since it granted the job its reservation: the region's
    -- record when the region got its first detail, and the chunk figure when the chunk became held. Its resident
    -- reservation is its grant less these.
    jobReturned ∷ !Word64
  }
  deriving stock (Eq, Show)

modelJobs ∷ Model → [JobInfo]
modelJobs m =
  [ JobInfo i (jbArena j) (jbRevision j) (jbRegion j) (jbCoverage j) (phase j) (jbStale j) (jbActive j) (jbDeferred j) (jobStaging j) (jbSkips j) (jbAsks j) (jbLoadsChunk j) (jbChunkReserve j) (jbCamera j) (jbReturned j)
  | (i, j) ← Map.toAscList (mJobs m)
  ]
  where
    phase j = case jbState j of
      JobRunning → JobRunningPhase
      JobCancelling → JobCancellingPhase
      JobPending | jbDeferred j > 0 → JobWaiting
      JobPending → JobQueued

-- | Keep a sky level in a job's record until the job ends. A job the model no longer holds is left as it is.
noteJobSky ∷ JobId → Int64 → Model → Model
noteJobSky jid level m = m {mJobs = Map.adjust (\j → j {jbSky = level}) jid (mJobs m)}

-- | The sky level a job keeps, if it keeps one.
jobSky ∷ JobId → Model → Maybe Int64
jobSky jid m = case Map.lookup jid (mJobs m) of
  Just j | jbSky j /= noJobSky → Just (jbSky j)
  _ → Nothing

data InterestInfo = InterestInfo
  { interestOwner ∷ !Owner
  , interestArena ∷ !ArenaId
  , interestRegion ∷ !RegionCoord
  , interestCoverage ∷ !Coverage
  , -- | Whether it asked for the region's chunk.
    interestChunk ∷ !Bool
  }
  deriving stock (Eq, Show)

modelInterests ∷ Model → [InterestInfo]
modelInterests m =
  [ InterestInfo o a r (inCoverage i) (inChunk i)
  | ((a, r), t) ← Map.toAscList (mTargets m)
  , (o, i) ← Map.toAscList (tgInterests t)
  ]

data ViewInfo = ViewInfo
  { viewId ∷ !ViewId
  , viewArena ∷ !ArenaId
  , viewDemand ∷ ![RegionDemand]
  , -- | Regions of the latest demand with no interest of this view yet.
    viewPending ∷ ![RegionCoord]
  , viewFailed ∷ ![RegionCoord]
  }
  deriving stock (Eq, Show)

modelViews ∷ Model → [ViewInfo]
modelViews m =
  [ ViewInfo v (vwArena x) (vwDemand x) pending (Set.toAscList (vwFailed x))
  | (v, x) ← Map.toAscList (mViews m)
  , let pending = [demandRegion d | d ← vwDemand x, not (hasInterest m (vwArena x, demandRegion d) (OwnerView v))]
  ]

-- | What the model holds for one request, for a suite to measure on the heap beside what the request is charged: its entry in the
-- table of requests, and its interest's entry in each region it has one in. Each is the map's own key and value, in a map of that
-- entry alone; both are empty when the model does not hold the request. Read-only, for verification, and opaque outside the package.
modelRequestRecord ∷ RequestId → Model → (Map RequestId Request, [Map Owner Interest])
modelRequestRecord rid m =
  ( Map.filterWithKey (\r _ → r == rid) (mRequests m)
  , [own | t ← Map.elems (mTargets m), let own = Map.filterWithKey (\o _ → o == OwnerRequest rid) (tgInterests t), not (Map.null own)]
  )

-- | An accepted, unsettled request.
data RequestInfo = RequestInfo
  { requestId ∷ !RequestId
  , requestArena ∷ !ArenaId
  , requestRegions ∷ ![RegionCoord]
  , -- | Whether it holds an edit's (a removal's or a replacement's) retained and staging reservations.
    requestRemoval ∷ !Bool
  , -- | The edit's resident growth reserved now and still waiting for victims.
    requestResidentActive ∷ !Word64
  , requestResidentDeferred ∷ !Word64
  , -- | The cell a removal is for; none for a replacement or a query.
    requestRemovalCell ∷ !(Maybe Coverage)
  , -- | The regions an edit changes, each with the cells it writes there; none for a query.
    requestEditCells ∷ ![(RegionCoord, Coverage)]
  }
  deriving stock (Eq, Show)

modelRequests ∷ Model → [RequestInfo]
modelRequests m = [RequestInfo r (rqArena x) (demandedRegions x) (isJust (rqEdit x)) (rqActive x) (rqDeferred x) (removalCell x) (maybe [] (map (\d → (demandRegion d, demandCoverage d)) . erParts) (rqEdit x)) | (r, x) ← Map.toAscList (mRequests m)]
  where
    removalCell x = case rqEdit x of
      Just EditReservation {erRemoval = True, erParts = [d]} → Just (demandCoverage d)
      _ → Nothing

modelHolds ∷ Model → [(HoldId, ArenaId, HoldKind, [RegionCoord])]
modelHolds m = [(h, hdArena x, hdKind x, hdRegions x) | (h, x) ← Map.toAscList (mHolds m)]

hasInterest ∷ Model → RegionKey → Owner → Bool
hasInterest m key owner = maybe False (Map.member owner . tgInterests) (Map.lookup key (mTargets m))

-- ---------------------------------------------------------------------------
-- Stepping

-- | Apply one event. A refusal returns the model unchanged. After an accepted
-- event, any retiring arena whose in-flight work, holds and handoffs have all
-- acknowledged is released in the same step.
step ∷ Model → Event → (Model, Either Refusal Report)
step m event
  | mClock m == maxBound = (m, Left (ContractFailure ClockExhausted))
  | otherwise = case run m {mClock = mClock m + 1} event of
      Left refusal → (m, Left refusal)
      Right (m1, decision) →
        let (m2, settled) = settleAll m1
            funded = [i | (i, j) ← Map.toAscList (mJobs m), jbDeferred j > 0, Just j' ← [Map.lookup i (mJobs m2)], jbDeferred j' == 0]
            -- One account of dropped asks for every path: what the chain held before and no longer holds, less what
            -- the chain's owner itself released or retired.
            ownDrop (a, r) = case event of
              ReleaseChunkAsk a' r' → (a, r) == (a', r')
              RetireArena a' → a == a'
              _ → False
            chainDropped = [k | k ← Set.toAscList (chainAsks m `Set.difference` chainAsks m2), not (ownDrop k)]
         in -- The one gate: no transition's result is returned unless it obeys the
            -- charge rules, so a rule cannot be bypassed by a path that forgot it.
            case chargeCheck m2 of
              [] → (m2, Right (Report decision settled funded chainDropped))
              (v : _) → (m, Left (ContractFailure (ChargeBreached v)))

-- | The regions in which a reveal chain holds an ask.
chainAsks ∷ Model → Set RegionKey
chainAsks m = Set.fromList [k | (k, t) ← Map.toList (mTargets m), OwnerChain _ ← Map.keys (tgInterests t)]

type Run = Either Refusal (Model, Decision)

-- | An owner's report is accepted only if the state it produces obeys the charge rules;
-- an impossible figure is a contract failure and changes nothing.
guardCharge ∷ Model → Decision → Run
guardCharge m decision = case chargeCheck m of
  [] → Right (m, decision)
  (RegionOverMaximum _ bytes largest : _) → Left (ContractFailure (RegionExceedsMaximum bytes largest))
  (v : _) → Left (ContractFailure (ChargeBreached v))

run ∷ Model → Event → Run
run m = \case
  OpenArena a rev → openArena a rev False m
  OpenExactArena a rev
    | not (limitsFundExactCorners (mLimits m)) → Left (Invalid (ExactCornersUnfunded a))
    | otherwise → openArena a rev True m
  RetireArena a → do
    arena ← knownArena m a
    case arPhase arena of
      ArenaRetiringPhase → Left (Stale (ArenaRetiring a))
      ArenaLive → do
        let owners =
              [OwnerRequest r | (r, q) ← Map.toList (mRequests m), rqArena q == a]
                <> [OwnerView v | (v, w) ← Map.toList (mViews m), vwArena w == a]
                <> [OwnerChain a]
            m1 =
              m
                { mArenas = Map.insert a arena {arPhase = ArenaRetiringPhase} (mArenas m)
                , mRequests = Map.filter ((/= a) . rqArena) (mRequests m)
                , mViews = Map.filter ((/= a) . vwArena) (mViews m)
                }
            (m2, gone, cancelling) = pruneJobs (foldl' (flip withdrawOwner) m1 owners)
        Right (m2, ArenaRetirement gone cancelling)
  SubmitQuery rid a rev demands → submit m rid a rev demands 0 False
  SubmitRemoval rid a rev tile asks → submit m rid a rev (cellDemands [(tile, asks)]) 1 True
  SubmitReplacement rid a rev tiles
    | wellShaped → submit m rid a rev (cellDemands tiles) (length tiles) False
    | otherwise → Left (Invalid EmptyDemand)
    where
      -- reads one entry past the cap, so a longer list is refused unread
      wellShaped = not (null named) && length named <= maxReplacedCells && Set.size (Set.fromList named) == length named
      named = map fst (take (maxReplacedCells + 1) tiles)
  SetCameraDemand v a demands → setCamera m v a demands
  ClearCameraDemand v → case Map.lookup v (mViews m) of
    Nothing → Left (Stale (UnknownView v))
    Just w →
      let m1 = withdrawOwner (OwnerView v) m {mViews = Map.delete v (mViews m)}
          (m2, gone, cancelling) = pruneJobs m1
       in Right (m2, CameraCleared (map demandRegion (vwDemand w)) gone cancelling)
  AskChunk a region → askChunk m a region
  ReleaseChunkAsk a region →
    let (m1, gone, cancelling) = pruneJobs (dropInterest (a, region) (OwnerChain a) m)
     in Right (m1, ChunkAskReleased gone cancelling)
  Withdraw rid → case Map.lookup rid (mRequests m) of
    Nothing → Left (Stale (UnknownRequest rid))
    Just _ →
      let m1 = withdrawOwner (OwnerRequest rid) m {mRequests = Map.delete rid (mRequests m)}
          (m2, gone, cancelling) = pruneJobs m1
       in Right (m2, Withdrawn gone cancelling)
  Service → Right (service m)
  Dispatch → Right (dispatch m)
  JobCompleted j cost chunk → completeJob m j cost chunk
  JobFailed j → failJob m j
  JobAcknowledged j → case Map.lookup j (mJobs m) of
    Nothing → Left (Stale (UnknownJob j))
    Just job
      | jbState job == JobCancelling → Right (m {mJobs = Map.delete j (mJobs m)}, Discarded j)
      | otherwise → Left (ContractFailure (JobNotCancelling j))
  RemovalCommitted rid newRev actual growth → commitEdit m rid newRev actual (RemovalGrowth growth)
  ReplacementCommitted rid newRev actual growths → commitEdit m rid newRev actual (RegionGrowth growths)
  AcquireHold h a kind regions → acquireHold m h a kind regions
  ReleaseHold h
    | Map.member h (mHolds m) → Right (m {mHolds = Map.delete h (mHolds m)}, HoldReleased)
    | otherwise → Left (Stale (UnknownHold h))
  BeginHandoff a region dup → beginHandoff m a region dup
  HandoffConfirmed a region → endHandoff m a region True
  HandoffFailed a region → endHandoff m a region False
  -- A whole region goes with its chunk; a chunk going alone leaves the detail.
  VictimReleased a region → case Map.lookup (a, region) (mTargets m) of
    Just t
      | Just r ← tgResident t, rsEvicting r → Right (releaseVictim (a, region) (putTarget (a, region) t {tgResident = Nothing, tgChunk = Nothing} m), VictimFreed)
      | Just c ← tgChunk t, chEvicting c → Right (releaseVictim (a, region) (putTarget (a, region) t {tgChunk = Nothing} m), VictimFreed)
    _ → Left (Stale (NotEvicting region))

openArena ∷ ArenaId → Revision → Bool → Model → Run
openArena a rev exact m
  | maybe False (a <=) (mArenaHigh m) = Left (Invalid (ArenaNotIncreasing a))
  | otherwise = Right (m {mArenaHigh = Just a, mArenas = Map.insert a (Arena ArenaLive rev 0 exact) (mArenas m)}, ArenaOpened)

knownArena ∷ Model → ArenaId → Either Refusal Arena
knownArena m a = maybe (Left (Stale (UnknownArena a))) Right (Map.lookup a (mArenas m))

liveArena ∷ Model → ArenaId → Either Refusal Arena
liveArena m a = do
  arena ← knownArena m a
  case arPhase arena of
    ArenaLive → Right arena
    ArenaRetiringPhase → Left (Stale (ArenaRetiring a))

-- ---------------------------------------------------------------------------
-- Target and job plumbing

putTarget ∷ RegionKey → Target → Model → Model
putTarget key t m
  | emptyTarget t = m {mTargets = Map.delete key (mTargets m)}
  | otherwise = m {mTargets = Map.insert key t (mTargets m)}

-- | A region with no detail, no interest and no chunk is not kept.
emptyTarget ∷ Target → Bool
emptyTarget t = isNothing (tgResident t) && Map.null (tgInterests t) && isNothing (tgChunk t)

noTarget ∷ Target
noTarget = Target Nothing Map.empty Nothing

-- | Move a region's last use: its detail's, and its chunk's for when it holds no detail.
touchTarget ∷ Word64 → Target → Target
touchTarget clock t = t {tgResident = fmap (\r → r {rsLastUse = clock}) (tgResident t), tgChunk = fmap (\c → c {chLastUse = clock}) (tgChunk t)}

-- | A region's last use: its detail's, or its chunk's when it holds no detail.
targetUse ∷ Target → Word64
targetUse t = maybe (maybe 0 chLastUse (tgChunk t)) rsLastUse (tgResident t)

-- | Drop every interest of an owner everywhere.
withdrawOwner ∷ Owner → Model → Model
withdrawOwner owner m =
  m
    { mTargets =
        Map.filter (not . emptyTarget) $
          Map.map (\t → t {tgInterests = Map.delete owner (tgInterests t)}) (mTargets m)
    }

jobsFor ∷ Model → RegionKey → [(JobId, Job)]
jobsFor m (a, r) = [(i, j) | (i, j) ← Map.toAscList (mJobs m), jbArena j == a, jbRegion j == r]

-- | What a region will know without new work: resident detail plus the
-- coverage of every live (not cancelling, not stale) job.
haveCoverage ∷ Model → RegionKey → Coverage
haveCoverage m key =
  foldr
    coverageUnion
    (maybe emptyCover (rsCoverage) (Map.lookup key (mTargets m) >>= tgResident))
    [jbCoverage j | (_, j) ← jobsFor m key, jbState j /= JobCancelling, not (jbStale j)]

emptyCover ∷ Coverage
emptyCover = coverageDifference whole whole
  where
    whole = either (error "emptyCover") id (coverageBox 0 1 0 1 0 1)

-- | A job is needed while some interest of its target intersects its coverage, and, while the chunk is not held and
-- the job loads it, by every interest that asked for the chunk: an explicit request's always, a view's or a chain's
-- only while the job is camera work (best-effort demand keeps work only through a camera admission).
neededBy ∷ Model → Job → [(Owner, Interest)]
neededBy m j =
  [ (o, i)
  | Just t ← [Map.lookup (jbArena j, jbRegion j) (mTargets m)]
  , (o, i) ← Map.toList (tgInterests t)
  , needsJob t o i j
  ]

-- | Whether this interest of a region needs this job of it: see 'neededBy'.
needsJob ∷ Target → Owner → Interest → Job → Bool
needsJob t o i j = coverageIntersects (inCoverage i) (jbCoverage j) || (chunkFrom t i j && (jbCamera j || not (cameraOwner o)))

-- | Whether the interest asked for the chunk, the chunk is not held and the job loads it.
chunkFrom ∷ Target → Interest → Job → Bool
chunkFrom t i j = inChunk i && jbLoadsChunk j && isNothing (tgChunk t)

-- | Whether an owner's demand is best effort, camera demand: a view's or a reveal chain's. Every rule of the model
-- (what is camera work, what it may wait on, the camera's share, what an admission may take, dispatch order) treats the
-- two alike; only a view has a stored description and pending demand.
cameraOwner ∷ Owner → Bool
cameraOwner = \case
  OwnerRequest _ → False
  OwnerView _ → True
  OwnerChain _ → True

-- | Accepted and not cancelling: waiting for funding, queued or running.
liveJob ∷ Job → Bool
liveJob j = jbState j /= JobCancelling

-- | The region's chunk, if held.
chunkOf ∷ Model → RegionKey → Maybe Chunk
chunkOf m key = Map.lookup key (mTargets m) >>= tgChunk

-- | Whether a live job loads the region's chunk.
chunkLoading ∷ Model → RegionKey → Bool
chunkLoading m key = or [True | (_, j) ← jobsFor m key, liveJob j, jbLoadsChunk j]

-- | Whether a live job that is camera work loads the region's chunk: what a view's or a chain's interest can wait on for
-- it.
cameraChunkLoading ∷ Model → RegionKey → Bool
cameraChunkLoading m key = or [True | (_, j) ← jobsFor m key, liveJob j, jbLoadsChunk j, jbCamera j]

-- | Whether something keeps the region's held chunk: an interest that asked for it or a live asking job.
chunkKept ∷ Model → RegionKey → Bool
chunkKept m key =
  or [True | Just t ← [Map.lookup key (mTargets m)], i ← Map.elems (tgInterests t), inChunk i]
    || or [True | (_, j) ← jobsFor m key, liveJob j, jbAsks j]

-- | Return part of a job's resident reservation (for a chunk now held, or for the record of a region that now has
-- detail): off the bytes it still awaits first, victim by victim in the order of their keys, and only the rest off its
-- funded bytes. A victim's release is never recalled: whatever it brings beyond what jobs still await is free.
returnReserve ∷ Word64 → Job → Job
returnReserve amount j =
  let (awaiting, rest) = shrink amount (Map.toAscList (jbAwaiting j))
      fromAwaited = amount - rest
   in j {jbAwaiting = Map.fromList awaiting, jbDeferred = jbDeferred j - fromAwaited, jbActive = jbActive j - rest, jbReturned = jbReturned j + amount}
  where
    shrink n [] = ([], n)
    shrink 0 credits = (credits, 0)
    shrink n ((k, credit) : credits)
      | credit > n = ((k, credit - n) : credits, 0)
      | otherwise = shrink (n - credit) credits

-- | Remove jobs nobody needs: pending ones are dropped (their reservations
-- return), running ones are marked cancelling and keep their reservations until
-- acknowledged. Returns the dropped and the newly cancelling jobs.
pruneJobs ∷ Model → (Model, [JobId], [JobId])
pruneJobs m =
  let unneeded = [(i, j) | (i, j) ← Map.toAscList (mJobs m), jbState j /= JobCancelling, null (neededBy m j)]
      gone = [i | (i, j) ← unneeded, jbState j == JobPending]
      cancelling = [i | (i, j) ← unneeded, jbState j == JobRunning]
      jobs1 = foldr Map.delete (mJobs m) gone
      jobs2 = foldr (Map.adjust (\j → j {jbState = JobCancelling})) jobs1 cancelling
   in (m {mJobs = jobs2}, gone, cancelling)

-- | Convert a released victim's credit into the funding of the jobs awaiting it.
releaseVictim ∷ RegionKey → Model → Model
releaseVictim key m = m {mJobs = Map.map convert (mJobs m), mRequests = Map.map convertRequest (mRequests m)}
  where
    convert j = case Map.lookup key (jbAwaiting j) of
      Nothing → j
      Just credit →
        j {jbActive = jbActive j + credit, jbDeferred = jbDeferred j - credit, jbAwaiting = Map.delete key (jbAwaiting j)}
    convertRequest q = case Map.lookup key (rqAwaiting q) of
      Nothing → q
      Just credit →
        q {rqActive = rqActive q + credit, rqDeferred = rqDeferred q - credit, rqAwaiting = Map.delete key (rqAwaiting q)}

-- | Release every retiring arena whose in-flight work has all acknowledged.
settleAll ∷ Model → (Model, [ArenaId])
settleAll m0 = foldl' settle (m0, []) [a | (a, x) ← Map.toAscList (mArenas m0), arPhase x == ArenaRetiringPhase]
  where
    settle (m, done) a
      | ready m a =
          let keys = [k | k@(a', _) ← Map.keys (mTargets m), a' == a]
           in (m {mTargets = foldr Map.delete (mTargets m) keys, mArenas = Map.delete a (mArenas m)}, done <> [a])
      | otherwise = (m, done)
    ready m a =
      null (jobsFor' m a)
        && null [() | h ← Map.elems (mHolds m), hdArena h == a]
        && null [() | ((a', _), Target {tgResident = Just Residence {rsHandoff = Just _}}) ← Map.toList (mTargets m), a' == a]
        -- A committed victim's credit funds another admission only once the owner
        -- has reported the physical release: retirement waits for it too.
        && null [() | ((a', _), Target {tgResident = Just Residence {rsEvicting = True}}) ← Map.toList (mTargets m), a' == a]
        && null [() | ((a', _), Target {tgChunk = Just Chunk {chEvicting = True}}) ← Map.toList (mTargets m), a' == a]
    jobsFor' m a = [() | j ← Map.elems (mJobs m), jbArena j == a]

-- ---------------------------------------------------------------------------
-- Admission

-- | Why a resident region may not be chosen as a victim, if it may not.
-- | Whether every cell of a region key is a supported tile: its lowest and
-- highest cells both compose into the supported coordinate range.
supportedRegion ∷ RegionCoord → Bool
supportedRegion region = case (mkLocalCoord 0 0 0, mkLocalCoord 15 15 31) of
  (Right low, Right high) → isRight (composeTile region low) && isRight (composeTile region high)
  _ → False

data Block = BlockEvicting | BlockHandoff | BlockDirty | BlockHeld | BlockInterest | BlockJob
  deriving stock (Eq, Show)

-- | The first reason a resident region cannot be a victim. An explicit request may
-- take a region only a camera view has an interest in (camera work is best effort
-- and yields to explicit work; the view's interest is dropped and the region is
-- pending again), while camera work never takes a region anyone has an interest
-- in. A region with a job, a hold, unsettled changes or a handoff is never taken.
blockOf ∷ Bool → Set RegionKey → Set RegionKey → RegionKey → Target → Residence → Maybe Block
blockOf explicit held jobKeys key t r
  | rsEvicting r || maybe False chEvicting (tgChunk t) = Just BlockEvicting
  | isJust (rsHandoff r) = Just BlockHandoff
  | rsDirty r = Just BlockDirty
  | Set.member key held = Just BlockHeld
  | interested = Just BlockInterest
  | Set.member key jobKeys = Just BlockJob
  | otherwise = Nothing
  where
    interested
      | explicit = any (not . cameraOwner) (Map.keys (tgInterests t))
      | otherwise = not (Map.null (tgInterests t))

-- | A job to create: the cells it loads, its resident reservation and its scratch, whether its demand asked for the
-- region's chunk, whether it loads the chunk, and the chunk figure it reserves for that (inside its resident
-- reservation, and in staging beside its scratch).
data NewJob = NewJob
  { njCover ∷ !Coverage
  , njNeed ∷ !Word64
  , njScratch ∷ !Word64
  , njAsks ∷ !Bool
  , njLoads ∷ !Bool
  , njChunk ∷ !Word64
  , -- | The region's record, inside its resident reservation: reserved when it loads cells into a region with no detail.
    njRecord ∷ !Word64
  }

data UnitPlan = UnitPlan
  { upDemand ∷ !RegionDemand
  , upNewInterest ∷ !Bool
  , upJob ∷ !(Maybe NewJob)
  }

-- | Extra reservations an admission carries beyond its units.
data Extras = Extras
  { exCommand ∷ !Bool
  , exRequestBytes ∷ !Word64
  , -- | The cells an edit writes (none for anything else): each reserves a removal's figures.
    exCells ∷ !Word64
  }

noExtras ∷ Extras
noExtras = Extras False 0 0

planUnit ∷ Model → ArenaId → Owner → RegionDemand → Either Refusal UnitPlan
planUnit m arena owner d@(RegionDemand region cover asks) = do
  let key = (arena, region)
      target = Map.lookup key (mTargets m)
      resident = target >>= tgResident
      chunk = target >>= tgChunk
  case resident of
    Just r | rsEvicting r → Left (Busy (RegionEvicting region))
    _ → Right ()
  -- Only the chunk is leaving: a demand for it waits for the release, while the detail stays within reach.
  case chunk of
    Just c | asks && chEvicting c → Left (Busy (ChunkEvicting region))
    _ → Right ()
  let have = haveCoverage m key
      delta = coverageDifference cover have
      exact = arenaExact m arena
      levels = let (_, _, z) = limitExtent (mLimits m) in fromIntegral z
      figure = limitChunkBytes (mLimits m)
      -- An asking job created while the chunk is not held loads it with its cells, whether or not another job loads it
      -- too, so that no job depends on another's. With no cell left to load, a job is created for the chunk alone only
      -- when the chunk is absent (so not being released either) and no live job already loads it.
      loads
        | not asks || isJust chunk = False
        | coverageIsEmpty delta = not (chunkLoading m key)
        | otherwise = True
      chunkBytes = if loads then figure else 0
  job ←
    if coverageIsEmpty delta && not loads
      then Right Nothing
      else do
        -- The region's record is charged with its first detail, so a job for the chunk alone reserves only the chunk.
        let record = if not (coverageIsEmpty delta) && isNothing resident then regionMetadataBytes else 0
        cells ←
          if coverageIsEmpty delta
            then Right 0
            else do
              bytes ← maybe (Left (Invalid CostArithmetic)) Right (costBytes (if exact then exactReserveCost levels delta else reserveCost delta))
              maybe (Left (Invalid CostArithmetic)) Right (checkedAdd bytes record)
        need ← maybe (Left (Invalid CostArithmetic)) Right (checkedAdd cells chunkBytes)
        Right (Just (NewJob delta need ((if exact then exactScratchBytes else scratchBytes) levels delta) asks loads chunkBytes record))
  pure (UnitPlan d (maybe True (not . Map.member owner . tgInterests) target) job)

-- | The units, the funding of each new job (active bytes, deferred bytes and the
-- victims it awaits) and the committed victims, each with whether it is taken whole
-- (its detail and its chunk) or only its chunk goes.
data Plan = Plan ![UnitPlan] ![(Word64, Word64, Map RegionKey Word64)] ![(RegionKey, Bool)]

-- | Plan an admission of units for one owner in one arena: validate it can ever
-- fit, check every slot and bank in a fixed order and fund the resident bytes
-- from free capacity plus a committed eviction set. Nothing is changed.
planAdmission ∷ Model → ArenaId → Owner → [RegionDemand] → Extras → Either Refusal Plan
planAdmission m arena owner demands extras = do
  -- No capacity check can refuse permanently here: a request within its caps
  -- fits an empty model by the minimum budgets 'mkLimits' enforced, so every
  -- shortfall below is pressure (busy), or exhausted retained edits.
  units ← mapM (planUnit m arena owner) demands
  let jobs = [j | UnitPlan {upJob = Just j} ← units]
      newInterests = fromIntegral (length [() | u ← units, upNewInterest u])
      nJobs = fromIntegral (length jobs) ∷ Word64
      nCommands = if exCommand extras then 1 else 0
      growth = exCells extras * (if arenaExact m arena then exactEditResidentGrowthBytes else removalResidentGrowthBytes)
      stagingNeed = newInterests * interestRecordBytes + sum [njScratch j + njChunk j | j ← jobs] + exRequestBytes extras
      editNeed = exCells extras * removalRetainedBytes
  -- Retained edits are exhausted, not merely busy, when the committed bytes
  -- plus this edit cannot fit even with every reservation returned.
  let editLedger = bankLedger m EditBank
  if editNeed > 0 && ledgerOccupied editLedger + editNeed > ledgerLimit editLedger
    then Left (RetainedEditsExhausted EditBank (ledgerLimit editLedger) (ledgerOccupied editLedger) editNeed)
    else Right ()
  slotFree CommandSlot nCommands
  if stagingNeed > 0 then bankFree StagingBank (stagingNeed + stagingHeadroom) else Right ()
  bankFree EditBank editNeed
  if nJobs > maxBound - mNextJob m then Left (ContractFailure JobIdsExhausted) else Right ()
  -- Resident funding: free bytes first, in unit order; the rest from victims.
  let free0 = freeBytes (bankLedger m ResidentBank)
      split _ [] = []
      split free (need : needs) = let active = min free need in (active, need - active) : split (free - active) needs
      -- Each new job is funded in turn, then an edit's resident growth.
      parts = split free0 (map njNeed jobs <> [growth | exCells extras > 0])
      shortfall = sum (map snd parts)
      named = Set.fromList [(arena, demandRegion d) | d ← demands]
      asking = Set.fromList [(arena, demandRegion d) | d ← demands, demandChunk d]
  (funding, victims) ←
    if shortfall == 0
      then Right ([(a, d, Map.empty) | (a, d) ← parts], [])
      else fundByEviction m explicit owner named asking parts shortfall
  -- Camera work draws only on the camera share: the state this admission would produce,
  -- the jobs it shares included, must obey the charge rules, or the camera waits (busy)
  -- and explicit work keeps its reserve.
  let plan = Plan units funding victims
  if explicit
    then Right ()
    else
      let (m1, _, _) = applyPlan m arena owner plan
          before = cameraTotal m
          stagingBefore = cameraStagingUsed m
       in case [v | v ← chargeCheck m1, cameraOver v] of
            (CameraResidentOverShare used cap : _) → Left (Busy (BankFull ResidentBank cap before (used - min used before)))
            (CameraStagingOverShare used cap : _) → Left (Busy (BankFull StagingBank cap stagingBefore (used - min used stagingBefore)))
            _ → Right ()
  pure plan
  where
    explicit = not (cameraOwner owner)
    cameraOver = \case
      CameraResidentOverShare {} → True
      CameraStagingOverShare {} → True
      _ → False
    -- Camera work is best effort and leaves room for explicit requests: the staging
    -- bytes the largest explicit request needs.
    stagingHeadroom = if explicit then 0 else limitExplicitStagingBytes (mLimits m)
    slotFree slot n =
      let total = limitSlot (mLimits m) slot
          used = slotInUse m slot
       in if n > 0 && used + n > total then Left (Busy (SlotFull slot total used n)) else Right ()
    bankFree bank n =
      let l = bankLedger m bank
       in if n > freeBytes l then Left (Busy (BankFull bank (ledgerLimit l) (ledgerOccupied l + ledgerReserved l) n)) else Right ()

-- | Choose victims, in LRU order, to fund the deferred part of each job. A candidate is a whole region today's rules
-- allow, its chunk going with its detail (both credits fund the admission), or a chunk that nothing keeps, going alone,
-- wherever its region is not taken whole: where something keeps the detail, where the admission names the region, and
-- where the region holds no detail. Whether a chunk is kept is judged with the admission's own interests in place, so a
-- region it names keeps its chunk exactly when something else keeps it or the admission's demand asks for it. A view's
-- interest keeps a chunk against a camera admission only: an explicit admission takes it and drops the interest, as
-- it does for detail. Each victim is returned with whether it is taken whole.
fundByEviction ∷ Model → Bool → Owner → Set RegionKey → Set RegionKey → [(Word64, Word64)] → Word64 → Either Refusal ([(Word64, Word64, Map RegionKey Word64)], [(RegionKey, Bool)])
fundByEviction m explicit owner exclude asking parts shortfall =
  case assign parts [] [] candidates of
    Just (funding, used) → Right (funding, [(k, Set.member k wholeKeys) | k ← used])
    Nothing →
      Left
        ( Busy
            ( NoEligibleEviction
                shortfall
                (sum (map snd candidates))
                (blockers m explicit exclude held jobKeys)
            )
        )
  where
    held = heldKeys m
    jobKeys = Set.fromList [(jbArena j, jbRegion j) | j ← Map.elems (mJobs m)]
    live a = maybe False ((== ArenaLive) . arPhase) (Map.lookup a (mArenas m))
    whole =
      [ (key, targetUse t, rsBytes r + maybe 0 chBytes (tgChunk t))
      | (key@(a, _), t@Target {tgResident = Just r}) ← Map.toAscList (mTargets m)
      , live a
      , not (Set.member key exclude)
      , isNothing (blockOf explicit held jobKeys key t r)
      ]
    wholeKeys = Set.fromList [k | (k, _, _) ← whole]
    alone =
      [ (key, targetUse t, chBytes c)
      | (key@(a, _), t@Target {tgChunk = Just c}) ← Map.toAscList (mTargets m)
      , live a
      , not (chEvicting c)
      , not (maybe False rsEvicting (tgResident t))
      , not (Set.member key wholeKeys)
      , not (kept key t)
      ]
    named key = Set.member key exclude
    kept key t =
      (named key && Set.member key asking)
        || or [True | (o, i) ← Map.toList (tgInterests t), inChunk i, not (named key && o == owner), not (explicit && cameraOwner o)]
        || or [True | (_, j) ← jobsFor m key, liveJob j, jbAsks j]
    candidates =
      map (\(k, _, b) → (k, b)) . sortOn (\(k, u, _) → (u, k)) $ whole <> alone
    -- Victims are shared across the jobs of one admission: each job takes the
    -- credit it lacks from the least recently used victims in turn, and a
    -- victim's bytes are never promised twice.
    assign [] acc used _ = Just (reverse acc, used)
    assign ((active, deferred) : rest) acc used pool
      | deferred == 0 = assign rest ((active, 0, Map.empty) : acc) used pool
      | otherwise = do
          (taken, pool') ← takeFor deferred pool
          assign rest ((active, deferred, Map.fromList taken) : acc) (used <> [k | (k, _) ← taken, k `notElem` used]) pool'
    takeFor 0 pool = Just ([], pool)
    takeFor _ [] = Nothing
    takeFor need ((k, remaining) : pool)
      | remaining == 0 = takeFor need pool
      | otherwise =
          let credit = min remaining need
              pool' = if remaining == credit then pool else (k, remaining - credit) : pool
           in fmap (\(t, r) → ((k, credit) : t, r)) (takeFor (need - credit) pool')

blockers ∷ Model → Bool → Set RegionKey → Set RegionKey → Set RegionKey → Blockers
blockers m explicit exclude held jobKeys =
  foldl' count (Blockers 0 0 0 0 0 0 0) [(k, t, r) | (k, t@Target {tgResident = Just r}) ← Map.toAscList (mTargets m)]
  where
    count b (k, t, r)
      | Set.member k exclude = b {blockedByRequest = blockedByRequest b + 1}
      | otherwise = case blockOf explicit held jobKeys k t r of
          Nothing → b
          Just BlockEvicting → b {blockedEvicting = blockedEvicting b + 1}
          Just BlockHandoff → b {blockedHandoff = blockedHandoff b + 1}
          Just BlockDirty → b {blockedDirty = blockedDirty b + 1}
          Just BlockHeld → b {blockedHeld = blockedHeld b + 1}
          Just BlockInterest → b {blockedInterest = blockedInterest b + 1}
          Just BlockJob → b {blockedJob = blockedJob b + 1}

-- | Apply a plan: add the interests, create the jobs funded as planned, commit the
-- victims, and, for a camera admission, share every live job the view's interest
-- needs in each of its regions, by its cells or, while the chunk is not held, because
-- it loads the chunk the interest asked for: from then until it ends that job is camera
-- work, charged to the camera share. A view's interest that a victim drops can leave
-- jobs unneeded; they end as any unneeded job does.
applyPlan ∷ Model → ArenaId → Owner → Plan → (Model, Admission, Maybe (Word64, Word64, Map RegionKey Word64))
applyPlan m arena owner (Plan units funding victims) =
  let clock = mClock m
      revision = maybe (Revision 0) arRevision (Map.lookup arena (mArenas m))
      camera = cameraOwner owner
      withInterest mm (UnitPlan (RegionDemand region cover asks) _ _) =
        let key = (arena, region)
            t = fromMaybe noTarget (Map.lookup key (mTargets mm))
            served = maybe clock inServed (Map.lookup owner (tgInterests t))
            t' = (touchTarget clock t) {tgInterests = Map.insert owner (Interest cover served asks) (tgInterests t)}
         in mm {mTargets = Map.insert key t' (mTargets mm)}
      m1 = foldl' withInterest m units
      m2 = foldl' markVictim m1 victims
      markVictim mm (key, whole) = case Map.lookup key (mTargets mm) of
        -- A whole victim loses any camera interest in it (only an explicit request can take a
        -- region a view or a chain has an interest in); a view's demand for it is pending again.
        Just t@Target {tgResident = Just r}
          | whole → mm {mTargets = Map.insert key t {tgResident = Just r {rsEvicting = True}, tgInterests = Map.filterWithKey (\o _ → not (cameraOwner o)) (tgInterests t)} (mTargets mm)}
        -- A chunk going alone: nothing but a view's or a chain's interest keeps it, which only an explicit admission
        -- takes. That interest is dropped (a view's demand for the region is pending again); the detail and other
        -- interests stay.
        Just t@Target {tgChunk = Just c}
          | not whole →
              let keeps o i = cameraOwner o && inChunk i
               in mm {mTargets = Map.insert key t {tgChunk = Just c {chEvicting = True}, tgInterests = Map.filterWithKey (\o i → not (keeps o i)) (tgInterests t)} (mTargets mm)}
        _ → mm
      newJobs = [(u, j) | u@UnitPlan {upJob = Just j} ← units]
      allocate (mm, acc) ((UnitPlan (RegionDemand region _ _) _ _, nj), (active, deferred, awaiting)) =
        let jid = JobId (mNextJob mm)
            job =
              Job
                { jbArena = arena
                , jbRevision = revision
                , jbRegion = region
                , jbCoverage = njCover nj
                , jbState = JobPending
                , jbActive = active
                , jbDeferred = deferred
                , jbAwaiting = awaiting
                , jbScratch = njScratch nj
                , jbSkips = 0
                , jbStale = False
                , jbCamera = camera
                , jbAsks = njAsks nj
                , jbLoadsChunk = njLoads nj
                , jbChunkReserve = njChunk nj
                , jbChunkStaging = njChunk nj
                , jbRecordReserve = njRecord nj
                , jbReturned = 0
                , jbSky = noJobSky
                }
         in (mm {mNextJob = mNextJob mm + 1, mJobs = Map.insert jid job (mJobs mm)}, acc <> [(jid, region)])
      (m3, created) = foldl' allocate (m2, []) (zip newJobs funding)
      share mm (UnitPlan (RegionDemand region cover asks) _ _) =
        let t = fromMaybe noTarget (Map.lookup (arena, region) (mTargets mm))
            interest = Interest cover 0 asks
            shares j = jbArena j == arena && jbRegion j == region && liveJob j && (coverageIntersects cover (jbCoverage j) || chunkFrom t interest j)
         in mm {mJobs = Map.map (\j → if shares j then j {jbCamera = True} else j) (mJobs mm)}
      m4 = if camera then foldl' share m3 units else m3
      (m5, gone, cancelling) = pruneJobs m4
      -- Whatever funding is left after the jobs belongs to an edit's growth.
      requestFunding = listToMaybe (drop (length newJobs) funding)
      shared = [demandRegion (upDemand u) | u ← units, isNothing (upJob u)]
      deferredTotal = sum [d | (_, d, _) ← funding]
   in (m5, Admission created shared [k | (k, True) ← victims] deferredTotal [k | (k, False) ← victims] gone cancelling, requestFunding)

-- | The demand of the cells an edit writes: one per region, covering the cells it writes there, and asking for the
-- region's chunk when any of them does.
cellDemands ∷ [(TileCoord, Bool)] → [RegionDemand]
cellDemands tiles =
  [ RegionDemand region cover asks
  | (region, (cover, asks)) ← Map.toAscList (Map.fromListWith merge [(r, (coverageTile l, ask)) | (tile, ask) ← tiles, let (r, l) = decomposeTile tile])
  ]
  where
    merge (c, x) (c', x') = (coverageUnion c c', x || x')

-- | Accept a request for these demands, of an edit that writes this many cells (none for a query). An edit
-- reserves a removal's figures for each cell, and is marked when it was submitted as a removal.
submit ∷ Model → RequestId → ArenaId → Revision → [RegionDemand] → Int → Bool → Run
submit m rid a rev demands written removal = do
  if Map.member rid (mRequests m) then Left (Invalid (DuplicateRequest rid)) else Right ()
  -- asking for a chunk under limits without chunks is invalid whatever the arena's state, so before its checks
  case [demandRegion d | d ← demands, demandChunk d] of
    r : _ | limitChunkBytes (mLimits m) == 0 → Left (Invalid (ChunksDisabled r))
    -- so is an edit that asks and writes more cells than the limits hold with their chunks
    _ : _ | cells > mostAsking → Left (Invalid (EditTooLarge written mostAsking))
    _ → Right ()
  arena ← liveArena m a
  if arRevision arena /= rev then Left (Stale (RevisionMismatch (arRevision arena) rev)) else Right ()
  -- an edit of several cells is admitted only under limits whose explicit reserve holds it ('limitEditCells'), and may then
  -- name all its regions whatever the query cap; limits too small for it refuse it from every state
  if cells > max 1 most then Left (Invalid (EditTooLarge written most)) else Right ()
  checkDemand m (Just (max cells (limitQueryRegions (mLimits m)))) demands
  let count = fromIntegral (length demands)
      recordBytes = commandRecordBytes count
      extras = Extras True (recordBytes + cells * staging) cells
  plan ← planAdmission m a (OwnerRequest rid) demands extras
  let (m1, admission, funding) = applyPlan m a (OwnerRequest rid) plan
      reservation
        | written == 0 = Nothing
        | otherwise = Just (EditReservation demands rev removal)
      (active, deferred, awaiting) = fromMaybe (0, 0, Map.empty) funding
      request = Request a (if written == 0 then map demandRegion demands else []) recordBytes reservation active deferred awaiting
  Right (m1 {mRequests = Map.insert rid request (mRequests m1)}, Accepted admission)
  where
    cells = fromIntegral written ∷ Word64
    -- what an edit's cells reserve of staging and the most it may write are its arena's own: an arena whose cells may hold exact
    -- corner contents reserves more for each, and the ordinary arenas beside it keep the ordinary figures
    (staging, most, mostAsking)
      | arenaExact m a = (cellStaging True, limitExactEditCells (mLimits m), limitExactEditChunkCells (mLimits m))
      | otherwise = (cellStaging False, limitEditCells (mLimits m), limitEditChunkCells (mLimits m))

-- | The request-only checks: a nonempty demand of distinct, supported regions
-- within the cap for its kind (an explicit request has one; camera demand is best
-- effort and has none), naming only cells inside the configured extent, and asking
-- for a chunk only under limits with a chunk figure.
-- Nothing here reads the model's state, so what fails is invalid from every state.
checkDemand ∷ Model → Maybe Word64 → [RegionDemand] → Either Refusal ()
checkDemand m cap demands = do
  if null demands then Left (Invalid EmptyDemand) else Right ()
  case cap of
    Just limit | fromIntegral (length demands) > limit → Left (Invalid (DemandTooLarge (length demands) limit))
    _ → Right ()
  let regions = map demandRegion demands
  case [r | (r, n) ← Map.toList (Map.fromListWith (+) [(r', 1 ∷ Int) | r' ← regions]), n > 1] of
    (r : _) → Left (Invalid (DuplicateRegion r))
    [] → Right ()
  case filter (not . supportedRegion) regions of
    (r : _) → Left (Invalid (UnsupportedRegion r))
    [] → Right ()
  case [demandRegion d | d ← demands, not (coverageWithin (limitExtent (mLimits m)) (demandCoverage d))] of
    (r : _) → Left (Invalid (OutsideExtent r))
    [] → Right ()
  case [demandRegion d | d ← demands, demandChunk d, limitChunkBytes (mLimits m) == 0] of
    (r : _) → Left (Invalid (ChunksDisabled r))
    [] → Right ()

-- ---------------------------------------------------------------------------
-- Camera demand

-- | The staging bytes camera work may still use: what is free beyond the headroom
-- kept for explicit requests.
-- | What the camera may still take of the staging bank, beside the headroom kept for
-- explicit requests: negative when a state takes more than that.
cameraStagingRoom ∷ Model → Integer
cameraStagingRoom m = toInteger (freeBytes (bankLedger m StagingBank)) - toInteger (limitExplicitStagingBytes (mLimits m))

cameraFree ∷ Model → Word64
cameraFree m = fromInteger (max 0 (cameraStagingRoom m))

-- | Normalize a camera description: unsupported keys are excluded, cells outside the
-- configured extent are clipped away (a region left with none is excluded, whatever it
-- asks: a view cannot ask for a chunk alone), and repeated keys coalesce into the first
-- occurrence, which keeps the priority order and asks for the chunk when any of them does.
normalizeCamera ∷ (Int, Int, Int) → [RegionDemand] → ([RegionDemand], [RegionCoord])
normalizeCamera extent = foldl' step' ([], [])
  where
    (ex, ey, ez) = extent
    window = either (const Nothing) Just (coverageBox 0 ex 0 ey 0 ez)
    clip cover = case window of
      Just box → coverageDifference cover (coverageDifference cover box)
      Nothing → cover
    step' (kept, excluded) (RegionDemand region cover asks)
      | not (supportedRegion region) = (kept, excluded <> [region | region `notElem` excluded])
      | coverageIsEmpty clipped = (kept, excluded <> [region | region `notElem` excluded])
      | any ((== region) . demandRegion) kept =
          (map (\d → if demandRegion d == region then d {demandCoverage = coverageUnion (demandCoverage d) clipped, demandChunk = demandChunk d || asks} else d) kept, excluded)
      | otherwise = (kept <> [RegionDemand region clipped asks], excluded)
      where
        clipped = clip cover

-- | Withdraw a view's demand: its interests, description and unneeded jobs.
clearView ∷ Model → ViewId → (Model, [RegionCoord], [JobId], [JobId])
clearView m v = case Map.lookup v (mViews m) of
  Nothing → (m, [], [], [])
  Just w →
    let m1 = withdrawOwner (OwnerView v) m {mViews = Map.delete v (mViews m)}
        (m2, gone, cancelling) = pruneJobs m1
     in (m2, map demandRegion (vwDemand w), gone, cancelling)

setCamera ∷ Model → ViewId → ArenaId → [RegionDemand] → Run
setCamera m v a demands0 = do
  -- A view may ask for its regions' chunks, except under limits whose chunk figure is zero, as a query: the description
  -- as submitted, before it is merged or clipped, is then invalid whole, and the view's stored demand is left as it was.
  case [demandRegion d | d ← demands0, demandChunk d] of
    r : _ | limitChunkBytes (mLimits m) == 0 → Left (Invalid (ChunksDisabled r))
    _ → Right ()
  _ ← liveArena m a
  -- Replacing a view's camera demand is withdrawing the old one, storing the new one and
  -- admitting from it: there is no replacement-specific path. The withdrawal releases the
  -- view's description and interests and prunes the queued work nothing else needs (work
  -- in flight is cancelled and freed only when its owner acknowledges it).
  --
  -- The demand is best effort and its description is normalized, never refused: an empty
  -- description withdraws the demand, repeated keys coalesce, unsupported keys and cells
  -- outside the extent are excluded and reported. What is stored is that description in
  -- priority order, cut only by its own bytes: its structural maximum, and the staging
  -- the camera may use beside the headroom kept for explicit requests (the ledger's
  -- 'descriptionBytes' against 'cameraStagingRoom' and the camera share). Nothing predicts what will or will
  -- not load, and the stored demand is dropped only by withdrawal or replacement. What is
  -- cut is reported.
  let limits = mLimits m
      (normal, excluded) = normalizeCamera (limitExtent limits) demands0
      (mw, withdrawn, gone, cancelling) = clearView m v
      -- Beside its description the share must always hold one camera region's interest and
      -- scratch (a configured bound, the same one the staging minimum keeps), or a kept
      -- description could leave the camera no room to start its first region.
      share = toInteger (cameraStagingCap mw) - toInteger (limitCameraRegionStagingBytes limits)
      room = min (cameraStagingRoom mw) share
      fits k = toInteger (descriptionBytes (fromIntegral k)) <= room
      most = min (length normal) (fromIntegral (limitCameraRegions limits))
      keep = length (takeWhile fits [1 .. most])
      demands = take keep normal
      truncated = map demandRegion (drop keep normal)
  if null demands
    then Right (mw, CameraSet [] [] withdrawn gone cancelling excluded truncated)
    else do
      (m1, admitted, pending) ← admitWhileFits mw v a demands
      Right (m1, CameraSet admitted pending withdrawn gone cancelling excluded truncated)

-- | Store a camera demand and admit its regions in priority order through the ordinary
-- admission ('planAdmission', the code 'service' runs later) while they fit now; the rest
-- stay pending and 'service' admits them, in order, whenever they fit. Admission is
-- strictly in demand order: nothing behind a pending region is admitted. Only pressure
-- leaves a region pending: any other refusal fails the event.
admitWhileFits ∷ Model → ViewId → ArenaId → [RegionDemand] → Either Refusal (Model, [Admission], [RegionCoord])
admitWhileFits m v a demands = go (m {mViews = Map.insert v (View a demands Set.empty) (mViews m)}) [] demands
  where
    owner = OwnerView v
    go mm done [] = Right (mm, done, [])
    go mm done (d : ds) = case planAdmission mm a owner [d] noExtras of
      Right plan → let (m1, admission, _) = applyPlan mm a owner plan in go m1 (done <> [admission]) ds
      Left (Busy _) → Right (mm, done, map demandRegion (d : ds))
      Left other → Left other

-- | Retry the pending part of every view's latest camera demand, in view order.
service ∷ Model → (Model, Decision)
service m0 =
  let views = Map.toAscList (mViews m0)
      go (m, acc) (v, w) = let (m', acc', _) = foldl' (try v w) (m, acc, False) (vwDemand w) in (m', acc')
      -- In demand order, like the first admission: the first region that cannot
      -- be admitted holds back the regions after it.
      try v w (m, acc, blocked) d
        | Set.member (demandRegion d) (vwFailed w) = (m, acc, blocked)
        | needs m v w d =
            if blocked
              then (m, acc, True)
              else case planAdmission m (vwArena w) (OwnerView v) [d] noExtras of
                Right plan → let (m', admission, _) = applyPlan m (vwArena w) (OwnerView v) plan in (m', acc <> [(v, admission)], False)
                Left _ → (m, acc, True)
        | otherwise = (m, acc, blocked)
      needs m v w d =
        let key = (vwArena w, demandRegion d)
         in case Map.lookup key (mTargets m) >>= Map.lookup (OwnerView v) . tgInterests of
              Nothing → True
              Just _ → not (coverageSubset (demandCoverage d) (haveCoverage m key))
      (m1, admitted) = foldl' go (m0, []) views
   in (m1, Serviced admitted)

-- ---------------------------------------------------------------------------
-- A reveal chain's asks

-- | A reveal chain asks for one region's chunk. Under a chunk figure of zero it is invalid, as a demand that asks is, and
-- so is a region outside the supported coordinates; an arena that is unknown or retiring refuses it as it refuses a
-- camera demand. An ask the chain already holds is accepted and admitted nothing. Otherwise it is the ordinary admission
-- of one camera unit ('planAdmission', 'applyPlan') for a demand of no cell that asks for the chunk, so it is busy, or
-- gains its interest and perhaps a job, exactly as a view's demand for that region would whose cells are all resident:
-- best effort within the camera share, taking only victims nothing keeps.
askChunk ∷ Model → ArenaId → RegionCoord → Run
askChunk m a region = do
  if limitChunkBytes (mLimits m) == 0 then Left (Invalid (ChunksDisabled region)) else Right ()
  if supportedRegion region then Right () else Left (Invalid (UnsupportedRegion region))
  _ ← liveArena m a
  if hasInterest m (a, region) owner
    then Right (m, ChunkAskHeld)
    else do
      plan ← planAdmission m a owner [RegionDemand region emptyCover True] noExtras
      let (m1, admission, _) = applyPlan m a owner plan
      Right (m1, ChunkAsked admission)
  where
    owner = OwnerChain a

-- ---------------------------------------------------------------------------
-- Dispatch, completion and failure

-- | Pick the next queued job. Foreground work (any explicit interest) and jobs
-- passed over at least the aging threshold come first; within a class the job
-- whose interests were arrived or served longest ago comes first, then the
-- lowest job number. Every other queued job ages by one.
dispatch ∷ Model → (Model, Decision)
dispatch m =
  case sortOn rank queued of
    _ | not (loadSlotFree m) → (m, NothingToDispatch)
    [] → (m, NothingToDispatch)
    ((jid, job, _) : _) →
      let clock = mClock m
          target = (jbArena job, jbRegion job)
          -- Every interest of each owner served is moved to the back, so the
          -- owners take turns however many regions each asked for.
          served = Set.fromList (map fst (neededBy m job))
          touchInterests t =
            t {tgInterests = Map.mapWithKey (\o i → if Set.member o served then i {inServed = clock} else i) (tgInterests t)}
          age j = j {jbSkips = jbSkips j + 1}
          jobs1 = Map.mapWithKey (\i j → if i == jid then j {jbState = JobRunning} else if isQueued j then age j else j) (mJobs m)
          targets1 = Map.map touchInterests (mTargets m)
          -- The job is to load the chunk when it was created to and the chunk is still not held.
          loadsChunk = jbLoadsChunk job && isNothing (chunkOf m target)
       in (m {mJobs = jobs1, mTargets = targets1}, Dispatched jid target (jbCoverage job) loadsChunk)
  where
    aging = limitAgingQuanta (mLimits m)
    isQueued j = jbState j == JobPending && jbDeferred j == 0
    queued =
      [ (i, j, served)
      | (i, j) ← Map.toAscList (mJobs m)
      , isQueued j
      , let needers = neededBy m j
      , let served = minimum (maxBound : [inServed n | (_, n) ← needers])
      ]
    foreground j = any (not . cameraOwner . fst) (neededBy m j)
    rank (i, j, served) = (if foreground j || jbSkips j >= aging then 0 else 1 ∷ Int, served, i)

-- | A running job's completion. A result that is discarded (cancelled, late or superseded) is discarded first, whatever
-- its chunk report says. A used result's chunk report is checked before anything changes: above the chunk limit, or of
-- no bytes from a completion that makes the chunk held, it is a contract failure. A job that loads the chunk while it is
-- not held makes it held at the reported bytes, beside the region's detail; every other job's resident reservation for
-- that chunk then returns (off its awaited bytes first), and the jobs that the step leaves unneeded end as any
-- unneeded job does. Each job's chunk figure in staging stays until that job ends. A completion that gives the region
-- its first detail returns, the same way, every other job's reservation for the region's record, so the record is
-- charged once. Each return is independent of the other, and a cancelling job returns these and nothing else.
completeJob ∷ Model → JobId → Cost → Word64 → Run
completeJob m jid cost chunkReport = case Map.lookup jid (mJobs m) of
  Nothing → Left (Stale (UnknownJob jid))
  Just job → case jbState job of
    JobPending → Left (ContractFailure (JobNotRunning jid))
    JobCancelling → Right (discard job)
    JobRunning → do
          let key = (jbArena job, jbRegion job)
              target = fromMaybe noTarget (Map.lookup key (mTargets m))
              figure = limitChunkBytes (mLimits m)
              makesHeld = jbLoadsChunk job && isNothing (tgChunk target)
              cells = jbCoverage job
              loadsCells = not (coverageIsEmpty cells)
          if chunkReport > figure then Left (ContractFailure (ChunkExceedsLimit chunkReport figure)) else Right ()
          if makesHeld && chunkReport == 0 then Left (ContractFailure (ChunkReportedEmpty jid)) else Right ()
          let meta = if loadsCells && isNothing (tgResident target) then regionMetadataBytes else 0
              before = maybe 0 (coverageColumns . rsCoverage) (tgResident target)
              after = maybe cells (coverageUnion cells . rsCoverage) (tgResident target)
              -- A region is charged for its own column entries, once each: the
              -- columns its coverage gains, not the columns each job reports, so the
              -- charge of many jobs in one column cannot exceed the region's maximum.
              gained = coverageColumns after - before
              cellReserve = jbActive job - jbChunkReserve job
          bytes ← maybe (Left (ContractFailure CostOverflow)) Right (costBytes cost {costColumns = gained})
          actual ← maybe (Left (ContractFailure CostOverflow)) Right (checkedAdd bytes meta)
          if actual > cellReserve then Left (ContractFailure (CostExceedsReservation cellReserve actual)) else Right ()
          let clock = mClock m
              res = case tgResident target of
                Nothing
                  | loadsCells → Just (Residence cells actual clock False 0 Nothing False)
                  | otherwise → Nothing
                Just r → Just r {rsCoverage = coverageUnion (rsCoverage r) cells, rsBytes = rsBytes r + actual, rsLastUse = clock}
              chunk
                | makesHeld = Just (Chunk chunkReport clock False)
                | otherwise = fmap (\c → c {chLastUse = clock}) (tgChunk target)
              held = isJust chunk
              -- An interest is satisfied when its cells are resident and, if it asked for the chunk, the chunk is held;
              -- this completion reports the ones it brought there.
              satisfied =
                [ o
                | (o, i) ← Map.toList (tgInterests target)
                , coverageIntersects (inCoverage i) cells || (makesHeld && inChunk i)
                , coverageIsEmpty (inCoverage i) || maybe False (coverageSubset (inCoverage i) . rsCoverage) res
                , not (inChunk i) || held
                ]
              firstDetail = loadsCells && isNothing (tgResident target)
              -- No job holds a resident reservation for a chunk that is held, or for the record of a region with detail.
              returned j
                | jbArena j == jbArena job && jbRegion j == jbRegion job = returnRecord (returnChunk j)
                | otherwise = j
              returnChunk j
                | makesHeld && jbChunkReserve j > 0 = returnReserve (jbChunkReserve j) j {jbChunkReserve = 0}
                | otherwise = j
              returnRecord j
                | firstDetail && jbRecordReserve j > 0 = returnReserve (jbRecordReserve j) j {jbRecordReserve = 0}
                | otherwise = j
              m1 =
                m
                  { mJobs = Map.map returned (Map.delete jid (mJobs m))
                  , mTargets = Map.insert key target {tgResident = res, tgChunk = chunk} (mTargets m)
                  }
              (m2, gone, cancelling) = pruneJobs m1
          -- (A cost that would take the region past what its extent allows is an
          -- impossible figure from the owner: the charge function refuses it.)
          guardCharge m2 (Published jid satisfied gone cancelling)
  where
    discard _ = (m {mJobs = Map.delete jid (mJobs m)}, Discarded jid)

failJob ∷ Model → JobId → Run
failJob m jid = case Map.lookup jid (mJobs m) of
  Nothing → Left (Stale (UnknownJob jid))
  Just job → case jbState job of
    JobPending → Left (ContractFailure (JobNotRunning jid))
    JobCancelling → Right (m {mJobs = Map.delete jid (mJobs m)}, Discarded jid)
    -- (Work a commit superseded is cancelling, handled above, so a late failure of
    -- it never reaches the running case and cannot touch current demand.)
    JobRunning →
      let key = (jbArena job, jbRegion job)
          interests = maybe [] (Map.toList . tgInterests) (Map.lookup key (mTargets m))
          m1 = m {mJobs = Map.delete jid (mJobs m)}
          dropOwners os mm = case Map.lookup key (mTargets mm) of
            Nothing → mm
            Just t → putTarget key t {tgInterests = foldr Map.delete (tgInterests t) os} mm
          -- It fails the interests that asked for a cell it loaded.
          cellOwners = [o | (o, i) ← interests, coverageIntersects (inCoverage i) (jbCoverage job)]
          -- It loaded the chunk, which is not held: whoever else asked for the chunk now waits on the jobs still loading
          -- it once those interests are dropped and the jobs only they needed have ended.
          chunkAffected = jbLoadsChunk job && isNothing (chunkOf m key)
          (left, _, _) = pruneJobs (dropOwners cellOwners m1)
          askers = [o | chunkAffected, (o, i) ← interests, inChunk i, o `notElem` cellOwners]
          -- With no live job left loading the chunk, it fails them too. A view or a chain keeps work only through camera
          -- work: one whose chunk only explicit work still loads loses its interest (a view's region is pending again),
          -- and is not failed.
          owners = cellOwners <> [o | not (chunkLoading left key), o ← askers]
          orphaned = [o | chunkLoading left key, not (cameraChunkLoading left key), o ← askers, cameraOwner o]
          m2 = dropOwners (owners <> orphaned) m1
          markFailed mm = case [v | OwnerView v ← owners] of
            [] → mm
            vs → mm {mViews = foldr (Map.adjust (\w → w {vwFailed = Set.insert (jbRegion job) (vwFailed w)})) (mViews mm) vs}
          (m3, gone, cancelling) = pruneJobs (markFailed m2)
       in Right (m3, JobFailedFor jid owners gone cancelling)

-- ---------------------------------------------------------------------------
-- Edit commit

-- | The resident growth a commit reports: a removal's, of its one region, or a replacement's, region by region.
data CommitGrowth
  = RemovalGrowth !Word64
  | RegionGrowth ![(RegionCoord, Word64)]

-- | Commit an edit: every region it was accepted for changes at one revision, or nothing does.
commitEdit ∷ Model → RequestId → Revision → Word64 → CommitGrowth → Run
commitEdit m rid newRev actual reported = do
  request ← maybe (Left (Stale (UnknownRequest rid))) Right (Map.lookup rid (mRequests m))
  reservation ← maybe (Left (ContractFailure (NotAnEdit rid))) Right (rqEdit request)
  let parts = erParts reservation
      retained = editRetained reservation
      a = rqArena request
  growths ← case reported of
    RemovalGrowth growth
      | [d] ← parts → Right (Map.singleton (demandRegion d) growth)
    RegionGrowth given
      | sort (map fst given) == sort (map demandRegion parts) → Right (Map.fromList given)
    _ → Left (ContractFailure (EditRegionsMismatch rid))
  -- summed exactly: the reports are the caller's, and a wrapped total would pass the reservation check below
  let growth = sum (map toInteger (Map.elems growths))
  arena ← liveArena m a
  if arRevision arena /= erRevision reservation then Left (Stale (RevisionMismatch (arRevision arena) (erRevision reservation))) else Right ()
  if newRev <= arRevision arena then Left (ContractFailure (RevisionNotAdvancing (arRevision arena) newRev)) else Right ()
  if actual > retained then Left (ContractFailure (CommitExceedsReservation retained actual)) else Right ()
  -- The rebuilt segments' growth must have been funded, not merely promised.
  if rqDeferred request > 0 then Left (ContractFailure (EditNotFunded rid)) else Right ()
  if growth > toInteger (rqActive request) then Left (ContractFailure (ResidentGrowthExceedsReservation (rqActive request) (fromInteger (min growth (toInteger (maxBound ∷ Word64)))))) else Right ()
  -- Every cell it names must be resident, and every chunk it asked for held and not leaving.
  targets ← forM parts $ \(RegionDemand region cover asks) → case Map.lookup (a, region) (mTargets m) of
    Just t@Target {tgResident = Just r}
      | not (rsEvicting r) && coverageSubset cover (rsCoverage r) && (not asks || maybe False (not . chEvicting) (tgChunk t)) → Right (region, t)
    _ → Left (ContractFailure (EditBeforeResident rid))
  let edited = Set.fromList (map demandRegion parts)
      m1 = withdrawOwner (OwnerRequest rid) m {mRequests = Map.delete rid (mRequests m)}
      -- Re-read each target after dropping this request's interest.
      after = [(region, fromMaybe t (Map.lookup (a, region) (mTargets m1))) | (region, t) ← targets]
      dirty region r = r {rsDirty = True, rsGeneration = rsGeneration r + 1, rsBytes = rsBytes r + Map.findWithDefault 0 region growths, rsLastUse = mClock m}
      m2 =
        m1
          { mTargets = foldl' (\ts (region, t) → Map.insert (a, region) t {tgResident = dirty region <$> tgResident t} ts) (mTargets m1) after
          }
      m3 =
        m2
          { mArenas = Map.insert a arena {arRevision = newRev, arRetained = arRetained arena + actual} (mArenas m2)
          , mJobs = Map.mapMaybe (restamp a edited newRev) (mJobs m2)
          }
      editedJobs = [(i, j) | (i, j) ← Map.toAscList (mJobs m2), jbArena j == a, Set.member (jbRegion j) edited]
      droppedJobs = [i | (i, j) ← editedJobs, jbState j == JobPending]
      staleJobs = [i | (i, j) ← editedJobs, jbState j == JobRunning, not (jbStale j)]
      -- Every owner left asking for something neither held nor loaded by a live job, a
      -- cell or the chunk. A held chunk is untouched ground and stays held and charged.
      lostIn =
        [ (region, o)
        | (region, t) ← after
        , (o, i) ← Map.toList (tgInterests t)
        , not (coverageSubset (inCoverage i) (haveCoverage m3 (a, region)))
            || (inChunk i && isNothing (chunkOf m3 (a, region)) && not (chunkLoading m3 (a, region)))
        ]
      -- each owner once, whichever and however many of the edited regions it lost work in
      lost = Set.toList (Set.fromList (map snd lostIn))
      -- A view or a chain keeps work only through camera work: its interest there is dropped
      -- (a view's demand for the region is pending again). An explicit request's interest stays.
      m4 = foldl' (\mm (region, o) → if cameraOwner o then dropInterest (a, region) o mm else mm) m3 lostIn
  guardCharge m4 (Committed newRev (retained - actual) lost droppedJobs staleJobs)
  where
    restamp a regions rev j
      | jbArena j /= a = Just j
      | not (Set.member (jbRegion j) regions) = Just j {jbRevision = rev}
      | jbState j == JobPending = Nothing
      -- Superseded work that is running becomes cancelling: its result is
      -- discarded, and the owner's completion or acknowledgement releases it.
      | otherwise = Just j {jbState = JobCancelling, jbStale = True}

-- | Drop one owner's interest in one region.
dropInterest ∷ RegionKey → Owner → Model → Model
dropInterest key o m = case Map.lookup key (mTargets m) of
  Nothing → m
  Just t → putTarget key t {tgInterests = Map.delete o (tgInterests t)} m

-- ---------------------------------------------------------------------------
-- Holds and handoffs

-- | The regions any hold protects.
heldKeys ∷ Model → Set RegionKey
heldKeys m = Set.fromList [(hdArena h, r) | h ← Map.elems (mHolds m), protects h, r ← hdRegions h]

-- | Whether a hold protects its regions' resident detail: every kind but a copied
-- borrow, which holds none.
protects ∷ Hold → Bool
protects h = hdKind h /= Copied

-- ---------------------------------------------------------------------------
-- The charge function
--
-- Every bank total is /derived/ from the records ('bankLedger'); nothing stores or
-- adjusts one. The rules a total must obey are defined once, here, and every
-- transition is held to them: an admission, a hold and an owner's report are each
-- tested against the state they would produce ('chargeCheck'), and
-- 'step' refuses any transition whose result breaks them ('ChargeBreached'). The
-- partition of each bank into an explicit reserve and a camera share, and the stored
-- maximum of a region, are enforced nowhere else.

-- | A breach of the charge rules.
data ChargeViolation
  = -- | A bank's occupied and reserved bytes, and its limit.
    BankOverLimit !Bank !Word64 !Word64
  | -- | A slot's use, and its limit.
    SlotOverLimit !Slot !Word64 !Word64
  | -- | A resident region's bytes, and the most its extent allows.
    RegionOverMaximum !RegionKey !Word64 !Word64
  | -- | What the camera side keeps out of explicit reach in the resident bank, and the
    -- camera share.
    CameraResidentOverShare !Word64 !Word64
  | -- | What the camera side uses of the staging bank, and the camera share.
    CameraStagingOverShare !Word64 !Word64
  deriving stock (Eq, Show)

-- | What the camera side keeps out of explicit reach in the resident bank, by part; their sum is within the camera
-- share in every state ('chargeCheck'), so 'modelInvariants' checks it after every step.
--
-- * Every region that is held, or that a camera job is in (a job a camera admission created or came to share, from
--   then until it completes, fails, is dropped or is acknowledged), at its stored maximum
--   ('limitRegionStoredBytes'), once each: such a region can grow and cannot be evicted.
-- * The resident reservations of camera jobs, their chunk reservations included, less one region record
--   ('regionMetadataBytes') for each region in which a camera job reserves one: the region's stored maximum already
--   holds it. A region's record is charged once: when the region gets its first detail, every job there returns its
--   reservation for it.
-- * Each held chunk that a live camera job which asked for it keeps, at the bytes it is charged.
--
-- Only a camera admission and the acquisition of a protecting hold raise it, and each is refused (busy) when the
-- state it would produce takes the count past the share.
data CameraCount = CameraCount
  { cameraRegionBytes ∷ !Word64
  , cameraReservedBytes ∷ !Word64
  , cameraChunkBytes ∷ !Word64
  }
  deriving stock (Eq, Show)

modelCameraCount ∷ Model → CameraCount
modelCameraCount m =
  let cameraJobs = [j | j ← Map.elems (mJobs m), jbCamera j]
      regions = heldKeys m <> Set.fromList [(jbArena j, jbRegion j) | j ← cameraJobs]
      records = Set.fromList [(jbArena j, jbRegion j) | j ← cameraJobs, jbRecordReserve j > 0]
      keptChunks = Set.fromList [(jbArena j, jbRegion j) | j ← cameraJobs, liveJob j, jbAsks j]
   in CameraCount
        { cameraRegionBytes = sum [regionStoredMax m arena | (arena, _) ← Set.toList regions]
        , cameraReservedBytes = sum [jbActive j + jbDeferred j | j ← cameraJobs] - regionMetadataBytes * fromIntegral (Set.size records)
        , cameraChunkBytes = sum [maybe 0 chBytes (chunkOf m key) | key ← Set.toList keptChunks]
        }

-- | Whether an arena's cells may hold exact corner contents.
arenaExact ∷ Model → ArenaId → Bool
arenaExact m a = maybe False arExact (Map.lookup a (mArenas m))

-- | The most one region of an arena can hold.
regionStoredMax ∷ Model → ArenaId → Word64
regionStoredMax m a = (if arenaExact m a then limitExactRegionStoredBytes else limitRegionStoredBytes) (mLimits m)

-- | The camera's count, all three parts.
cameraTotal ∷ Model → Word64
cameraTotal m = let CameraCount r q c = modelCameraCount m in r + q + c

-- | The resident camera share: the bank less the most an explicit request may need.
cameraResidentCap ∷ Model → Word64
cameraResidentCap m =
  let limit = limitBytes (mLimits m) ResidentBank
      reserve = limitExplicitResidentBytes (mLimits m)
   in if limit > reserve then limit - reserve else 0

-- | The staging the camera side uses: view descriptions, the interest records of
-- views and reveal chains, hold records and the staging of camera work, its chunk figure included.
cameraStagingUsed ∷ Model → Word64
cameraStagingUsed m =
  sum [descriptionBytes (fromIntegral (length (vwDemand v))) | v ← Map.elems (mViews m)]
    + interestRecordBytes * fromIntegral (length [() | t ← Map.elems (mTargets m), o ← Map.keys (tgInterests t), cameraOwner o])
    + sum [fromIntegral (length (hdRegions h)) * holdRecordBytes | h ← Map.elems (mHolds m)]
    + sum [jobStaging j | j ← Map.elems (mJobs m), jbCamera j]

-- | The camera share of the staging bank.
cameraStagingCap ∷ Model → Word64
cameraStagingCap m =
  let limit = limitBytes (mLimits m) StagingBank
      reserve = limitExplicitStagingBytes (mLimits m)
   in if limit > reserve then limit - reserve else 0

-- | The charge rules every state obeys: no bank or slot over its limit, no region over
-- the most its extent allows, and what the camera side holds within the camera share of
-- the resident and the staging bank.
chargeCheck ∷ Model → [ChargeViolation]
chargeCheck m =
  [BankOverLimit b (ledgerOccupied l + ledgerReserved l) (ledgerLimit l) | b ← allBanks, let l = bankLedger m b, ledgerOccupied l + ledgerReserved l > ledgerLimit l]
    <> [SlotOverLimit s (slotInUse m s) (limitSlot (mLimits m) s) | s ← [LoadJobSlot, CommandSlot, ViewPinSlot], slotInUse m s > limitSlot (mLimits m) s]
    <> [RegionOverMaximum k (rsBytes r) storedMax | (k, r) ← residentTargets m, let storedMax = regionStoredMax m (fst k), rsBytes r > storedMax]
    <> [CameraResidentOverShare camera (cameraResidentCap m) | camera > cameraResidentCap m]
    <> [CameraStagingOverShare (cameraStagingUsed m) (cameraStagingCap m) | cameraStagingUsed m > cameraStagingCap m]
  where
    camera = cameraTotal m

acquireHold ∷ Model → HoldId → ArenaId → HoldKind → [RegionCoord] → Run
acquireHold m h a kind regions = do
  if Map.member h (mHolds m) then Left (Invalid (DuplicateHold h)) else Right ()
  _ ← liveArena m a
  if null regions then Left (Invalid EmptyDemand) else Right ()
  case [r | (r, n) ← Map.toList (Map.fromListWith (+) [(r', 1 ∷ Int) | r' ← regions]), n > 1] of
    (r : _) → Left (Invalid (DuplicateRegion r))
    [] → Right ()
  case kind of
    -- A copied borrow names whole regions of supported tiles and needs none of them
    -- resident: its data is copied out of the store, not borrowed from residency. No
    -- extent is checked here: the terrain service refuses a regional snapshot under an
    -- extent smaller than a region before it takes the hold.
    Copied →
      case filter (not . supportedRegion) regions of
        (r : _) → Left (Invalid (UnsupportedRegion r))
        [] → Right ()
    _ →
      mapM_
        ( \r → case Map.lookup (a, r) (mTargets m) of
            Just Target {tgResident = Just res} | not (rsEvicting res) → Right ()
            _ → Left (Stale (NotResident r))
        )
        regions
  -- A hold is bounded by a static region cap, a typed refusal when exceeded; its
  -- records and the bytes it pins draw on what camera work may use, never on the
  -- headroom kept for explicit requests.
  let holdCap = limitHoldRegions (mLimits m)
  if fromIntegral (length regions) > holdCap then Left (Invalid (DemandTooLarge (length regions) holdCap)) else Right ()
  let bytes = fromIntegral (length regions) * holdRecordBytes
      staging = bankLedger m StagingBank
      held' = Hold a kind regions
      mHeld = m {mHolds = Map.insert h held' (mHolds m)}
      before = cameraTotal m
  -- A held region can grow while it is pinned, so it is charged at its stored maximum
  -- from the moment it is held, together with the camera's jobs in flight: pins can
  -- never take the room an explicit request may need, however they are re-acquired.
  -- A copied borrow pins no resident detail, so this does not apply to it.
  case [v | protects held', v@(CameraResidentOverShare _ _) ← chargeCheck mHeld] of
    (CameraResidentOverShare used cap : _) → Left (Busy (BankFull ResidentBank cap before (used - min used before)))
    _ → Right ()
  case kind of
    Pin v → do
      let total = limitSlot (mLimits m) ViewPinSlot
          used = viewPins m v
      if used + 1 > total then Left (Busy (SlotFull ViewPinSlot total used 1)) else Right ()
    Borrow → Right ()
    Copied → Right ()
  if bytes > cameraFree m then Left (Busy (BankFull StagingBank (ledgerLimit staging) (ledgerOccupied staging + ledgerReserved staging) bytes)) else Right ()
  -- A copied borrow never touches recency: it uses no resident detail.
  let touch key mm = case Map.lookup key (mTargets mm) of
        Just t@Target {tgResident = Just r} → mm {mTargets = Map.insert key t {tgResident = Just r {rsLastUse = mClock mm}} (mTargets mm)}
        _ → mm
      m1 = if protects held' then foldr (\r → touch (a, r)) m regions else m
  Right (m1 {mHolds = Map.insert h (Hold a kind regions) (mHolds m1)}, HoldAcquired)

beginHandoff ∷ Model → ArenaId → RegionCoord → Word64 → Run
beginHandoff m a region dup = do
  _ ← liveArena m a
  let key = (a, region)
  (t, r) ← case Map.lookup key (mTargets m) of
    Just t@Target {tgResident = Just r} | not (rsEvicting r) → Right (t, r)
    _ → Left (Stale (NotResident region))
  if not (rsDirty r) || isJust (rsHandoff r) then Left (ContractFailure (HandoffNotNeeded region)) else Right ()
  let staging = bankLedger m StagingBank
  -- A duplicate larger than a region can ever be is a contract-size violation by
  -- the owner, independent of the model's state; the minimum budgets guarantee a
  -- region-sized duplicate fits an otherwise empty staging bank.
  let largest = regionStoredMax m a
  if dup > largest then Left (Invalid (HandoffTooLarge dup largest)) else Right ()
  if dup > freeBytes staging then Left (Busy (BankFull StagingBank (ledgerLimit staging) (ledgerOccupied staging + ledgerReserved staging) dup)) else Right ()
  Right (m {mTargets = Map.insert key t {tgResident = Just r {rsHandoff = Just (dup, rsGeneration r)}} (mTargets m)}, HandoffStarted)

-- | Settle a handoff. A confirmed transfer clears the pending changes it
-- transferred (they are already funded in the retained bank) but not a removal
-- committed in the region after the handoff began: the region stays changed, and
-- protected, until that one has been transferred too. A failed transfer keeps
-- every change, and the region stays protected.
endHandoff ∷ Model → ArenaId → RegionCoord → Bool → Run
endHandoff m a region ok = do
  let key = (a, region)
  (t, r) ← case Map.lookup key (mTargets m) of
    Just t@Target {tgResident = Just r} → Right (t, r)
    _ → Left (Stale (NotResident region))
  transferred ← maybe (Left (ContractFailure (HandoffNotPending region))) (Right . snd) (rsHandoff r)
  let r' = r {rsHandoff = Nothing, rsDirty = not ok || transferred /= rsGeneration r}
  Right (m {mTargets = Map.insert key t {tgResident = Just r'} (mTargets m)}, if ok then HandoffSettled else HandoffAbandoned)

-- ---------------------------------------------------------------------------
-- Invariants

-- | The conditions every reachable model satisfies; the empty list means all
-- hold. The suite asserts it after every step and also checks the observable
-- figures independently.
modelInvariants ∷ Model → [String]
modelInvariants m =
  concat
    [ map show (chargeCheck m)
    , [ "job " <> show i <> " deferred bytes disagree with its awaiting victims"
      | (i, j) ← Map.toList (mJobs m)
      , jbDeferred j /= sum (Map.elems (jbAwaiting j))
      ]
    , [ "request " <> show i <> " deferred bytes disagree with its awaiting victims"
      | (i, q) ← Map.toList (mRequests m)
      , rqDeferred q /= sum (Map.elems (rqAwaiting q))
      ]
    , [ "request " <> show i <> " awaits " <> show k <> ", which is not a committed victim"
      | (i, q) ← Map.toList (mRequests m)
      , k ← Map.keys (rqAwaiting q)
      , not (committedVictim k)
      ]
    , [ "job " <> show i <> " awaits " <> show k <> ", which is not a committed victim"
      | (i, j) ← Map.toList (mJobs m)
      , k ← Map.keys (jbAwaiting j)
      , not (committedVictim k)
      ]
    , [ "victim " <> show k <> " is still in use"
      | (k@(a, r), Target (Just res) interests _) ← Map.toList (mTargets m)
      , rsEvicting res
      , not (Map.null interests) || isJust (rsHandoff res) || rsDirty res
          || any (\h → protects h && hdArena h == a && r `elem` hdRegions h) (Map.elems (mHolds m))
          || any (\j → jbArena j == a && jbRegion j == r) (Map.elems (mJobs m))
      ]
    , ["handoff pending on a clean region " <> show k | (k, Target (Just res) _ _) ← Map.toList (mTargets m), isJust (rsHandoff res), not (rsDirty res)]
    , [ "job " <> show i <> " is needed by nobody"
      | (i, j) ← Map.toList (mJobs m)
      , jbState j /= JobCancelling
      , null (neededBy m j)
      ]
    , [ "interest of " <> show o <> " has no live owner"
      | InterestInfo o _ _ _ _ ← modelInterests m
      , not (ownerLive o)
      ]
    , ["request " <> show r <> " has no arena" | (r, q) ← Map.toList (mRequests m), not (Map.member (rqArena q) (mArenas m))]
    , ["hold " <> show h <> " has no arena" | (h, x) ← Map.toList (mHolds m), not (Map.member (hdArena x) (mArenas m))]
    , [ "a hold protects a region that is not resident: " <> show r
      | x ← Map.elems (mHolds m)
      , protects x
      , r ← hdRegions x
      , isNothing (Map.lookup (hdArena x, r) (mTargets m) >>= tgResident)
      ]
    , [ "region " <> show key <> " has a live asking job " <> show i <> " but its chunk is neither held nor loaded by a live job"
      | (i, j) ← Map.toList (mJobs m)
      , liveJob j
      , jbAsks j
      , let key = (jbArena j, jbRegion j)
      , isNothing (chunkOf m key)
      , not (chunkLoading m key)
      ]
    , [ "job " <> show i <> " holds a resident reservation for the held chunk of " <> show (jbArena j, jbRegion j)
      | (i, j) ← Map.toList (mJobs m)
      , jbChunkReserve j > 0
      , isJust (chunkOf m (jbArena j, jbRegion j))
      ]
    , [ "job " <> show i <> " holds a resident reservation for the record of " <> show (jbArena j, jbRegion j) <> ", which has detail"
      | (i, j) ← Map.toList (mJobs m)
      , jbRecordReserve j > 0
      , isJust (Map.lookup (jbArena j, jbRegion j) (mTargets m) >>= tgResident)
      ]
    , [ "job " <> show i <> " reserves " <> show (jbRecordReserve j) <> " resident bytes for its region's record, not the record or nothing"
      | (i, j) ← Map.toList (mJobs m)
      , jbRecordReserve j /= 0
      , jbRecordReserve j /= regionMetadataBytes || coverageIsEmpty (jbCoverage j) || jbChunkReserve j + jbRecordReserve j > jbActive j + jbDeferred j
      ]
    , [ "job " <> show i <> " reserves " <> show (jbChunkReserve j) <> " resident bytes for a chunk it does not load"
      | (i, j) ← Map.toList (mJobs m)
      , jbChunkReserve j > 0
      , not (jbLoadsChunk j) || jbChunkReserve j /= figure || jbChunkReserve j > jbActive j + jbDeferred j
      ]
    , [ "job " <> show i <> " keeps " <> show (jbChunkStaging j) <> " staging bytes for a chunk, not the chunk figure it was created with"
      | (i, j) ← Map.toList (mJobs m)
      , jbChunkStaging j /= (if jbLoadsChunk j then figure else 0)
      ]
    , [ "held chunk of " <> show key <> " is charged no bytes"
      | (key, Target {tgChunk = Just c}) ← Map.toList (mTargets m)
      , chBytes c == 0
      ]
    , [ "chunk of " <> show key <> " is being released while something keeps it"
      | (key, Target {tgChunk = Just c}) ← Map.toList (mTargets m)
      , chEvicting c
      , chunkKept m key
      ]
    , [ "interest of " <> show o <> " in " <> show key <> " asks for cells neither resident nor loaded by a live camera job"
      | (key, t) ← Map.toList (mTargets m)
      , (o, i) ← Map.toList (tgInterests t)
      , cameraOwner o
      , not (coverageSubset (inCoverage i) (cameraHave key t))
      ]
    , [ "interest of " <> show o <> " in " <> show key <> " asks for a chunk neither held nor loaded by a live camera job"
      | (key, t) ← Map.toList (mTargets m)
      , (o, i) ← Map.toList (tgInterests t)
      , cameraOwner o
      , inChunk i
      , isNothing (tgChunk t)
      , not (cameraChunkLoading m key)
      ]
    , [ "job " <> show i <> " is needed by a view or a chain but is not camera work"
      | (i, j) ← Map.toList (mJobs m)
      , liveJob j
      , not (jbCamera j)
      , any (cameraOwner . fst) (neededBy m j)
      ]
    , [ "the ask of " <> show o <> " in " <> show key <> " is not one chunk-only ask of the region's own arena"
      | (key, t) ← Map.toList (mTargets m)
      , (o@(OwnerChain a), i) ← Map.toList (tgInterests t)
      , a /= fst key || not (inChunk i) || not (coverageIsEmpty (inCoverage i))
      ]
    ]
  where
    -- A whole region or a chunk going alone, its release not yet reported.
    committedVictim k = case Map.lookup k (mTargets m) of
      Just t → maybe False rsEvicting (tgResident t) || maybe False chEvicting (tgChunk t)
      Nothing → False
    figure = limitChunkBytes (mLimits m)
    cameraHave key t =
      foldr
        coverageUnion
        (maybe emptyCover rsCoverage (tgResident t))
        [jbCoverage j | (_, j) ← jobsFor m key, liveJob j, not (jbStale j), jbCamera j]
    ownerLive (OwnerRequest r) = Map.member r (mRequests m)
    ownerLive (OwnerView v) = Map.member v (mViews m)
    ownerLive (OwnerChain a) = maybe False ((== ArenaLive) . arPhase) (Map.lookup a (mArenas m))
