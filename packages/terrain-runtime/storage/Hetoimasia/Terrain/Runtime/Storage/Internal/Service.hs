-- | The storage service: two I/O workers, a bounded queue, the backing files and
-- their accounting.
--
-- = State, owner, thread and lifetime
--
-- All mutable service state is one record ('St') behind one 'TVar', beside two
-- counters with a variable each: the private files' names ('svNames') and the
-- changes of the queue ('svQueueTurn'). Every
-- decision that races (admission of a job, its dispatch, its completion, a
-- cancellation, a close) is one transaction on it, together with the shared
-- edit-bank 'Admission' the caller injected, so there is no second slot that can
-- win independently and no credit is taken twice or released twice.
--
-- * __Callers__ (the terrain owner, tests) submit jobs and read outcomes. They
--   run no native call: a submission is a transaction that either creates the
--   job and charges it, or refuses and changes nothing.
-- * __The two workers__ are the only threads that touch a descriptor. A worker
--   takes a queued job in a transaction, runs its native calls with exceptions
--   masked (a @safe@ call is never interrupted, and an asynchronous exception
--   never lands between a native step and the bookkeeping that records it), and
--   completes it in a transaction. The wait for work is the only interruptible
--   point. A waiting worker reads neither 'St' nor any job: a blocked
--   transaction keeps what it read alive until its thread runs again, so it
--   watches the count of queue changes and, only while a queued job is unfunded,
--   the shared admission ('awaitDispatch').
-- * __The descriptor__ belongs to its backing entry from the open job's success
--   to 'closeBacking', which closes it once. No other function closes one, and a
--   handle is an opaque number the service resolves: a stale or foreign handle
--   finds no entry and never reaches a descriptor, so a descriptor number reused
--   by a later file cannot be named by an old job.
-- * __Results__ are owned by the service until retired: a read's bytes are
--   charged to the cache until the outcome is taken or discarded, and a finished
--   job's record is charged until then.
--
-- = Jobs and their accounting
--
-- A job carries the arena and source incarnation it was made for, its work class
-- and a validated range or staged write; it is charged at submission one record
-- (the 128-byte queued descriptor of the model plus the measured table entry),
-- all or nothing. A read's transfer buffer and its result are charged when it is
-- dispatched, not when it is queued, so a full queue holds no maximum-size
-- buffers. A write retains the staged pages the transaction already accounts and
-- charges nothing for them.
--
-- = Scheduling
--
-- Explicit work is dispatched before camera prefetch; maintenance (accepted work
-- and reclamation) is served after at most 'fairMaintenance' explicit jobs and
-- camera after at most 'fairCamera' jobs of the other classes, so none starves.
-- There is at most one mutating job (a transaction's write or a growth step) in
-- the session at a time; reads proceed beside it.
module Hetoimasia.Terrain.Runtime.Storage.Internal.Service
  ( -- * The service
    StorageService
  , OpenCleanupFailed (..)
  , evidenceOf
  , StoragePorts (..)
  , StartFailure (..)
  , withStorageService
  , serviceSeam

    -- * Handles
  , Backing (..)
  , backingIdentity
  , Ticket
  , PreparedGrowth (..)
  , preparedFrom
  , preparedTo
  , preparedAllocated

    -- * Jobs
  , OpenSpec (..)
  , ReadMode (..)
  , WriteRefusal (..)
  , stageWrite
  , stagedPages
  , stagedTxn
  , submitOpen
  , submitRead
  , submitWrite
  , submitGrowth
  , submitAbandon
  , submitReleasePending
  , commitBackingGrowth
  , commitBackingGrowthSTM

    -- * Outcomes
  , Outcome (..)
  , Reservation (..)
  , WriteReport (..)
  , PageResult (..)
  , writeOutcomes
  , awaitTicket
  , pollTicket
  , withOutcome
  , discardTicket
  , cancelTicket
  , CancelResult (..)

    -- * Scoped use and closing
  , withUse
  , closeBacking
  , CloseReport (..)
  , backingView
  , BackingView (..)

    -- * Inspection
  , Snapshot (..)
  , JobSnap (..)
  , JobKind (..)
  , BackingSnap (..)
  , HeldSnap (..)
  , Held (..)
  , OpenRec (..)
  , SlotTag (..)
  , snapshotOf
  , drainWaitsMessage
  , ServiceView (..)
  , serviceView
  , jobRecordBytes
  , writeEntryBytes
  , writeFailureBytes
  , jobCharge
  , maxHostFailureChars
  , maxKept
  , keepEvidence
  , keptEntryBytes
  , forceOutcome
  , scrubWork
  , Entry (..)
  , payloadOf
  , budgetOf
  , Job (..)
  , JobPhase (..)
  , Work (..)
  , ReadSpec (..)
  , GrowthSlot (..)
  , EntryPhase (..)
  , StagedWrite (..)
  , Kept (..)
  , KeptFailure (..)
  , CloseFailure (..)
  , EvidenceDropped (..)
  , SealedMutation (..)
  , OpenChargeMissing (..)
  , ClosingRec (..)
  , transferBufferBytes
  , resultPageBytes
  , backingRecordBytes
  , maxRecordControlBytes
  , fairMaintenance
  , fairCamera
  ) where

import Control.Concurrent (rtsSupportsBoundThreads)
import Control.Concurrent.STM
import Control.Exception
  ( Exception
  , ExceptionWithContext (..)
  , SomeAsyncException
  , SomeException
  , fromException
  , bracket_
  , evaluate
  , mask
  , mask_
  , rethrowIO
  , throwIO
  , tryWithContext
  , uninterruptibleMask_
  )
import Control.Monad (forM, forM_, unless, void, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Internal as BSI
import qualified Data.ByteString.Unsafe as BSU
import Data.Foldable (toList)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Sequence (Seq)
import qualified Data.Sequence as Seq
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import Data.Unique (Unique, newUnique)
import Data.Word (Word64)
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Ptr (castPtr, plusPtr)
import Hetoimasia.Foundation.Log (Component, Logger, logError, logInfo, logWarning, unsafeComponent)
import Hetoimasia.Foundation.Resource (allocResource, cleanupFailuresInContext, composeCleanup, displayCleanupFailure)
import Hetoimasia.Foundation.Worker
  ( StartOutcome (..)
  , StopToken
  , Worker
  , WorkerDefinition
  , WorkerGroup
  , awaitCompletion
  , awaitStopRequest
  , requestStop
  , startWorker
  , workerDefinition
  )
import Hetoimasia.Terrain.Runtime.Storage.Internal.File
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types
import Hetoimasia.Terrain.Runtime.Storage.Internal.Volume
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), StoreIdentity (..), pageSize)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (TxnId, WriteOutcome (..), activePages, storeConfig, storeIdentity, Store)
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (checkPage)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
  ( ConfigError (..)
  , StoreConfig
  , cfgAllowanceBytes
  , allowanceUnitBytes
  , cfgOffsetLimit
  , cfgOverheadBytes
  , cfgTotalPages
  , minAllowanceBytes
  , pageFileOffset
  )

-- ---------------------------------------------------------------------------
-- Constants

-- | The accounted bytes of one job record from submission to retirement: the
-- model's queued descriptor ('A.descriptorRecordBytes') plus the service's own
-- table entry for the same job, which the suite's @Memory@ example measures
-- against the live heap of the largest valid job (every work kind, every field
-- at its largest) and asserts is within this figure.
jobRecordBytes ∷ Word64
jobRecordBytes = 4096

-- | The accounted bytes of a read's transfer buffer of @n@ pages: the pages, the
-- runtime's own accounting of a large object (a descriptor for every 4 KiB block it
-- spans, measured at 1/64 of the object, charged here at 1/32) and one block of
-- slack. Measured by the suite (Memory) against the live heap of held transfers.
transferBufferBytes ∷ Int → Word64
transferBufferBytes n = fromIntegral (n * pageSize) + fromIntegral (n * pageSize) `div` 32 + 4096

-- | The accounted bytes of one page of a held read result: the 4,096 bytes the
-- caller reads and what holds them (the byte string, the pair and the list cell the
-- outcome carries). Measured by the suite against the live heap of a held result.
resultPageBytes ∷ Word64
resultPageBytes = 4864

-- | The accounted bytes of one entry of a write's report (a page number and its result, in a list), which a write
-- builds as it runs and keeps in its finished outcome until retired. Charged at ADMISSION for every staged page
-- (nothing is allocated at result time without a charge); measured by the suite (Memory) at the largest report.
writeEntryBytes ∷ Word64
writeEntryBytes = 112

-- | The accounted bytes of the one failure a write report may carry (the first failed page's record; every page
-- after it is only marked not attempted).
writeFailureBytes ∷ Word64
writeFailureBytes = 512

-- | What a job is charged to the control account from submission to retirement: the record, and for a write the
-- bounded metadata of the report it will build (one entry per staged page and at most one failure).
jobCharge ∷ Work → Word64
jobCharge w = jobRecordBytes + case w of
  WWrite sw → fromIntegral (length (swPages sw)) * writeEntryBytes + writeFailureBytes
  WOpen _ → 0
  WRead _ → 0
  WGrow _ → 0
  WRelease _ _ _ → 0

-- | The accounted bytes of one open backing's record (its entry, its growth and
-- pending-reservation slots at their largest, its place in the volume's ledger),
-- charged to the control account from the open's success to the close. Measured by
-- the suite.
backingRecordBytes ∷ Word64
backingRecordBytes = 4096

-- | The most the service charges the edit bank's control account for its own records at once, given
-- how many backings it can hold: every job record at its largest (a write of 'maxIoPages' pages that
-- may fail), one record per backing, and every kept failure.
maxRecordControlBytes ∷ Int → Word64
maxRecordControlBytes backings =
  fromIntegral maxJobRecords * (jobRecordBytes + fromIntegral maxIoPages * writeEntryBytes + writeFailureBytes)
    + fromIntegral backings * backingRecordBytes
    + fromIntegral maxKept * keptEntryBytes

-- | Maintenance is served after at most this many explicit jobs while it waits.
fairMaintenance ∷ Int
fairMaintenance = 3

-- | Camera is served after at most this many jobs of the other classes while it
-- waits.
fairCamera ∷ Int
fairCamera = 7

component ∷ Component
component = unsafeComponent "terrain.storage"

-- ---------------------------------------------------------------------------
-- Handles

-- | An opaque authority for one backing file of one arena and source
-- incarnation. It names no descriptor; the service resolves it, and a closed or
-- foreign one is refused before any work.
data Backing = Backing !Unique !Word64 !StoreIdentity

instance Eq Backing where
  Backing u a _ == Backing v b _ = u == v && a == b

instance Show Backing where
  show (Backing _ n _) = "Backing#" <> show n

backingIdentity ∷ Backing → StoreIdentity
backingIdentity (Backing _ _ i) = i

-- | An opaque authority for one job, tied to the incarnation it was made for.
data Ticket = Ticket !Unique !Word64

instance Eq Ticket where
  Ticket u a == Ticket v b = u == v && a == b

instance Show Ticket where
  show (Ticket _ n) = "Ticket#" <> show n

-- ---------------------------------------------------------------------------
-- THE RESOLVERS. A handle names something in ONE service: its service identity first, then its id. These are the only
-- places a handle's fields are read for a handle a CALLER supplied: every public function that takes a handle goes
-- through one of them, so a handle of another service (every service numbers its backings and jobs from 1), or of one that
-- has ended, can never read or change an unrelated record. (`backingIdentity` and the `Eq` and `Show` instances read
-- nothing of a service.)

-- | What a backing handle names to THIS service.
data BackingRef = ForeignBacking | OwnBacking !Word64 !StoreIdentity

resolveBacking ∷ StorageService → Backing → BackingRef
resolveBacking svc (Backing u bid ident)
  | u /= svId svc = ForeignBacking
  | otherwise = OwnBacking bid ident

-- | The entry a backing handle names in this state, with its id and identity, or why it names none: a handle of
-- another service is 'ForeignHandle', one of this service whose backing is gone is 'BackingClosed'.
lookBacking ∷ StorageService → Backing → St → Either StorageFailure (Word64, StoreIdentity, Entry)
lookBacking svc b s = case resolveBacking svc b of
  ForeignBacking → Left ForeignHandle
  OwnBacking bid ident → maybe (Left BackingClosed) (\e → Right (bid, ident, e)) (Map.lookup bid (stBackings s))

-- | The id of a backing handle THIS SERVICE MADE (an outcome it produced), never of one a caller supplied.
madeBacking ∷ Backing → Word64
madeBacking (Backing _ bid _) = bid

-- | The job id a ticket names to this service, or nothing when it is another service's.
resolveTicket ∷ StorageService → Ticket → Maybe Word64
resolveTicket svc (Ticket u jid)
  | u /= svId svc = Nothing
  | otherwise = Just jid

-- | Whether a growth token was made by this service.
ownsPrepared ∷ StorageService → PreparedGrowth → Bool
ownsPrepared svc p = pgService p == svId svc

-- | A growth whose extra reservation was obtained and proven but which is not
-- spendable: only the owner's 'commitBackingGrowth', after the model committed,
-- makes the capacity usable.
data PreparedGrowth = PreparedGrowth
  { pgService ∷ !Unique
  -- ^ The service that prepared it: a token of another service is refused.
  , pgAttempt ∷ !Word64
  -- ^ A fresh identity for this preparation (the job that made it): a token of an
  -- earlier, abandoned or committed preparation of the same growth is refused.
  , pgBacking ∷ !Word64
  , pgFrom ∷ !Word64
  , pgTo ∷ !Word64
  , pgAllocated ∷ !Word64
  }
  deriving stock (Eq)

instance Show PreparedGrowth where
  show p = "PreparedGrowth#" <> show (pgAttempt p) <> " backing " <> show (pgBacking p) <> " " <> show (pgFrom p) <> "->" <> show (pgTo p)

preparedFrom, preparedTo, preparedAllocated ∷ PreparedGrowth → Word64
preparedFrom = pgFrom
preparedTo = pgTo
preparedAllocated = pgAllocated

-- ---------------------------------------------------------------------------
-- Jobs

-- | What opening a backing needs: where its private file goes (an explicit
-- directory, never an implicit current one), the incarnation it serves and the
-- store configuration whose allowance it reserves.
data OpenSpec = OpenSpec
  { osDirectory ∷ !ByteString
  , osIdentity ∷ !StoreIdentity
  , osConfig ∷ !StoreConfig
  }

-- | Whether a read validates the pages it returns as pages of this store.
data ReadMode
  = -- | Decode and validate each page (checksum, format, arena, source, place).
    ReadValidated
  | -- | Return the bytes read, for an ownership probe that tolerates garbage.
    ReadProbe
  deriving stock (Eq, Show)

data ReadSpec = ReadSpec !StoreConfig !PageNo !Int !ReadMode

-- | The pages of the active transaction, as the store model holds them: a witness
-- that these pages are the staged pages of that transaction and nothing else.
data StagedWrite = StagedWrite
  { swIdentity ∷ !StoreIdentity
  , swConfig ∷ !StoreConfig
  , swTxn ∷ !TxnId
  , swPages ∷ ![(PageNo, ByteString)]
  }

stagedPages ∷ StagedWrite → [PageNo]
stagedPages = map fst . swPages

stagedTxn ∷ StagedWrite → TxnId
stagedTxn = swTxn

data WriteRefusal = NoActiveTransaction | NothingStaged | PageCount !Int
  deriving stock (Eq, Show)

-- | Witness the staged pages of a transaction. The model holds them and answers
-- only for its one active transaction, so these are never a committed page or a
-- reader's.
stageWrite ∷ Store → TxnId → Either WriteRefusal StagedWrite
stageWrite store tid = case activePages tid store of
  Nothing → Left NoActiveTransaction
  Just [] → Left NothingStaged
  Just ps
    | length ps > maxIoPages → Left (PageCount (length ps))
    | otherwise → Right (StagedWrite (storeIdentity store) (storeConfig store) tid ps)

data GrowSpec = GrowSpec !Word64 !Word64

data Work
  = WOpen !OpenSpec
  | WRead !ReadSpec
  | WWrite !StagedWrite
  | WGrow !GrowSpec
  | -- | Give back the extra reservation of [from, to): an abandoned growth or a
    -- pending release retried.
    WRelease !Word64 !Word64 !(Maybe PreparedGrowth)

-- | The class of work a job is, for scheduling and for the mutation slot.
workMutates ∷ Work → Bool
workMutates w = case w of
  WWrite _ → True
  WGrow _ → True
  WRelease _ _ _ → True
  _ → False

