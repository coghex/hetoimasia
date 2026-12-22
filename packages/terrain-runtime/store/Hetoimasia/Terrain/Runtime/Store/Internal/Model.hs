-- | The store as one pure state machine: the committed roots, the readers pinned to
-- older versions, the one active transaction, the allowance and its growth, and the
-- conditions that pause new history.
--
-- Nothing here performs I/O, runs a thread, reads a clock or takes a lock. The later
-- terrain owner holds the one current 'Store' and feeds it the outcomes its workers
-- and its requests report; every transition returns the next value or a typed
-- refusal and leaves the argument untouched.
--
-- = The transaction
--
-- @
--   plan -> admit -> ( dispatch -> complete )* -> publish
--                       \\                         ^
--                        cancel (a request)       | eligible only when every page is
--                        \\                        |  Written and no I/O is outstanding
--                         abort (after drain)
-- @
--
-- At most one transaction is active. 'admit' claims the plan's pages (they are
-- /staged/: unreachable from the committed roots, claimed by this transaction
-- alone). A page's outcome is supplied by the owner: 'WriteDone' or 'WriteFailed'.
-- Completing every page makes the transaction eligible for the owner's decision; an
-- I/O completion is not a publication, and 'publish' is the owner's. Cancellation is
-- a request: it is recorded and releases nothing. 'abort' releases the claims only
-- once no write is in flight, and it needs no write: the committed roots were never
-- changed, so the old content, knowledge and frontier are exactly as they were.
-- After 'publish' the new roots are authoritative and a late cancellation or
-- outcome of that transaction changes nothing. A duplicate or stale outcome (an
-- unknown transaction, a page the transaction does not hold, a result already
-- recorded) changes nothing and is reported as such.
--
-- = Readers
--
-- A reader pins the record trees of one committed version. Writes, publication and
-- reclamation cannot change its answers: replaced record pages are retired and
-- reclaimed only once the oldest pinned version has passed the retirement entry's
-- version. A token for a released reader, another store or another incarnation
-- reads nothing.
--
-- = The allowance and growth
--
-- See "Hetoimasia.Terrain.Runtime.Store.Internal.State" for the page states and the
-- accounting. Growth is proposed purely, begun (serialised with mutation), recorded
-- as reserved when the effect owner reports it, and committed only then; a growth
-- that fails keeps the old allowance, and any extra reservation it had obtained
-- stays accounted as pending until its release is reported.
--
-- State, ownership and lifetime: values; the terrain owner is the only writer of
-- the current 'Store', on its one thread.
module Hetoimasia.Terrain.Runtime.Store.Internal.Model
  ( -- * The store
    Store
  , newStore
  , storeFromRoots
  , modifyRoots
  , modifyPins
  , storeConfig
  , storeIdentity
  , storeRoots
  , storeVersion
  , storeHeader
  , oldestPin
  , pinnedRoots
  , pinsOf
  , committedRoot
  , PageState (..)

    -- * Usage
  , Usage (..)
  , usage
  , controlBytes

    -- * Planning
  , planEdit
  , planRemoval
  , planRemovalWith
  , planNarrowing
  , planNarrowingWith
  , Placed (..)
  , planReplacement
  , planClosure
  , planClosureWith
  , BuildStep (..)
  , planBuildStep
  , planBuildStepWith
  , planBuildStepThrough
  , publicationReads
  , candidateOpenReads
  , closureStepUnits
  , planAbandon
  , exhausting
  , holdingCells
  , buildLive
  , buildReady
  , functionReady
  , ContentSince (..)
  , contentSince
  , planReplacementWith
  , stagedOver
  , settleReads
  , prepare
  , planDiscovery
  , planDiscoveryWith
  , planChunk
  , planChunkWith
  , planMaintenanceWith
  , planMaintenance
  , planFunctionRoom
  , planFunctionRoomWith
  , maintenanceOwed
  , discoveryOwed
  , upkeepOwed
  , planWriteProbeFor
  , WindowRefusal (..)
  , storeWindow
  , providerAt
  , missingAt
  , MissingRefusal (..)

    -- * The transaction
  , TxnId
  , txnSerial
  , AdmitRefusal (..)
  , admit
  , EventResult (..)
  , WriteOutcome (..)
  , dispatchWrite
  , completeWrite
  , requestCancel
  , Eligibility (..)
  , eligibility
  , Published (..)
  , PublishRefusal (..)
  , publish
  , AbortRefusal (..)
  , abortTransaction
  , activePages
  , ActiveView (..)
  , activeView

    -- * Conditions
  , Condition (..)
  , conditions
  , pauseFor
  , clearCondition

    -- * Readers
  , ReaderToken
  , ReaderRefusal (..)
  , StaleReader (..)
  , acquireReader
  , releaseReader
  , readerVersion
  , readerWindow
  , ReadOutcome (..)
  , maxRangeRecords
  , readerLookup
  , checkpointReads
  , readOutcome
  , readerFloorRun
  , readerRange
  , readerRangeFold
  , readerRegionMarked
  , PinRefusal (..)
  , readerProviderFor
  , readerCheckpoint
  , readerMissing

    -- * Growth
  , GrowthProposal
  , gpFrom
  , gpTo
  , GrowthDecision (..)
  , GrowthRefusal (..)
  , proposeGrowth
  , beginGrowth
  , growthReserved
  , commitGrowth
  , growthFailed
  , growthReleased
  , growthReleaseFailed
  , growthReconciled
  , GrowthView (..)
  , growthView

    -- * Feasibility
  , Counterexample (..)
  , minimumRemovalFeasible
  , minimumRemovalPages
  , minimumRemovalRam
  , minimumDiscoveryUnitRam
  ) where

import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString)
import Data.List (nub)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing, isJust)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column)
import Hetoimasia.Terrain.Changes (CellReplacement (replaceFinal, replaceTile))
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Discovery
  ( Allowance (..)
  , Authority (..)
  , Candidate
  , ChunkOutcome (ChunkStaged, ChunkSuspended, ChunkUnchanged)
  , ClosureMissing (..)
  , ClosureOutcome (..)
  , ClosureStep (..)
  , ClosureUnfinished (..)
  , Env
  , Fetch (..)
  , Header (..)
  , Lookup (..)
  , NarrowOutcome (NarrowRefused, NarrowStaged, NarrowSuspended)
  , Provider (..)
  , ReadSet (..)
  , Record
  , RunValue
  , RecordKey (..)
  , Refusal
  , Report (..)
  , StageOutcome (NoChange, EditSuspended)
  , Step (..)
  , WorkWrite
  , allowanceOf
  , beginClosureTraced
  , candidateReport
  , closureOpen
  , closureOutput
  , envLimits
  , stageChunkTraced
  , stageNarrowingTraced
  , stageRemovalTraced
  , stageReplacementTraced
  , stepClosureWithin
  , stepDiscoveryTraced
  , worstEdgeReads
  , worstEdgeWrites
  )
import Data.Int (Int64)
import qualified Hetoimasia.Terrain.Discovery as Discovery
import qualified Hetoimasia.Terrain.Discovery.Stored as Stored
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (regionOfTile)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (encodeWork, packRequest, storableWork)

-- ---------------------------------------------------------------------------
-- The store

data PageState = PsStaged | PsInFlight | PsWritten | PsFailed
  deriving stock (Eq, Show)

data Active = Active
  { acId ∷ !TxnId
  , acPlan ∷ !Plan
  , acPages ∷ !(Map PageNo PageState)
  , acCancel ∷ !Bool
  }

-- | A transaction's identity: the store's reader-independent serial. Outcomes
-- carry it, so one for another transaction or an earlier one changes nothing.
data TxnId = TxnId !StoreIdentity !Word64
  deriving stock (Eq, Show)

-- | The transaction's serial within its store. The identity of a transaction is the
-- store (arena and source) and this serial, so an outcome for another store's
-- transaction with the same serial changes nothing.
txnSerial ∷ TxnId → Word64
txnSerial (TxnId _ n) = n

-- | Why new history is paused. The first three of these pause an arena; none is
-- cleared by another's recovery.
data Condition = CondCapacity | CondIo | CondIntegrity
  deriving stock (Eq, Ord, Show, Enum, Bounded)

data GrowthState
  = GrowthIdle
  | -- | A proposal is being executed; the flag says whether the extra reservation
    -- has been obtained.
    GrowthExecuting !GrowthProposal !Bool
  | -- | Extra reservation obtained by a growth that did not commit, awaiting
    -- release by the effect owner.
    GrowthReleasing !Word64

-- | A validated proposal to enlarge the allowance of the same store.
data GrowthProposal = GrowthProposal
  { gpIdentity ∷ !StoreIdentity
  , gpFrom ∷ !Word64
  , gpTo ∷ !Word64
  , gpConfig ∷ !StoreConfig
  }
  deriving stock (Eq, Show)

-- | The store.
data Store = Store
  { sCfg ∷ !StoreConfig
  , sIdent ∷ !StoreIdentity
  , sRoots ∷ !Roots
  , sReaders ∷ !(Map Word64 Pins)
  , sNextReader ∷ !Word64
  , sActive ∷ !(Maybe Active)
  , sNextTxn ∷ !Word64
  , sGrowth ∷ !GrowthState
  , sConditions ∷ !(Set Condition)
  }