data JobPhase = JQueued | JRunning | JDone !Outcome

data Job = Job
  { jBacking ∷ !(Maybe Word64)
  , jIdent ∷ !StoreIdentity
  , jClass ∷ !WorkClass
  , jWork ∷ !Work
  , jPhase ∷ !JobPhase
  , jCancel ∷ !Bool
  , jControl ∷ !A.Grant
  , jDispatch ∷ !(Maybe A.Grant)
  , jBorrowed ∷ !Int
  , jDiscard ∷ !Bool
  -- ^ The holder discarded the ticket while the job ran: it is retired when it finishes.
  , jDelivered ∷ !Bool
  -- ^ A callback of 'withOutcome' returned normally with the outcome: the caller owns what it carries. A delivery
  -- has three ends: delivered (this mark), failed (the callback raised: nobody owns it) and undelivered.
  , jCharge ∷ !Word64
  -- ^ The control charge this record paid at admission ('jobCharge' of its work then): kept as a number, so that a
  -- finished job's work can be dropped to its shape and the snapshot still reads what the record paid.
  }

-- ---------------------------------------------------------------------------
-- Outcomes

-- | What a backing's reservation measured: the model charges the overhead before
-- admission, so it is reported, never discovered as uncharged growth.
data Reservation = Reservation
  { rsAllocated ∷ !Word64
  , rsLength ∷ !Word64
  , rsOverhead ∷ !Word64
  , rsFilesystem ∷ !ByteString
  , rsBlockSize ∷ !Word64
  , rsVolume ∷ !Word64
  }
  deriving stock (Eq, Show)

data PageResult
  = Wrote
  | WriteFailedAt !StorageFailure
  | NotAttempted
  deriving stock (Eq, Show)

-- | The per-page result of a write job, in the order the pages were staged. No
-- outcome publishes a root: the owner reports these to the model and decides.
data WriteReport = WriteReport
  { wrTxn ∷ !TxnId
  , wrPages ∷ ![(PageNo, PageResult)]
  }
  deriving stock (Eq, Show)

-- | The model's outcome for each page.
writeOutcomes ∷ WriteReport → [(PageNo, WriteOutcome)]
writeOutcomes r = [(p, if res == Wrote then WriteDone else WriteFailed) | (p, res) ← wrPages r]

data Outcome
  = Opened !Backing !Reservation
  | Pages ![(PageNo, ByteString)]
  | Written !WriteReport
  | GrowthPrepared !PreparedGrowth !Reservation
  | -- | The requested allowance is the committed one: an idempotent no-op that
    -- reserved nothing and changed nothing.
    GrowthNoChange
  | Released
  | -- | A failure, with the cleanup that also failed beside it.
    Failed !StorageFailure ![CleanupNote]
  | -- | The job ended at a safe point after a cancellation request.
    Cancelled ![CleanupNote]
  deriving stock (Eq)

instance Show Outcome where
  show o = case o of
    Opened b r → "Opened " <> show b <> " " <> show r
    Pages ps → "Pages " <> show (map fst ps)
    Written w → "Written " <> show w
    GrowthPrepared p r → "GrowthPrepared " <> show p <> " " <> show r
    GrowthNoChange → "GrowthNoChange"
    Released → "Released"
    Failed f n → "Failed " <> show f <> " " <> show n
    Cancelled n → "Cancelled " <> show n

-- ---------------------------------------------------------------------------
-- The service

-- | The service's phase. 'Sealed' is the end: the drain has completed (every worker joined, every backing closed, every
-- closing record ended, every record disposed of, the evidence composed), so nothing may commit state or a charge to
-- it any more: a mutator that could is refused or finds nothing, and the one that cannot be refused ('keepEvidence')
-- is a defect.
data Phase = Running | Closing | Stopped | Sealed
  deriving stock (Eq, Show)

-- | The growth state of a backing. Every event is one transaction on it:
--
-- +----------------------------+------------------------------------------------------------+
-- | state                      | events                                                     |
-- +============================+============================================================+
-- | 'GIdle'                    | submit growth: 'GRunning' (admission); submit release of a |
-- |                            | pending reservation: 'GReleasing' 'Nothing'; commit and   |
-- |                            | abandon: refused                                           |
-- | 'GRunning'                 | prepare publishes (cancellation arbitrated in the same     |
-- |                            | step): 'GPrepared', or the extra is released and 'GIdle'   |
-- |                            | (a failed release leaves a charged pending record);        |
-- |                            | commit, abandon, a second growth: refused                  |
-- | 'GPrepared' p              | commit p (the token must be this service's and this        |
-- |                            | attempt's): 'GIdle' and the cap rises; abandon p:          |
-- |                            | 'GReleasing' (commit authority revoked in the same step);  |
-- |                            | a second growth: refused; close: released with the file    |
-- | 'GReleasing'               | the release finishes: 'GIdle' (or 'GIdle' with the extra  |
-- |                            | pending when the release failed); commit, a second         |
-- |                            | release, a growth: refused                                 |
-- +----------------------------+------------------------------------------------------------+
data GrowthSlot = GIdle | GRunning | GPrepared !PreparedGrowth | GReleasing !(Maybe PreparedGrowth)

data EntryPhase = EOpen | EClosing
  deriving stock (Eq)

data Entry = Entry
  { eFd ∷ !Fd
  , eIdent ∷ !StoreIdentity
  , eVolume ∷ !Word64
  , eCap ∷ !Word64
  -- ^ The committed allowance: the cap the model and the caller speak of. The file never occupies more than this.
  , eReserved ∷ !Word64
  -- ^ The allowance RESERVED for this backing (the committed one, or the prepared one while a growth is prepared), in
  -- the same units as 'eCap'. It is the backing's contribution to the volume's figure: never less than what the file
  -- physically occupies. The file's own length is 'payloadOf' this.
  , eAllocated ∷ !Word64
  -- ^ The bytes the filesystem reported the file occupies after the last step that changed it. THE INVARIANT: this
  -- never exceeds 'eReserved' plus a pending extra (the volume contribution), so the physical allocation fits the allowance.
  , eOverheadModel ∷ !Word64
  , eGrowth ∷ !GrowthSlot
  , ePending ∷ !(Maybe Word64)
  , ePhase ∷ !EntryPhase
  , eBorrows ∷ !Int
  , eOffsetLimit ∷ !Word64
  , eGrant ∷ !A.Grant
  -- ^ The control charge of this record, released at the close.
  }

data Fair = Fair {fMaint ∷ !Int, fCamera ∷ !Int}

data St = St
  { stPhase ∷ !Phase
  , stNextJob ∷ !Word64
  , stNextBacking ∷ !Word64
  , stJobs ∷ !(Map Word64 Job)
  , stQueue ∷ !(Map WorkClass (Seq Word64))
  , stBackings ∷ !(Map Word64 Entry)
  , stMutation ∷ !(Maybe Word64)
  , stRunning ∷ !Int
  , stFair ∷ !Fair
  , stBusyVolumes ∷ !(Set Word64)
  , stReserved ∷ !(Map Word64 Word64)
  , stDefect ∷ !(Maybe Text)
  , stClosingRecs ∷ !(Map Word64 ClosingRec)
  -- ^ THE CLOSING RECORD. A backing claimed for close MOVES here whole (its grant, its volume contribution, its
  -- descriptor) and nothing it pays for is released until its native close has returned; ONE transaction then
  -- subtracts the reservation (the space is free) and KEEPS a failing close as evidence, and the record stays,
  -- 'CrReporting', CARRYING THE GRANT, until the close has nothing left to do with the service (its diagnostics are
  -- done); another transaction releases the grant and deletes it. The drain joins the records, so the service cannot end, and its logger cannot be used after its scope, while a
  -- close is in its diagnostics, and nothing is ever added to a drained service.
  , stHeld ∷ !(Map Word64 Held)
  -- ^ THE HELD CLOSES. A close that failed on a platform where a failed close is not established to have released the
  -- descriptor ('CloseNotEstablished') is made once and never retried, and the backing's reservation STAYS COUNTED here, as
  -- possibly still held, with the control grant that paid for the backing's record, until the service ends (the seal releases
  -- them). Owner: the close core (inserts, once per backing); the seal (clears). Readers: the snapshot, the checker.
  -- Bounded by the control account like every record. Lifetime: the service.
  , stOpening ∷ !(Map Word64 OpenRec)
  -- ^ THE PRESECURED CHARGE OF A RUNNING OPEN, by job id (round 8). The backing-record grant is taken BEFORE anything is created or
  -- allocated (a control account under pressure refuses the open before it touches the platform), and it is carried through every
  -- exit: registered, it becomes the entry's grant; a clean unwind releases it; a HELD unwind (a close that is not established to
  -- have released the descriptor) moves it to the held record. The job's own finish releases whatever is left (never a leak). The
  -- record also names the descriptor the open owns, so every open descriptor is named by exactly one record.
  , stEvidence ∷ ![Kept]
  -- ^ Cleanup failures that nobody received (an outcome disposed of undelivered, a close nobody waited for), kept
  -- (at most 'maxKept') for the scope that ends the service.
  , stEvidenceDropped ∷ !Int
  -- ^ How many were dropped because the evidence was full: counted, and reported at the end, never silent.
  , stWorkers ∷ !Int
  -- ^ Workers alive (started and not yet ended): admission is open only while both are.
  , stStopReason ∷ !(Maybe Text)
  -- ^ Why the service was stopped by something other than its own drain (the first reason wins).
  }

-- | A backing being closed: still holding everything (the native close has not returned) or reporting (it has: the
-- file is gone and the volume's figure is reduced, the diagnostics are pending). BOTH are charged for as long as they
-- live: a reporting record keeps the control grant of the backing it was (its measured size is under that charge),
-- released by the transaction that deletes it, so the number of records a held logger can accumulate is bounded by the
-- control account like every other record.
--
-- ONE GRANT, TWO RECORDS (a held close). The grant of the backing the record was is carried by exactly one record at a time:
-- by 'CrNative' until the native close returns, then, for a close that is not held, by 'CrReporting' (@Just@) until the
-- diagnostics return; for a HELD close it moves to the 'Held' record in 'stHeld' (to the service's end) and the reporting record
-- carries @Nothing@. The one charge (a backing record, 'backingRecordBytes') therefore covers both records of a held close
-- together: the Memory suite measures the Held record, the reporting record and their volume-ledger node TOGETHER against it.
data ClosingRec = CrNative !Entry | CrReporting !(Maybe A.Grant)

-- | A failure of a cleanup nobody received, with what it was.
-- | What the service keeps of a failure nobody received, with its identity: a cleanup note, or the failure of a backing's
-- close, typed with the backing's id and the errno or the (bounded) text of the exception the close raised.
data KeptFailure = KeptNote !CleanupNote | KeptClose !Word64 !CloseFailure

-- | How a close failed, fully evaluated when kept (a lazy value would retain what it was made from).
data CloseFailure = CloseErrno !Errno | CloseRaised !Text

-- | A close whose reservation stays counted: the volume it is counted on, the bytes (the backing's contribution at the
-- close: its allowance and any pending extra), and the grant that is charged for the record.
data Held = Held {hVolume ∷ !Word64, hBytes ∷ !Word64, hGrant ∷ !A.Grant, hFd ∷ !Fd}

-- | An open between its start and its registration (or its unwinding): the charge secured for it, and the descriptor it owns once the
-- native create has returned.
data OpenRec = OpenRec !A.Grant !(Maybe Fd)

data Kept = Kept !Text !KeptFailure !A.Grant

-- | The accounted bytes of one kept failure (its label, its note, its place in the list and its grant), charged to
-- the control account from the moment it is kept until the service's end. Measured by the suite (Memory).
keptEntryBytes ∷ Word64
keptEntryBytes = 2048

-- | A mutator reached a sealed (drained) service: nothing may commit to it any more, and the one that cannot be
-- refused is a defect.
-- | A defect of the open's accounting: its presecured charge was gone when a held close was settled (unreachable by construction).
newtype OpenChargeMissing = OpenChargeMissing Text
  deriving stock (Show)

instance Exception OpenChargeMissing

newtype SealedMutation = SealedMutation Text
  deriving stock (Show)

instance Exception SealedMutation

-- | The most failures the service keeps for its end.
maxKept ∷ Int
maxKept = 64

-- | The failures dropped for want of room at the end of the service.
newtype EvidenceDropped = EvidenceDropped Int
  deriving stock (Show)

instance Exception EvidenceDropped

-- | The service.
data StorageService = StorageService
  { svId ∷ !Unique
  , svSeam ∷ !Seam
  , svConfig ∷ !StorageConfig
  , svState ∷ !(TVar St)
  , svAdmission ∷ !(TVar A.Admission)
  , svLogger ∷ !Logger
  , svNames ∷ !(TVar Word64)
  , svQueueTurn ∷ !(TVar Word64)
  -- ^ How many times 'stQueue' has changed. Writers: 'queueChanged', in the same transaction as every change of the
  -- queue (a job queued, withdrawn or dispatched). Readers: the workers, for which a changed count means that what
  -- they last found in the queue is stale. Outside 'St' so that a waiting worker holds this and not the state. Any
  -- thread; lives as long as the service.
  }

serviceSeam ∷ StorageService → Seam
serviceSeam = svSeam

-- | What the service borrows: the shared edit-bank admission (a variable the
-- terrain owner also reserves its transactions' credits from), the worker group
-- that owns the two workers' lifetime, a logger and the native seam.
data StoragePorts = StoragePorts
  { portAdmission ∷ !(TVar A.Admission)
  , portGroup ∷ !WorkerGroup
  , portLogger ∷ !Logger
  , portSeam ∷ !Seam
  , portConfig ∷ !StorageConfig
  }

data StartFailure
  = NotThreaded
  | WorkerNotStarted !Text
  deriving stock (Show)

instance Exception StartFailure

-- | A cleanup step of the service's own close that failed: kept beside the
-- primary failure (or as the failure, when there was none), never replaced by
-- it and never retried.
data StorageCleanupFailure
  = -- | The one close of a backing's descriptor failed.
    BackingCloseFailed !Text !Errno
  | -- | The one close raised an exception.
    BackingCloseRaised !Text !Text
  deriving stock (Show)

instance Exception StorageCleanupFailure

emptySt ∷ St
emptySt = St Running 1 1 Map.empty Map.empty Map.empty Nothing 0 (Fair 0 0) Set.empty Map.empty Nothing Map.empty Map.empty Map.empty [] 0 0 Nothing

-- | Run a body with the service. The two workers are started in the group the
-- caller owns; the body runs; then, in the protected boundary and whatever ended
-- the body, admission is closed, queued jobs are withdrawn, every backing is
-- closed (waiting for running calls and borrowers, with no deadline) and both
-- workers are stopped and joined. A cancellation delivered while it drains is
-- remembered and delivered after the drain.
withStorageService ∷ StoragePorts → (StorageService → IO a) → IO a
withStorageService ports body = do
  unless rtsSupportsBoundThreads (throwIO NotThreaded)
  sid ← newUnique
  st ← newTVarIO emptySt
  names ← newTVarIO 0
  turn ← newTVarIO 0
  let svc = StorageService sid (portSeam ports) (portConfig ports) st (portAdmission ports) (portLogger ports) names turn
  mask $ \restore → do
    workers ← startWorkers svc (portGroup ports)
    -- the body is the caller's: the service commits nothing inside this unmasked region (every service transaction
    -- is made by a service function the body calls, each complete in itself); everything after it is masked
    outcome ← tryWithContext (restore (body svc))
    (late, caught) ← drainService svc workers
    let primary = case outcome of
          Left e → Just e
          Right _ → late
    final ← composeCleanup primary caught
    case (final, outcome) of
      (Just e, _) → rethrowIO e
      (Nothing, Right r) → pure r
      (Nothing, Left e) → rethrowIO e

-- | Start the two workers, each acknowledged before the next. A worker that
-- cannot start stops the ones already started before the failure propagates.
startWorkers ∷ StorageService → WorkerGroup → IO [Worker ()]
startWorkers svc group = do
  started ← newIORef []
  r ← tryWithContext (go started (2 ∷ Int)) ∷ IO (Either (ExceptionWithContext SomeException) [Worker ()])
  case r of
    Right ws → pure ws
    Left ewc → do
      -- every exit of the start sequence, a typed failure, an exception or a cancellation (the cancellation of the
      -- abort's own join included), stops and joins every worker that was started, in the protected wait the drain
      -- uses: no worker is left without an owner, and the primary failure is the one that propagates
      ws ← readIORef started
      _ ← protectedly (atomically (modifyTVar' (svState svc) (\s → s {stPhase = Stopped}) >> mapM_ requestStop ws))
      _ ← protectedly (atomically (mapM_ awaitCompletion ws))
      rethrowIO ewc
  where
    go started 0 = reverse <$> readIORef started
    go started n = do
      r ← startWorker group (workerDef svc n)
      case r of
        Started w → modifyIORef' started (w :) >> go started (n - 1)
        StartupFailed _ _ → throwIO (WorkerNotStarted "storage worker startup failed")
        StartRejected _ → throwIO (WorkerNotStarted "storage worker group is closed")

-- | A storage worker. Its scoped startup registers THE ONE GUARD before the worker is acknowledged: the release runs
-- on every exit of the worker after it (an exception, a cancellation before or after 'workerLoop' takes its mask, a
-- return through the stop token), before the worker's completion is published, and in one transaction counts the
-- worker gone and, if admission is still open, closes it ('workerGone'). A failure before the guard is registered
-- (at 'OpWorkerStart') is construction failure, which 'startWorkers' rolls back.
workerDef ∷ StorageService → Int → WorkerDefinition ()
workerDef svc n =
  workerDefinition
    (T.pack ("terrain-storage-io-" <> show n))
    (\_ → allocResource (seamBefore (svSeam svc) (OpWorkerStart n) >> atomically (modifyTVar' (svState svc) (\s → s {stWorkers = stWorkers s + 1}))) (\_ → uninterruptibleMask_ (atomically (workerGone svc)) >> seamBefore (svSeam svc) (OpWorkerStop n)))
    -- the test seam's gate after the acknowledgement and before the loop's mask: a cancellation here ends the worker
    -- before 'workerLoop' has a handler, and only the guard closes admission
    (\token () → seamBefore (svSeam svc) (OpWorkerRunning n) >> workerLoop svc token)

-- | The guard of a worker that is gone: one fewer worker, and admission open over it closes, keeping the first reason
-- recorded, or \"a storage worker ended\" when none was. Where admission is already closed (the drain, the start's
-- rollback, an earlier stop) nothing else changes, the reason included.
workerGone ∷ StorageService → STM ()
workerGone svc = do
  modifyTVar' (svState svc) (\s → s {stWorkers = stWorkers s - 1})
  open ← (== Running) . stPhase <$> readTVar (svState svc)
  when open (stopService svc "a storage worker ended")

-- | Close admission, withdraw what is queued, close every backing and stop the
-- workers. Returns a cancellation that arrived during the drain, to deliver after
-- it.
drainService ∷ StorageService → [Worker ()] → IO (Maybe (ExceptionWithContext SomeException), [(Text, ExceptionWithContext SomeException)])
drainService svc workers = do
  (late0, _) ← protectedly (atomically (closeAdmission svc))
  -- the workers first: a running job (an open included) finishes, so every backing is registered and no call is in flight
  (late1, _) ← protectedly (atomically (mapM_ requestStop workers))
  (late2, _) ← protectedly (atomically (mapM_ awaitCompletion workers))
  entries ← atomically (Map.keys . stBackings <$> readTVar (svState svc))
  closed ← forM entries $ \bid → closeBackingCore svc bid
  -- a close another caller claimed is still tracked until its native call has returned: the drain joins it, and
  -- says so before it waits (the one observation of the wait that needs no timing)
  inFlight ← atomically (Map.size . stClosingRecs <$> readTVar (svState svc))
  late5 ← if inFlight > 0
    then quietly (logInfo (svLogger svc) component drainWaitsMessage [("closing", T.pack (show inFlight))])
    else pure Nothing
  (late4, _) ← protectedly (atomically (readTVar (svState svc) >>= \s → check (Map.null (stClosingRecs s))))
  -- every record still in the table (an outcome nobody took, an opened backing nobody named) is disposed of once its
  -- borrowers have finished, and the cleanup failures such outcomes carry are kept as evidence
  (late3, _) ← protectedly . atomically $ do
    s ← readTVar (svState svc)
    check (null [() | j ← Map.elems (stJobs s), jBorrowed j > 0])
    forM_ (Map.keys (stJobs s)) (disposeUndelivered svc)
  -- THE SEAL: one transaction, after every closing record has ended, reads the kept failures, releases what they were
  -- charged, clears them and seals the service. After it nothing can commit to the service ('keepEvidence' is a
  -- defect on a sealed one), so nothing is added after the evidence was read.
  (late6, sealed) ← protectedly . atomically $ do
    s ← readTVar (svState svc)
    check (Map.null (stClosingRecs s))
    forM_ (stEvidence s) (\(Kept _ _ g) → releaseGrant svc g)
    -- the held closes end with the service: their charge is released and their reservation is no longer counted
    forM_ (Map.elems (stHeld s)) (\h → releaseGrant svc (hGrant h))
    modifyTVar' (svState svc) (\t → t { stEvidence = [], stPhase = Sealed, stHeld = Map.empty
                                       , stReserved = foldl (\m h → subReserved (hVolume h) (hBytes h) m) (stReserved t) (Map.elems (stHeld s)) })
    pure (stEvidence s, stEvidenceDropped s)
  let (undelivered, dropped) = fromMaybe ([], 0) sealed
  evidence ← sequence ([(,) label <$> keptEvidenceOf k | Kept label k _ ← undelivered]
    <> [(,) "evidence dropped for want of room" <$> evidenceOf (EvidenceDropped dropped) | dropped > 0])
  pure (firstLate ([late0, late1, late2, late3, late4, late5, late6] <> map fst closed), evidence)

-- | The message the drain logs when it waits for closes another caller claimed.
drainWaitsMessage ∷ Text
drainWaitsMessage = "Drain waits for closes in flight"

-- | A diagnostic is never an exit. A logger that raises synchronously is the logger's defect and is dropped. An
-- asynchronous exception (a cancellation delivered at an interruptible point inside a sink that blocks, which every
-- masked caller of this reaches) is NOT rethrown here: that would leave the caller between a state change and the
-- bookkeeping that completes it. It is returned instead, the log entry dropped and not retried, and the caller
-- remembers it and delivers it once its own bookkeeping is done (first one wins, as 'protectedly' does).
quietly ∷ IO () → IO (Maybe (ExceptionWithContext SomeException))
quietly act = do
  r ← tryWithContext act ∷ IO (Either (ExceptionWithContext SomeException) ())
  pure $ case r of
    Right () → Nothing
    Left ewc@(ExceptionWithContext _ e) → case fromException e ∷ Maybe SomeAsyncException of
      Just _ → Just ewc
      Nothing → Nothing

-- | The first remembered exception of several.
firstLate ∷ [Maybe (ExceptionWithContext SomeException)] → Maybe (ExceptionWithContext SomeException)
firstLate xs = case [e | Just e ← xs] of
  (e : _) → Just e
  [] → Nothing

-- | The evidence a kept failure becomes at the end of the service, with its own exception type: a close that failed is
-- 'BackingCloseFailed' (the backing and the errno), one that raised is 'BackingCloseRaised' (the backing and the text).
keptEvidenceOf ∷ KeptFailure → IO (ExceptionWithContext SomeException)
keptEvidenceOf k = case k of
  KeptNote (CleanupNote op e) → evidenceOf (OpenCleanupFailed op e)
  KeptClose bid (CloseErrno en) → evidenceOf (BackingCloseFailed (T.pack (show bid)) en)
  KeptClose bid (CloseRaised t) → evidenceOf (BackingCloseRaised (T.pack (show bid)) t)

-- | An exception with the context a throw would give it, for cleanup evidence.
evidenceOf ∷ Exception e ⇒ e → IO (ExceptionWithContext SomeException)
evidenceOf e = do
  r ← tryWithContext (throwIO e)
  case r of
    Left ewc → pure ewc
    Right () → error "storage: a throw returned"

-- | Run an action that must finish, remembering (not obeying) any exception that
-- is delivered while it waits, and delivering it afterwards.
protectedly ∷ IO a → IO (Maybe (ExceptionWithContext SomeException), Maybe a)
protectedly act = loop Nothing
  where
    loop remembered = do
      r ← tryWithContext act
      case r of
        Right x → pure (remembered, Just x)
        Left ewc@(ExceptionWithContext _ e) → case fromException e ∷ Maybe SomeAsyncException of
          Just _ → loop (Just (fromMaybe ewc remembered))
          Nothing → rethrowIO ewc

-- | Stop accepting work and withdraw every queued job (each settles as
-- cancelled, its record released).
closeAdmission ∷ StorageService → STM ()
closeAdmission svc = do
  -- a sealed service stays sealed: nothing may change it
  modifyTVar' (svState svc) (\s → s {stPhase = if stPhase s == Sealed then Sealed else Closing})
  withdrawWhere svc (const True)

-- | Complete the queued jobs a predicate names as cancelled, and discard them:
-- nothing is running for them, so nothing is in use.
withdrawWhere ∷ StorageService → (Job → Bool) → STM ()
withdrawWhere svc p = do
  s ← readTVar (svState svc)
  forM_ [jid | (jid, j) ← Map.toList (stJobs s), isQueued (jPhase j), p j] (\jid → withdrawQueued svc jid True)
  -- running jobs of the predicate stop at their next safe point
  forM_ [jid | (jid, j) ← Map.toList (stJobs s), isRunning (jPhase j), p j] $ \jid →
    modifyTVar' (svState svc) (\t → t {stJobs = Map.adjust (\j → j {jCancel = True}) jid (stJobs t)})
  where
    isQueued JQueued = True
    isQueued _ = False
    isRunning JRunning = True
    isRunning _ = False

-- | THE ONE WAY A QUEUED JOB LEAVES (a cancellation, a discard, the closing of admission, the close of its
-- backing): it comes out of the queue, what its admission installed is reversed in the same transaction, and it
-- settles as cancelled (and is retired when nobody will take the outcome).
withdrawQueued ∷ StorageService → Word64 → Bool → STM ()
withdrawQueued svc jid retire = do
  s ← readTVar (svState svc)
  forM_ (Map.lookup jid (stJobs s)) $ \j → do
    dequeue svc jid
    undoAdmission svc j
    void (finishJob svc jid (Cancelled []))
    when retire (void (disposeUndelivered svc jid))

-- | What the admission of a kind of work installed, reversed: a growth's slot returns to idle, an
-- abandonment's to prepared with its token valid again, a release of a pending reservation's to idle (the
-- reservation stays pending, recoverable). Only a slot still in the state the admission left is moved.
undoAdmission ∷ StorageService → Job → STM ()
undoAdmission svc j = forM_ (jBacking j) $ \bid → case jWork j of
  WGrow (GrowSpec f t) | f /= t → onSlot bid (\sl → case sl of GRunning → Just GIdle; _ → Nothing)
  WGrow _ → pure ()
  WRelease _ _ (Just p) → onSlot bid (\sl → case sl of GReleasing (Just q) | q == p → Just (GPrepared p); _ → Nothing)
  WRelease _ _ Nothing → onSlot bid (\sl → case sl of GReleasing Nothing → Just GIdle; _ → Nothing)
  WOpen _ → pure ()
  WRead _ → pure ()
  WWrite _ → pure ()
  where
    onSlot bid f = do
      s ← readTVar (svState svc)
      forM_ (Map.lookup bid (stBackings s)) $ \e → forM_ (f (eGrowth e)) (setSlot svc bid)

-- | THE ONE DISPOSAL OF AN OUTCOME NOBODY TOOK (a discard, the close of its backing, the end of the service): the
-- record is retired and what each kind of outcome still owns is settled. Every constructor is handled here, none
-- by a wildcard. The result is the backing an undelivered 'Opened' left that nobody can name (for the caller to
-- close; the native close is not an STM action).
disposeUndelivered ∷ StorageService → Word64 → STM (Maybe Word64)
disposeUndelivered svc jid = do
  s ← readTVar (svState svc)
  case Map.lookup jid (stJobs s) of
    Just j | JDone o ← jPhase j, jBorrowed j == 0 → do
      retireJob svc jid
      case o of
        Opened b _ → pure (Just (madeBacking b))
        GrowthPrepared p _ → do
          -- the token that could commit or abandon it was never delivered: the preparation becomes an explicit
          -- pending reservation (length and extra unchanged in the volume's figure), recoverable by a release
          forM_ (Map.lookup (pgBacking p) (stBackings s)) $ \e → case eGrowth e of
            GPrepared q | q == p → setEntry (pgBacking p) (\x → x {eGrowth = GIdle, ePending = let n = pgTo p - pgFrom p in n `seq` Just n, eReserved = pgFrom p})
            GIdle → pure ()
            GRunning → pure ()
            GPrepared _ → pure ()
            GReleasing _ → pure ()
          pure Nothing
        Failed _ notes → keepEvidence svc "undelivered outcome cleanup" (map KeptNote notes) >> pure Nothing
        Cancelled notes → keepEvidence svc "undelivered outcome cleanup" (map KeptNote notes) >> pure Nothing
        Pages _ → pure Nothing
        Written _ → pure Nothing
        GrowthNoChange → pure Nothing
        Released → pure Nothing
    _ → pure Nothing
  where
    setEntry bid f = modifyTVar' (svState svc) (\t → t {stBackings = Map.adjust f bid (stBackings t)})

-- | THE ONE KEEPER OF A FAILURE NOBODY RECEIVED: the failure goes into the service's evidence, which ends the
-- service's scope as labelled cleanup failures. At most 'maxKept' are kept; one that does not fit is COUNTED, and
-- the count is reported at the end (never dropped silently).
keepEvidence ∷ StorageService → Text → [KeptFailure] → STM ()
keepEvidence svc label notes = do
  sealed ← (== Sealed) . stPhase <$> readTVar (svState svc)
  when sealed (throwSTM (SealedMutation "keepEvidence"))
  mapM_ keepOne notes
  where
    -- every kept failure is CHARGED ('keptEntryBytes', control) while it is kept; one that does not fit, or whose
    -- charge is refused, is counted
    keepOne n = do
      s ← readTVar (svState svc)
      if length (stEvidence s) >= maxKept then dropOne else do
        charged ← withAdmission svc (\a → A.reserve A.Foreground [A.ControlCredit keptEntryBytes] a)
        case charged of
          Left _ → dropOne
          -- evaluated when kept (a lazy entry would hold what it was made from, not what it is)
          Right g → let k = Kept label n g in k `seq` modifyTVar' (svState svc) (\t → t {stEvidence = forceSpine (stEvidence t <> [k])})
    dropOne = modifyTVar' (svState svc) (\t → t {stEvidenceDropped = stEvidenceDropped t + 1})

-- | THE ONE STOP of the service, run by a worker's loop for every way out of it other than the cooperative stop its
-- token carries (a defect, a cancellation delivered at any point of its loop, a remembered cancellation delivered
-- after a job), and by the worker's guard ('workerGone') for any exit that leaves admission open:
-- admission closes, queued work settles as cancelled, running work is asked to stop, and the reason is recorded
-- (the first one wins). A worker that is gone while admission is open would accept tickets nobody runs.
stopService ∷ StorageService → Text → STM ()
stopService svc why0 = do
  -- a copy, evaluated: a lazy slice would retain the exception text it was cut from
  let why = T.copy why0
  why `seq` modifyTVar' (svState svc) (\s → s {stStopReason = case stStopReason s of Nothing → Just why; r → r})
  closeAdmission svc

dequeue ∷ StorageService → Word64 → STM ()
dequeue svc jid = queueChanged svc >> modifyTVar' (svState svc) (\s → s {stQueue = Map.map (Seq.filter (/= jid)) (stQueue s)})

-- | Count a change of the queue, in the transaction that makes it.
queueChanged ∷ StorageService → STM ()
queueChanged svc = modifyTVar' (svQueueTurn svc) (+ 1)

-- ---------------------------------------------------------------------------
-- Accounting

-- | Run a pure admission step against the shared variable.
withAdmission ∷ StorageService → (A.Admission → Either r (a, A.Admission)) → STM (Either r a)
withAdmission svc f = do
  a ← readTVar (svAdmission svc)
  case f a of
    Left r → pure (Left r)
    Right (x, a') → writeTVar (svAdmission svc) a' >> pure (Right x)

-- | Release a grant's staging and control charges and its cache entries (a read's
-- result copy), unpinned and dropped.
releaseGrant ∷ StorageService → A.Grant → STM ()
releaseGrant svc g = do
  modifyTVar' (svAdmission svc) $ \a →
    let a1 = A.release g a
        a2 = foldr A.unpinEntry a1 (A.grantEntries g)
     in foldr (\e acc → either (const acc) id (A.dropEntry e acc)) a2 (A.grantEntries g)

-- | Release only the transfer's staging (the cache entries stay, pinned, as the
-- result's charge).
releaseStaging ∷ StorageService → A.Grant → STM ()
releaseStaging svc g = modifyTVar' (svAdmission svc) (A.release g)

-- ---------------------------------------------------------------------------
-- Submission

mapRefusal ∷ A.Refusal → StorageFailure
mapRefusal r = case r of
  A.RefusedBusy w → BusyNow (AccountPressure w)
  A.RefusedInvalid c → InvalidRequest (CreditInvalid c)

-- | The common admission of a job, all or nothing: the phase, the backing it
-- names, the record count, the queue, the mutation slot and the record's charge
-- are checked in this one transaction and nothing changes on a refusal.
admitJob ∷ StorageService → Either StoreIdentity Backing → WorkClass → Work → STM (Either StorageFailure Ticket)
admitJob svc target cls work = do
  s ← readTVar (svState svc)
  let queued = sum (map Seq.length (Map.elems (stQueue s)))
      checks = do
        when (stPhase s /= Running) (Left ServiceStopped)
        -- an open names no backing; any other job names one, through the resolver
        owner ← case target of
          Left ident → Right (Nothing, ident)
          Right b → do
            (bid, bident, e) ← lookBacking svc b s
            when (ePhase e /= EOpen) (Left BackingClosed)
            when (eIdent e /= bident) (Left (InvalidRequest IdentityMismatch))
            Right (Just bid, bident)
        when (Map.size (stJobs s) >= maxJobRecords) (Left (BusyNow RecordsFull))
        when (queued >= maxQueuedJobs) (Left (BusyNow QueueFull))
        when (workMutates work && isJust (stMutation s)) (Left (BusyNow MutationActive))
        Right owner
  case checks of
    Left f → pure (Left f)
    Right (owned, ident) → do
      charged ← withAdmission svc (\a → A.reserve A.Foreground [A.ControlCredit (jobCharge work)] a)
      case charged of
        Left r → pure (Left (mapRefusal r))
        Right grant → do
          let jid = stNextJob s
              job = Job (case owned of Nothing → Nothing; Just n → n `seq` Just n) ident cls work JQueued False grant Nothing 0 False False (jobCharge work)
          queueChanged svc
          writeTVar (svState svc) s
            { stNextJob = jid + 1
            , stJobs = Map.insert jid job (stJobs s)
            , stQueue = Map.insertWith (flip (<>)) cls (Seq.singleton jid) (stQueue s)
            , stMutation = if workMutates work then Just jid else stMutation s
            }
          pure (Right (Ticket (svId svc) jid))

submitOpen ∷ StorageService → WorkClass → OpenSpec → IO (Either StorageFailure Ticket)
submitOpen svc cls spec
  | BS.null dir || BS.length dir > maxDirectoryBytes || BS.elem 0 dir = pure (Left (InvalidRequest DirectoryInvalid))
  -- THE SERVICE RETAINS ITS OWN COPY: a 'ByteString' is a view, and a four-byte directory cut from a 16 MiB buffer keeps the
  -- whole buffer alive for as long as the job record exists (queued, running, finished and untaken), at the price of one
  -- record. The validated directory is copied (and so bounded by 'maxDirectoryBytes') before anything stores it.
  | otherwise = let own = spec {osDirectory = BS.copy dir} in own `seq` atomically (admitJob svc (Left (osIdentity own)) cls (WOpen own))
  where
    dir = osDirectory spec

-- | Queue a read of @count@ contiguous pages (1 to 256) from @start@. The range
-- is validated against the request's configuration before anything is queued.
submitRead ∷ StorageService → Backing → WorkClass → StoreConfig → PageNo → Int → ReadMode → IO (Either StorageFailure Ticket)
submitRead svc b cls cfg start@(PageNo n) count mode
  | count < 1 = pure (Left (InvalidRequest EmptyRequest))
  | count > maxIoPages = pure (Left (InvalidRequest (TooManyPages count)))
  | Left e ← pageFileOffset cfg start = pure (Left (InvalidRequest (PageOutsideFile start e)))
  | Left e ← pageFileOffset cfg lastPage = pure (Left (InvalidRequest (PageOutsideFile lastPage e)))
  | otherwise = atomically $ do
      refused ← capRefusal svc b cfg
      case refused of
        Just f → pure (Left f)
        Nothing → admitJob svc (Right b) cls (WRead (ReadSpec cfg start count mode))
  where
    lastPage = PageNo (n + fromIntegral count - 1)

-- | Queue a transaction's staged pages. Writes are explicit work.
submitWrite ∷ StorageService → Backing → StagedWrite → IO (Either StorageFailure Ticket)
submitWrite svc b w
  | ForeignBacking ← resolveBacking svc b = pure (Left ForeignHandle)
  | OwnBacking _ bident ← resolveBacking svc b, swIdentity w /= bident = pure (Left (InvalidRequest IdentityMismatch))
  | length (swPages w) > maxIoPages = pure (Left (InvalidRequest (TooManyPages (length (swPages w)))))
  | otherwise = case firstBad of
      Just f → pure (Left f)
      Nothing → atomically $ do
        refused ← capRefusal svc b (swConfig w)
        grown ← growthBlocks svc b
        case (refused, grown) of
          (Just f, _) → pure (Left f)
          (_, Just f) → pure (Left f)
          _ → admitJob svc (Right b) ExplicitWork (WWrite w)
  where
    firstBad = foldr pick Nothing (checkPages (swConfig w) (swPages w))
    pick x acc = maybe acc Just x

-- | The page-level validation of a write, before any I/O: every page is exactly
-- one page long, inside the file, and named once.
checkPages ∷ StoreConfig → [(PageNo, ByteString)] → [Maybe StorageFailure]
checkPages cfg ps = go Set.empty ps
  where
    go _ [] = []
    go seen ((p, bytes) : rest) =
      let bad
            | BS.length bytes /= pageSize = Just (InvalidRequest (PageWrongSize p (BS.length bytes)))
            | Left e ← pageFileOffset cfg p = Just (InvalidRequest (PageOutsideFile p e))
            | p `Set.member` seen = Just (InvalidRequest (DuplicatePage p))
            | otherwise = Nothing
       in bad : go (Set.insert p seen) rest

-- | A request may not name an allowance the backing has not reserved and
-- committed (a prepared growth is not capacity), nor usable pages beyond the payload the backing holds. THE ONE PLACE a
-- request is validated against its backing.
capRefusal ∷ StorageService → Backing → StoreConfig → STM (Maybe StorageFailure)
capRefusal svc b cfg = do
  s ← readTVar (svState svc)
  pure $ case lookBacking svc b s of
    Left f → Just f
    Right (_, _, e)
      | cfgAllowanceBytes cfg > eCap e → Just (InvalidRequest (BeyondCommittedCap (cfgAllowanceBytes cfg) (eCap e)))
      -- THE BACKING'S OWN FIGURES ARE THE AUTHORITY, never the caller's configuration: a configuration with the same
      -- allowance and a SMALLER overhead has more usable pages than the file holds, and a write to one of them would
      -- extend the file past its payload and allocate beyond the cap. The request's usable range must lie inside the
      -- payload the backing was opened with. (A growth cannot make the overheads differ: 'growConfig' keeps the
      -- configuration's overhead, and the backing sizes every growth from the overhead it was opened with.)
      | requestPayload > backingPayload → Just (InvalidRequest (PayloadBeyondBacking requestPayload backingPayload))
      | otherwise → Nothing
      where
        requestPayload = payloadOf (cfgAllowanceBytes cfg) (cfgOverheadBytes cfg)
        backingPayload = payloadOf (eCap e) (eOverheadModel e)

growthBlocks ∷ StorageService → Backing → STM (Maybe StorageFailure)
growthBlocks svc b = do
  s ← readTVar (svState svc)
  pure $ case lookBacking svc b s of
    Right (_, _, e) | GIdle ← eGrowth e → Nothing
    Right _ → Just (BusyNow GrowthActive)
    Left _ → Nothing

-- | Queue the execution of a growth to a larger allowance. The size rules were
-- decided by the model (@proposeGrowth@); the backend re-checks what it owns: the
-- base is the committed allowance, the target is larger, no growth is prepared and
-- no earlier extra reservation is still unreleased.
submitGrowth ∷ StorageService → Backing → Word64 → Word64 → IO (Either StorageFailure Ticket)
submitGrowth svc b from to
  | to < from = pure (Left (InvalidRequest (GrowthNotIncreasing from to)))
  | otherwise = atomically $ do
      s ← readTVar (svState svc)
      case lookBacking svc b s of
        Left f → pure (Left f)
        Right (bid, _, e)
          | from /= eCap e → pure (Left (InvalidRequest (GrowthStaleBase from (eCap e))))
          | Just bad ← growthSizeError e to → pure (Left (InvalidRequest bad))
          -- an equal size is an idempotent no-op: it needs no reservation, so nothing blocks it
          | from == to → admitJob svc (Right b) MaintenanceWork (WGrow (GrowSpec from to))
          | Just p ← ePending e → pure (Left (ReservationFailed (PendingReservationBlocks p)))
          | GIdle ← eGrowth e → do
              t ← admitJob svc (Right b) MaintenanceWork (WGrow (GrowSpec from to))
              -- the slot moves in the transaction that admits the job, never after it
              when (either (const False) (const True) t) (setSlot svc bid GRunning)
              pure t
          | otherwise → pure (Left (BusyNow GrowthActive))

-- | The size rules at this boundary, the model's own (@proposeGrowth@) re-applied to the number
-- this backend is about to reserve: the minimum, the 1 MiB grid and the native offset limit.
growthSizeError ∷ Entry → Word64 → Maybe InvalidWhy
growthSizeError e to
  | to < minAllowanceBytes = Just (AllowanceInvalid (AllowanceBelowMinimum (toInteger to)))
  | to `mod` allowanceUnitBytes /= 0 = Just (AllowanceInvalid (AllowanceNotAligned (toInteger to)))
  | to > eOffsetLimit e = Just (AllowanceInvalid (AllowanceBeyondOffsetLimit (toInteger to) (toInteger (eOffsetLimit e))))
  | otherwise = Nothing

-- | What a backing holds of its volume: the length of its file and any extra reservation still pending. The
-- volume's reserved figure is the sum of these over its backings, and a close gives back exactly this.
backingContribution ∷ Entry → Word64
backingContribution e = eReserved e + fromMaybe 0 (ePending e)

-- | THE PAYLOAD RULE, in one place (round 7). An arena's file holds the model's usable pages and nothing else:
-- @payload = usable pages x page@, with @usable pages = (allowance - overhead) / page@, which is the model's own
-- @cfgUsablePages@ (the same expression, on the same page grid; a test asserts the two agree). The platform's own overhead
-- (an extent block, a rounding) must fit in what the allowance leaves, 'budgetOf': allocated bytes <= the allowance, always.
-- No page the model can produce lies beyond the payload: the model hands out page @n@ only when @n < usable pages@
-- (@pageFileOffset@), so its end is @(n + 1) * page <= usable pages * page = payload@. A write below the payload never
-- extends the file; a page in the tail between the payload and the allowance is refused before any native call.
payloadOf ∷ Word64 → Word64 → Word64
payloadOf allowance overhead = ((allowance - overhead) `div` pageW) * pageW
  where pageW = fromIntegral pageSize

-- | What an allowance leaves for the platform's own overhead: the allowance less its payload.
budgetOf ∷ Word64 → Word64 → Word64
budgetOf allowance overhead = allowance - payloadOf allowance overhead

setSlot ∷ StorageService → Word64 → GrowthSlot → STM ()
setSlot svc bid slot = modifyTVar' (svState svc) (\s → s {stBackings = Map.adjust (\x → x {eGrowth = slot}) bid (stBackings s)})

-- | Queue the release of a prepared growth that will not be committed. Accepting it revokes the
-- commit authority in the same transaction.
submitAbandon ∷ StorageService → Backing → PreparedGrowth → IO (Either StorageFailure Ticket)
submitAbandon svc b p = atomically $ do
  s ← readTVar (svState svc)
  case lookBacking svc b s of
    Left f → pure (Left f)
    Right _ | not (ownsPrepared svc p) → pure (Left ForeignHandle)
    Right (bid, _, e)
      | GPrepared q ← eGrowth e, q == p → do
          t ← admitJob svc (Right b) MaintenanceWork (WRelease (pgFrom p) (pgTo p) (Just p))
          when (either (const False) (const True) t) (setSlot svc bid (GReleasing (Just p)))
          pure t
      | otherwise → pure (Left (InvalidRequest NoPreparedGrowth))

-- | Queue another attempt to release an extra reservation a failed release left
-- pending.
submitReleasePending ∷ StorageService → Backing → IO (Either StorageFailure Ticket)
submitReleasePending svc b = atomically $ do
  s ← readTVar (svState svc)
  case lookBacking svc b s of
    Left f → pure (Left f)
    Right (bid, _, e)
      | Just extra ← ePending e, GIdle ← eGrowth e → do
          t ← admitJob svc (Right b) MaintenanceWork (WRelease (eCap e) (eCap e + extra) Nothing)
          when (either (const False) (const True) t) (setSlot svc bid (GReleasing Nothing))
          pure t
      | Just _ ← ePending e → pure (Left (BusyNow GrowthActive))
      | otherwise → pure (Left (InvalidRequest NoPreparedGrowth))

-- | The owner's commit of a prepared growth, after the model committed its own:
-- only now is the larger allowance spendable by this backend. The token must be the one this
-- service's current preparation made.
commitBackingGrowth ∷ StorageService → Backing → PreparedGrowth → IO (Either StorageFailure ())
commitBackingGrowth svc b p = atomically (commitBackingGrowthSTM svc b p)

-- | 'commitBackingGrowth' as the transaction it is, for the ONE caller that must commit the backend's
-- cap in the same transaction as the store's cap and the creator's result: the terrain owner's
-- publication decision (#665, requirement 9). It runs only inside that decision; every other caller
-- uses 'commitBackingGrowth'. The body is unchanged: it was the body of 'commitBackingGrowth'.
commitBackingGrowthSTM ∷ StorageService → Backing → PreparedGrowth → STM (Either StorageFailure ())
commitBackingGrowthSTM svc b p = do
  s ← readTVar (svState svc)
  case lookBacking svc b s of
    Left f → pure (Left f)
    Right _ | not (ownsPrepared svc p) → pure (Left ForeignHandle)
    Right (bid, _, e)
      | ePhase e /= EOpen → pure (Left BackingClosed)
      | GPrepared q ← eGrowth e, q == p → do
          writeTVar (svState svc) s {stBackings = Map.insert bid e {eCap = pgTo p, eGrowth = GIdle} (stBackings s)}
          pure (Right ())
      | otherwise → pure (Left (InvalidRequest NoPreparedGrowth))

-- ---------------------------------------------------------------------------
-- Tickets

lookupTicket ∷ StorageService → Ticket → St → Maybe (Word64, Job)
lookupTicket svc t s = do
  jid ← resolveTicket svc t
  (,) jid <$> Map.lookup jid (stJobs s)

-- | Wait until the job has finished (an outcome exists). A ticket that names no
-- job (already taken, discarded or foreign) is finished.
awaitTicket ∷ StorageService → Ticket → STM ()
awaitTicket svc t = do
  s ← readTVar (svState svc)
  case lookupTicket svc t s of
    Nothing → pure ()
    Just (_, j) → case jPhase j of
      JDone _ → pure ()
      _ → retry

-- | Whether a job has finished, without waiting.
pollTicket ∷ StorageService → Ticket → STM Bool
pollTicket svc t = (awaitTicket svc t >> pure True) `orElse` pure False

-- | Run a body over a finished outcome while the service still holds its
-- accounting: a read's bytes stay charged until the body returns, and the record
-- is retired on every exit of the body. The outcome of a ticket that is not
-- finished, was taken, was discarded or is foreign is 'Nothing'.
withOutcome ∷ ∀ a. StorageService → Ticket → (Outcome → IO a) → IO (Maybe a)
withOutcome svc t body = mask $ \restore → do
  taken ← atomically $ do
    s ← readTVar (svState svc)
    case lookupTicket svc t s of
      Just (jid, j) | JDone o ← jPhase j, not (closingBacking s (jBacking j)) → do
        modifyTVar' (svState svc) $ \st →
          st
            { stJobs = Map.adjust (\x → x {jBorrowed = jBorrowed x + 1}) jid (stJobs st)
            , stBackings = adjustBorrow (jBacking j) 1 (stBackings st)
            }
        pure (Just (jid, o))
      _ → pure Nothing
  case taken of
    Nothing → pure Nothing
    Just (jid, o) → do
      -- the borrow was committed above and is released below, both masked: nothing is committed inside this
      -- unmasked region, and an exception delivered anywhere in it (after the body returned too) is caught here, so
      -- the borrow is always released and the delivery counted as failed (the caller sees the exception)
      r ← tryWithContext (restore (body o))
      -- A DELIVERY HAS THREE ENDS. Delivered: the callback returned, the caller owns what the outcome carries (a
      -- token, an opened backing) and the record is retired. Failed: the callback raised or was cancelled and no
      -- borrower received it: nobody owns it, and it goes through the ONE disposal. Undelivered is the discard.
      toClose ← atomically $ do
        modifyTVar' (svState svc) $ \st →
          st
            { stJobs = Map.adjust (\x → x {jBorrowed = jBorrowed x - 1, jDelivered = jDelivered x || either (const False) (const True) r}) jid (stJobs st)
            , stBackings = adjustBorrow (backingOfJob st jid) (-1) (stBackings st)
            }
        finishDelivery svc jid
      case r ∷ Either (ExceptionWithContext SomeException) a of
        Right x → pure (Just x)
        Left e → do
          -- an opened backing nobody can name is closed with its failure kept; the callback's own exception is the
          -- one propagated (a cancellation that reached that close's diagnostics is subsumed by it)
          forM_ toClose (closeUnwaited svc)
          rethrowIO e
  where
    backingOfJob st jid = Map.lookup jid (stJobs st) >>= jBacking
    -- a backing that is closing takes no new borrower: its records are retired by the close, and a caller taking outcomes
    -- must not be able to hold the close open
    closingBacking s mb = case mb >>= \bid → Map.lookup bid (stBackings s) of
      Just e → ePhase e /= EOpen
      Nothing → False

-- | The end of a borrow: once nobody borrows, a delivered outcome is retired (its owner took it) and an outcome no
-- borrower received goes through the one disposal.
finishDelivery ∷ StorageService → Word64 → STM (Maybe Word64)
finishDelivery svc jid = do
  s ← readTVar (svState svc)
  case Map.lookup jid (stJobs s) of
    Just j | JDone _ ← jPhase j, jBorrowed j == 0 →
      if jDelivered j then retireJob svc jid >> pure Nothing else disposeUndelivered svc jid
    _ → pure Nothing

adjustBorrow ∷ Maybe Word64 → Int → Map Word64 Entry → Map Word64 Entry
adjustBorrow Nothing _ m = m
adjustBorrow (Just bid) d m = Map.adjust (\e → e {eBorrows = eBorrows e + d}) bid m

-- | Give up a job's outcome. A finished job is retired (its record and bytes
-- released, and an opened backing it never delivered is closed). A queued job is
-- cancelled. A running job is asked to stop and retired when it ends.
discardTicket ∷ StorageService → Ticket → IO ()
discardTicket svc t = mask_ $ do
  -- masked end to end: the transaction that retires the record and names the backing nobody can name is followed by
  -- the close of that backing with no unmasked point between the effect and its record
  toClose ← atomically $ do
    s ← readTVar (svState svc)
    case lookupTicket svc t s of
      Nothing → pure Nothing
      Just (jid, j) → case jPhase j of
        JDone _ | jBorrowed j == 0 → disposeUndelivered svc jid
        JDone _ → pure Nothing
        JQueued → withdrawQueued svc jid True >> pure Nothing
        JRunning → do
          -- the holder gives the outcome up: the job stops at its next safe point and is disposed of when it ends
          modifyTVar' (svState svc) (\st → st {stJobs = Map.adjust (\x → x {jCancel = True, jDiscard = True}) jid (stJobs st)})
          pure Nothing
  forM_ toClose (\b → closeUnwaited svc b >>= mapM_ rethrowIO)

data CancelResult
  = -- | A queued job was withdrawn and settled as cancelled.
    CancelledBeforeDispatch
  | -- | A running job will stop at its next safe point; nothing is released yet.
    CancelRequested
  | -- | The job had already finished: its outcome stands.
    CancelTooLate
  | CancelUnknown
  deriving stock (Eq, Show)

-- | Request a job's cancellation. It is a request: a running job keeps every
-- resource it uses until it has actually returned.
cancelTicket ∷ StorageService → Ticket → IO CancelResult
cancelTicket svc t = atomically $ do
  s ← readTVar (svState svc)
  case lookupTicket svc t s of
    Nothing → pure CancelUnknown
    Just (jid, j) → case jPhase j of
      JQueued → do
        withdrawQueued svc jid False
        pure CancelledBeforeDispatch
      JRunning → do
        modifyTVar' (svState svc) (\st → st {stJobs = Map.adjust (\x → x {jCancel = True}) jid (stJobs st)})
        pure CancelRequested
      JDone _ → pure CancelTooLate

-- | Record a job's outcome: its resources of the running phase end here (the
-- transfer's staging, the mutation slot), its result stays until retired.
finishJob ∷ StorageService → Word64 → Outcome → STM (Maybe Word64)
finishJob svc jid outcome0 = do
  -- a presecured open charge that no exit consumed is released with the job: never a leak
  releaseOpening svc jid
  -- THE SERVICE RETAINS ONLY EVALUATED VALUES: an outcome is stored after a total walk of it (below), so a thunk built
  -- from what the job held (a lazily appended tail holding the staged pages' bytes, for one) is gone before the record
  -- is
  let outcome = forceOutcome outcome0
  s ← readTVar (svState svc)
  case Map.lookup jid (stJobs s) of
    Nothing → pure Nothing
    Just j → do
      forM_ (jDispatch j) $ \g → if holdsResult outcome then releaseStaging svc g else releaseGrant svc g
      let linked = case outcome of Opened b _ → Just (madeBacking b); _ → jBacking j
          j' = j {jPhase = JDone outcome, jDispatch = if holdsResult outcome then jDispatch j else Nothing, jBacking = linked, jWork = scrubWork (jWork j)}
      writeTVar (svState svc) s
        { stJobs = Map.insert jid j' (stJobs s)
        , stRunning = if isRunningPhase (jPhase j) then stRunning s - 1 else stRunning s
        , stMutation = if stMutation s == Just jid then Nothing else stMutation s
        }
      -- a ticket discarded while the job ran: nobody will take the outcome, so it is retired here, and
      -- a backing it opened (which nobody can name) is for the worker to close
      if jDiscard j then disposeUndelivered svc jid else pure Nothing
  where
    isRunningPhase JRunning = True
    isRunningPhase _ = False
    holdsResult o = case o of Pages _ → True; _ → False

-- | A finished job keeps what it needs to be inspected, never the bytes the owner staged for it: the pages of a write are
-- the transaction's own, released by the owner when it has reported its outcomes, and a record that outlived that (an
-- outcome nobody has taken yet) must not keep them alive, nor a list that names them (256 cells and pairs are 12 KB a
-- job). The record keeps its shape (a write) and the charge it paid ('jCharge').
scrubWork ∷ Work → Work
scrubWork w = case w of
  WWrite sw → WWrite sw {swPages = []}
  _ → w

-- | The list with its whole spine evaluated (its elements are the caller's).
forceSpine ∷ [a] → [a]
forceSpine xs = foldr (\_ k → k) () xs `seq` xs

-- | An outcome, walked completely before it is retained. Which fields could hold a thunk, and what forces them: the
-- lists (the pages of a write's report, a read's pages, the cleanup notes) are walked to the end and each element
-- forced; a page result that is a failure is forced through its derived 'Show' (the failure types are strict records
-- whose only lazy places are the contents of a 'Maybe' and a 'String', which 'show' reaches); the other constructors'
-- fields are all strict scalars, byte strings and records of them.
forceOutcome ∷ Outcome → Outcome
forceOutcome o = walk o `seq` o
  where
    walk x = case x of
      Opened b r → b `seq` r `seq` ()
      Pages ps → foldr (\(p, b) k → p `seq` b `seq` k) () ps
      Written w → wrTxn w `seq` foldr (\(p, r) k → p `seq` result r `seq` k) () (wrPages w)
      GrowthPrepared p r → p `seq` r `seq` ()
      GrowthNoChange → ()
      Released → ()
      Failed f ns → failure f `seq` notes ns
      Cancelled ns → notes ns
    result r = case r of
      WriteFailedAt f → failure f
      _ → r `seq` ()
    failure f = length (show f) `seq` ()
    notes = foldr (\n k → n `seq` k) ()

-- | Retire a finished job: its record's charge and its result's bytes are
-- released and it leaves the table. A job still borrowed or not finished stays.
retireJob ∷ StorageService → Word64 → STM ()
retireJob svc jid = do
  s ← readTVar (svState svc)
  case Map.lookup jid (stJobs s) of
    Just j | JDone _ ← jPhase j, jBorrowed j == 0 → do
      forM_ (jDispatch j) (releaseGrant svc)
      releaseGrant svc (jControl j)
      modifyTVar' (svState svc) (\st → st {stJobs = Map.delete jid (stJobs st)})
    _ → pure ()

-- ---------------------------------------------------------------------------
-- Scheduling and the workers

-- | The classes in the order they are offered, by the fairness counters.
offerOrder ∷ St → [WorkClass]
offerOrder s
  | waiting MaintenanceWork && fMaint (stFair s) >= fairMaintenance = [MaintenanceWork, ExplicitWork, CameraWork]
  | waiting CameraWork && fCamera (stFair s) >= fairCamera = [CameraWork, ExplicitWork, MaintenanceWork]
  | otherwise = [ExplicitWork, MaintenanceWork, CameraWork]
  where
    waiting c = maybe False (not . Seq.null) (Map.lookup c (stQueue s))

-- | What a dispatched job is charged beyond its record: a read's transfer buffer
-- (staging, camera work limited to the unprotected share) and its result copy
-- (cache, pinned until retired). Nothing else is charged at dispatch.
dispatchCredits ∷ Job → Maybe (A.Class, [A.Credit])
dispatchCredits j = case jWork j of
  WRead (ReadSpec _ _ n _) →
    let cls = if jClass j == CameraWork then A.Camera else A.Foreground
     in Just (cls, [A.StagingCredit (transferBufferBytes n), A.CacheCredit (siArena (jIdent j)) (fromIntegral n * resultPageBytes) A.Backed True])
  _ → Nothing

-- | The reservation that funds a dispatch charge now, and the admission after it.
-- The service never evicts what another consumer caches: a dispatch that would
-- need that is not funded until the owner has released (dropped) enough, and the
-- reservation made for it is discarded.
fundDispatch ∷ (A.Class, [A.Credit]) → A.Admission → Maybe (A.Grant, A.Admission)
fundDispatch (cls, credits) a = case A.reserve cls credits a of
  Right (g, a') | null (A.grantEvicted g) → Just (g, a')
  _ → Nothing

-- | What one scheduling pass came to.
data Pass
  = -- | A job taken: it is running.
    Dispatched !Word64
  | -- | Nothing queued can run now: the count of queue changes as the pass saw it, and the dispatch charges of the
    -- queued jobs it could not fund, fully evaluated, so that neither holds anything of the state it was read from.
    Idle !Word64 ![(A.Class, [A.Credit])]

-- | Take the next dispatchable job: the first queued job, in the offered order,
-- whose dispatch charge is funded. A job that cannot be funded now stays queued
-- and a later one may run; none waits on a job that waits on it. It never
-- waits: 'awaitDispatch' does.
dispatchNext ∷ StorageService → STM Pass
dispatchNext svc = do
  s ← readTVar (svState svc)
  a ← readTVar (svAdmission svc)
  let candidates = [(c, jid) | c ← offerOrder s, jid ← toList (Map.findWithDefault Seq.empty c (stQueue s))]
      try' [] = Nothing
      try' ((c, jid) : rest) = case Map.lookup jid (stJobs s) of
        Nothing → try' rest
        Just j → case dispatchCredits j of
          Nothing → Just (c, jid, Nothing, a)
          Just charge → case fundDispatch charge a of
            Just (g, a') → Just (c, jid, Just g, a')
            Nothing → try' rest
  case try' candidates of
    Nothing → do
      seen ← readTVar (svQueueTurn svc)
      let unfunded = [charge | (_, jid) ← candidates, Just j ← [Map.lookup jid (stJobs s)], Just charge ← [dispatchCredits j]]
          evaluated = foldr (\(cls, credits) k → cls `seq` foldr seq k credits) () unfunded
      evaluated `seq` pure (Idle seen unfunded)
    Just (c, jid, grant, a') → do
      queueChanged svc
      writeTVar (svAdmission svc) a'
      let advance (Fair m cm) = case c of
            ExplicitWork → Fair (m + bump MaintenanceWork) (cm + bump CameraWork)
            MaintenanceWork → Fair 0 (cm + bump CameraWork)
            CameraWork → Fair m 0
          bump k = if maybe False (not . Seq.null) (Map.lookup k (stQueue s)) then 1 else 0
      writeTVar (svState svc) s
        { stQueue = Map.adjust (Seq.filter (/= jid)) c (stQueue s)
        , stJobs = Map.adjust (\j → j {jPhase = JRunning, jDispatch = grant}) jid (stJobs s)
        , stRunning = stRunning s + 1
        , stFair = advance (stFair s)
        }
      pure (Dispatched jid)

-- | Wait until a pass that found nothing may be stale: the queue has changed
-- since it, or one of the charges it could not fund can be funded now, by
-- whoever released shared credit. A queued job that leaves changes the queue, so
-- no charge is watched for a job that has gone. With no unfunded charge the
-- admission is not read at all, so only the queue wakes the worker and it holds
-- nothing of the admission either.
awaitDispatch ∷ StorageService → Word64 → [(A.Class, [A.Credit])] → STM ()
awaitDispatch svc seen unfunded = do
  turn ← readTVar (svQueueTurn svc)
  when (turn == seen) $
    if null unfunded
      then retry
      else readTVar (svAdmission svc) >>= \a → check (any (\charge → isJust (fundDispatch charge a)) unfunded)

-- | The worker. The cooperative stop its token carries is the ONLY normal way out; every other way out (an exception
-- out of the dispatch wait, a cancellation or a defect out of a job, a remembered cancellation delivered after a job
-- that had finished) runs the one 'stopService' first, recording the exception as the reason, and then propagates.
-- What the loop cannot see (a cancellation before its mask, a return through the stop token while admission is open)
-- is the worker's guard's ('workerDef'): admission never stays open over a worker that is gone.
workerLoop ∷ StorageService → StopToken → IO ()
workerLoop svc token = mask_ $ do
  r ← tryWithContext loop ∷ IO (Either (ExceptionWithContext SomeException) ())
  case r of
    Right () → pure ()
    Left ewc@(ExceptionWithContext _ e) → do
      atomically (stopService svc ("a storage worker ended: " <> T.take 256 (T.pack (show e))))
      rethrowIO ewc
  where
    -- THE DISPATCH IS MASKED, with no unmasked region around it. Under 'mask', 'atomically' is interruptible exactly
    -- while it is blocked in a retry (the wait for work or for the stop, a transaction of its own after a pass that
    -- found nothing) and at no other point, so the wait can still be cancelled, and a transaction that committed (the job is running, 'stRunning' counted) is always followed by
    -- 'runJob': an unmasked region around it would let a cancellation land between the commit and the run, leaving a
    -- job running for ever with no worker, a close waiting on it and the service's end hanging.
    loop =
      atomically (dispatchNext svc) >>= \case
        Dispatched jid → runJob svc jid >> loop
        Idle seen unfunded → do
          again ← atomically ((awaitDispatch svc seen unfunded >> pure True) `orElse` (awaitStopRequest token >> pure False))
          when again loop

-- | Run one dispatched job and record its outcome. A defect (an exception that is
-- not an expected storage result) is recorded, completes the job as a host
-- failure, stops the service and ends the worker with it: it is never reported
-- as an ordinary failure.
runJob ∷ StorageService → Word64 → IO ()
runJob svc jid = do
  job ← atomically (Map.lookup jid . stJobs <$> readTVar (svState svc))
  case job of
    Nothing → pure ()
    Just j → do
      r ← tryWithContext (execute svc jid j)
      case r ∷ Either (ExceptionWithContext SomeException) Outcome of
        Right outcome → do
          toClose ← atomically (finishJob svc jid outcome)
          -- a close nobody waits for: its failure has a keeper, its cancellation is remembered
          lateClose ← maybe (pure Nothing) (closeUnwaited svc) toClose
          -- the job is finished; only now the diagnostic. A cancellation that arrives at the log is delivered
          -- after it, with the close's: the worker ends with it (the one stop of 'workerLoop' runs)
          lateLog ← case outcome of
            Opened b rv → quietly (logInfo (svLogger svc) component "Backing opened" [("backing", T.pack (show b)), ("allocated", T.pack (show (rsAllocated rv)))])
            _ → pure Nothing
          forM_ (firstLate [lateClose, lateLog]) rethrowIO
        Left ewc@(ExceptionWithContext ctx e) → do
          -- the defect keeps its context (the cleanup failures of every scope it crossed) all the way to the
          -- worker's completion, and the job's outcome names them
          let cleanup = map (T.pack . displayCleanupFailure) (cleanupFailuresInContext ctx)
              why = T.intercalate "; " (T.pack (show e) : map ("cleanup: " <>) cleanup)
          -- the bookkeeping first (the job finishes, its record and charge are released, the service stops), the
          -- diagnostic after it: nothing a log does can leave the job running. A cancellation that arrives at the
          -- log is dropped with the entry, because the worker ends with the defect either way
          -- (the outcome's text is bounded: what is retained is charged and measured at its largest)
          -- the bounded text is a COPY, evaluated before it is stored: a lazy slice would retain the whole text
          let bounded = T.copy (T.take maxHostFailureChars why)
          bounded `seq` atomically (do
            void (finishJob svc jid (Failed (HostFailure bounded) []))
            modifyTVar' (svState svc) (\s → s {stDefect = Just bounded})
            stopService svc (T.take 256 why))
          _ ← quietly (logError (svLogger svc) component "Storage worker defect" [("defect", why)])
          rethrowIO ewc

-- | The most characters of a defect's text a job's outcome and the service's record retain.
maxHostFailureChars ∷ Int
maxHostFailureChars = 256

cancelled ∷ StorageService → Word64 → IO Bool
cancelled svc jid = atomically (maybe False jCancel . Map.lookup jid . stJobs <$> readTVar (svState svc))

execute ∷ StorageService → Word64 → Job → IO Outcome
execute svc jid j = case jWork j of
  WOpen spec → execOpen svc jid spec
  WRead spec → execRead svc jid j spec
  WWrite w → execWrite svc jid j w
  WGrow (GrowSpec from to) → execGrow svc jid j from to
  WRelease from to _ → execRelease svc j from to

entryOf ∷ StorageService → Maybe Word64 → STM (Maybe (Word64, Entry))
entryOf svc mb = case mb of
  Nothing → pure Nothing
  Just bid → fmap ((,) bid) . Map.lookup bid . stBackings <$> readTVar (svState svc)

-- ---------------------------------------------------------------------------
-- Reads and writes

execRead ∷ StorageService → Word64 → Job → ReadSpec → IO Outcome
execRead svc jid j (ReadSpec cfg (PageNo first) count mode) = do
  me ← atomically (entryOf svc (jBacking j))
  case me of
    Nothing → pure (Failed BackingClosed [])
    Just (_, e) → do
      let seam = svSeam svc
          ident = jIdent j
      buf ← BSI.mallocByteString (count * pageSize)
      withForeignPtr buf $ \base → go seam e ident base (0 ∷ Int) []
  where
    go seam e ident base i acc
      | i >= count = pure (Pages (reverse acc))
      | otherwise = do
          stop ← cancelled svc jid
          if stop
            then pure (Cancelled [])
            else do
              let page = PageNo (first + fromIntegral i)
              case pageFileOffset cfg page of
                Left off → pure (Failed (InvalidRequest (PageOutsideFile page off)) [])
                Right off → do
                  r ← readFully seam (base `plusPtr` (i * pageSize)) pageSize off (eFd e)
                  case r of
                    Left (ReadFailed f) → pure (Failed (StorageIo f {ioPage = Just page}) [])
                    Left (ReadEnded got want) → pure (Failed (StorageIntegrity (PageTruncated page off got want)) [])
                    Right () → do
                      bytes ← BS.packCStringLen (castPtr (base `plusPtr` (i * pageSize)), pageSize)
                      case mode of
                        ReadProbe → go seam e ident base (i + 1) ((page, bytes) : acc)
                        -- the check keeps none of the page's entries, so a worker needs no more than the buffer it was charged for
                        ReadValidated → case checkPage ident (cfgTotalPages cfg) page bytes of
                          Left err → pure (Failed (StorageIntegrity (PageInvalid page off err)) [])
                          Right _ → go seam e ident base (i + 1) ((page, bytes) : acc)
execWrite ∷ StorageService → Word64 → Job → StagedWrite → IO Outcome
execWrite svc jid j w = do
  me ← atomically (entryOf svc (jBacking j))
  case me of
    Nothing → pure (Written (WriteReport (swTxn w) [(p, WriteFailedAt BackingClosed) | (p, _) ← swPages w]))
    Just (_, e) → do
      results ← go e (swPages w) []
      -- built completely: the report holds results and never the pages it was made from
      evaluated ← evaluate (forceSpine results)
      pure (Written (WriteReport (swTxn w) evaluated))
  where
    go _ [] acc = pure (reverse acc)
    go e ((p, bytes) : rest) acc = do
      stop ← cancelled svc jid
      failedAlready ← pure (any (\(_, r) → r /= Wrote) acc)
      if stop || failedAlready
        then pure (reverse acc <> [(q, NotAttempted) | (q, _) ← (p, bytes) : rest])
        else case pageFileOffset (swConfig w) p of
          Left off → pure (reverse acc <> [(p, WriteFailedAt (InvalidRequest (PageOutsideFile p off)))] <> [(q, NotAttempted) | (q, _) ← rest])
          Right off → do
            r ← BSU.unsafeUseAsCStringLen bytes $ \(ptr, len) → writeFully (svSeam svc) (castPtr ptr) len off (eFd e)
            case r of
              Right () → go e rest ((p, Wrote) : acc)
              Left f → pure (reverse acc <> [(p, WriteFailedAt (StorageIo f {ioPage = Just p}))] <> [(q, NotAttempted) | (q, _) ← rest])

-- ---------------------------------------------------------------------------
-- Opening

-- | Run an action holding the volume's coordination: no other reservation on the
-- same volume runs while it does, so two arenas cannot spend the same observed
-- headroom. Waiting for it is uninterruptible by design: the holder is another
-- worker's native reservation, which cannot wait for this one.
withVolume ∷ StorageService → Word64 → IO a → IO a
withVolume svc dev act =
  seamBefore (svSeam svc) (OpVolumeWait dev) *> bracket_ (uninterruptibleMask_ (atomically acquire)) (atomically release) act
  where
    acquire = do
      s ← readTVar (svState svc)
      check (not (Set.member dev (stBusyVolumes s)))
      writeTVar (svState svc) s {stBusyVolumes = Set.insert dev (stBusyVolumes s)}
    release = modifyTVar' (svState svc) (\s → s {stBusyVolumes = Set.delete dev (stBusyVolumes s)})

-- | A cleanup step of an open that failed while an exception unwound it.
data OpenCleanupFailed = OpenCleanupFailed !IoOp !Errno
  deriving stock (Show)

instance Exception OpenCleanupFailed

data OpenStop = OpenCancelled | OpenFailed !StorageFailure

-- | Open a backing. From the moment the file exists until the backing table owns the descriptor
-- (the one transaction that registers it), THIS function owns it, on every exit: a typed failure
-- unwinds explicitly, and an exception (from any native step, the seam included) closes it too,
-- keeping the cleanup failures beside the primary exception.
--
-- THE CHARGE IS SECURED FIRST (round 8): the backing record's control grant is taken before anything is created or allocated
-- ('stOpening'), so a control account under pressure refuses the open before it touches the platform, and so that a failure
-- AFTER the allocation always has the charge a HELD record needs. It is carried through every exit: registered, it is the
-- entry's grant; a clean unwind releases it; a held unwind (the one classified close says the reservation may still be held) moves
-- it, with the volume and the bytes the file may occupy (the larger of the allowance asked and what was observed), to a held record
-- that lives to the service's end.
execOpen ∷ StorageService → Word64 → OpenSpec → IO Outcome
execOpen svc jid spec = do
  stop0 ← cancelled svc jid
  if stop0 then pure (Cancelled []) else do
    secured ← atomically secureOpening
    case secured of
      Left f → pure (Failed f [])
      Right () → do
        unique ← atomically (stateTVar (svNames svc) (\n → (n, n + 1)))
        -- the descriptor and its name are owned the instant the native create succeeds: 'createPrivate' records them in
        -- this reference BEFORE the seam's after-hook runs, so the handler below finds them whatever the hook did
        created ← newIORef Nothing
        owned ← newIORef (0 ∷ Int)
        -- what the open knows of the allocation: the volume, whether a reservation was attempted, the bytes observed
        -- the recorder of the allocations the platform reports for this file during this open (see 'Seen')
        seen ← newSeen
        info ← newIORef (OpenInfo 0 False)
        r ← tryWithContext $ do
          made ← createPrivate seam (osDirectory spec) unique (\c → writeIORef created (Just c) >> atomically (nameOpeningFd c))
          case made of
            Left f → pure (Failed (StorageIo f) [])
            Right c → afterCreate c owned info seen
        case r of
          Right o → do
            -- whatever the exits above did not consume (no descriptor was ever made, a cancellation before the create) is released
            atomically (releaseOpening svc jid)
            pure o
          Left ewc → do
            state ← readIORef owned
            mc ← readIORef created
            -- an exception: the descriptor is closed here unless the table already owns it; the name is
            -- unlinked again if it still exists (a second unlink finding none is not a failure)
            -- 0: still ours; 1: the table owns it; 2: its close was already attempted (never repeated)
            notes ← case mc of
              Just c | state == 0 → unwind owned info seen c True
              _ → pure []
            atomically (releaseOpening svc jid)
            evidence ← sequence [(,) "open cleanup" <$> evidenceOf (OpenCleanupFailed op e) | CleanupNote op e ← notes, e /= Errno 2]
            final ← composeCleanup (Just ewc) evidence
            rethrowIO (fromMaybe ewc final)
  where
    seam = svSeam svc
    cfg = osConfig spec
    allowance = cfgAllowanceBytes cfg
    secureOpening = do
      s ← readTVar (svState svc)
      if stPhase s /= Running
        then pure (Left ServiceStopped)
        else do
          charged ← withAdmission svc (\a → A.reserve A.Foreground [A.ControlCredit backingRecordBytes] a)
          case charged of
            Left r → pure (Left (mapRefusal r))
            Right g → do
              modifyTVar' (svState svc) (\t → t {stOpening = Map.insert jid (OpenRec g Nothing) (stOpening t)})
              pure (Right ())
    nameOpeningFd c = modifyTVar' (svState svc) (\t → t {stOpening = Map.adjust (\(OpenRec g _) → OpenRec g (Just (crFd c))) jid (stOpening t)})
    -- every failure after the file exists makes the ONE classified close (which releases everything the descriptor obtained,
    -- unless the platform has not established that) and keeps what the cleanup could not do
    -- the cleanup steps run independently: each is attempted whatever the other does, an exception from one is a
    -- cleanup failure (errno -1) and never prevents the other, and the close is attempted exactly once
    unwind owned info seen c named = do
      notes1 ← if named then step IoUnlink (retryUnlink c) else pure []
      -- recorded BEFORE the close is attempted, so an exception from it can never lead to a second close
      -- THE COUNTED FIGURE COVERS WHAT WAS OBSERVED: once a reservation was attempted, a fresh report of the descriptor's allocation (while it is
      -- still open) joins what the steps observed, so a held record counts at least what the file is known to hold
      inf0 ← readIORef info
      case inf0 of
        OpenInfo _ True → void (observedAllocationFd svc seen (crFd c))
        _ → pure ()
      writeIORef owned 2
      co ← classifiedClose svc (crFd c)
      l ← case clThrown co of
        Just t → quietly (logWarning (svLogger svc) component "Open cleanup step raised" [("exception", t)])
        Nothing → pure Nothing
      let notes2 = [CleanupNote IoClose e | Just e ← [clErr co]] <> [CleanupNote IoClose (Errno (-1)) | Just _ ← [clThrown co]] <> [CleanupNote IoClose (Errno (-1)) | Just _ ← [l]]
      inf ← readIORef info
      high ← readSeen seen
      atomically (settleUnwound co c inf high)
      pure (notes1 <> notes2)
    -- the presecured charge after the close: released (the allocation went with the descriptor), or HELD (it may not have)
    settleUnwound co c (OpenInfo dev attempted) high = do
      s ← readTVar (svState svc)
      case Map.lookup jid (stOpening s) of
        -- UNREACHABLE BY CONSTRUCTION, and therefore LOUD: the open's charge is secured before anything exists and is consumed by exactly one
        -- exit (the registration, this settlement, or the job's finish), and the unwind runs only before the registration. A held close that
        -- found no presecured record would otherwise be dropped silently (no record, no bytes, no evidence): it is a defect instead.
        Nothing → throwSTM (OpenChargeMissing "the open's presecured charge was gone when its close was settled")
        Just (OpenRec g _)
          | clHeld co → do
              let bytes = if attempted then max allowance high else 0
                  hid = stNextBacking s
              writeTVar (svState svc) s
                { stOpening = Map.delete jid (stOpening s)
                , stNextBacking = hid + 1
                , stHeld = Map.insert hid (Held dev bytes g (crFd c)) (stHeld s)
                , stReserved = if bytes > 0 then Map.insertWith (+) dev bytes (stReserved s) else stReserved s
                }
              -- kept TYPED like the close of a registered backing (round 4): the held record's id, and the errno or the (bounded) text the
              -- close raised; the end reports it as BackingCloseFailed or BackingCloseRaised
              keepEvidence svc ("open cleanup: the close of an unregistered backing " <> T.pack (show hid) <> " (reservation held: a failed close is not established to release)")
                ([KeptClose hid (CloseErrno en) | Just en ← [clErr co]] <> [KeptClose hid (CloseRaised t) | Just t ← [clThrown co]])
          | otherwise → releaseOpening svc jid
    step op act = do
      r ← tryWithContext act ∷ IO (Either (ExceptionWithContext SomeException) [CleanupNote])
      case r of
        Right ns → pure ns
        Left (ExceptionWithContext _ ex) → do
          -- a cancellation that arrives at this log is one more failure of the step: it is kept as a second note
          -- of it, and the cleanup goes on (the close is still made, once)
          l ← quietly (logWarning (svLogger svc) component "Open cleanup step raised" [("exception", T.pack (show ex))])
          pure (CleanupNote op (Errno (-1)) : [CleanupNote op (Errno (-1)) | Just _ ← [l]])
    retryUnlink c = do
      r ← unlinkFile seam (osDirectory spec) (crName c)
      pure [CleanupNote IoUnlink e | Left e ← [r]]
    afterCreate c owned info seen = do
      un ← unlinkFile seam (osDirectory spec) (crName c)
      case un of
        Left e → do
          notes ← unwind owned info seen c True
          pure (Failed (StorageIo (IoFailure IoUnlink (IoErrno e) Nothing Nothing 0 0)) notes)
        Right () → do
          v ← verifyPrivate seam (crFd c)
          case v of
            Left f → do
              notes ← unwind owned info seen c False
              pure (Failed (StorageIo f) notes)
            Right st → do
              writeIORef info (OpenInfo (nsDevice st) False)
              stop ← cancelled svc jid
              if stop
                then Cancelled <$> unwind owned info seen c False
                else withVolume svc (nsDevice st) (reserveAndRegister c owned info seen st)
    reserveAndRegister c owned info seen st = do
      -- from here on an allocation may exist: the held record, should the close be held, counts at least the allowance asked
      writeIORef info (OpenInfo (nsDevice st) True)
      -- the PAYLOAD is asked of the platform, never the whole allowance: the overhead must fit in what is left of it
      r ← reserveRange seam (svConfig svc) (cancelled svc jid) (crFd c) seen 0 (payloadOf allowance (cfgOverheadBytes cfg)) allowance
      case r of
        Left (StoppedCancelled _) → Cancelled <$> unwind owned info seen c False
        Left (StoppedFailure f _) → do
          notes ← unwind owned info seen c False
          pure (Failed f notes)
        Right rv
          | rvAllocated rv > allowance → do
              -- the physical allocation does not fit the allowance: the overhead exceeded what the allowance leaves for it; what was
              -- observed is what the held record would count
              notes ← unwind owned info seen c False
              pure (Failed (ReservationFailed (OverheadExceedsModel (rvOverhead rv) (budgetOf allowance (cfgOverheadBytes cfg)))) notes)
          | otherwise → do
              registered ← atomically (register c st rv)
              case registered of
                Left OpenCancelled → Cancelled <$> unwind owned info seen c False
                Left (OpenFailed f) → do
                  notes ← unwind owned info seen c False
                  pure (Failed f notes)
                Right (b, reservation) → do
                  -- the table owns the descriptor from the transaction above
                  writeIORef owned 1
                  pure (Opened b reservation)
    -- cancellation is arbitrated in the transaction that publishes the backing; the presecured grant becomes the entry's
    register c st rv = do
      s ← readTVar (svState svc)
      let cancelRequested = maybe False jCancel (Map.lookup jid (stJobs s))
      if stPhase s /= Running
        then pure (Left (OpenFailed ServiceStopped))
        else
          if cancelRequested
            then pure (Left OpenCancelled)
            else case Map.lookup jid (stOpening s) of
              Nothing → pure (Left (OpenFailed (HostFailure "the open's presecured charge is missing")))
              Just (OpenRec grant _) → do
                let bid = stNextBacking s
                    ident = osIdentity spec
                    entry = Entry (crFd c) ident (nsDevice st) allowance allowance (rvAllocated rv) (cfgOverheadBytes cfg) GIdle Nothing EOpen 0 (cfgOffsetLimit cfg) grant
                    prof = rvProfile rv
                writeTVar (svState svc) s
                  { stNextBacking = bid + 1
                  , stBackings = Map.insert bid entry (stBackings s)
                  , stOpening = Map.delete jid (stOpening s)
                  , stReserved = Map.insertWith (+) (nsDevice st) allowance (stReserved s)
                  }
                pure (Right (Backing (svId svc) bid ident, Reservation (rvAllocated rv) (rvLength rv) (rvOverhead rv) (vpFilesystem prof) (vpBlockSize prof) (nsDevice st)))

-- | What an open knows of the allocation while it runs: the volume (known once the file is verified), whether a reservation was
-- attempted (so an allocation may exist), and the bytes the platform reported.
data OpenInfo = OpenInfo !Word64 !Bool

-- | Release a job's presecured open charge, if it still holds one (registered or held, it holds none): idempotent.
releaseOpening ∷ StorageService → Word64 → STM ()
releaseOpening svc jid = do
  s ← readTVar (svState svc)
  case Map.lookup jid (stOpening s) of
    Nothing → pure ()
    Just (OpenRec g _) → do
      releaseGrant svc g
      modifyTVar' (svState svc) (\t → t {stOpening = Map.delete jid (stOpening t)})

-- ---------------------------------------------------------------------------
-- Growth

-- | Execute a growth: reserve and prove the extra range, then publish it as prepared in ONE transaction that
-- also arbitrates cancellation. Whatever may have been acquired (every stop after the native allocation was
-- attempted, a failed final query included, and an exception from any step) is released before the slot
-- returns to idle, or left as a charged pending reservation when that release fails.
execGrow ∷ StorageService → Word64 → Job → Word64 → Word64 → IO Outcome
execGrow svc jid j from to = do
  me ← atomically (entryOf svc (jBacking j))
  case me of
    Just _ | from == to → pure GrowthNoChange
    Nothing → pure (Failed BackingClosed [])
    Just (bid, e) → withVolume svc (eVolume e) $ do
      -- the recorder of what the platform reports for this file during this growth: every exit below reads it
      sc ← newSeen
      -- the extra PAYLOAD, [payload from, payload to) (the file is shorter than the allowance by the budget), with the headroom
      -- kept after the extra ALLOWANCE (to - from)
      r ← tryWithContext (reserveRange seam (svConfig svc) (cancelled svc jid) (eFd e) sc (payloadOf from (eOverheadModel e)) (payloadOf to (eOverheadModel e) - payloadOf from (eOverheadModel e)) (to - from))
      case r of
        Left ewc → do
          notes ← giveBack bid e True sc
          evidence ← sequence [(,) "growth release" <$> evidenceOf (OpenCleanupFailed op err) | CleanupNote op err ← notes]
          final ← composeCleanup (Just ewc) evidence
          rethrowIO (fromMaybe ewc final)
        Right (Left (StoppedCancelled acquired)) → Cancelled <$> giveBack bid e acquired sc
        Right (Left (StoppedFailure f acquired)) → (\notes → Failed f notes) <$> giveBack bid e acquired sc
        Right (Right rv)
          | rvAllocated rv > to →
              -- the physical allocation does not fit the NEW allowance
              (\notes → Failed (ReservationFailed (OverheadExceedsModel (rvOverhead rv) (budgetOf to (eOverheadModel e)))) notes) <$> giveBack bid e True sc
          | otherwise → do
              let p = PreparedGrowth (svId svc) jid bid from to (rvAllocated rv)
              published ← atomically $ do
                s ← readTVar (svState svc)
                let cancelRequested = maybe False jCancel (Map.lookup jid (stJobs s))
                case Map.lookup bid (stBackings s) of
                  Just x | not cancelRequested, GRunning ← eGrowth x → do
                    writeTVar (svState svc) s
                      { stBackings = Map.insert bid x {eGrowth = GPrepared p, eReserved = to, eAllocated = rvAllocated rv} (stBackings s)
                      , stReserved = Map.insertWith (+) (eVolume e) (to - from) (stReserved s)
                      }
                    pure True
                  _ → pure False
              if published
                then do
                  let prof = rvProfile rv
                  pure (GrowthPrepared p (Reservation (rvAllocated rv) (rvLength rv) (rvOverhead rv) (vpFilesystem prof) (vpBlockSize prof) (eVolume e)))
                else Cancelled <$> giveBack bid e True sc
  where
    seam = svSeam svc
    -- give the extra back and return the slot to idle; a release that fails leaves a bounded pending record
    -- that stays charged until an explicit retry or the close
    --
    -- THE COUNTED FIGURE COVERS WHAT WAS OBSERVED (round 8): when the release fails, the pending charge is not the nominal request
    -- (@to - from@) but everything the file is KNOWN to hold beyond the committed reservation: the allocation the reservation's own
    -- verification observed (@seen@) and a fresh report, whichever is larger; 'eAllocated' is set to it. Where nothing can be
    -- observed (no verification ran and the fresh report fails) there is no observed figure and no better bound exists than the
    -- request itself (the fit rule bounds an allocation that was verified; an unverified one cannot be bounded): the nominal extra is used.
    giveBack bid e acquired sc
      | not acquired = atomically (setSlot svc bid GIdle) >> pure []
      | otherwise = do
          -- an exception from the release is a release that failed: the extra is then kept as pending
          released ← tryWithContext (releaseExtra seam sc (eFd e) (payloadOf from (eOverheadModel e)) (payloadOf to (eOverheadModel e))) ∷ IO (Either (ExceptionWithContext SomeException) (Either Errno ()))
          case either (const (Left (Errno (-1)))) id released of
            Right () → do
              allocated ← allocatedAfter svc sc e from
              -- A RELEASE THAT SUCCEEDED, whose fresh report still shows the file holding more than the committed reservation, did not
              -- free everything: the excess is a pending charge (a retry or the close releases it), never an unaccounted allocation
              let excess = allocated - min allocated from
              atomically $ do
                setSlot svc bid GIdle
                modifyTVar' (svState svc) $ \s →
                  s { stBackings = Map.adjust (\x → x {eAllocated = allocated, ePending = if excess > 0 then Just excess else Nothing}) bid (stBackings s)
                    , stReserved = if excess > 0 then Map.insertWith (+) (eVolume e) excess (stReserved s) else stReserved s
                    }
              pure []
            Left err → do
              _ ← observedAllocation svc sc e
              high ← readSeen sc
              let observed = if high > 0 then Just high else Nothing
                  n = pendingCovering (eReserved e) (to - from) observed
              atomically $ modifyTVar' (svState svc) $ \s →
                s { stBackings = Map.adjust (\x → x {ePending = n `seq` Just n, eGrowth = GIdle, eAllocated = maybe (eAllocated x) (max (eAllocated x)) observed}) bid (stBackings s)
                  , stReserved = Map.insertWith (+) (eVolume e) n (stReserved s)
                  }
              pure [CleanupNote IoSetLength err]

-- | Release an abandoned growth's or a pending extra reservation. The slot is 'GReleasing' from the
-- transaction that admitted the job; it is idle again when this ends, however it ends.
execRelease ∷ StorageService → Job → Word64 → Word64 → IO Outcome
execRelease svc j from to = do
  me ← atomically (entryOf svc (jBacking j))
  case me of
    Nothing → pure (Failed BackingClosed [])
    Just (bid, e) → withVolume svc (eVolume e) $ do
      sc ← newSeen
      released ← tryWithContext (releaseExtra (svSeam svc) sc (eFd e) (payloadOf from (eOverheadModel e)) (payloadOf to (eOverheadModel e))) ∷ IO (Either (ExceptionWithContext SomeException) (Either Errno ()))
      case released of
        Left ewc → do
          -- an exception: what the release did is unknown, so the extra stays accounted as pending
          pendAgain sc bid e
          rethrowIO ewc
        Right (Right ()) → do
          allocated ← allocatedAfter svc sc e from
          -- (see giveBack: a release that succeeded but left the file holding more than the committed reservation leaves the excess pending)
          let excess = allocated - min allocated from
          atomically $ modifyTVar' (svState svc) $ \s →
            s { stBackings = Map.adjust (\x → x {eGrowth = GIdle, ePending = if excess > 0 then Just excess else Nothing, eReserved = from, eAllocated = allocated}) bid (stBackings s)
              , stReserved = (if excess > 0 then Map.insertWith (+) (eVolume e) excess else id) (subReserved (eVolume e) (to - from) (stReserved s))
              }
          pure Released
        Right (Left err) → do
          pendAgain sc bid e
          pure (Failed (StorageIo (IoFailure IoSetLength (IoErrno err) Nothing Nothing 0 0)) [CleanupNote IoSetLength err])
  where
    -- the extra is now the pending record's: the length is the committed size again, so a backing's contribution to the volume's
    -- reserved figure is always its length plus its pending extra. THE PENDING CHARGE COVERS WHAT IS OBSERVED: a fresh report
    -- of the file's allocation can show more than the nominal extra (an overhead the failed release left), and then the pending
    -- charge, the volume's figure and 'eAllocated' all follow it (the figure only ever grows here: a release that fails frees nothing)
    pendAgain sc bid e = do
      _ ← observedAllocation svc sc e
      high ← readSeen sc
      let fresh = if high > 0 then Just high else Nothing
      atomically $ modifyTVar' (svState svc) $ \s →
        let n = pendingCovering from (to - from) fresh
            counted = to - from
            more = n - min n counted
         in s { stBackings = Map.adjust (\x → x {eGrowth = GIdle, ePending = n `seq` Just n, eReserved = from, eAllocated = maybe (eAllocated x) (max (eAllocated x)) fresh}) bid (stBackings s)
              , stReserved = if more > 0 then Map.insertWith (+) (eVolume e) more (stReserved s) else stReserved s
              }

-- ---------------------------------------------------------------------------
-- Scoped use and closing

-- | Borrow a backing for the duration of an action: a close waits for the
-- borrower. The owner holds one for each live reader pin. A closed backing
-- refuses.
withUse ∷ ∀ a. StorageService → Backing → IO a → IO (Either StorageFailure a)
withUse svc b act = mask $ \restore → do
  entered ← atomically $ do
    s ← readTVar (svState svc)
    case lookBacking svc b s of
      Right (bid, _, e) | ePhase e == EOpen → do
        writeTVar (svState svc) s {stBackings = Map.insert bid e {eBorrows = eBorrows e + 1} (stBackings s)}
        pure (Right bid)
      Right _ → pure (Left BackingClosed)
      Left f → pure (Left f)
  case entered of
    Left f → pure (Left f)
    Right bid → do
      -- the borrow was committed above and is released below, both masked: nothing is committed in this region
      r ← tryWithContext (restore act)
      atomically (modifyTVar' (svState svc) (\s → s {stBackings = Map.adjust (\e → e {eBorrows = eBorrows e - 1}) bid (stBackings s)}))
      case r ∷ Either (ExceptionWithContext SomeException) a of
        Right x → pure (Right x)
        Left ex → rethrowIO ex

-- | What closing a backing did.
data CloseReport = CloseReport
  { crClosed ∷ !Bool
  -- ^ This call closed the descriptor (a second close finds nothing to close).
  , crCloseError ∷ !(Maybe Errno)
  -- ^ The platform's error from the one close, kept and never retried.
  , crPendingReservation ∷ !(Maybe Word64)
  -- ^ An extra reservation still pending when the file closed; closing it
  -- released it with the file.
  , crCloseException ∷ !(Maybe Text)
  -- ^ An exception the one close raised (the call was made once and is not repeated).
  , crReservationHeld ∷ !Bool
  -- ^ The close failed on a platform where a failed close is not established to have released the descriptor: the
  -- backing's reservation stays counted, in a charged record, until the service ends.
  }
  deriving stock (Eq, Show)

-- | Close one backing: stop admission to it, withdraw its queued jobs, ask its
-- running jobs to stop, wait (no deadline, no detach) for them and for every
-- borrower to retire, then close the descriptor, once. The wait is in the
-- caller's protected boundary, not in an uninterruptibly masked release; the
-- close itself is a bounded call, made uninterruptibly.
noClose ∷ CloseReport
noClose = CloseReport False Nothing Nothing Nothing False

closeBacking ∷ StorageService → Backing → IO CloseReport
closeBacking svc b = case resolveBacking svc b of
  ForeignBacking → pure noClose
  OwnBacking bid _ → closeBackingId svc bid

-- | Close a backing for a caller that receives the report. A failing close is ALWAYS kept by the service (below), so
-- the report is a copy: a cancellation remembered by the close is delivered after it, and nothing is lost behind it.
closeBackingId ∷ StorageService → Word64 → IO CloseReport
closeBackingId svc bid = do
  (late, report) ← closeBackingCore svc bid
  forM_ late rethrowIO
  pure report

-- | A close NOBODY WAITS FOR (a discarded opened backing, one a failed delivery left, one a worker closes): the
-- service keeps its failing report like every other, and the remembered cancellation is for the caller to deliver
-- once its own bookkeeping is done.
closeUnwaited ∷ StorageService → Word64 → IO (Maybe (ExceptionWithContext SomeException))
closeUnwaited svc bid = fst <$> closeBackingCore svc bid

-- | THE ONE CLASSIFIED CLOSE (round 8). There is exactly ONE place the service makes a native close: this function, used by the close of a
-- registered backing ('closeBackingCore') and by the unwind of an open that failed after the file existed. It makes the close once
-- (uninterruptibly, never retried), catches an exception from it, and classifies the outcome with the platform-fact table
-- ('classifyHeld'): the answer says whether the reservation is HELD (an errno where a failed close is not established to have released the
-- descriptor, or a raise on any platform) and nothing else in the service calls 'closeFile'.
data CloseResult = CloseResult
  { clErr ∷ !(Maybe Errno)
  , clThrown ∷ !(Maybe Text)
  -- ^ The bounded text of an exception the close raised.
  , clHeld ∷ !Bool
  }

classifiedClose ∷ StorageService → Fd → IO CloseResult
classifiedClose svc fd = do
  r ← tryWithContext (uninterruptibleMask_ (closeFile (svSeam svc) fd)) ∷ IO (Either (ExceptionWithContext SomeException) (Either Errno ()))
  let (err, thrown) = case r of
        Right (Left en) → (Just en, Nothing)
        Right (Right ()) → (Nothing, Nothing)
        Left (ExceptionWithContext _ ex) → (Nothing, Just (T.copy (T.take maxHostFailureChars (T.pack (show ex)))))
  pure (CloseResult err thrown (classifyHeld (nativeCloseFact (seamNative (svSeam svc))) err thrown))

-- | The pure classification: an errno RETURNED BY close(2) follows the platform's row; a raise is not an error return of the call (it can
-- come from the seam's before-hook, where the native close was never made and the descriptor is certainly still open), so it is
-- "not established" on every platform.
classifyHeld ∷ CloseFact → Maybe Errno → Maybe Text → Bool
classifyHeld fact err thrown = isJust thrown || (isJust err && fact == CloseNotEstablished)

-- | The close, returning an interruption it remembered instead of obeying, for the caller to deliver. THE CLOSE CORE
-- OWNS EVERYTHING UNTIL IT RETURNS: the claim moves the entry into a closing record; the native close is made once;
-- ONE transaction then releases the grant, subtracts the reservation, KEEPS a failing close as labelled evidence (the
-- service always keeps it, whoever asked: a cancellation pending during the uninterruptible close is delivered the
-- moment this mask ends, before any caller could receive the report, so "the caller is the keeper" can never be made
-- safe) and marks the record reporting; the diagnostics follow ('quietly' cannot raise); another transaction deletes
-- the record. The drain joins the records, so the service cannot end while a close is in its diagnostics.
closeBackingCore ∷ StorageService → Word64 → IO (Maybe (ExceptionWithContext SomeException), CloseReport)
closeBackingCore svc bid = mask_ $ do
  started ← atomically $ do
    s ← readTVar (svState svc)
    case Map.lookup bid (stBackings s) of
      Nothing → pure False
      Just e → do
        writeTVar (svState svc) s {stBackings = Map.insert bid e {ePhase = EClosing} (stBackings s)}
        withdrawWhere svc ((== Just bid) . jBacking)
        pure True
  if not started
    then pure (Nothing, noClose)
    else do
      -- the drain check and the claim of the descriptor are ONE transaction: nothing (a job, a borrower, an
      -- outcome taken for a body) can begin between the two, and the wait for it is in the caller's boundary,
      -- every interruption remembered and delivered after the close. The whole hand-off to the native close is
      -- masked, so no exception can fall between the entry leaving the table and the close being made.
      (late, claimed) ← protectedly (atomically (claim bid))
      case claimed of
        Just (Just e) → do
          -- THE ONE CLASSIFIED CLOSE: made once, classified by the platform-fact table (an errno follows the row, a raise holds)
          CloseResult err thrown held ← classifiedClose svc (eFd e)
          let -- the typed failure of the close: the backing's id and the errno, or the (bounded) text of the exception
              failing = [KeptClose bid (CloseErrno en) | Just en ← [err]] <> [KeptClose bid (CloseRaised t) | Just t ← [thrown]]
          atomically (finishClosing svc bid e held ("close of backing " <> T.pack (show bid) <> (if held then " (reservation held: a failed close is not established to release)" else "")) failing)
          -- the diagnostics, each remembered and not obeyed: the report is still made and the caller (the drain,
          -- which goes on to close the other backings) delivers a cancellation afterwards
          l1 ← maybe (pure Nothing) (\(Errno n) → quietly (logWarning (svLogger svc) component "Backing close failed" [("errno", T.pack (show n)), ("reservation", if held then "held" else "released")])) err
          l2 ← maybe (pure Nothing) (\t → quietly (logWarning (svLogger svc) component "Backing close raised" [("exception", t), ("reservation", if held then "held" else "released")])) thrown
          l3 ← quietly (logInfo (svLogger svc) component "Backing closed" [("backing", T.pack (show bid))])
          -- nothing is left to do with the service: the record ends
          atomically (endClosing svc bid)
          pure (firstLate [late, l1, l2, l3], CloseReport True err (ePending e) thrown held)
        _ → pure (late, noClose)
  where
    claim b = do
      s ← readTVar (svState svc)
      case Map.lookup b (stBackings s) of
        Nothing → pure Nothing
        Just e → do
          let active = [() | j ← Map.elems (stJobs s), jBacking j == Just b, activePhase (jPhase j) || jBorrowed j > 0]
          check (null active && eBorrows e == 0)
          -- the records of this backing's jobs are disposed of here (an open outcome's backing is this one: no second close)
          forM_ [jid | (jid, j) ← Map.toList (stJobs s), jBacking j == Just b] (disposeUndelivered svc)
          -- the entry MOVES into the closing record whole: nothing it pays for is released here, because the
          -- descriptor, the file's allocation and the entry are all still live until the native close returns
          modifyTVar' (svState svc) $ \t →
            t { stBackings = Map.delete b (stBackings t)
              , stClosingRecs = Map.insert b (CrNative e) (stClosingRecs t)
              }
          pure (Just e)
    activePhase JQueued = True
    activePhase JRunning = True
    activePhase (JDone _) = False

-- | The native close has returned, so what the file held is gone: in ONE transaction the backing's contribution leaves
-- the volume's reserved figure, a failing close is KEPT as evidence and the record becomes 'CrReporting', still
-- carrying the control grant (a record is charged for as long as it lives: the diagnostics may be held by a logger
-- for as long as that logger likes).
--
-- A HELD close (a failure on a platform where it is not established to have released the descriptor) subtracts nothing: the
-- contribution stays on the volume's figure, and the grant moves to the held record ('stHeld'), which lives to the
-- service's end; the reporting record then carries no grant of its own.
finishClosing ∷ StorageService → Word64 → Entry → Bool → Text → [KeptFailure] → STM ()
finishClosing svc bid e held label failing = do
  modifyTVar' (svState svc) $ \t →
    if held
      then t { stHeld = Map.insert bid (Held (eVolume e) (backingContribution e) (eGrant e) (eFd e)) (stHeld t)
             , stClosingRecs = Map.insert bid (CrReporting Nothing) (stClosingRecs t)
             }
      else t { stReserved = subReserved (eVolume e) (backingContribution e) (stReserved t)
             , stClosingRecs = Map.insert bid (CrReporting (Just (eGrant e))) (stClosingRecs t)
             }
  keepEvidence svc label failing

-- | The close has nothing left to do with the service: the record's charge is released and the record ends, in ONE
-- transaction.
endClosing ∷ StorageService → Word64 → STM ()
endClosing svc bid = do
  s ← readTVar (svState svc)
  case Map.lookup bid (stClosingRecs s) of
    Just (CrReporting (Just g)) → releaseGrant svc g
    _ → pure ()
  modifyTVar' (svState svc) (\t → t {stClosingRecs = Map.delete bid (stClosingRecs t)})

-- | Whether a closing record carries a control grant of its own.
carriesGrant ∷ ClosingRec → Bool
carriesGrant (CrNative _) = True
carriesGrant (CrReporting g) = isJust g

-- | The pending charge that covers what is observed: the nominal extra, or whatever the file is known to hold beyond the committed
-- reservation, whichever is larger (allowance units).
pendingCovering ∷ Word64 → Word64 → Maybe Word64 → Word64
pendingCovering reserved nominal observed = case observed of
  Nothing → nominal
  Just o → max nominal (o - min o reserved)

-- | A fresh report of the file's allocation by the adapter (read straight from it, not through the seam's hooks: it is
-- bookkeeping, not a step of the work); 'Nothing' when it cannot be read.
observedAllocation ∷ StorageService → Seen → Entry → IO (Maybe Word64)
observedAllocation svc sc e = observedAllocationFd svc sc (eFd e)

-- | A fresh report of a descriptor's allocation by the adapter (read straight from it, not through the seam's hooks: it is bookkeeping, not a
-- step of the work), RECORDED in the episode's recorder the instant it is read; 'Nothing' when it cannot be read.
observedAllocationFd ∷ StorageService → Seen → Fd → IO (Maybe Word64)
observedAllocationFd svc sc fd = do
  r ← tryWithContext (nativeStat (seamNative (svSeam svc)) fd) ∷ IO (Either (ExceptionWithContext SomeException) (Either Errno NativeStat))
  case r of
    Right (Right st) → noteSeen sc (nsAllocated st) >> pure (Just (nsAllocated st))
    _ → pure Nothing

-- | What the file occupies after a release, by a fresh report of the platform; when it cannot be read, the allowance the backing is now
-- reserved for (an upper bound: the invariant holds either way).
allocatedAfter ∷ StorageService → Seen → Entry → Word64 → IO Word64
allocatedAfter svc sc e bound = fromMaybe bound <$> observedAllocation svc sc e

-- | A volume's figure less @n@. A volume nothing is reserved on holds no place in the service: its node leaves the
-- map at zero, so a node never outlives the charge of the last record that paid for it.
subReserved ∷ Word64 → Word64 → Map Word64 Word64 → Map Word64 Word64
subReserved dev n = Map.update (\v → let r = v - min v n in if r == 0 then Nothing else Just r) dev

-- ---------------------------------------------------------------------------
-- Inspection

-- | What a backing reports of itself.
data BackingView = BackingView
  { bvCommittedBytes ∷ !Word64
  , bvReservedBytes ∷ !Word64
  -- ^ The ALLOWANCE reserved for the backing: the committed one, or the prepared one while a growth is prepared. It is NOT the
  -- file's length (the file holds the payload, the allowance less the model's overhead budget; see 'payloadOf').
  , bvPendingReservation ∷ !(Maybe Word64)
  , bvGrowthPrepared ∷ !Bool
  , bvBorrows ∷ !Int
  , bvClosing ∷ !Bool
  }
  deriving stock (Eq, Show)

backingView ∷ StorageService → Backing → STM (Maybe BackingView)
backingView svc b = do
  s ← readTVar (svState svc)
  -- through the resolver: a handle of another service (or of one that ended) names nothing here
  pure $ flip fmap (either (const Nothing) (\(_, _, e) → Just e) (lookBacking svc b s)) $ \e →
    BackingView (eCap e) (eReserved e) (ePending e) (case eGrowth e of GIdle → False; _ → True) (eBorrows e) (ePhase e /= EOpen)

-- | What the service reports of itself: the counts the contract bounds.
data ServiceView = ServiceView
  { svQueued ∷ !Int
  , svRunning ∷ !Int
  , svRecords ∷ !Int
  , svBackings ∷ !Int
  , svMutating ∷ !Bool
  , svReserved ∷ !(Map Word64 Word64)
  , svDefect ∷ !(Maybe Text)
  , svWaitingForCache ∷ !Int
  -- ^ Queued jobs the service refuses to dispatch because it would have to evict a copy another consumer
  -- caches: the owner must drop (release) backed, unpinned copies before they can run. The signal is this count.
  }
  deriving stock (Eq, Show)

serviceView ∷ StorageService → STM ServiceView
serviceView svc = do
  s ← readTVar (svState svc)
  a ← readTVar (svAdmission svc)
  let needsEviction j = case dispatchCredits j of
        Just (cls, credits) → case A.reserve cls credits a of
          Right (g, _) → not (null (A.grantEvicted g))
          Left _ → False
        Nothing → False
      queuedIds = concatMap toList (Map.elems (stQueue s))
      waiting = length [() | jid ← queuedIds, Just j ← [Map.lookup jid (stJobs s)], needsEviction j]
  pure ServiceView
    { svQueued = sum (map Seq.length (Map.elems (stQueue s)))
    , svRunning = stRunning s
    , svRecords = Map.size (stJobs s)
    , svBackings = Map.size (stBackings s)
    , svMutating = isJust (stMutation s)
    , svReserved = stReserved s
    , svDefect = stDefect s
    , svWaitingForCache = waiting
    }

-- ---------------------------------------------------------------------------
-- The snapshot the invariants are checked against

data JobKind = KOpen | KRead !Int | KWrite | KGrow | KGrowNoop | KAbandon | KReleasePending
  deriving stock (Eq, Show)

data SlotTag = SlotIdle | SlotRunning | SlotPrepared | SlotReleasing
  deriving stock (Eq, Show)

-- | One job record, as the invariants need it.
data JobSnap = JobSnap
  { jsId ∷ !Word64
  , jsKind ∷ !JobKind
  , jsPhase ∷ !Int
  -- ^ 0 queued, 1 running, 2 finished
  , jsBacking ∷ !(Maybe Word64)
  , jsBorrowed ∷ !Int
  , jsPrepared ∷ !(Maybe Word64)
  -- ^ A finished growth's untaken preparation: the backing it prepared.
  , jsHoldsResult ∷ !Bool
  -- ^ A finished read that still holds its bytes.
  , jsCharge ∷ !Word64
  -- ^ What the job's record is charged to the control account ('jobCharge').
  , jsDelivered ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | One tracked backing.
data HeldSnap = HeldSnap {hsId ∷ !Word64, hsVolume ∷ !Word64, hsBytes ∷ !Word64, hsFd ∷ !Int}
  deriving stock (Eq, Show)

data BackingSnap = BackingSnap
  { bsId ∷ !Word64
  , bsSlot ∷ !SlotTag
  , bsPending ∷ !(Maybe Word64)
  , bsReserved ∷ !Word64
  , bsAllocated ∷ !Word64
  -- ^ What the file physically occupies (the last report): never more than 'bsReserved' plus a pending extra.
  , bsVolume ∷ !Word64
  , bsBorrows ∷ !Int
  , bsClosing ∷ !Bool
  , bsFd ∷ !Int
  -- ^ The descriptor number the record names (the checker's oracle matches it against the descriptors the adapter holds open).
  }
  deriving stock (Eq, Show)

-- | The whole service state at one instant, read in one transaction.
data Snapshot = Snapshot
  { snJobs ∷ ![JobSnap]
  , snBackings ∷ ![BackingSnap]
  , snClosing ∷ !Int
  , snClosingCharged ∷ !Int
  -- ^ How many closing records carry a control grant (every one but a held close's reporting record: its grant is the held record's).
  , snClosingRecs ∷ ![BackingSnap]
  , snOpening ∷ ![(Word64, Maybe Int)]
  -- ^ The running opens that hold a presecured charge: the job and the descriptor it owns, once the create has returned.
  , snHeld ∷ ![HeldSnap]
  -- ^ The held closes: a backing whose close failed where a failed close is not established to have released the
  -- descriptor, its volume and the bytes still counted on it.
  -- ^ The closing records, each with what it still pays for.
  , snWorkers ∷ !Int
  , snAdmissionOpen ∷ !Bool
  , snStopReason ∷ !(Maybe Text)
  , snEvidence ∷ !Int
  , snEvidenceDropped ∷ !Int
  , snReserved ∷ !(Map Word64 Word64)
  , snQueued ∷ !Int
  , snRunning ∷ !Int
  , snMutation ∷ !(Maybe Word64)
  , snBusyVolumes ∷ !Int
  -- ^ The volumes a worker holds for a reservation right now (at most one per worker).
  }
  deriving stock (Show)

snapshotOf ∷ StorageService → STM Snapshot
snapshotOf svc = do
  s ← readTVar (svState svc)
  let kindOf w = case w of
        WOpen _ → KOpen
        WRead (ReadSpec _ _ n _) → KRead n
        WWrite _ → KWrite
        WGrow (GrowSpec f t) → if f == t then KGrowNoop else KGrow
        WRelease _ _ (Just _) → KAbandon
        WRelease _ _ Nothing → KReleasePending
      jobSnap (jid, j) =
        JobSnap
          { jsId = jid
          , jsKind = kindOf (jWork j)
          , jsPhase = case jPhase j of JQueued → 0; JRunning → 1; JDone _ → 2
          , jsBacking = jBacking j
          , jsBorrowed = jBorrowed j
          , jsPrepared = case jPhase j of JDone (GrowthPrepared p _) → Just (pgBacking p); _ → Nothing
          , jsHoldsResult = case jPhase j of JDone (Pages _) → True; _ → False
          , jsCharge = jCharge j
          , jsDelivered = jDelivered j
          }
      slotTag g = case g of GIdle → SlotIdle; GRunning → SlotRunning; GPrepared _ → SlotPrepared; GReleasing _ → SlotReleasing
      backingSnap (bid, e) = BackingSnap bid (slotTag (eGrowth e)) (ePending e) (eReserved e) (eAllocated e) (eVolume e) (eBorrows e) (ePhase e /= EOpen) (fdNumber (eFd e))
  pure Snapshot
    { snJobs = map jobSnap (Map.toList (stJobs s))
    , snBackings = map backingSnap (Map.toList (stBackings s))
    , snClosing = Map.size (stClosingRecs s)
    , snClosingCharged = length [() | r ← Map.elems (stClosingRecs s), carriesGrant r]
    , snClosingRecs = [backingSnap (bid, e) | (bid, CrNative e) ← Map.toList (stClosingRecs s)]
    , snOpening = [(jid, fdNumber <$> mfd) | (jid, OpenRec _ mfd) ← Map.toList (stOpening s)]
    , snHeld = [HeldSnap bid (hVolume h) (hBytes h) (fdNumber (hFd h)) | (bid, h) ← Map.toList (stHeld s)]
    , snWorkers = stWorkers s
    , snAdmissionOpen = stPhase s == Running
    , snStopReason = stStopReason s
    , snEvidence = length (stEvidence s)
    , snEvidenceDropped = stEvidenceDropped s
    , snReserved = stReserved s
    , snQueued = sum (map Seq.length (Map.elems (stQueue s)))
    , snRunning = stRunning s
    , snMutation = stMutation s
    , snBusyVolumes = Set.size (stBusyVolumes s)
    }