-- | A fresh store: no page, no record, no reader, revisions zero.
newStore ∷ StoreConfig → StoreIdentity → Store
newStore cfg ident =
  Store
    { sCfg = cfg
    , sIdent = ident
    , sRoots = emptyRoots (siArena ident)
    , sReaders = Map.empty
    , sNextReader = 1
    , sActive = Nothing
    , sNextTxn = 1
    , sGrowth = GrowthIdle
    , sConditions = Set.empty
    }

-- | A store over given committed roots, with no reader, transaction or pause. This
-- is a seam of the private library for the suite (to reach states, such as revisions
-- at their limit, that no sequence of public operations reaches in a test's time);
-- it is not in the public interface and checks nothing about the roots.
storeFromRoots ∷ StoreConfig → StoreIdentity → Roots → Store
storeFromRoots cfg ident roots = (newStore cfg ident) {sRoots = evaluated roots}

-- | The same store with every reader's pinned roots changed: the same kind of seam, to forge what a
-- reader pinned. It checks nothing.
modifyPins ∷ (Pins → Pins) → Store → Store
modifyPins f s = s {sReaders = Map.map (evaluated . f) (sReaders s)}

-- | The same store (its readers, transaction and pauses kept) over changed committed
-- roots: another seam of the private library for the suite, to forge a root set a
-- test then plans against. It checks nothing about the roots.
modifyRoots ∷ (Roots → Roots) → Store → Store
modifyRoots f s = s {sRoots = evaluated (f (sRoots s))}

storeConfig ∷ Store → StoreConfig
storeConfig = sCfg

storeIdentity ∷ Store → StoreIdentity
storeIdentity = sIdent

-- | The committed root set.
storeRoots ∷ Store → Roots
storeRoots = sRoots

storeVersion ∷ Store → Word64
storeVersion = rVersion . sRoots

-- | The discovery control header of the committed version.
storeHeader ∷ Store → Header
storeHeader = rHeader . sRoots

-- | The oldest version a reader still pins, if any.
oldestPin ∷ Store → Maybe Word64
oldestPin s = case Map.elems (sReaders s) of
  [] → Nothing
  ps → Just (minimum (map pinVersion ps))

-- | The record roots every pinned reader holds, one for each distinct pin.
pinnedRoots ∷ Store → [Pins]
pinnedRoots = nub . Map.elems . sReaders

-- | A tree's committed root page.
committedRoot ∷ Store → TreeId → Maybe PageNo
committedRoot = rootOf . sRoots

-- ---------------------------------------------------------------------------
-- Usage

-- | The allowance, by what holds it. Every figure is a count of whole pages times
-- the page size, except the overhead, which is the conservative format and
-- reservation overhead the configuration states.
data Usage = Usage
  { usAllowanceBytes ∷ !Word64
  , usOverheadBytes ∷ !Word64
  , usUsedBytes ∷ !Word64
  -- ^ Live, retired, loose and staged pages and the overhead: free extents are not
  -- used bytes.
  , usLiveBytes ∷ !Word64
  , usStagedBytes ∷ !Word64
  , usRetiredBytes ∷ !Word64
  -- ^ Pending reclaim: a subset of the used bytes, not free capacity.
  , usLooseBytes ∷ !Word64
  , usFreeBytes ∷ !Word64
  -- ^ Free extents and the untouched tail, less what a pending transaction staged.
  , usProtectedBytes ∷ !Word64
  , usAvailableBytes ∷ !Word64
  -- ^ What ordinary history may still take: the free bytes less the protected
  -- reserve.
  , usPendingGrowthBytes ∷ !Word64
  , usReaders ∷ !Int
  , usPinnedVersions ∷ !Int
  , usHighWater ∷ !Word64
  }
  deriving stock (Eq, Show)

-- | The usage of the store now.
usage ∷ Store → Usage
usage s =
  Usage
    { usAllowanceBytes = allowance
    , usOverheadBytes = overhead
    , usUsedBytes = allowance - freeBytes
    , usLiveBytes = rLivePages r * pageSizeW
    , usStagedBytes = staged * pageSizeW
    , usRetiredBytes = rRetiredPages r * pageSizeW
    , usLooseBytes = fromIntegral (length (rLoose r)) * pageSizeW
    , usFreeBytes = freeBytes
    , usProtectedBytes = min protectedReserveBytes freeBytes
    , usAvailableBytes = if freeBytes > protectedReserveBytes then freeBytes - protectedReserveBytes else 0
    , usPendingGrowthBytes = pending
    , usReaders = Map.size (sReaders s)
    , usPinnedVersions = Set.size (Set.fromList (map pinVersion (Map.elems (sReaders s))))
    , usHighWater = rHw r
    }
  where
    r = sRoots s
    cfg = sCfg s
    allowance = cfgAllowanceBytes cfg
    usable = cfgUsablePages cfg
    overhead = allowance - usable * pageSizeW
    staged = maybe 0 (fromIntegral . mClaimed . plMeasure . acPlan) (sActive s) ∷ Word64
    poolPages = freePool cfg r
    freeBytes = (if poolPages > staged then poolPages - staged else 0) * pageSizeW
    pending = case sGrowth s of
      GrowthIdle → 0
      GrowthExecuting p True → gpTo p - gpFrom p
      GrowthExecuting _ False → 0
      GrowthReleasing b → b

-- | The RAM the store's control records hold: the root record, one record per
-- pinned reader and the active transaction's record.
controlBytes ∷ Store → Int
controlBytes s =
  rootRecordBytes
    + Discovery.headerBytes
    + Map.size (sReaders s) * readerRecordBytes
    + maybe 0 (const activeRecordBytes) (sActive s)

-- ---------------------------------------------------------------------------
-- Planning

-- | Plan an ordinary candidate against the committed roots.
planEdit ∷ Store → Window → Candidate → Planned
planEdit = planEditWith standardBounds

-- | 'planEdit' under given bounds. The transaction also marks the region of each cell the candidate changes
-- ('Discovery.candidateEdited'): a region an explicit edit has changed a cell of stays marked while the arena is open. A candidate that
-- changes more than 'maxPlannedCells' is refused ('TooManyCells').
planEditWith ∷ Bounds → Store → Window → Candidate → Planned
planEditWith bounds s win cand = planDeltaMarking bounds (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s) (map regionOfTile (Discovery.candidateEdited cand)) win Ordinary (deltaOf cand)

-- | Whether the boundary changes held leave no room for one more edit, the largest there is. Maintenance runs until they do, and no other
-- transaction before it, so an edit commits in one transaction and is never refused for them.
upkeepOwed ∷ Store → Bool
upkeepOwed s = or [True | FoldChanges _ ← duties s]

-- | Whether a build is live: a closure is prepared and no publication has ended it.
buildLive ∷ Store → Bool
buildLive s = case rPrivate (sRoots s) of
  Building {} → True
  _ → False

-- | Whether 'planClosure' would begin a build now: no build is live, nothing of an earlier one is left and no held boundary
-- change waits for maintenance. Otherwise a request that may seal waits.
buildReady ∷ Store → Bool
buildReady s = rPrivate (sRoots s) == NoBuild && not (upkeepOwed s)

-- | The same for three cells of function ground, which begin over fewer held boundary changes ('functionHeldCap') than an edit does.
-- While it is not so and no build is live, 'planFunctionRoom' is what makes it so.
functionReady ∷ Store → Bool
functionReady s = rPrivate (sRoots s) == NoBuild && rHeld (sRoots s) <= functionHeldCap

-- | What a build that ended was overtaken by, for a request that waits to be prepared again.
data ContentSince
  = -- | No cell has changed since: the cells observed are the store's still, and the request may be prepared again from the newer state.
    ContentSame
  | -- | An edit was committed since: what the request observed is stale, whichever cells it changed.
    ContentChanged
  deriving stock (Eq, Show)

-- | Whether the content is what it was at an authority of this store: that of the plan which began the build ('effAuthority'), whose content
-- revision no step of the build moves. An authority of another arena observed nothing here.
contentSince ∷ Authority → Store → ContentSince
contentSince was s
  | (authArena was, authContent was) == (authArena now, authContent now) = ContentSame
  | otherwise = ContentChanged
  where
    now = hAuthority (storeHeader s)

-- | Whether maintenance has work.
maintenanceOwed ∷ Store → Bool
maintenanceOwed = not . null . duties

duties ∷ Store → [Duty]
duties s = maintenanceDuties pendingSoftCap (sRoots s) (pinnedRoots s)

-- | Whether discovery has work: obligations in its queue, those a closure finished included, or a header the next plan reports as corrupt.
discoveryOwed ∷ Store → Bool
discoveryOwed s = hHead hdr /= hTail hdr || not (headerAgrees (sRoots s))
  where
    hdr = rHeader (sRoots s)

-- | Plan the reclamation of the oldest retired pages the readers no longer hold.
planMaintenance ∷ Store → Window → Planned
planMaintenance = planMaintenanceWith standardBounds

-- | Plan an explicit retry's write probe of the pages whose write failed (see "Plan"'s
-- 'planWriteProbe'): never published.
planWriteProbeFor ∷ Store → [PageNo] → Window → Planned
planWriteProbeFor s = planWriteProbe standardBounds (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s)

-- | 'planMaintenance' under given bounds.
planMaintenanceWith ∷ Bounds → Store → Window → Planned
planMaintenanceWith bounds = maintained bounds pendingSoftCap

-- | Plan the maintenance three cells of function ground wait for: 'planMaintenance', which here folds held boundary changes until no more
-- than 'functionHeldCap' are left, where otherwise it leaves up to 'pendingSoftCap'. Whoever holds the request plans this until
-- 'functionReady', and begins next: each fold lowers what is held, so the request never waits for changes that nothing folds.
planFunctionRoom ∷ Store → Window → Planned
planFunctionRoom = planFunctionRoomWith standardBounds

-- | 'planFunctionRoom' under given bounds.
planFunctionRoomWith ∷ Bounds → Store → Window → Planned
planFunctionRoomWith bounds = maintained bounds functionHeldCap

-- | Maintenance that leaves so many held boundary changes at most.
maintained ∷ Bounds → Int → Store → Window → Planned
maintained bounds most s = planMaintenancePinned bounds most (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s)

-- | Why a window cannot be used for a store or a pinned version.
data WindowRefusal
  = -- | The window was made for another arena or source.
    WindowOfAnotherStore
  | -- | The window was filled for another version: the window's, the one asked for.
    WindowOfAnotherVersion !Word64 !Word64
  deriving stock (Eq, Show)

windowRefusal ∷ StoreIdentity → Word64 → Window → Maybe WindowRefusal
windowRefusal ident version win
  | windowIdentity win /= ident = Just WindowOfAnotherStore
  | windowVersion win /= version = Just (WindowOfAnotherVersion (windowVersion win) version)
  | otherwise = Nothing

-- | The view of the store's state.
below ∷ Store → Window → Window
below s = stateView (sIdent s) (sRoots s) (pinnedRoots s)

-- | A reader's view of its pinned version.
pinView ∷ Store → Pins → Window → Window
pinView s p = readView (readerFingerprint s p) (pinHw p) (pinTrust p)

-- | The view of a live build's candidate, which nothing the committed roots answered is true of.
candidateView ∷ Store → Pins → Window → Window
candidateView s p = windowFactsFor (readerFingerprint s p) . below s

-- | A window for the committed version of the store.
storeWindow ∷ Store → Window
storeWindow s = windowTrust (rootTrust (sRoots s)) (emptyWindow (sIdent s) (rVersion (sRoots s)))

-- | The provider #661's operations read the committed records through. A record the
-- window cannot supply is 'Unavailable', never absent. A window of another store or
-- version is refused, never read.
providerAt ∷ Store → Window → Either WindowRefusal Provider
providerAt s win = maybe (Right (providerFor (below s win) (rHeader (sRoots s)) (committedRoot s))) Left (windowRefusal (sIdent s) (rVersion (sRoots s)) win)

-- | Why a committed-store lookup of a missing record cannot say what to fetch: the window is not this store's, or the key is
data MissingRefusal = MissingWindow !WindowRefusal
  deriving stock (Eq, Show)

-- | Why a record is unavailable: the page to fetch, or an integrity failure.
missingAt ∷ Store → Window → Lookup → Either MissingRefusal (Either IntegrityWhy (Maybe PageNo))
missingAt s win key =
  maybe (Right (missingPage (below s win) (rHeader (sRoots s)) (committedRoot s) key)) (Left . MissingWindow) (windowRefusal (sIdent s) (rVersion (sRoots s)) win)

-- | Plan the removal of one whole cell with its minimum connection obligation, as
-- one candidate. Removing air or an already removed cell is 'NoWork'.
planRemoval ∷ Env → Store → Window → TileCoord → Planned
planRemoval = planRemovalWith standardBounds

-- | 'planRemoval' under given bounds.
--
-- A removal reads logical records (union-find chains, floor runs) before it can say what it writes, and every page of every read
-- stays in the caller's window until staging ends. Its READ phase is therefore bounded like the rest: the records it has read
-- are facts ('Checkpoint'), the provider answers from them first, and the phase ends in one of three ways: staging needs a
-- page and the window cannot take it (a 'Checkpoint' of what was read; the caller continues through a fresh window and staging
-- replays from the facts), staging completes holding more than 'readResiduePages' read pages (the same checkpoint, so the
-- edit phase starts from an empty window), or staging completes. A checkpoint that would carry no new fact is the typed
-- window result, never a loop. The record facts of a plan are for the retries of THAT plan.
planRemovalWith ∷ Bounds → Env → Store → Window → TileCoord → Planned
planRemovalWith bounds env s win0 tile = withWindow s win0 $ \_ →
  let (fp, win, prov) = readPhase s win0
   in case stageRemovalTraced env (rHeader (sRoots s)) prov (readCapped bounds (editAllowance env)) tile of
        (Left refusal, _) → Refused (refusalOf refusal)
        (Right NoChange, _) → NoWork
        (Right (EditSuspended key), rs) → suspendedReads bounds s fp win rs key
        (Right (Discovery.Staged cand), rs) → settleReads bounds fp win rs (planEditWith bounds s win cand)

-- | Plan the narrowing of one cell to a corner mask with its connection obligation, as one candidate: the run holding the
-- cell is split and the neighbours that carry the same payload are coalesced, the void the cell held is joined to the new one,
-- and the obligation to inspect its faces is written with them. It is one atomic edit, and a cell that is not a narrowing (air,
-- a mask that is not a strict subset of the cell's corners, or a cell the target equals) is 'NoWork'. A target of mask 0 is the
-- removal of the cell. Its read phase and its bounds are the removal's ('planRemovalWith'), over the larger figures
-- ('maxEditWrites', 'maxEditReads') of an edit in a history that holds narrowed cells.
planNarrowing ∷ Env → Store → Window → TileCoord → CornerMask → Planned
planNarrowing = planNarrowingWith standardBounds

-- | 'planNarrowing' under given bounds.
planNarrowingWith ∷ Bounds → Env → Store → Window → TileCoord → CornerMask → Planned
planNarrowingWith bounds env s win0 tile target = withWindow s win0 $ \_ →
  let (fp, win, prov) = readPhase s win0
   in case stageNarrowingTraced env (rHeader (sRoots s)) prov (readCapped bounds (editAllowance env)) tile target of
        (Left refusal, _) → Refused (refusalOf refusal)
        (Right NarrowRefused, _) → NoWork
        (Right (NarrowSuspended key), rs) → suspendedReads bounds s fp win rs key
        (Right (NarrowStaged cand), rs) → settleReads bounds fp win rs (planEditWith bounds s win cand)

-- | The result of planning a replacement of one or two observed cells: the planner's own results, and the ordinary 'Planned' of
-- the transaction that commits it.
data Placed
  = -- | A fresh, matched request that adds solid and fails the local detour test ('Discovery.MaySeal'). Nothing was
    -- planned, no page was claimed and the committed root is as it was. Distinct from 'NoWork', which a request that
    -- changes no cell gets, and from every refusal.
    PlacedMaySeal
  | -- | An observed cell is not the cell the committed records resolve: nothing was planned.
    PlacedStale
  | -- | The request is malformed (a cell the source cannot hold, a duplicate position, an empty request) or names more than
    -- 'maxPlannedCells' cells: nothing was planned.
    PlacedInvalid
  | -- | Everything else, as every planner reports it: a plan, no work (the request changes nothing), a page to fetch, a
    -- checkpoint, or a typed refusal (capacity, integrity, stale window).
    PlacedBy !Planned
  deriving stock (Eq, Show)

-- | Plan the replacement of one or two observed cells by their exact final cells as ONE candidate: both entries are
-- resolved against the same committed version, the certificate decides whether the exchange may proceed, and one transaction
-- writes every run and obligation of both points, so one version carries the pair. Its read phase and its bounds are the
-- removal's ('planRemovalWith') over the same figures ('maxEditWrites', 'maxEditReads').
planReplacement ∷ Env → Store → Window → [CellReplacement] → Placed
planReplacement = planReplacementWith standardBounds

-- | 'planReplacement' under given bounds.
planReplacementWith ∷ Bounds → Env → Store → Window → [CellReplacement] → Placed
-- the staging of a function source takes three cells; the bounds of a transaction are a pair's
planReplacementWith bounds env s win0 entries = case stagedOver maxPlannedCells bounds env s win0 entries of
  Left answer → answer
  Right ((fp, win), rs, cand) → PlacedBy (settleReads bounds fp win rs (planEditWith bounds s win cand))

-- | The candidate staging answers for a request of so many cells at most over the store's committed records, with the read phase that gave it. Any
-- other answer is the plan's own.
stagedOver ∷ Int → Bounds → Env → Store → Window → [CellReplacement] → Either Placed ((Fingerprint, Window), ReadSet, Candidate)
stagedOver most bounds env s win0 entries = case withWindow s win0 (const NoWork) of
  NoWork
    -- counted before it is walked
    | not (null (drop most entries)) → Left PlacedInvalid
    | otherwise → case stageReplacementTraced env (rHeader (sRoots s)) prov (readCapped bounds (editAllowance env)) entries of
        (Left refusal, _) → Left (PlacedBy (Refused (refusalOf refusal)))
        (Right (Discovery.PlaceStaged cand), rs) → Right ((fp, win), rs, cand)
        (Right outcome, rs) → Left (placed bounds s phase rs outcome)
  refused → Left (PlacedBy refused)
  where
    phase@(fp, win, prov) = readPhase s win0

-- | Answer from the store's read phase, if the window is one of the store's.
inPhase ∷ Store → Window → ((Fingerprint, Window, Provider) → Placed) → Placed
inPhase s win0 answer = case withWindow s win0 (const NoWork) of
  NoWork → answer (readPhase s win0)
  refused → PlacedBy refused

-- | What a staged replacement is for the store, with the records its read phase was answered.
placed ∷ Bounds → Store → (Fingerprint, Window, Provider) → ReadSet → Discovery.PlaceOutcome → Placed
placed bounds s (fp, win, _) rs = \case
  Discovery.PlaceInvalid → PlacedInvalid
  Discovery.PlaceStale → PlacedStale
  Discovery.PlaceUnchanged → PlacedBy NoWork
  Discovery.MaySeal → PlacedMaySeal
  Discovery.PlaceSuspended key → PlacedBy (suspendedReads bounds s fp win rs key)
  Discovery.PlaceStaged cand → PlacedBy (settleReads bounds fp win rs (planEditWith bounds s win cand))

-- | Plan the replacement of one or two observed cells, a cut that may seal included. Every answer is 'planReplacement''s, except that
-- a request it answers with 'PlacedMaySeal' begins a build: the plan writes the first private records of its closure.
planClosure ∷ Env → Store → Window → [CellReplacement] → Placed
planClosure = planClosureWith standardBounds

-- | 'planClosure' under given bounds.
planClosureWith ∷ Bounds → Env → Store → Window → [CellReplacement] → Placed
planClosureWith bounds env s win0 entries = case rPrivate roots of
  NoBuild | not (upkeepOwed s) → inPhase s win0 $ \phase@(fp, win, prov) →
    -- the replacement is certified once, whether it begins a build or not
    case beginClosureTraced env (rHeader roots) prov (readCapped bounds (editAllowance env)) entries of
      -- the build begins with the marks of the regions its cells are in, in its candidate: published with them at the switch, never before
      (Right (ClosureBegun ws), rs) → PlacedBy (settleReads bounds fp win rs (privately s ws (prepare bounds s win (Preparation (CandidateBegins (requested s ws) (sealingMarks ws)) (workEntries s ws) Nothing []))))
      (Right (ClosureDecided outcome), rs) → placed bounds s phase rs outcome
      (Left refusal, _) → PlacedBy (Refused (refusalOf refusal))
  Building {} → orWaits BuildActive
  _ → orWaits MaintenanceDue
  where
    roots = sRoots s
    -- only a request that may seal has to wait
    orWaits why = case planReplacementWith bounds env s win0 entries of
      PlacedMaySeal → PlacedBy (Refused (Capacity why))
      decided → decided

-- | What the next step of a build is.
data BuildStep
  = -- | No build is live: none began, or a publication that changed what it was pinned to ended it. Nothing was planned.
    BuildEnded
  | -- | The plan of the next step: private records, records the candidate takes, or the switch to the complete candidate, whose
    -- effects say the terrain changed.
    BuildBy !Planned
  | -- | The backing cannot hold the build: the plan ends it, and maintenance gives its pages back. The figures are the step's.
    BuildExhausted !CapacityWhy !Planned
  deriving stock (Eq, Show)

-- | Plan the next step of the live build from the committed roots and its private records alone.
planBuildStep ∷ Env → Store → Window → BuildStep
planBuildStep = planBuildStepWith standardBounds

-- | 'planBuildStep' under given bounds.
planBuildStepWith ∷ Bounds → Env → Store → Window → BuildStep
planBuildStepWith = planBuildStepThrough id id

-- | The same, reading the private records and the candidate's records through the functions given.
planBuildStepThrough ∷ (Discovery.WorkProvider → Discovery.WorkProvider) → (Provider → Provider) → Bounds → Env → Store → Window → BuildStep
planBuildStepThrough throughWork throughRecords bounds env s win0 = case rPrivate roots of
  Building request next taken → exhausting bounds s win (withWindow s win0 (const (maybe (work next) (publishing . takes request next) taken)))
  _ → BuildEnded
  where
    roots = sRoots s
    (fp, win, _) = readPhase s win0
    -- the control record, read once, and the cursor it opens
    private = held {Discovery.workRecord = \key → if key == Discovery.WorkProgress then control else Discovery.workRecord held key}
      where
        held = throughWork (workFor (below s win) roots)
        control = Discovery.workRecord held Discovery.WorkProgress
    opened = case rPrivate roots of
      Building _ next _ → closureOpen (pinHeader next) private
      _ → Left ClosureIncomplete
    units = min closureStepUnits (windowWorkAtLeast 1 win0)
    allow = readCapped bounds (editAllowance env)
    -- publication never runs short of reads above this: a step that may read less is refused before it begins
    publishing planned
      | allowReads allow < publicationReads = Refused (refusalOf (Discovery.CapacityBlocked Discovery.CapacityReads publicationReads (allowReads allow)))
      | otherwise = planned
    contradiction = Refused (Integrity (RecordsContradict TreeWork))
    -- the next private records, with the header the build is pinned to
    work next =
      let hdr = pinHeader next
          prov = providerFacts (below s win) hdr (committedRoot s)
          written rs ws = smaller (settleReads bounds fp win rs (privately s ws (prepare bounds s win (Preparation CandidateKept (workEntries s ws) (completed ws) []))))
       in case stepClosureWithin units env hdr prov private allow {allowWrites = closureStepUnits} of
            (Left refusal, _) → Refused (refusalOf refusal)
            (Right (ClosureAdvanced ws), rs) → written rs ws
            -- the units before it stand, so a full window writes them instead of waiting
            (Right (ClosureSuspended missing ws), rs)
              | windowFull bounds win, not (null ws) → written rs ws
              | otherwise → case missing of
                  MissingTerrain asked → suspendedReads bounds s fp win rs asked
                  MissingPrivate key → waiting bounds fp win rs (missingWork (below s win) roots key)
            -- the roots say when the records are complete
            (Right _, _) → contradiction
    completed ws = if Stored.Complete `elem` [Stored.progressPhase p | (_, Just (Stored.WorkState p)) ← ws] then Just Opening else Nothing
    -- the candidate's own trees take the next outputs, or fold the boundary changes they hold first
    takes request next taken = case candidateHeld (candidateView s next win) (pinRootOf TreePending next) pendingSoftCap of
      Left stop' → waiting bounds fp win noReads (stopWhy stop')
      Right held
        | held > pendingSoftCap → smaller (prepare bounds s win (Preparation (CandidateFolds (min foldUnitEntries units)) [] (Just taken) []))
        | otherwise → case taken of
            Opening → either unfinished (clear 0 [] units . snd) opened
            Clearing grown t → clear grown [] units t
            Writing grown t → go grown [] units t
      where
        -- the run outputs come first; each deletes what it replaces, and the writes begin once none is left, in a step of their own
        clear grown acc n t
          | n == 0 = taking acc (Clearing grown t)
          | otherwise = case output t of
              Right (Just ((key@(KeyRun _ _), _), t')) → clear grown ((key, Nothing) : acc) (n - 1) t'
              Left why → short acc (Clearing grown t) why
              _ → either (short acc (Clearing grown t)) (taking acc . Writing grown . snd) opened
        go grown acc n t
          | n == 0 = taking acc (Writing grown t)
          | otherwise = case output t of
              Right (Just (write, t')) → go grown (write : acc) (n - 1) t'
              Left why → short acc (Writing grown t) why
              Right Nothing
                | null acc → either unfinished (switch grown . fst) opened
                | otherwise → taking acc (Writing grown t)
        output t = closureOutput (pinHeader next) private t
        -- the build's request is the one it began with, and the candidate holds the cells it asks for, or its control record was not complete
        switch grown hdr = case Discovery.workRecord private Discovery.WorkProgress of
          Discovery.WorkFound (Stored.WorkState p) | packRequest (siPalette (sIdent s)) (Stored.progressEntries p) == request → holding (Stored.progressEntries p)
          _ → contradiction
          where
            holding entries = holdingCells throughRecords bounds env s win0 next hdr entries (planSwitch bounds (sIdent s) roots (pinnedRoots s) next grown hdr win0)
        -- a full window writes the outputs before a missing page instead of waiting for it
        short acc at = \case
          ClosureUnsupplied _ | not (null acc), windowFull bounds win → taking acc at
          why → unfinished why
        taking acc t = smaller (prepare bounds s win (Preparation (CandidateTakes (ordinaryCells (siPalette (sIdent s))) (reverse acc) [] Nothing) [] (Just t) []))
    unfinished = \case
      ClosureUnsupplied key → waiting bounds fp win noReads (missingWork (below s win) roots key)
      _ → contradiction
    -- a step past a bound, or past the room on the disk, is planned again with half the work, through a checkpoint that releases what the
    -- window held: only a step of one unit ends the build
    smaller = \case
      Refused why | shrinkable why || noRoom why, units > 1 → Checkpoint (Facts fp [FactChunk (units `div` 2)] noReadFacts)
      other → other
    noRoom = \case Capacity DiskFull {} → True; _ → False

-- | A step of a live build, or its end when the backing has no room for the step: the plan that ends the build writes no page.
exhausting ∷ Bounds → Store → Window → Planned → BuildStep
exhausting bounds s win = \case
  Refused (Capacity why@DiskFull {}) → case planDiscard bounds (sIdent s) (sRoots s) (pinnedRoots s) win of
    refused@(Refused _) → BuildBy refused
    discard → BuildExhausted why discard
  planned → BuildBy planned

-- | What follows once a candidate under a header holds the final cell of every entry: a page or a chunk of the ground a cell waits for is asked
-- for, and another cell contradicts the build's records. Ground is read for a cell the candidate leaves to it, and at the entries' own tiles
-- alone. The candidate's records are read through the function given.
holdingCells ∷ (Provider → Provider) → Bounds → Env → Store → Window → Pins → Header → [CellReplacement] → Planned → Planned
holdingCells through bounds env s win0 next hdr entries held = go entries
  where
    (fp, win, _) = readPhase s win0
    view = candidateView s next win
    prov = through (providerFor view hdr (`pinRootOf` next))
    go [] = held
    go (entry : rest) = case Discovery.observedValue (Discovery.queryResolvedCell env prov (replaceTile entry)) of
      Right cell | cell == replaceFinal entry → go rest
      Left (Discovery.MissingRecord (LookupChunk region)) → ChunkNeeded region
      Left (Discovery.MissingRecord asked) → waiting bounds fp win noReads (missingPage view hdr (`pinRootOf` next) asked)
      _ → Refused (Integrity (RecordsContradict TreeWork))

-- | The most lookups one step of a publication makes: one for each output it may take, and those that open the candidate. A switch takes no
-- output: it opens the candidate, finds the end of the outputs and looks at the cells asked for, which are two at most.
publicationReads ∷ Int
publicationReads = closureStepUnits + candidateOpenReads

-- | What opens a finished candidate: its control record and its first gain.
candidateOpenReads ∷ Int
candidateOpenReads = 2

-- | Plan the end of the live build without its candidate. There is nothing to end when none is live.
planAbandon ∷ Store → Window → Planned
planAbandon s win = case rPrivate (sRoots s) of
  Building {} → withWindow s win (const (planDiscard standardBounds (sIdent s) (sRoots s) (pinnedRoots s) win))
  _ → NoWork

-- | The most units a closure's step makes, and the most private records it writes. A step that does not fit is planned again with half the
-- units, down to one, which writes at most five records.
closureStepUnits ∷ Int
closureStepUnits = 64

-- | The regions of the cells the request in the control record a build begins with changes.
sealingMarks ∷ [WorkWrite] → [RegionCoord]
sealingMarks ws = map regionOfTile (Discovery.sealingEdited (concat [Stored.progressEntries p | (_, Just (Stored.WorkState p)) ← ws]))

-- | The request in the control record a build begins with, packed.
requested ∷ Store → [WorkWrite] → ShortByteString
requested s ws = packRequest (siPalette (sIdent s)) (concat [Stored.progressEntries p | (_, Just (Stored.WorkState p)) ← ws])

prepare ∷ Bounds → Store → Window → Preparation → Planned
prepare bounds s win p = planPreparation bounds (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s) Ordinary p win

workEntries ∷ Store → [WorkWrite] → [(ByteString, Maybe ByteString)]
workEntries s = concatMap (uncurry (encodeWork (siPalette (sIdent s))))

-- | The plan that writes these private records, or its refusal when the pages cannot hold one of them.
privately ∷ Store → [WorkWrite] → Planned → Planned
privately s ws planned
  | all (maybe True (storableWork (siPalette (sIdent s))) . snd) ws = planned
  | otherwise = Refused (Invalid UnsupportedRecordKind)

noReads ∷ ReadSet
noReads = ReadSet [] [] [] [] [] []

stopWhy ∷ Stop → Either IntegrityWhy (Maybe PageNo)
stopWhy stop' = whyMissing [Left stop']

-- | A read that waits: for its page, when the window can take it, else through a checkpoint of what was read.
waiting ∷ Bounds → Fingerprint → Window → ReadSet → Either IntegrityWhy (Maybe PageNo) → Planned
waiting bounds fp win rs = waitingWith bounds fp win (packReads (windowCells win) rs)

waitingWith ∷ Bounds → Fingerprint → Window → PackedReads → Either IntegrityWhy (Maybe PageNo) → Planned
waitingWith bounds fp win reads' = \case
  Right (Just p)
    | windowFull bounds win → checkpointPacked bounds fp win reads'
    | otherwise → Pending p
  Right Nothing → Refused (Integrity CorruptCounters)
  Left why → Refused (Integrity why)

-- | The window as the read phase of a plan sees it (its read facts kept only for this very state), its fingerprint, and the
-- provider over it: the facts first, then the pages.
readPhase ∷ Store → Window → (Fingerprint, Window, Provider)
readPhase s win0 =
  let fp = fingerprintOf (sIdent s) (sRoots s) (pinnedRoots s)
      win = below s win0
   in (fp, win, providerFacts win (rHeader (sRoots s)) (committedRoot s))

-- | How many of the answers a read phase was given the window does not carry as facts yet.
newReadFacts ∷ Window → ReadSet → Int
newReadFacts win rs = fst (packedReadsFresh (packReads (windowCells win) rs) win)

-- | A read phase's checkpoint: every record it resolved, as facts the next window carries. With no new fact it is the typed window
-- result (the window cannot hold one read, so no retry helps); with more facts than the plan's RAM may hold it is the shrinkable
-- 'TxnRamExceeded' (a discovery batch halves its work; a removal reads too few for it to happen).
checkpointReads ∷ Bounds → Fingerprint → Window → ReadSet → Planned
checkpointReads bounds fp win = checkpointPacked bounds fp win . packReads (windowCells win)

checkpointPacked ∷ Bounds → Fingerprint → Window → PackedReads → Planned
checkpointPacked bounds fp win packed
  | fresh == 0 = Refused (Capacity (windowShort bounds win))
  | windowReadFactBytes win + freshBytes > maxReadFactBytes = Refused (Capacity (TxnRamExceeded (windowReadFactBytes win + freshBytes) maxReadFactBytes))
  | otherwise = Checkpoint (Facts fp [] packed)
  where
    -- packed at creation: nothing typed leaves the planner, and the ceiling counts the bytes the facts hold
    (fresh, freshBytes) = packedReadsFresh packed win

-- | What a plan read, and how far the lookup it waits for got when that is an area's.
readsAt ∷ Store → Window → ReadSet → Lookup → PackedReads
readsAt s win rs = \case
  LookupArea tile | Just at ← areaProgress (below s win) (rHeader (sRoots s)) (committedRoot s) tile → withAreaProgress tile at packed
  _ → packed
  where
    packed = packReads (windowCells win) rs

-- | A read phase the model suspended: the page when the window can take it, else a checkpoint of what was read. A chunk of a function
-- source's ground is no page: the plan names its region ('ChunkNeeded'), and nothing is planned. The one rule for every plan.
suspendedReads ∷ Bounds → Store → Fingerprint → Window → ReadSet → Lookup → Planned
suspendedReads bounds s fp win rs = \case
  LookupChunk region → ChunkNeeded region
  key → either (const (Refused (Stale ForeignWindow))) (waitingWith bounds fp win (readsAt s win rs key)) (missingAt s win key)

-- | The end of a read phase: more read pages than the residue a promised bound leaves for the edit hand what was read on as facts,
-- so the edit starts from an empty window; otherwise the edit goes on.
settleReads ∷ Bounds → Fingerprint → Window → ReadSet → Planned → Planned
settleReads bounds fp win rs next
  | windowSize win > bdReadResidue bounds && newReadFacts win rs > 0 = checkpointReads bounds fp win rs
  | otherwise = next

-- | Plan one discovery batch: as many structural updates as #661's limits and this
-- plan's page and RAM bounds allow (at most 64), the continuation staying in the
-- obligation records. When a batch does not fit the transaction bounds it is
-- planned again with fewer writes, so a bound that is tighter than 64 updates
-- stops the batch earlier. Its read phase is the removal's ('planRemovalWith').
planDiscovery ∷ Env → Store → Window → Planned
planDiscovery = planDiscoveryWith standardBounds

-- | 'planDiscovery' under given bounds.
planDiscoveryWith ∷ Bounds → Env → Store → Window → Planned
planDiscoveryWith bounds env s win0 = withWindow s win0 $ \_ →
  let (fp, win, prov) = readPhase s win0
   in go fp win prov (min (allowWrites full) (windowWorkAtLeast discoveryUnitWrites win0))
  where
    full = allowanceOf (envLimits env)
    go fp win prov writes =
      case stepDiscoveryTraced env (rHeader (sRoots s)) prov (readCapped bounds full) {allowWrites = writes} of
        (Left refusal, _) → Refused (refusalOf refusal)
        (Right Idle, _) → NoWork
        (Right (Stalled key), rs) → suspendedReads bounds s fp win rs key
        (Right (Progress cand _), rs) → case settleReads bounds fp win rs (planDeltaPinned bounds (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s) win Ordinary (deltaOf cand)) of
          Refused why
            -- a smaller batch is taken only through a CHECKPOINT that publishes the reduced allowance ('FactChunk': the work limit of the window)
            -- and releases the memos the window held, and the next call plans it in that fresh window (the reads it made are carried as facts)
            | tooBig why && reportWrites (candidateReport cand) > discoveryUnitWrites →
                Checkpoint (Facts fp [FactChunk (max discoveryUnitWrites (reportWrites (candidateReport cand) `div` 2))] noReadFacts)
          other → other
    tooBig = shrinkable

-- | Plan the processing of one chunk of a function source: what 'Discovery.stageChunk' stages, as one candidate in one transaction.
-- The chunk is recorded as processed, its want removed and its obligation queued; no cell changes, no region is marked and the
-- content revision stays. A chunk with nothing to record is 'NoWork'; one the environment was not given, or a record it reads that
-- is, is the chunk's region ('ChunkNeeded') or the page to fetch. Over a recipe's environment the plan is refused as invalid
-- ('ChunkOverRecipe'). It writes at most a unit of discovery's records ('discoveryUnitWrites') and reads fewer than one, so it
-- cannot shrink and is held to that unit's bounds; its read phase is the removal's ('planRemovalWith').
planChunk ∷ Env → Store → Window → RegionCoord → Planned
planChunk = planChunkWith standardBounds

-- | 'planChunk' under given bounds.
planChunkWith ∷ Bounds → Env → Store → Window → RegionCoord → Planned
planChunkWith bounds env s win0 region = withWindow s win0 $ \_ →
  let (fp, win, prov) = readPhase s win0
   in case stageChunkTraced env (rHeader (sRoots s)) prov (readCapped bounds (editAllowance env)) region of
        (Left refusal, _) → Refused (refusalOf refusal)
        (Right ChunkUnchanged, _) → NoWork
        (Right Discovery.ChunkOverRecipe, _) → Refused (Invalid ChunkOverRecipe)
        (Right (ChunkSuspended key), rs) → suspendedReads bounds s fp win rs key
        (Right (ChunkStaged cand), rs) → settleReads bounds fp win rs (planDeltaPinned bounds (sCfg s) (sIdent s) (sRoots s) (pinnedRoots s) win Ordinary (deltaOf cand))

editAllowance ∷ Env → Allowance
editAllowance = allowanceOf . envLimits

-- | The allowance of a read phase under the plan's bounds: it never reads more records than the bounds' read cap, because #661 holds
-- them typed while it reads ('maxTypedReads'). A discovery batch that reaches the cap ends early as progress.
readCapped ∷ Bounds → Allowance → Allowance
readCapped bounds a = a {allowReads = min (allowReads a) (bdMaxReads bounds)}

-- | Run a planner over the committed provider, refusing a window of another store or
-- version, or a header that miscounts its queue, before anything is read.
withWindow ∷ Store → Window → (Provider → Planned) → Planned
withWindow s win f = case windowRefusal (sIdent s) (rVersion (sRoots s)) win of
  Just WindowOfAnotherStore → Refused (Stale ForeignWindow)
  Just (WindowOfAnotherVersion a b) → Refused (Stale (StaleWindow a b))
  Nothing
    | headerAgrees (sRoots s) → f (providerFor (below s win) (rHeader (sRoots s)) (committedRoot s))
    | otherwise → Refused (Integrity CorruptCounters)

refusalOf ∷ Refusal → PlanRefusal
refusalOf = refusalToPlan

-- ---------------------------------------------------------------------------
-- Admission and the transaction

-- | Why a plan was not admitted. A refusal changes nothing.
data AdmitRefusal
  = -- | Another mutating transaction is active, or a growth is being executed.
    BusyTransaction
  | BusyGrowth
  | -- | The plan was made against another version, authority or store.
    StalePlan
  | -- | New history is paused for a condition.
    Paused !Condition
  | -- | The pages the plan stages do not fit the allowance beside the protected
    -- reserve: pages needed, available.
    NoCapacity !Word64 !Word64
  deriving stock (Eq, Show)

-- | Claim a plan's pages for the one active transaction. The plan must have been
-- made against exactly the committed roots; an ordinary plan must leave the
-- protected reserve untouched; a paused store admits nothing ordinary.
admit ∷ Plan → Store → Either AdmitRefusal (TxnId, Store)
admit plan s
  | isJust (sActive s) = Left BusyTransaction
  | growing (sGrowth s) = Left BusyGrowth
  | plIdentity plan /= PlanIdentity (sIdent s) (rVersion (sRoots s)) (hAuthority (rHeader (sRoots s))) = Left StalePlan
  | Just c ← blocking = Left (Paused c)
  | claim > availablePages (sCfg s) (plClass plan) (sRoots s) = Left (NoCapacity claim (availablePages (sCfg s) (plClass plan) (sRoots s)))
  | otherwise =
      let tid = TxnId (sIdent s) (sNextTxn s)
          pages = Map.fromList [(p, PsStaged) | (p, _) ← plPages plan]
       in Right (tid, s {sActive = Just (Active tid plan pages False), sNextTxn = sNextTxn s + 1})
  where
    claim = fromIntegral (mClaimed (plMeasure plan)) ∷ Word64
    growing GrowthIdle = False
    growing (GrowthReleasing _) = False
    growing (GrowthExecuting _ _) = True
    blocking = case plClass plan of
      Ordinary → listToMaybe' (Set.toDescList (sConditions s))
      Maintenance → if Set.member CondIntegrity (sConditions s) then Just CondIntegrity else Nothing
    listToMaybe' (x : _) = Just x
    listToMaybe' [] = Nothing

-- | What a reported outcome did.
data EventResult
  = Applied
  | -- | The same outcome was already recorded.
    Duplicate
  | -- | The transaction or the page is not one the store holds (stale, published,
    -- aborted or foreign): nothing changed.
    Unknown
  deriving stock (Eq, Show)

-- | What the owner's worker reports for one page write.
data WriteOutcome = WriteDone | WriteFailed
  deriving stock (Eq, Show)

withActive ∷ TxnId → Store → (Active → (EventResult, Active)) → (EventResult, Store)
withActive tid s f = case sActive s of
  Just a | acId a == tid → let (r, a') = f a in (r, s {sActive = Just a'})
  _ → (Unknown, s)

-- | A page's write was handed to a worker.
dispatchWrite ∷ TxnId → PageNo → Store → (EventResult, Store)
dispatchWrite tid p s = withActive tid s $ \a → case Map.lookup p (acPages a) of
  Just PsStaged → (Applied, a {acPages = Map.insert p PsInFlight (acPages a)})
  Just _ → (Duplicate, a)
  Nothing → (Unknown, a)

-- | A page's write finished or failed. Only an in-flight page can complete.
completeWrite ∷ TxnId → PageNo → WriteOutcome → Store → (EventResult, Store)
completeWrite tid p outcome s = withActive tid s $ \a → case Map.lookup p (acPages a) of
  Just PsInFlight → (Applied, a {acPages = Map.insert p (if outcome == WriteDone then PsWritten else PsFailed) (acPages a)})
  Just PsStaged → (Unknown, a)
  Just _ → (Duplicate, a)
  Nothing → (Unknown, a)

-- | A request to cancel. It is recorded and releases nothing: the claims stay until
-- 'abortTransaction' once the I/O has drained, or the owner publishes anyway.
requestCancel ∷ TxnId → Store → (EventResult, Store)
requestCancel tid s = withActive tid s $ \a →
  if acCancel a then (Duplicate, a) else (Applied, a {acCancel = True})

-- | Whether the owner may decide to publish.
data Eligibility
  = Eligible
  | -- | Pages not yet written or still in flight.
    StillWriting !Int
  | -- | Pages whose writes failed.
    WriteFailures [PageNo]
  | NoSuchTransaction
  deriving stock (Eq, Show)

-- | A transaction is eligible only when every page it must write has completed
-- successfully and none is in flight. This is not publication.
eligibility ∷ TxnId → Store → Eligibility
eligibility tid s = case sActive s of
  Just a | acId a == tid →
    let states = Map.toList (acPages a)
        failed = [p | (p, PsFailed) ← states]
        unwritten = length [() | (_, st) ← states, st /= PsWritten, st /= PsFailed]
     in if not (null failed)
          then WriteFailures failed
          else if unwritten > 0 then StillWriting unwritten else Eligible
  _ → NoSuchTransaction

-- | What publishing made authoritative.
data Published = Published
  { pubEffects ∷ !Effects
  , pubVersion ∷ !Word64
  , pubRetiredPages ∷ !Word64
  }
  deriving stock (Eq, Show)

data PublishRefusal
  = PublishNoSuchTransaction
  | PublishNotEligible !Eligibility
  | -- | The committed roots are no longer the plan's base.
    PublishStale
  deriving stock (Eq, Show)

-- | The owner's publication of an eligible transaction: the new roots become
-- authoritative at once, the replaced record pages are retired (their pending
-- obligation is in the new roots' retirement tree) and the transaction ends. The
-- owner decides it against cancellation and closure exactly once; this function is
-- that decision's effect.
publish ∷ TxnId → Store → Either PublishRefusal (Published, Store)
publish tid s = case sActive s of
  Just a | acId a == tid → case eligibility tid s of
    Eligible
      | plIdentity (acPlan a) /= PlanIdentity (sIdent s) (rVersion (sRoots s)) (hAuthority (rHeader (sRoots s))) → Left PublishStale
      | otherwise →
          let p = acPlan a
              next = evaluated (plNext p)
              done = evaluated (Published (plEffects p) (rVersion next) (fromIntegral (mReplacedRecord (plMeasure p))))
              s' = s {sRoots = next, sActive = Nothing}
           in done `seq` s' `seq` Right (done, s')
    other → Left (PublishNotEligible other)
  _ → Left PublishNoSuchTransaction

data AbortRefusal
  = AbortNoSuchTransaction
  | -- | Writes are still in flight: the pages and buffers are in use and stay
    -- claimed until they drain.
    AbortStillInFlight !Int
  deriving stock (Eq, Show)

-- | Abandon a transaction that has not published. It needs no write: the committed
-- roots were never changed. It is refused while any write is in flight, so no page
-- or buffer is released while it is in use.
abortTransaction ∷ TxnId → Store → Either AbortRefusal Store
abortTransaction tid s = case sActive s of
  Just a | acId a == tid →
    let inflight = length [() | (_, PsInFlight) ← Map.toList (acPages a)]
     in if inflight > 0 then Left (AbortStillInFlight inflight) else Right $! s {sActive = Nothing}
  _ → Left AbortNoSuchTransaction

-- | The encoded pages the active transaction must write.
activePages ∷ TxnId → Store → Maybe [(PageNo, ByteString)]
activePages tid s = case sActive s of
  Just a | acId a == tid → Just (plPages (acPlan a))
  _ → Nothing

-- | What the owner may inspect of the active transaction.
data ActiveView = ActiveView
  { avId ∷ !TxnId
  , avStaged ∷ !Int
  , avInFlight ∷ !Int
  , avWritten ∷ !Int
  , avFailed ∷ !Int
  , avCancelRequested ∷ !Bool
  , avClaimedPages ∷ !Int
  , avBase ∷ !Authority
  }
  deriving stock (Eq, Show)

activeView ∷ Store → Maybe ActiveView
activeView s = do
  a ← sActive s
  let states = map snd (Map.toList (acPages a))
      count st = length (filter (== st) states)
  Just
    ActiveView
      { avId = acId a
      , avStaged = count PsStaged
      , avInFlight = count PsInFlight
      , avWritten = count PsWritten
      , avFailed = count PsFailed
      , avCancelRequested = acCancel a
      , avClaimedPages = mClaimed (plMeasure (acPlan a))
      , avBase = pidBase (plIdentity (acPlan a))
      }

-- ---------------------------------------------------------------------------
-- Conditions

-- | The conditions that pause new history now.
conditions ∷ Store → [Condition]
conditions = Set.toAscList . sConditions

-- | Record a condition (the effect owner's report): idempotent.
pauseFor ∷ Condition → Store → Store
pauseFor c s = s {sConditions = Set.insert c (sConditions s)}

-- | Clear one condition after the owner has verified it is gone. A larger
-- allowance clears only the capacity condition, through 'commitGrowth'; this is the
-- explicit path for the others.
clearCondition ∷ Condition → Store → Store
clearCondition c s = s {sConditions = Set.delete c (sConditions s)}

-- ---------------------------------------------------------------------------
-- Readers

-- | A pin on one committed version, unforgeable outside this module.
data ReaderToken = ReaderToken
  { rtStore ∷ !StoreIdentity
  , rtSerial ∷ !Word64
  , rtVersion ∷ !Word64
  }
  deriving stock (Eq, Show)

data ReaderRefusal = TooManyReaders !Int
  deriving stock (Eq, Show)

data StaleReader = StaleReader
  deriving stock (Eq, Show)

-- | Pin the committed version. The pin is accounted and bounded.
acquireReader ∷ Store → Either ReaderRefusal (ReaderToken, Store)
acquireReader s
  | Map.size (sReaders s) >= maxReaders = Left (TooManyReaders maxReaders)
  | otherwise =
      let r = sRoots s
          n = sNextReader s
          s' = s {sReaders = Map.insert n (evaluated (pinsFrom r)) (sReaders s), sNextReader = n + 1}
       in s' `seq` Right (ReaderToken (sIdent s) n (rVersion r), s')

-- | Release a pin. Releasing twice, or a token of another store, changes nothing.
releaseReader ∷ ReaderToken → Store → (EventResult, Store)
releaseReader tok s
  | rtStore tok /= sIdent s = (Unknown, s)
  | Map.member (rtSerial tok) (sReaders s) = (Applied, s {sReaders = Map.delete (rtSerial tok) (sReaders s)})
  | otherwise = (Duplicate, s)

pinsOf ∷ Store → ReaderToken → Either StaleReader Pins
pinsOf s tok
  | rtStore tok /= sIdent s = Left StaleReader
  | otherwise = case Map.lookup (rtSerial tok) (sReaders s) of
      Just p | pinVersion p == rtVersion tok → Right p
      _ → Left StaleReader

-- | The version a live token pins.
readerVersion ∷ Store → ReaderToken → Either StaleReader Word64
readerVersion s tok = pinVersion <$> pinsOf s tok

-- | An empty window for a reader's version.
readerWindow ∷ Store → ReaderToken → Either StaleReader Window
readerWindow s tok = (\p → windowTrust (pinTrust p) (emptyWindow (sIdent s) (pinVersion p))) <$> pinsOf s tok

rootsOfPins ∷ Pins → TreeId → Maybe PageNo
rootsOfPins p tree = pinRootOf tree p

-- | What a bounded read through a window answered.
data ReadOutcome a
  = -- | The answer (a confirmed absence is an answer: @Nothing@ or an empty list).
    Read !a
  | -- | A page is missing from the window: fetch it, add it and read again. The
    -- read is pending, never answered as absent.
    ReadNeeds !PageNo
  | -- | A page contradicts its place in the tree: an integrity failure, never an
    -- empty or absent answer.
    ReadCorrupt !IntegrityWhy
  | -- | The token is not a live pin of this store.
    ReadStale
  | -- | The window was made for another store or another version than the pin's.
    ReadWrongWindow !WindowRefusal
  deriving stock (Eq, Show)

readOutcome ∷ Either Stop a → ReadOutcome a
readOutcome (Right a) = Read a
readOutcome (Left (Need p)) = ReadNeeds p
readOutcome (Left (Bad err p)) = ReadCorrupt (BadPage err p)
readOutcome (Left (TooTall t)) = ReadCorrupt (BrokenInvariant t)
readOutcome (Left (Contradiction t)) = ReadCorrupt (RecordsContradict t)
readOutcome (Left (Invariant t)) = ReadCorrupt (BrokenInvariant t)
readOutcome (Left (Over _ _)) = ReadCorrupt CorruptCounters
readOutcome (Left (MemoOver _ _)) = ReadCorrupt CorruptCounters

-- | Run a read against a pinned version, refusing a dead token and a window of another
-- store or version before any page is read.
withPins ∷ Store → ReaderToken → Window → (Pins → Either Stop a) → ReadOutcome a
withPins s tok win f = case pinsOf s tok of
  Left StaleReader → ReadStale
  Right p → case windowRefusal (sIdent s) (pinVersion p) win of
    Just w → ReadWrongWindow w
    Nothing → readOutcome (f p)

-- | The pinned record for a key.
readerLookup ∷ Store → ReaderToken → Window → RecordKey → ReadOutcome (Maybe Record)
readerLookup s tok win key = withPins s tok win (\p → lookupRecord (pinView s p win) (pinHeader p) (rootsOfPins p) key)

-- | The pinned replacement run of a column at or below a level: its two ends and what it does to its levels.
readerFloorRun ∷ Store → ReaderToken → Window → Column → Int64 → ReadOutcome (Maybe (Int64, Int64, RunValue))
readerFloorRun s tok win col z = withPins s tok win (\p → floorRun (pinView s p win) (pinHeader p) (rootsOfPins p) col z)

-- | A bounded ordered read of one record tree from a start (a key, or strictly after
-- one): at most 'maxRangeRecords' records, each costing one bounded successor lookup.
readerRange ∷ Store → ReaderToken → Window → TreeId → RangeStart → Int → ReadOutcome [(RecordKey, Record)]
readerRange s tok win tree start limit = withPins s tok win (\p → rangeRecords (pinView s p win) (pinHeader p) (rootsOfPins p) tree start (min limit maxRangeRecords))

-- | 'readerRange' as a strict fold over the records ('rangeFold'): no list of decoded records is made.
readerRangeFold ∷ Store → ReaderToken → Window → TreeId → RangeStart → Int → (a → RecordKey → Record → a) → a → ReadOutcome a
readerRangeFold s tok win tree start limit step initial = withPins s tok win (\p → rangeFold (pinView s p win) (pinHeader p) (rootsOfPins p) tree start (min limit maxRangeRecords) step initial)

-- | Whether an explicit edit has changed a cell of a region at the pinned version: one point lookup of the region's mark. It reads no run.
readerRegionMarked ∷ Store → ReaderToken → Window → RegionCoord → ReadOutcome Bool
readerRegionMarked s tok win region = withPins s tok win (\p → regionMarked (pinView s p win) (rootsOfPins p) region)

-- | The most records one ranged read returns.
maxRangeRecords ∷ Int
maxRangeRecords = 256

-- | Why a pinned provider or lookup could not be made.
data PinRefusal = PinStale | PinWindow !WindowRefusal
  deriving stock (Eq, Show)

-- | The provider over a pinned version.
readerProviderFor ∷ Store → ReaderToken → Window → Either PinRefusal Provider
readerProviderFor s tok win = do
  p ← either (const (Left PinStale)) Right (pinsOf s tok)
  maybe (Right (providerFacts (pinView s p win) (pinHeader p) (rootsOfPins p))) (Left . PinWindow) (windowRefusal (sIdent s) (pinVersion p) win)

-- | What the answers a reader's window carries were read from.
readerFingerprint ∷ Store → Pins → Fingerprint
readerFingerprint s p = Fingerprint (sIdent s) (pinVersion p) (pinTrust p) []

-- | A reader's window with none of its pages, which carries its answers to these lookups; 'Nothing' when it carried each already or
-- answers none. A read that fills its window goes on from what it was told.
readerCheckpoint ∷ Store → ReaderToken → Window → [Lookup] → Either PinRefusal (Maybe Window)
readerCheckpoint s tok win asked = do
  p ← either (const (Left PinStale)) Right (pinsOf s tok)
  prov ← readerProviderFor s tok win
  let fp = readerFingerprint s p
      answers =
        ReadSet
          [(k, a) | LookupRecord k ← asked, Just a ← [told (fetchRecord prov k)]]
          [((c, z), a) | LookupFloor c z ← asked, Just a ← [told (fetchFloorRun prov c z)]]
          [(t, a) | LookupArea t ← asked, Just a ← [told (fetchArea prov t)]]
          [(k, a) | LookupNext k ← asked, Just a ← [told (fetchNext prov k)]]
          [((kind, axis, up, v), a) | LookupBound kind axis up v ← asked, Just a ← [told (fetchBound prov kind axis up v)]]
          -- ground is the caller's: no page answers a chunk
          []
      packed = foldr (uncurry withAreaProgress) (packReads (windowCells win) answers) [(t, at) | LookupArea t ← asked, isNothing (told (fetchArea prov t)), Just at ← [areaProgress (pinView s p win) (pinHeader p) (rootsOfPins p) t]]
      seen = windowFactsFor fp win
  pure (if fst (packedReadsFresh packed seen) == 0 then Nothing else Just (windowCheckpoint (Facts fp [] packed) win))
  where
    told ∷ Fetch a → Maybe (Maybe a)
    told = \case
      Found a → Just (Just a)
      Absent → Just Nothing
      Unavailable _ → Nothing

-- | Why a pinned record is unavailable: the page to fetch, or an integrity failure.
readerMissing ∷ Store → ReaderToken → Window → Lookup → Either PinRefusal (Either IntegrityWhy (Maybe PageNo))
readerMissing s tok win key = do
  p ← either (const (Left PinStale)) Right (pinsOf s tok)
  maybe (Right (missingPage (pinView s p win) (pinHeader p) (rootsOfPins p) key)) (Left . PinWindow) (windowRefusal (sIdent s) (pinVersion p) win)

-- ---------------------------------------------------------------------------
-- Growth

-- | What a request to enlarge the allowance decided, before any provider work.
data GrowthDecision
  = -- | The same size: an idempotent success that changes nothing.
    GrowthNoOp
  | -- | A well-formed size below the current allowance: the request settles as
    -- @storage_size_not_increased@.
    GrowthNotIncreased
  | -- | A malformed, misaligned, too small or out-of-range size: a validation
    -- refusal before any provider work.
    GrowthInvalid !ConfigError
  | GrowthProposed !GrowthProposal
  deriving stock (Eq, Show)

-- | Propose a larger allowance for this store.
proposeGrowth ∷ Store → Integer → GrowthDecision
proposeGrowth s bytes = case validateSize (sCfg s) bytes of
  -- the size rules (minimum, alignment, offset limit) come first and alone
  Left err → GrowthInvalid err
  Right ()
    | bytes == toInteger (cfgAllowanceBytes (sCfg s)) → GrowthNoOp
    | bytes < toInteger (cfgAllowanceBytes (sCfg s)) → GrowthNotIncreased
    -- only an increase builds a replacement configuration, with the overhead it already has
    | otherwise → case growConfig (sCfg s) bytes of
        Left err → GrowthInvalid err
        Right cfg → GrowthProposed (GrowthProposal (sIdent s) (cfgAllowanceBytes (sCfg s)) (cfgAllowanceBytes cfg) cfg)

data GrowthRefusal
  = GrowthBusyTransaction
  | GrowthAlreadyExecuting
  | -- | An earlier growth's extra reservation is still to be released.
    GrowthReleasePending
  | -- | The proposal was made against another allowance or store: re-propose.
    GrowthStale
  | GrowthNotExecuting
  | GrowthNotReserved
  deriving stock (Eq, Show)

-- | Begin executing a proposal: serialised with mutation, against the allowance as
-- it is now.
beginGrowth ∷ GrowthProposal → Store → Either GrowthRefusal Store
beginGrowth p s
  | isJust (sActive s) = Left GrowthBusyTransaction
  | GrowthExecuting _ _ ← sGrowth s = Left GrowthAlreadyExecuting
  | GrowthReleasing _ ← sGrowth s = Left GrowthReleasePending
  | gpIdentity p /= sIdent s || gpFrom p /= cfgAllowanceBytes (sCfg s) = Left GrowthStale
  | otherwise = Right s {sGrowth = GrowthExecuting p False}

-- | The effect owner obtained the additional reservation. It is accounted as
-- pending and is not spendable until 'commitGrowth'.
growthReserved ∷ Store → Either GrowthRefusal Store
growthReserved s = case sGrowth s of
  GrowthExecuting p _ → Right s {sGrowth = GrowthExecuting p True}
  _ → Left GrowthNotExecuting

-- | Publish the larger allowance. Only a growth whose reservation was reported
-- obtained commits; it clears the capacity pause and nothing else.
commitGrowth ∷ Store → Either GrowthRefusal Store
commitGrowth s = case sGrowth s of
  GrowthExecuting p True
    | gpFrom p /= cfgAllowanceBytes (sCfg s) → Left GrowthStale
    | otherwise →
        Right s {sCfg = gpConfig p, sGrowth = GrowthIdle, sConditions = Set.delete CondCapacity (sConditions s)}
  GrowthExecuting _ False → Left GrowthNotReserved
  _ → Left GrowthNotExecuting

-- | The growth failed or was cancelled before commitment: the old allowance and
-- roots stand. An extra reservation it had obtained stays accounted as pending
-- until the owner reports its release.
growthFailed ∷ Store → Store
growthFailed s = case sGrowth s of
  GrowthExecuting p True → s {sGrowth = GrowthReleasing (gpTo p - gpFrom p)}
  GrowthExecuting _ False → s {sGrowth = GrowthIdle}
  _ → s

-- | The extra reservation was released.
growthReleased ∷ Store → Store
growthReleased s = case sGrowth s of
  GrowthReleasing _ → s {sGrowth = GrowthIdle}
  _ → s

-- | The release itself failed: the pending reservation stays accounted and reported.
growthReleaseFailed ∷ Store → Store
growthReleaseFailed = id

-- | A growth's or a pending extra's release has ended, however it ended: the store's growth state
-- follows what the backend holds, which is the ONE owner of an extra reservation. An extra the
-- backend keeps pending (its bytes as the backend counts them, which may exceed the nominal
-- delta) is being released; nothing pending is idle.
growthReconciled ∷ Maybe Word64 → Store → Store
growthReconciled pending s = s {sGrowth = maybe GrowthIdle GrowthReleasing pending}

-- | What a status request may report of growth.
data GrowthView = GrowthView
  { gvExecuting ∷ !Bool
  , gvPendingBytes ∷ !Word64
  , gvReleasing ∷ !Bool
  }
  deriving stock (Eq, Show)

growthView ∷ Store → GrowthView
growthView s = case sGrowth s of
  GrowthIdle → GrowthView False 0 False
  GrowthExecuting p r → GrowthView True (if r then gpTo p - gpFrom p else 0) False
  GrowthReleasing b → GrowthView False b True

-- ---------------------------------------------------------------------------
-- Feasibility

-- | A requirement that cannot be met by a configuration: what, the figure needed and
-- the figure available. It is retained for the design decision, never relaxed.
data Counterexample = Counterexample
  { cxWhat ∷ !String
  , cxNeeded ∷ !Integer
  , cxAvailable ∷ !Integer
  }
  deriving stock (Eq, Show)

-- | The most RAM the minimum explicit removal reserves: a full window, its pages and
-- the control records.
minimumRemovalRam ∷ Int
minimumRemovalRam = removalRamWith maxEditWrites maxEditReads minimumRemovalPages

-- | The RAM the smallest unit of discovery (one connection inspection: 'worstEdgeWrites' writes, 'worstEdgeReads' reads) reserves,
-- by the same account: a full window, its pages, the control records and the read facts it retains.
minimumDiscoveryUnitRam ∷ Int
minimumDiscoveryUnitRam = removalRamWith worstEdgeWrites worstEdgeReads discoveryUnitPagesWritten

-- | The RAM an edit of the given writes and reads reserves in the worst state: the pages it writes, a full window, the ownership
-- proofs, the overlay, the control records and, as a retained continuation, the 'recordFactBytes' of every record it reads.
removalRamWith ∷ Int → Int → Int → Int
removalRamWith writes nReads pages = ramTotal (worstChargeWith pages writes (nReads * recordFactBytes))

-- | Whether the supported minimum explicit removal fits a configuration in an empty
-- workspace: its pages within the transaction bound, its RAM within the
-- transaction bound, and its claim within the allowance beside the protected
-- reserve.
minimumRemovalFeasible ∷ StoreConfig → Either Counterexample ()
minimumRemovalFeasible cfg
  | minimumRemovalPages > maxTxnPages = Left (Counterexample "pages written by the minimum removal" (toInteger minimumRemovalPages) (toInteger maxTxnPages))
  | minimumRemovalRam > txnRamLimit = Left (Counterexample "RAM reserved by the minimum removal" (toInteger minimumRemovalRam) (toInteger txnRamLimit))
  | minimumDiscoveryUnitRam > txnRamLimit = Left (Counterexample "RAM reserved by the smallest unit of discovery" (toInteger minimumDiscoveryUnitRam) (toInteger txnRamLimit))
  | need > have = Left (Counterexample "allowance pages for the minimum removal beside the protected reserve" need have)
  | otherwise = Right ()
  where
    need = toInteger maxClaimPages + toInteger reservePages
    have = toInteger (cfgUsablePages cfg)
