-- | The terrain owner's backed work (TRA-22): opening an arena (compilation, reservation),
-- pinned reads of removed runs (a request's staging, a load job's detail), the session's one
-- mutating transaction and the drain and close of a closed arena's file.
--
-- == One step at a time
--
-- Every function here is ONE bounded step the owner takes between its waits, called MASKED:
-- it reads the state in one transaction, performs at most one effect of the storage backend
-- (a submission, the taking of an outcome, a cancellation, the one native close) or one pure
-- quantum (a compilation quantum, a planner run), and records the result in the next
-- transaction. Neither transaction blocks, so no asynchronous exception can arrive between an
-- effect and its record. A step never waits: what it waits for is its task's 'Wake', which
-- the owner composes with every other source in its one selection transaction.
--
-- == Ownership
--
-- Each task is a record in the service state ('OpenTask', 'GatherTask', 'SlotTask',
-- 'Closing''). A task whose request or arena has ended is not dropped: it is drained (its job
-- cancelled and waited for, its pin released, its credits returned, a backing an open made
-- anyway closed) and only then removed, so nothing the backend holds for it is orphaned.
module Hetoimasia.Terrain.Runtime.Internal.Backed
  ( -- * Configuration
    gathersPerArena
  , internalTurn
  , internalPlace

    -- * What the owner supplies
  , OwnerOps (..)

    -- * The edit bank
  , pinCredits
  , releaseCredit

    -- * Opening
  , beginOpen
  , stepOpen
  , openOrderAllows
  , openReady
  , preparePalette

    -- * Gathers
  , Gathered (..)
  , ReadWhat (..)
  , readStart
  , ReadStart (..)
  , lineArena
  , sameCommittedSTM
  , CommittedMovedOutsideDecision (..)
  , editBankChecked
  , removalStagingParts
  , editStagingParts
  , removalStagingChecked
  , queryKeepChecked
  , keptPinLimit
  , pressureMark
  , markOf
  , notePressure
  , pressureChanged
  , startGatherFor
  , GatherStart (..)
  , stepGatherTask

    -- * The slot
  , Contender (..)
  , contenders
  , historyEnded
  , editsForHand
  , editHandLost
  , grantSlot
  , stepSlot
  , slotGoesOn
  , SlotEnd (..)

    -- * Pause
  , pauseArena

    -- * Closing
  , drainReady
  , closeDrained

    -- * The oracle
  , backedInvariants

    -- * Shared
  , closingOf
  , storeOfArena
  , changeLimitsOf
  , changesOfRuns
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM
import Control.Exception (Exception, evaluate, finally, uninterruptibleMask_)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.Int (Int64)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import Data.Maybe (isJust, isNothing)
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Changes (ChangeLimits (..), Changes, changeColumnBytes, gatheredColumnFoldBytes, gatheredOverheadBytes, gatheredStepBytes, replacementRunBytes)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Segment (decodedCellBytes, maxExactSegmentPayloadBytes, maxSegmentLevels, maxSegmentPayloadBytes)
import qualified Hetoimasia.Terrain.Connectivity as C
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId (..), RequestId, Revision (..))
import Hetoimasia.Terrain.Runtime.Backed.Backend
import Hetoimasia.Terrain.Runtime.Backed.Fault
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, editableChangesOfGathered)
import Hetoimasia.Terrain.Runtime.Backed.Query
import Hetoimasia.Terrain.Runtime.Backed.Probe
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), CopiedChunks, buildChunks, buildDraining, buildProbing, buildRegionsDone, cancelBuild, endBuild, startBuild, startEditedBuild, startGeneratedBuild, stepBuildWith)
import Hetoimasia.Terrain.Runtime.Backed.Reads (CopyMove (..), ReadFacts (..), ReadStart (..), copyMayStart, copyMove, pinToSpare, readStartOf)
import qualified Hetoimasia.Terrain.Runtime.Backed.Growth as Growth
import Hetoimasia.Terrain.Runtime.Backed.Txn (Done (..), Io (..), Progress (..))
import qualified Hetoimasia.Terrain.Runtime.Backed.Txn as Txn
import qualified Hetoimasia.Terrain.Runtime.Backed.WriteProbe as WriteProbe
import Hetoimasia.Terrain.Palette (Palette, PaletteError, emptyPalette, internMaterial, internSourceMaterials)
import Hetoimasia.Terrain.Generated (generatedMaterials, heldChunk)
import Hetoimasia.Terrain.Runtime.Internal.Chain (chainPlanValid, chainPlanner, chainReadAlive, chainReadOver, chainReads, chainReady, wantedPageSize)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Hand (HandNeed (..), copyGround, copyStandingOf, editEnv, groundedRun, handNeed, knowledgeRun)
import Hetoimasia.Terrain.Runtime.Receipt (maxReceiptEntries)
import Hetoimasia.Terrain.Runtime.Internal.Types hiding (OwnerPhase (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service
  ( Backing
  , Snapshot (..)
  , backingRecordBytes
  , keptEntryBytes
  , maxRecordControlBytes
  , resultPageBytes
  , transferBufferBytes
  , OpenSpec (..)
  , PreparedGrowth
  , ReadMode
  , awaitTicket
  , cancelTicket
  , closeBacking
  , discardTicket
  , pollTicket
  , submitOpen
  , withOutcome
  )
import qualified Hetoimasia.Terrain.Runtime.Storage.Internal.Service as Storage
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (IoFailure (..), IoOp (..), WorkClass (..))
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Admission)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo, StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (ActiveView (..), BuildStep (BuildExhausted), Condition (..), buildLive, buildReady, functionReady, discoveryOwed, GrowthProposal, Store, activeView, storeConfig, storeHeader, TxnId, conditions, maintenanceOwed, oldestPin, pauseFor, storeFromRoots, storeRoots, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Plan, Planned (NoWork), RamCharge (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (abandonPlanner, buildPlanner, closurePlanner, discoveryPlanner, functionBuildPlanner, functionPlanner, functionRoomPlanner, maintenancePlanner, narrowingPlanner, removalPlanner, replacementPlanner)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Roots (..), StoreConfig, emptyRoots, maxReaders, readStepPages, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (parsedNodesBytes)

-- ---------------------------------------------------------------------------
-- Configuration

-- | The pinned reads one arena may have in flight: the readers per arena the edit bank was
-- validated for (at most the readers its store may pin), so the pins never pass what the bank's
-- proof counts.
gathersPerArena ∷ Config → Int
gathersPerArena config = fromInteger (min (toInteger maxReaders) (A.ebsReadersPerArena (configEditBank config)))

-- | The edit bank must also fund one read beside the worst transaction and every reader pin: the
-- storage service charges a read's result page to the cache and its transfer buffer to staging when
-- it dispatches the job (#663), beside what the transaction's grant and the pins already hold. Each
-- holder (a gather, the slot's transaction, a query or a probe) has at most one one-page read in
-- flight, so room for one read means some read can always be funded: a transaction and the pinned
-- reads never wait on each other. A bank at #662's own minimum (the transaction beside every pin,
-- nothing more) deadlocks the first time both read, so it is refused at construction.
--
-- The control account must also hold the storage service's own records at their most beside the
-- store's minimum (the worst transaction's control records, every reader record, the queued
-- descriptors): the service charges every job's record, every backing's and every kept failure to
-- that account, and the store's minimum counts none of them. Without that room a granted
-- transaction's write cannot be charged, or a removal is never granted. The spec's arenas are the
-- service's arena cap, which bounds its backings.
-- | What the staging a removal reserves for its whole life ('R.removalStagingBytes') holds, each part
-- at its bound: the decoded segment of its cell's column in its region ('decodedCellBytes' a cell over a
-- segment's levels), its rebuilt copy (a segment's worst-case payload, 'maxSegmentPayloadBytes'), the overlay its preparation builds
-- (the changes read over the cell and its two neighbours, at most four runs of one column, and one run more in a column of its own, each at
-- the tagged run's figure 'replacementRunBytes'; it ends with the preparation, which keeps the verdict alone) and the result settlement (a settled result's record).
removalStagingParts ∷ [(Text, Integer)]
removalStagingParts = editStagingParts RefuseExactCorners 1

-- | The same for an edit of this many cells, which reserves that many removals' staging: a segment, its copy and an overlay
-- for each cell, and one result record. A staged edit keeps no overlay (only its verdict), and the runs it reads and the
-- detour test's scratch are held under its read's credit, so the figure covers it.
editStagingParts ∷ ExactCorners → Integer → [(Text, Integer)]
editStagingParts exact cells =
  [ ("decoded segment", cells * decoded)
  , ("rebuilt copy", cells * rebuilt)
  , ("staged overlay", cells * (column + 4 * interval + column + interval))
  , ("result settlement", toInteger (R.commandRecordBytes (fromInteger cells)))
  ]
  where
    -- the segment an edit rebuilds may hold exact corner contents, where its arena may: their levels and lanes as they are decoded
    -- (80 bytes a level as lists), and in the copy their map and lanes and 16 bytes more of metadata
    (decoded, rebuilt) = case exact of
      RefuseExactCorners → (ordinaryDecoded, toInteger maxSegmentPayloadBytes)
      AcceptExactCorners → (ordinaryDecoded + 80 * toInteger maxSegmentLevels, toInteger maxExactSegmentPayloadBytes + 16)
    ordinaryDecoded = toInteger decodedCellBytes * toInteger maxSegmentLevels
    column = toInteger changeColumnBytes
    interval = toInteger replacementRunBytes

-- | The parts of an edit's staging, of one cell or two, fit the staging it reserves, in either kind of arena: refused at construction otherwise,
-- so the constant cannot drift below what it holds.
removalStagingChecked ∷ Either ConfigError ()
removalStagingChecked =
  forM_ [(exact, figure, cells) | (exact, figure) ← [(RefuseExactCorners, R.removalStagingBytes), (AcceptExactCorners, R.exactRemovalStagingBytes)], cells ← [1 .. toInteger maxReceiptEntries]] $ \(exact, figure, cells) → do
    let need = sum (map snd (editStagingParts exact cells))
        reserved = cells * toInteger figure
    unless (need <= reserved) (Left (ConfigRemovalStaging need reserved))

-- | The edit bank the service's grants draw on. The configured amounts are checked first, each in itself and then together, and only then is the
-- bank made: those amounts less what the owner's thread holds, always, for the B-tree nodes its calls parse ('parsedNodesBytes'). One hold covers
-- them all, a reader's or a transaction's, since 'stepSlot' and 'stepGatherTask' make every such call and the owner's loop
-- ("Hetoimasia.Terrain.Runtime.Internal.Owner") is all that runs either.
editBankChecked ∷ A.EditBankSpec → Either ConfigError A.EditBankConfig
editBankChecked spec = do
  _ ← bank spec
  needs "cache" cacheNeed A.ebsCache
  needs "staging" stagingNeed A.ebsStaging
  needs "control" controlNeed A.ebsControl
  bank spec {A.ebsControl = A.ebsControl spec - held, A.ebsEditBank = A.ebsEditBank spec - held}
  where
    bank = either (Left . ConfigEditBank) Right . A.mkEditBankConfig
    needs name need has = if need > has spec then Left (ConfigEditBankReads name need (has spec)) else Right ()
    held = toInteger parsedNodesBytes
    w = A.worstTransactionCharge
    pins = A.ebsArenas spec * min (toInteger maxReaders) (A.ebsReadersPerArena spec)
    controlNeed = A.controlNeedOf spec + toInteger (maxRecordControlBytes (fromInteger (A.ebsArenas spec))) + held
    cacheNeed = toInteger (ramDecodedCopies w) + pins * toInteger A.readerPinnedCacheBytes + toInteger resultPageBytes
    stagingNeed = toInteger (ramIoBuffers w + ramKeys w + ramScratch w) + toInteger (transferBufferBytes 1)

-- | The fairness rule of the slot: while explicit work waits, internal work (discovery,
-- reclamation) gets one grant after every 'internalTurn' explicit grants.
internalTurn ∷ Int
internalTurn = 3

changeLimitsOf ∷ Config → ChangeLimits
changeLimitsOf config =
  ChangeLimits (fromInteger (min (toInteger (maxBound ∷ Int)) (toInteger (R.limitBytes (configLimits config) R.EditBank `div` fromIntegral replacementRunBytes))))

-- | What the owner supplies to the steps here: its staging (which tells the host), and its end
-- with a defect (which records it and reaches supervision).
data OwnerOps = OwnerOps
  { opsStage ∷ RequestId → Maybe ArenaId → Revision → StagedWork → IO ()
  , opsDefect ∷ ∀ a. Defect → IO a
  }

-- ---------------------------------------------------------------------------
-- The edit bank

-- | A gather's pin: the pages one reader may pin, charged to the cache account before the pin
-- is taken.
pinCredits ∷ ArenaId → [A.Credit]
pinCredits aid = [A.CacheCredit aid A.readerPinnedCacheBytes A.Backed True]

-- ---------------------------------------------------------------------------
-- Shared

-- | Whether the owner is closing an arena: a backing that closes or a service that stops is
-- then the owner's own doing, and a defect otherwise.
closingOf ∷ St → ArenaId → Closing
closingOf st aid
  | statePhase st == Closing = OwnerClosing
  | Map.member aid (stateClosing st) = OwnerClosing
  | otherwise = OwnerRunning

-- | The store and backing of an arena, live or closing.
storeOfArena ∷ St → ArenaId → Maybe (Store, Backing)
storeOfArena st aid = case Map.lookup aid (stateArenas st) of
  Just a → Just (arenaStore a, arenaBacking a)
  Nothing → (\c → (closingStore c, closingBacking c)) <$> Map.lookup aid (stateClosing st)

-- | Write an arena's store, live or closing.
-- | THE CHECK OF EVERY OTHER WRITER. Every write of an arena's store outside the publication
-- decision (a gather's pin and its release, the slot's admit/abort and growth state, a pause, a
-- retry's cleared conditions) keeps the committed roots and version: only 'decide' publishes (and an
-- open's adoption makes a new arena's FIRST root). A write that would move them is a defect, thrown
-- inside the owner's transaction before anything is written.
sameCommittedSTM ∷ ArenaId → St → Store → STM ()
sameCommittedSTM aid st new = forM_ (storeOfArena st aid) $ \(old, _) →
  when (storeRoots old /= storeRoots new || storeVersion old /= storeVersion new) $
    throwSTM (CommittedMovedOutsideDecision aid (storeVersion old) (storeVersion new))

-- | A store write outside the decision that would have moved the committed roots or version.
data CommittedMovedOutsideDecision = CommittedMovedOutsideDecision !ArenaId !Word64 !Word64
  deriving stock (Show)

instance Exception CommittedMovedOutsideDecision

putStore ∷ ArenaId → Store → St → St
putStore aid store st =
  st
    { stateArenas = Map.adjust (\a → a {arenaStore = store}) aid (stateArenas st)
    , stateClosing = Map.adjust (\c → c {closingStore = store}) aid (stateClosing st)
    }

-- | The runs a gather read as the pure terrain model's changes: packed for an answer ('changesOfGathered'), and in the
-- map form for an edit ('editableChangesOfGathered'), whose reads may name a column twice and whose preparation
-- rewrites them.
changesOfRuns ∷ Config → Bool → PackedRuns → Either Text Changes
changesOfRuns _ edit = if edit then editableChangesOfGathered else changesOfGathered

-- ---------------------------------------------------------------------------
-- Pause

-- | Record a pause of an arena (requirement 8): the store pauses new history for the
-- condition, the failure is ADDED to the condition's record for the creator's retry (every failing
-- operation and page, bounded; see 'FaultRecord'), and every uncommitted user mutation of the
-- arena settles once with the fault. The last committed roots, terrain, knowledge and frontier are
-- untouched. A failure the record already holds adds nothing and moves no generation.
pauseArena ∷ Service → ArenaId → Condition → StorageFault → STM ()
pauseArena svc aid condition fault = do
  st ← readSt svc
  forM_ (Map.lookup aid (stateArenas st)) $ \arena → do
    let entries = faultEntriesOf fault
        old = Map.lookup condition (arenaFaults arena)
        kept = maybe [] faultEntries old
        fresh = [e | e ← entries, e `notElem` kept]
        merged = take faultPagesKept (kept <> fresh)
        -- a failure with no page, or one past the bound, cannot be re-tested
        incomplete = maybe False faultIncomplete old || null entries || length (kept <> fresh) > faultPagesKept
        added = maybe True (\r → not (null fresh) || (incomplete && not (faultIncomplete r))) old
        epoch = stateFaultEpoch st + 1
        record = case old of
          Just r | not added → r {faultEvents = faultEvents r + 1}
          Just r → r {faultEntries = merged, faultIncomplete = incomplete, faultGeneration = epoch, faultEvents = faultEvents r + 1}
          Nothing → FaultRecord fault merged incomplete epoch 1 []
    sameCommittedSTM aid st (pauseFor condition (arenaStore arena))
    modifySt svc $ \s →
      s
        { stateArenas =
            Map.insert
              aid
              arena
                { arenaStore = pauseFor condition (arenaStore arena)
                , arenaFaults = Map.insert condition record (arenaFaults arena)
                }
              (stateArenas s)
        , stateFaultEpoch = if added then epoch else stateFaultEpoch s
        }
    -- A FUNCTION ARENA'S CHAIN SEES ITS PAUSE where the pause is installed, in this transaction: its pass starts afresh when the
    -- pause ends, whatever ended it and however soon, and a head of the line in the arena leaves it now
    when (isJust (arenaGenerator arena)) $ do
      modifyChain svc aid (\c → c {chainPauseSeen = True})
      when (fmap headArena (stateLineHead st) == Just aid) (leaveLine svc)
      -- and the piece in hand in the arena ends at the gate now, whenever the pause ends: a pause stops its try and marks nothing
      modifySt svc (\s → s {statePiece = fmap (\p → if pieceArena p == aid then p {pieceEnd = pieceEnd p <|> Just EndGate} else p) (statePiece s)})
    forM_ [rid | (rid, req) ← Map.toList (stateRequests st), reqArena req == Just aid, isPendingRemoval req] $ \rid →
      terminate svc rid (Failed (StorageFailed fault))
  where
    -- what failed where: an I/O failure names its operation, an integrity failure is a read
    faultEntriesOf = \case
      FaultIo io → [FaultEntry op page | Just page ← [ioPage io], Just op ← [opOf (ioOp io)]]
      other → [FaultEntry FaultRead page | page ← faultPages other]
    opOf = \case
      IoRead → Just FaultRead
      IoWrite → Just FaultWrite
      _ → Nothing
    -- an overtaken replacement needs no storage: its stale outcome stands through a pause
    isPendingRemoval req = isEdit req && not (isDone req) && not (isOvertaken (reqCmd req))

-- ---------------------------------------------------------------------------
-- Opening

-- | Begin an open: it waits for the session's one compilation.
-- An open over a function compiles nothing and waits for no compilation.
beginOpen ∷ Service → RequestId → ArenaGround → ExactCorners → StoreConfig → STM ()
beginOpen svc rid ground exact store =
  modifySt svc (\st → if Map.member rid (stateOpens st) then st else st {stateOpens = Map.insert rid (OpenTask ground exact store OpenQueued) (stateOpens st)})

-- | Opens publish in the order their incarnations were allocated (the accounting model's
-- incarnations increase): an open waits while an earlier one is still being prepared.
openOrderAllows ∷ St → ArenaId → Bool
openOrderAllows st aid =
  null
    [ ()
    | task ← Map.elems (stateOpens st)
    , Just other ← [openArenaOf (openPhase task)]
    , other < aid
    ]
  where
    openArenaOf = \case
      OpenReserving a _ _ _ _ _ _ → Just a
      OpenPublishable a _ _ _ _ → Just a
      OpenQueued → Nothing
      OpenCompiling {} → Nothing
      OpenSubmitting a _ _ _ _ _ _ → Just a
      OpenUnwinding {} → Nothing

-- | An open whose file is reserved and whose store is ready, waiting for its publication: what
-- the open's commit installs.
openReady ∷ St → RequestId → Maybe (ArenaId, D.Env, Word64, Backing, Store)
openReady st rid = case openPhase <$> Map.lookup rid (stateOpens st) of
  Just (OpenPublishable aid env shared backing store) → Just (aid, env, shared, backing, store)
  _ → Nothing

-- | AN OPEN'S PALETTE IS PREPARED OUTSIDE EVERY TRANSACTION: the source's materials interned in
-- authored order, fully evaluated (a palette's fields are strict maps, so its weak head normal form is
-- the whole palette) on the owner, before the open is staged. The chooser and the arbitration read the
-- prepared value and intern nothing, so the commit's transaction does not grow with the definition and
-- cannot be kept restarting by a host whose own transactions outpace a long one. A source whose
-- materials do not fit a palette is prepared as that refusal, which the arbitration settles.
preparePalette ∷ Service → ArenaGround → IO (Either PaletteError Palette)
preparePalette svc ground = do
  prepared ← evaluate (probeInterning (serviceProbe svc) interned)
  either (\_ → pure prepared) (\palette → prepared <$ evaluate palette) prepared
  where
    -- a function's declared materials were named when its open was formed: interning them calls nothing of the game's
    interned = case ground of
      RecipeSource source → internSourceMaterials source emptyPalette
      FunctionSource (GenSource source _ _) → foldl (\acc material → acc >>= fmap snd . internMaterial material) (Right emptyPalette) (generatedMaterials source)

-- | One step of an open.
-- | What the storage service and the edit bank hold now (see 'PressureMark').
pressureMark ∷ Service → STM PressureMark
pressureMark svc = markOf <$> Storage.snapshotOf (serviceStorage svc) <*> (A.ledgers <$> readTVar (serviceEditBank svc))

-- | Every field the storage service's refusals for pressure read, and the edit bank's accounts:
--
-- * 'QueueFull': the queue's length;
-- * 'RecordsFull': the job records (each job's identity, kind, phase, untaken result and charge);
-- * 'MutationActive': the mutation in flight;
-- * 'GrowthActive': each backing's growth slot and pending extra;
-- * 'AccountPressure': the cache's backed, RAM-only and pinned bytes (eviction takes backed,
--   unpinned entries), staging's two classes and control, with every kind of record the service
--   charges to control (closing records, presecured opens, held closes, kept failures).
--
-- Job and backing identities are never reused.
markOf ∷ Storage.Snapshot → A.Ledger → PressureMark
markOf sn l =
  PressureMark $
    [fromIntegral (Storage.snQueued sn), fromIntegral (Storage.snRunning sn), maybe 0 (+ 1) (Storage.snMutation sn)]
      <> concat [[Storage.jsId j, kindCode (Storage.jsKind j), fromIntegral (Storage.jsPhase j), if Storage.jsHoldsResult j then 1 else 0, Storage.jsCharge j] | j <- Storage.snJobs sn]
      <> concat [[Storage.bsId b, slotCode (Storage.bsSlot b), maybe 0 (+ 1) (Storage.bsPending b)] | b <- Storage.snBackings sn]
      <> [fromIntegral (Storage.snClosing sn), fromIntegral (Storage.snClosingCharged sn), fromIntegral (length (Storage.snOpening sn)), fromIntegral (length (Storage.snHeld sn)), fromIntegral (Storage.snEvidence sn)]
      <> [A.lgCacheBacked l, A.lgCacheRamOnly l, A.lgCachePinned l, A.lgStagingForeground l, A.lgStagingCamera l, A.lgControlReserved l]
  where
    kindCode = \case
      Storage.KOpen → 0
      Storage.KRead n → 1 + 8 * fromIntegral n
      Storage.KWrite → 2
      Storage.KGrow → 3
      Storage.KGrowNoop → 4
      Storage.KAbandon → 5
      Storage.KReleasePending → 6
    slotCode = \case
      Storage.SlotIdle → 0
      Storage.SlotRunning → 1
      Storage.SlotPrepared → 2
      Storage.SlotReleasing → 3

-- | A caller was refused for the storage service's temporary pressure: no new storage work starts
-- until what the service and the edit bank hold has changed. Pressure is temporary only while
-- something in flight can change that: a job of the storage service, a pinned read, the slot's work
-- or an open's job (none of which the hold stops). With none, the refusal can never clear (the
-- control account held for good, by held closes): that is not pressure, and it is recorded as a
-- defect instead of holding the owner silently.
notePressure ∷ Service → STM ()
notePressure svc = do
  sn <- Storage.snapshotOf (serviceStorage svc)
  l <- A.ledgers <$> readTVar (serviceEditBank svc)
  st <- readSt svc
  let inFlight =
        not (null (Storage.snJobs sn))
          || not (Map.null (stateGathers st))
          || isJust (stateSlot st)
          || any (openWaits . openPhase) (Map.elems (stateOpens st))
          -- a closed arena whose file is still to close releases its backing's record when it does
          || not (Map.null (stateClosing st))
      openWaits = \case
        OpenReserving {} → True
        OpenUnwinding _ (Just _) _ → True
        _ → False
  if inFlight
    then pressureMark svc >>= \mark → modifySt svc (\s → s {stateStoragePressure = Just mark})
    else
      recordDefect svc . OwnerDefect . Text.pack $
        "the storage service refused work for pressure that nothing in flight can relieve (held closes: "
          <> show (length (Storage.snHeld sn))
          <> ", control reserved: "
          <> show (A.lgControlReserved l)
          <> ")"

-- | Wait until what the storage service and the edit bank hold differs from a mark.
pressureChanged ∷ Service → PressureMark → STM ()
pressureChanged svc mark = pressureMark svc >>= \now → check (now /= mark)

stepOpen ∷ Service → OwnerOps → RequestId → IO ()
stepOpen svc ops rid = do
  st ← atomically (readSt svc)
  let alive = Map.member rid (stateRequests st)
      config = serviceConfig svc
      limits = configConnectivity config
      peak = fromIntegral (C.limitPeakBytes limits) ∷ Word64
      setPhase task phase = modifySt svc (\s → s {stateOpens = Map.insert rid task {openPhase = phase} (stateOpens s)})
  forM_ (Map.lookup rid (stateOpens st)) $ \task → case openPhase task of
    OpenQueued
      | not alive → atomically (dropOpen svc rid 0)
      -- AN OPEN OVER A FUNCTION COMPILES NOTHING and charges the compile account nothing: its environment is the function's with
      -- no ground supplied, and its palette the declared materials
      | FunctionSource (GenSource source _ _) ← openGround task → do
          -- the environment that calls no function of the game: no plan or query over the arena can call one through it
          env ← evaluate (D.mkFunctionEnvWithSkies (configDiscovery config) source [] D.noGround)
          prepared ← preparePalette svc (openGround task)
          atomically $ do
            s ← readSt svc
            let aid = ArenaId (stateNextArena s)
                ident = liveIdentity aid (stateNextSource s) (openExact task) prepared
            writeTVar (serviceState svc) s {stateNextArena = stateNextArena s + 1, stateNextSource = stateNextSource s + 1}
            setPhase task (OpenSubmitting aid ident prepared env 0 0 WakeNow)
      | stateCompiling st /= Nothing → pure ()
      | stateCompileUse st + peak > serviceCompileBank svc →
          -- the account is sized so that valid work never exhausts it: a charge that does not fit is a defect
          failOpen 0 (Text.pack ("the compile account cannot take a compilation's peak: " <> show (stateCompileUse st) <> " + " <> show peak <> " > " <> show (serviceCompileBank svc)))
      | otherwise → atomically $ do
          modifySt svc (\s → s {stateCompiling = Just rid, stateCompileUse = stateCompileUse s + peak})
          forM_ (recipeOf task) $ \source → setPhase task (OpenCompiling (C.startPreparation limits source) peak)
    OpenCompiling preparation held
      | not alive → atomically (dropOpen svc rid held)
      | otherwise →
          evaluate (C.resumePreparation (C.limitQuantumSteps limits) preparation) >>= \case
            Left why → failOpen held (Text.pack ("a compilation quantum was refused: " <> show why))
            Right (C.Pending next) → atomically (setPhase task (OpenCompiling next held))
            Right (C.Refused (C.Complexity refusal) _) → do
              let fault = FaultComplexity (Text.pack (show (C.refusedResource refusal))) (fromInteger (C.refusedNeeded refusal)) (fromInteger (C.refusedLimit refusal))
              atomically (dropOpen svc rid held >> terminate svc rid (Failed (StorageFailed fault)))
            Right (C.Refused other _) → failOpen held (Text.pack ("the source compiler refused a valid source: " <> show other))
            Right (C.Complete conn _) | Just source ← recipeOf task → do
              env ← evaluate (D.mkEnv (configDiscovery config) source conn)
              let stats = C.connectivityStats conn
              shared ← evaluate (sharedCharge (C.statResultBytes stats) (C.statNodes stats))
              if toInteger shared /= D.envSharedBytes env
                then failOpen held (Text.pack ("the compile account's charge disagrees with #661's: " <> show shared <> " against " <> show (D.envSharedBytes env)))
              else if shared > perArenaShared limits
                then
                  -- what the arena would keep (its connectivity and every structure derived from it) passes
                  -- the per-arena bound of the compile account: the expected source_complexity, naming it
                  atomically (dropOpen svc rid held >> terminate svc rid (Failed (StorageFailed (FaultComplexity "compiled arena (connectivity and member index)" shared (perArenaShared limits)))))
                else do
                  -- the arena's palette is interned here, before its identity is made, and fully evaluated: the store's pages
                  -- name an exact cell by its index. A source whose materials do not fit a palette is prepared as that
                  -- refusal, which the open's arbitration settles; the identity then holds no material.
                  prepared ← preparePalette svc (openGround task)
                  atomically $ do
                    s ← readSt svc
                    let aid = ArenaId (stateNextArena s)
                        ident = liveIdentity aid (stateNextSource s) (openExact task) prepared
                    writeTVar (serviceState svc) s {stateNextArena = stateNextArena s + 1, stateNextSource = stateNextSource s + 1}
                    setPhase task (OpenSubmitting aid ident prepared env shared held WakeNow)
            Right (C.Complete _ _) → failOpen held "a compiled open has no recipe"
    OpenSubmitting aid ident prepared env shared held _
      | not alive → atomically (dropOpen svc rid held)
      | otherwise →
          submitOpen (serviceStorage svc) ExplicitWork (OpenSpec (serviceDirectory svc) ident (openStore task)) >>= \case
            Left failure → case classifyFailure OwnerRunning JkOpen failure of
              -- temporary pressure: the open keeps its place and its compiled result, and submits
              -- again once the storage service's capacity has changed
              HandleRetryLater _ → atomically $ do
                notePressure svc
                mark ← pressureMark svc
                setPhase task (OpenSubmitting aid ident prepared env shared held (WakeOn (pressureChanged svc mark)))
              handling → finish held handling
            Right ticket → atomically $ do
              modifySt svc $ \s →
                s {stateCompiling = if stateCompiling s == Just rid then Nothing else stateCompiling s, stateCompileUse = stateCompileUse s - held + shared}
              setPhase task (OpenReserving aid ident prepared env shared ticket (WakeOn (awaitTicket (serviceStorage svc) ticket)))
    OpenReserving aid ident prepared env shared ticket _
      | not alive → do
          _ ← cancelTicket (serviceStorage svc) ticket
          atomically (setPhase task (OpenUnwinding shared (Just ticket) (WakeOn (awaitTicket (serviceStorage svc) ticket))))
      | otherwise → do
          finished ← atomically (pollTicket (serviceStorage svc) ticket)
          when finished $
            withOutcome (serviceStorage svc) ticket (\outcome → evaluate $! reactTo OwnerRunning JkOpen outcome) >>= \case
              Just (GotBacking backing _) → do
                store ← evaluate (initialStore config aid ident (openStore task))
                atomically (setPhase task (OpenPublishable aid env shared backing store))
                probePoint (serviceProbe svc) (PointPrepared rid)
                -- the open is staged: the host is told, and its commit installs the arena and the palette its store was made for
                opsStage ops rid Nothing (Revision (configFirstRevision config)) (StagedOpen prepared)
              Just (GotFailure handling _) → finish shared handling
              Just (GotCancelled _) → finish shared (classifyUnaskedCancel OwnerRunning)
              Just (GotMismatch why) → failOpen shared why
              Just other → failOpen shared (Text.pack ("an open answered " <> show other))
              Nothing → failOpen shared "a finished open named a ticket the service does not hold"
    OpenPublishable _ _ shared backing _
      | alive → pure ()
      | otherwise → do
          -- the request ended before its commit: the reserved file is closed, nothing is published
          _ ← closeBacking (serviceStorage svc) backing
          atomically (dropOpen svc rid shared)
    OpenUnwinding shared ticket _ → case ticket of
      Nothing → atomically (dropOpen svc rid shared)
      Just t → do
        finished ← atomically (pollTicket (serviceStorage svc) t)
        when finished $ do
          late ← withOutcome (serviceStorage svc) t (\outcome → evaluate $! reactTo OwnerClosing JkOpen outcome)
          case late of
            Just (GotBacking backing _) → void (closeBacking (serviceStorage svc) backing)
            Just _ → pure ()
            Nothing → discardTicket (serviceStorage svc) t
          atomically (dropOpen svc rid shared)
  where
    recipeOf task = case openGround task of
      RecipeSource source → Just source
      FunctionSource _ → Nothing
    failOpen held why = do
      atomically (dropOpen svc rid held >> terminate svc rid (Failed (HostFailure why)))
      opsDefect ops (OwnerDefect why)
    finish held handling = case handling of
      HandleDomain fault → atomically (dropOpen svc rid held >> terminate svc rid (Failed (StorageFailed fault)))
      HandlePause _ fault → atomically (dropOpen svc rid held >> terminate svc rid (Failed (StorageFailed fault)))
      HandleClosing → atomically (dropOpen svc rid held)
      HandleDefect why → failOpen held why
      HandlePausedFor _ → failOpen held "an open answered a pause"
      -- an open's job secures its backing's record while it runs, so its outcome can carry pressure
      -- for the control account. On a bank the service accepts that needs held closes to have taken
      -- the room (nothing in flight returns it): a recorded defect, naming them, never a wait
      HandleRetryLater busy → do
        heldCloses ← length . Storage.snHeld <$> atomically (Storage.snapshotOf (serviceStorage svc))
        failOpen held (Text.pack ("an open's job was refused for pressure while it ran (" <> show busy <> "), which only held closes can cause (held closes: " <> show heldCloses <> ")"))
      HandleSerialize → failOpen held "an open was serialised"
      HandleReplan → failOpen held "an open answered replan"
      HandleWaitReclaim _ _ → failOpen held "an open answered reclamation"
      HandleExhausted → failOpen held "an open answered an exhausted revision"
      HandleCapacity {} → failOpen held "an open was refused for pending-work capacity"

-- | End an open's task: its compile charge and the session's compilation return.
dropOpen ∷ Service → RequestId → Word64 → STM ()
dropOpen svc rid held = do
  modifySt svc $ \s →
    s
      { stateOpens = Map.delete rid (stateOpens s)
      , stateCompiling = if stateCompiling s == Just rid then Nothing else stateCompiling s
      , stateCompileUse = stateCompileUse s - min held (stateCompileUse s)
      }
  markFreed svc

-- | The identity of a live arena's store, with whether its runs may hold exact corner contents: what the arena's open was given, never for
-- a recipe. It is the arena's one permission; every read, charge and reservation of the arena follows it.
liveIdentity ∷ ArenaId → Word64 → ExactCorners → Either PaletteError Palette → StoreIdentity
liveIdentity aid source exact prepared = StoreIdentity aid source (either (const emptyPalette) id prepared) exact

-- | A new arena's store: empty roots, its content, knowledge and store revisions starting at the
-- configured first revision. The roots are the store's own empty roots with only the header's
-- authority set ('storeFromRoots' checks nothing, and nothing here needs checking: no page exists).
initialStore ∷ Config → ArenaId → StoreIdentity → StoreConfig → Store
initialStore config aid ident cfg =
  let first = Revision (configFirstRevision config)
      roots = emptyRoots aid
   in storeFromRoots cfg ident roots {rHeader = (rHeader roots) {D.hAuthority = D.Authority aid first first first}}

-- ---------------------------------------------------------------------------
-- Gathers

-- | How a gather ended, for its owner. Its pin and credit are already released.
data Gathered
  = -- | Every run of the columns, read from one committed version, with that version's
    -- content revision.
    GatheredRuns !PackedRuns !Revision !(Int, Int, Int, [(Column, Int64, Int64)]) !Word64
  | -- | A load's read: the overlay of the runs of the columns, how many runs they were, and the content revision of the version they were read from.
    GatheredChanges !Changes !Int !Revision
  | -- | What is known of the cell, read from one committed version, with its content and knowledge revisions.
    GatheredKnowledge !D.CellKnowledge !Revision !Revision
  | -- | A knowledge read or a regional copy over a function arena named a chunk it was not given.
    GatheredNeedsChunk !RegionCoord
  | -- | A retry's probe: the conditions it was for, and whether every recorded page read back as it must.
    GatheredProbe ![Condition] !Bool !CreatorBasis
  | -- | A regional snapshot's copied regions, read from one committed version, with that version's content
    -- and knowledge revisions and the residency generation read when it was pinned; and, of a function arena, the chunks copied.
    GatheredRegions ![(RegionCoord, RegionCopy)] !(Maybe CopiedChunks) !Revision !Revision !Word64
  | -- | Whether each region was edited, read from one committed version, with how many regions that is, as the build counted them,
    -- and that version's content and knowledge revisions.
    GatheredEdited {-# UNPACK #-} !Int ![(RegionCoord, Bool)] !Revision !Revision
  | -- | The first chunks the store records as wanted, read from one committed version, for an arena's chain.
    GatheredWanted !D.WantedPage
  | GatheredFailed !Handling
  | -- | Cancelled and drained: nothing to deliver.
    GatheredNothing

-- | What a read's start is decided from ('readStartOf'): whether it is still to start ('readLive'), whether its arena has a reader
-- pin to spare for it ('pinToSpare'), and whether the edit bank has the pin's credit.
--
-- A FUNCTION ARENA'S PINS ARE NEVER ALL HELD BY BUILDS OF ITS COPIES: such a build keeps its pin while it waits for chunks and for
-- the hand, and what it waits for can need a pin of the arena (a load of the chunk's region, the read in hand). So a build takes its
-- pin only where one is left that no such build holds. It waits in the line as any read, and holds back none that can start.
readFacts ∷ Int → St → Admission → ReadKey → ArenaId → ReadFacts
readFacts cap st adm key aid =
  ReadFacts
    { readIsLive = readLive st key aid
    , readHasPin = pinToSpare cap (length pinned) (if copies then Just (length (filter isCopy pinned)) else Nothing)
    , readHasCredit = either (const False) (const True) (A.reserve A.Foreground (pinCredits aid) adm)
    }
  where
    pinned = [t | t ← Map.elems (stateGathers st), gatherArena t == aid]
    isCopy task = case gatherRun task of
      RegionalRead b → not (buildProbing b)
      _ → False
    copies = maybe False functionArena (Map.lookup aid (stateArenas st)) && case key of
      ReadOfRequest rid | Just (CRegions {}) ← reqCmd <$> Map.lookup rid (stateRequests st) → True
      _ → False

-- | WHETHER A PINNED READ STARTS: the one decision for every kind of read and every arena (recipe arenas too), made by the
-- owner's choice when it proposes a read and again by the transaction that takes the pin ('startGatherFor'), neither testing a
-- condition of its own. A read is GONE when its arena is not live or its work has ended (its request no longer held, its load
-- forgotten, a chain's read once the service stops running, or its read already in flight). It WAITS, its work kept, while
-- reads are held (@held@: the slot's grant first, a full storage queue, pressure, a parent session that no longer admits work),
-- while it does not fit ('readFacts': a reader pin of its arena, the pin's credit), or while a read waiting in the line ahead of
-- it fits: READS START FIRST COME, FIRST SERVED (requirement 6 of #905). Of the reads that can start now, the one with the
-- oldest place starts first, and a read with no place starts only when no read with a place can; a read that cannot start now
-- holds back none that can. So a freed pin goes to the read of its arena that has waited longest, and freed credit to the read
-- that has waited longest in any arena with a pin to spare. Otherwise it starts NOW. The decision itself is 'readStartOf'.
readStart ∷ Int → St → Admission → Bool → ReadKey → ArenaId → ReadStart
readStart cap st adm held key aid = readStartOf held (readFacts cap st adm key aid) ahead
  where
    mine = Map.lookup key (stateReadLine st)
    ahead =
      [ readFacts cap st adm other a
      | (other, place) ← Map.toList (stateReadLine st)
      , other /= key
      , maybe True (place <) mine
      , Just a ← [lineArena st other]
      ]

-- | Whether a read is still to start, the one liveness 'readStart' asks of a read and of each read ahead of it: its arena live
-- and its work not ended (its request held; its load dispatched, remembered and running, not being cancelled; a chain's read
-- while the service runs) nor its read already in flight. A regional copy's is, while its request waits with no build in flight
-- ('copyMove'): so is one whose build let go, whatever its arena owes and whatever it is paused for.
readLive ∷ St → ReadKey → ArenaId → Bool
readLive st key aid = Map.member aid (stateArenas st) && case key of
  ReadOfRequest rid → case reqCmd <$> Map.lookup rid (stateRequests st) of
    Nothing → False
    Just (CRegions {}) → copyMayStart (copyStandingOf st rid)
    Just _ → Map.notMember (GatherRequest rid) (stateGathers st)
  ReadOfJob jid →
    Map.member jid (stateLoadJobs st)
      && any (\j → R.jobId j == jid && R.jobPhase j == R.JobRunningPhase) (R.modelJobs (stateModel st))
      && Map.notMember (GatherJob jid) (stateGathers st)
  ReadOfChain a → statePhase st == Running && any ((== a) . fst) (chainReads st) && Map.notMember (GatherChain a) (stateGathers st)
  ReadOfLoads → True

-- | The arena a waiting read reads: for the loads not yet dispatched, the arena of the one the model would dispatch next. While
-- every load-job slot is busy it would dispatch none, and none is looked for ('nextDispatchStart' says why no load is left asleep).
lineArena ∷ St → ReadKey → Maybe ArenaId
lineArena st = \case
  ReadOfRequest rid → Map.lookup rid (stateRequests st) >>= reqArena
  ReadOfJob jid → (\(aid, _, _) → aid) <$> Map.lookup jid (stateLoadJobs st)
  ReadOfChain aid → Just aid
  ReadOfLoads
    | R.loadSlotFree (stateModel st)
    , Right report ← snd (R.step (stateModel st) R.Dispatch)
    , R.Dispatched _ (aid, _) _ _ ← R.reportDecision report →
        Just aid
    | otherwise → Nothing

-- | The key a read of this gather has in the line of reads.
-- | How a pinned read's start went ('startGatherFor'): started; waiting, its work kept ('StartWait'); or not started, its work
-- gone ('StartGone') or the store refusing the read.
data GatherStart = GatherStarted | GatherWaits | GatherRefused
  deriving stock (Eq, Show)

lineKeyOf ∷ GatherFor → ReadKey
lineKeyOf = \case
  GatherRequest rid → ReadOfRequest rid
  GatherJob jid → ReadOfJob jid
  GatherChain aid → ReadOfChain aid

-- | What a pinned read reads.
data ReadWhat
  = -- | The columns' runs over their ranges, keeping at most this many.
    ReadRuns ![(Column, Int64, Int64)] !Int
  | -- | a load's read of the columns its coverage of a region touches, over the loadable extent: it keeps the overlay of
    -- their runs as it reads, and no runs
    ReadLoad !RegionCoord !R.Coverage
  | -- | a surface's window, which also keeps the nearest run below it
    ReadSurface ![(Column, Int64, Int64)] !Int
  | ReadKnowledge !TileCoord
  | -- | what is known of a cell of a function arena, with the sky levels its read keeps
    ReadGeneratedKnowledge !TileCoord !KnowledgeSkies
  | -- | a retry's probe, with the allowance and growth state its preparation read
    ReadPages ![(PageNo, ReadMode)] ![Condition] !CreatorBasis
  | -- | a regional snapshot's build of these regions
    ReadRegions ![RegionCoord]
  | -- | whether each of these regions was edited, read from one pinned version, with whether the request's host prepares its
    -- settlement and how many regions they are, counted at admission
    ReadEdited !Bool !Int ![RegionCoord]
  | -- | a function arena's chain's read of a page of the chunks its store records as wanted, after a region ('Nothing': from the first)
    ReadWanted !(Maybe RegionCoord)

-- | Start a pinned read, as 'readStart' decides: the pin's credit is secured BEFORE the pin is taken (no credit, no pin).
-- Started; or waiting, with its place in the line; or refused, as gone. A decision of 'hostFirst': @held@ is the read gate,
-- answered by the host's recorded checks, and @st@ and @adm@ are the state and the bank read after them.
startGatherFor ∷ Service → Bool → St → Admission → GatherFor → ArenaId → ReadWhat → STM GatherStart
startGatherFor svc held st adm key aid what =
  -- THE TAKE DECIDES, by the one decision the owner's choice proposed the read by ('readStart', with the read's own key and the
  -- owner's read gate), as the state may have moved since the choice
  case (readStart (gathersPerArena (serviceConfig svc)) st adm held (lineKeyOf key) aid, Map.lookup aid (stateArenas st)) of
    -- a read that waits keeps its work and is given its place here if it has none: a wait is recorded where it is found
    (StartWait, _) → do
      when (Map.notMember (lineKeyOf key) (stateReadLine st)) $
        writeTVar (serviceState svc) st {stateReadLine = Map.insert (lineKeyOf key) (stateNextPlace st) (stateReadLine st), stateNextPlace = stateNextPlace st + 1}
      pure GatherWaits
    (StartNow, Just arena)
      | Right (grant, adm') ← A.reserve A.Foreground (pinCredits aid) adm
      , Right (store', run) ← begin arena → do
          sameCommittedSTM aid st store'
          writeTVar (serviceEditBank svc) adm'
          -- the start takes what the read needs, and gives up its place
          writeTVar (serviceState svc) (putStore aid store' st) {stateGathers = Map.insert key (GatherTask aid run grant (arenaRevision arena) (D.authKnowledge (arenaAuthority arena)) (arenaGeneration arena) (storeVersion (arenaStore arena)) WakeNow asked prepares) (stateGathers st), stateReadLine = Map.delete (lineKeyOf key) (stateReadLine st)}
          pure GatherStarted
    -- gone, or the store refused the read
    _ → pure GatherRefused
  where
    (prepares, asked) = case what of
      ReadEdited p n _ → (p, n)
      _ → (False, 0)
    begin arena = case what of
      ReadRuns columns cap → fmap RunsRead <$> startGatherCapped (keptPinLimit cap (length columns)) cap (arenaStore arena) columns
      ReadLoad region cover → fmap RunsRead <$> startGatherLoad (extentLevels (serviceConfig svc)) region cover (arenaStore arena)
      ReadSurface columns cap → fmap RunsRead <$> startGatherFloored (keptPinLimit cap (length columns)) cap (arenaStore arena) columns
      ReadKnowledge tile → fmap KnowledgeRead <$> startQuery (arenaStore arena) (\provider → D.queryCell (arenaEnv arena) provider tile)
      ReadGeneratedKnowledge tile skies → case knowledgeRun arena tile skies of
        Just run → fmap KnowledgeRead <$> startQuery (arenaStore arena) run
        Nothing → Left PinRefused
      ReadPages pages conds basis → Right (arenaStore arena, ProbeRead (startProbe pages) conds basis)
      -- ONE ROOT: the build's pin, and the revisions and the generation its snapshot is labelled with, are
      -- taken in this one transaction
      ReadRegions regions → case arenaGenerator arena of
        Nothing → fmap RegionalRead <$> startBuild (arenaStore arena) (arenaEnv arena) regions
        Just (GenSource source _ chunks) → fmap RegionalRead <$> startGeneratedBuild (arenaStore arena) (D.envLimits (arenaEnv arena)) source (\region → heldChunk region . genHeld <$> readTVar chunks) regions
      ReadEdited _ _ regions → fmap RegionalRead <$> startEditedBuild gatherPinLimit (arenaStore arena) regions
      -- one wanted chunk is enough: the chain stages one at a time, and status asks only whether there is any
      ReadWanted after → fmap WantedRead <$> startQuery (arenaStore arena) (\provider → D.queryWanted (arenaEnv arena) provider after wantedPageSize)

-- | WHAT A READ KEEPS IS CONTAINED IN ITS PIN CREDIT: a gather that may keep @cap@ runs of @columns@
-- columns pins at most the reader's pin credit less those runs' bytes (by "Hetoimasia.Terrain.Changes"'s
-- tagged-run figures), in window pages, so its pinned pages and its kept runs never pass the one credit it holds
-- for its whole life. A load ('maxBound') keeps the overlay of its runs in the scratch its job reserves: it pins the
-- whole credit.
keptPinLimit ∷ Int → Int → Int
keptPinLimit cap columns
  | cap == maxBound = loadPinLimit
  | otherwise = (fromIntegral A.readerPinnedCacheBytes - keptRunsBytes cap columns) `div` windowPageBytes

-- | The bytes @cap@ runs of @columns@ columns hold, at most, as a gather keeps them (one rule, for the pin limit and the query limits alike): the 24 bytes of
-- each run and the 48 of each column, and what a gather holds beyond them ('gatheredOverheadBytes': its chunks and the one it is packing).
keptRunsBytes ∷ Int → Int → Int
keptRunsBytes cap columns = fromInteger (keptRunsBytesI (toInteger cap) (toInteger columns))

-- | 'keptRunsBytes' in 'Integer': the public range limit is never multiplied in a fixed width.
keptRunsBytesI ∷ Integer → Integer → Integer
keptRunsBytesI cap columns = cap * toInteger replacementRunBytes + columns * toInteger changeColumnBytes + gatheredOverheadBytes cap columns

-- | What a column read holds from the last step's end to the end of its delivery: the packed runs (the chunks beside
-- them, no step in flight), what the fold holds beside them ('gatheredColumnFoldBytes'), and the answer folded from them, at most the returned-run
-- limit of 'columnRunBytes' each. No overlay is built for it. The credit is held through the delivery, so this is
-- what it must cover.
deliveryBytesI ∷ ExactCorners → Integer → Integer → Integer → Integer
deliveryBytesI exact cap columns returned =
  keptRunsBytesI cap columns - gatheredStepBytes + gatheredColumnFoldBytes + max 0 returned * toInteger (columnRunBytes exact)

-- | The query limits leave every read kind the pages one read step needs beside what it keeps, and what it holds through its delivery fits the credit: each
-- kind over the range limit (a column query, 'rangeKeep' of it with the returned-run limit's answer; a surface's window, one run more) is refused at
-- construction otherwise. Of a service that funds exact corner contents the answer's runs are counted as such an arena's.
queryKeepChecked ∷ Config → Either ConfigError ()
queryKeepChecked config
  | kept > allowed = Left (ConfigQueryKeep kept allowed)
  | delivered > toInteger A.readerPinnedCacheBytes = Left (ConfigQueryKeep delivered (toInteger A.readerPinnedCacheBytes))
  | otherwise = Right ()
  where
    -- in 'Integer': the public range limit is never multiplied in a fixed width, and the load's
    -- unbounded cap is not this check's
    levels = max 0 (toInteger (Q.limitRangeLevels (configQueryLimits config)))
    -- each kind of read for what it holds: a surface's window keeps one run more than its levels (the nearest run below it) while it reads; a column
    -- query holds through its delivery its runs and the answer it returns
    kept = keptRunsBytesI (levels + 1) 1
    delivered = deliveryBytesI (if configFundExactCorners config then AcceptExactCorners else RefuseExactCorners) levels 1 (toInteger (Q.limitReturnedRuns (configQueryLimits config)))
    allowed = toInteger A.readerPinnedCacheBytes - toInteger readStepPages * toInteger windowPageBytes

-- | What a copy's build that waits ('BWaits') waits for: that its one decision says anything else.
copyWake ∷ Service → RequestId → STM ()
copyWake svc rid = do
  st ← readSt svc
  when (copyMove (copyStandingOf st rid) == CopyWaits) retry

-- | A COPY'S BUILD LETS GO of its pin ('CopyLetsGo'), all in this transaction: the build ends, with what it copied; its ask, the hand,
-- its pin and the pin's credit are given up. No read of it is in flight: a build waits for chunks between two evaluations. Its
-- request stays as it was admitted, with its record, its copied hold and its reservation, and is an ordinary read waiting to start:
-- only its last build supplies the copy and what labels it.
letGoSTM ∷ Service → RequestId → STM ()
letGoSTM svc rid = do
  s ← readSt svc
  forM_ (Map.lookup (GatherRequest rid) (stateGathers s)) $ \task → do
    let aid = gatherArena task
    forM_ (storeOfArena s aid) $ \(current, _) → do
      let ended = case gatherRun task of
            RegionalRead b → endBuild current b
            _ → current
      sameCommittedSTM aid s ended
      writeTVar (serviceState svc) (putStore aid ended s) {stateGathers = Map.delete (GatherRequest rid) (stateGathers s)}
    modifyTVar' (serviceEditBank svc) (releaseCredit (gatherGrant task))
    endCopyAskSTM svc rid
    markFreed svc

-- | One step of a pinned read. When it ends, its pin and credit are released in the transaction
-- that removes it, and then its owner is given the result.
stepGatherTask ∷ Service → GatherFor → (Gathered → IO ()) → IO ()
stepGatherTask svc key deliver = do
  -- the analysed chunks of a knowledge read in hand are read with the state that says it is still wanted, and held for this step only
  -- A COPY'S BUILD IS STEPPED ONLY WHERE ITS ONE DECISION SAYS IT GOES ON ('copyMove'), or to be drained once its request has ended; one
  -- that lets go does so in the transaction that decides it
  (st, grounded, ground, waits) ← atomically $ do
    now ← readSt svc
    case key of
      GatherRequest rid → case copyBuildOf now rid of
        Just _ → case copyMove (copyStandingOf now rid) of
          CopyLetsGo → (now, Nothing, Nothing, True) <$ letGoSTM svc rid
          CopyWaits → (now, Nothing, Nothing, True) <$ modifySt svc (\s → s {stateGathers = Map.adjust (\t → t {gatherWake = WakeOn (copyWake svc rid)}) key (stateGathers s)})
          _ → (\env → (now, Nothing, env, False)) <$> copyGround now rid
        Nothing → (\run → (now, run, Nothing, False)) <$> groundedRun now rid
      _ → pure (now, Nothing, Nothing, False)
  unless waits . forM_ (Map.lookup key (stateGathers st)) $ \task →
    forM_ (storeOfArena st (gatherArena task)) $ \(store, backing) → do
      let aid = gatherArena task
          io = Io (serviceStorage svc) backing ExplicitWork
          wanted = ownerAlive st && Map.member aid (stateArenas st)
          closing = closingOf st aid
      (run, progress) ← case gatherRun task of
        RunsRead g → do
          (g', p) ← if wanted then stepGather io closing store g else cancelGather io g
          case (key, gatherFetching g') of
            (GatherRequest rid, Just page) | gatherFetching g /= Just page → probePoint (serviceProbe svc) (PointGatherPage rid page)
            _ → pure ()
          pure
            ( RunsRead g'
            , case p of
                GMore → Left WakeNow
                GBlocked wait → Left (WakeOn wait)
                GChanges changes count → Right (GatheredChanges changes count (gatherRevision task))
                GDone runs → Right (GatheredRuns runs (gatherRevision task) (gatherPeakWindow g', gatherPin g', gatherCap g', gatherAsked g') (gatherStore task))
                GFailed handling → Right (GatheredFailed handling)
                GDrained → Right GatheredNothing
            )
        ProbeRead pr conds basis → do
          (pr', p) ← if wanted then stepProbe io closing (storeConfig store) pr else cancelProbe io pr
          pure
            ( ProbeRead pr' conds basis
            , case p of
                PMore → Left WakeNow
                PBlocked wait → Left (WakeOn wait)
                PPassed → Right (GatheredProbe conds True basis)
                -- the cause the probe re-tests persists: the retry answers it as remaining (nothing new is
                -- recorded). Anything else keeps its own classification: temporary pressure, a defect,
                -- a closure, or a failure of another cause, which is recorded as its own pause
                PFailedWith handling
                  | persists conds handling → Right (GatheredProbe conds False basis)
                  | otherwise → Right (GatheredFailed handling)
                PDrained → Right GatheredNothing
            )
        RegionalRead b → do
          case key of
            GatherRequest rid | wanted, not (buildDraining b) → probePoint (serviceProbe svc) (PointRegionStep rid (buildRegionsDone b))
            _ → pure ()
          (b', p) ← if wanted then stepBuildWith ground io closing store b else cancelBuild io b
          progress ← case p of
            BMore → pure (Left WakeNow)
            -- a page the build could not read: its parts are unavailable, and the arena records the failure
            -- exactly as any failed read's (a pause for its cause); the build goes on
            BNoted handling → do
              case handling of
                HandlePause condition fault → atomically (pauseArena svc aid condition fault)
                _ → pure ()
              pure (Left WakeNow)
            BBlocked wait → pure (Left (WakeOn wait))
            -- temporary pressure keeps the build; its interrupted read starts again once what the storage
            -- service and the edit bank hold has changed
            BPressed _ → do
              mark ← atomically (notePressure svc >> stateStoragePressure <$> readSt svc)
              pure (Left (WakeOn (maybe (pure ()) (pressureChanged svc) mark)))
            -- the build is stepped again once it has what its part needs, or is to let go ('copyMove')
            BWaits → pure (Left (WakeOn (case key of GatherRequest rid → copyWake svc rid; _ → pure ())))
            BNeedsChunk region → pure (Right (GatheredNeedsChunk region))
            BDone copies → pure (Right (GatheredRegions copies (buildChunks b') (gatherRevision task) (gatherKnowledge task) (gatherGeneration task)))
            BEdited regions edited → pure (Right (GatheredEdited regions edited (gatherRevision task) (gatherKnowledge task)))
            BFailed handling → pure (Right (GatheredFailed handling))
            BDrained → pure (Right GatheredNothing)
          pure (RegionalRead b', progress)
        KnowledgeRead q → do
          (q', p) ← if wanted then maybe (stepQuery io closing store) (stepQueryWith io closing store) grounded q else cancelQuery io q
          pure
            ( KnowledgeRead q'
            , case p of
                QMore → Left WakeNow
                QBlocked wait → Left (WakeOn wait)
                QDone known → Right (GatheredKnowledge known (gatherRevision task) (gatherKnowledge task))
                QNeedsChunk region → Right (GatheredNeedsChunk region)
                QFailed handling → Right (GatheredFailed handling)
                QDrained → Right GatheredNothing
            )
        WantedRead q → do
          (q', p) ← if wanted then stepQuery io closing store q else cancelQuery io q
          pure
            ( WantedRead q'
            , case p of
                QMore → Left WakeNow
                QBlocked wait → Left (WakeOn wait)
                QDone page → Right (GatheredWanted page)
                -- a page of the store's own records reads no ground
                QNeedsChunk region → Right (GatheredFailed (Txn.unsuppliedDefect region))
                QFailed handling → Right (GatheredFailed handling)
                QDrained → Right GatheredNothing
            )
      case progress of
        Left wake → atomically $ do
          modifySt svc (\s → s {stateGathers = Map.adjust (\t → t {gatherRun = run, gatherWake = wake}) key (stateGathers s)})
          -- a copy's ask and its hand are those of the part its build is in now
          case (key, run) of
            (GatherRequest rid, RegionalRead b) | wanted, isJust (buildChunks b) → followCopySTM svc rid b
            _ → pure ()
        Right result → do
          -- a build's copies stay the request's until their delivery ends: the owner still holds and computes
          -- with them while it builds the snapshot, so a request that ends meanwhile leaves its borrow charged
          -- until then
          let holdsGrant = case result of
                GatheredRuns {} → True
                GatheredChanges {} → True
                _ → False
              delivering = case (key, result) of
                (GatherRequest rid, GatheredRegions {}) → Just (rid, DeliversRegions)
                -- an edited read's flags are delivered under its request's record as well, with the units its record in the
                -- retained bank is charged: from the build's own count, never the flags walked
                (GatherRequest rid, GatheredEdited regions _ _ _) → Just (rid, DeliversEdited regions (gatherPrepares task))
                _ → Nothing
          given ← atomically $ do
            s ← readSt svc
            forM_ (storeOfArena s aid) $ \(current, _) → do
              sameCommittedSTM aid s (release' current run)
              writeTVar (serviceState svc) (putStore aid (release' current run) s) {stateGathers = Map.delete key (stateGathers s)}
            -- a copy's ask and its hand end with its build
            case (key, run) of
              (GatherRequest rid, RegionalRead b) | isJust (buildChunks b) → endCopyAskSTM svc rid
              _ → pure ()
            -- the runs a read kept are delivered under the credit it held (their delivery holds them packed and as an overlay, which the credit is checked to
            -- cover): it is released when the delivery ends. Any other result releases it now.
            if holdsGrant
              then modifySt svc (\s' → s' {stateDeliveryGrants = stateDeliveryGrants s' + 1})
              else modifyTVar' (serviceEditBank svc) (releaseCredit (gatherGrant task))
            -- a regional borrow whose request ended while this build ran is released now it has drained, or
            -- once its delivery ends
            case (key, delivering) of
              (_, Just (rid, regions)) → modifySt svc (\s' → s' {stateDelivering = Map.insert rid regions (stateDelivering s')})
              (GatherRequest rid, Nothing) → releaseOrphanedSTM svc rid
              (GatherJob _, Nothing) → pure ()
              (GatherChain _, Nothing) → pure ()
            -- A CHAIN'S READ OF THE WANTED CHUNKS is applied here, in the transaction that ends the read, by its one place
            -- ('chainReadOver'), which checks it is current before it records anything, its cause included: no state between shows
            -- the read over and its result not yet applied. A defect is the owner's to fail on only if the read is current; one
            -- of a read that is not is dropped with the rest of it, and the owner is given nothing.
            given ← case (key, result) of
              (GatherChain a, GatheredWanted page) → result <$ chainReadOver svc a (pure ()) (Right page)
              (GatherChain a, GatheredFailed handling) → case handling of
                -- storage pressure, a gate: the read starts again once the pressure gate that holds every read opens
                HandleRetryLater _ → result <$ chainReadOver svc a (notePressure svc) (Left False)
                -- a pause, a gate: the pass starts afresh once it ends
                HandlePause condition fault → result <$ chainReadOver svc a (pauseArena svc a condition fault) (Left False)
                HandlePausedFor _ → result <$ chainReadOver svc a (pure ()) (Left False)
                HandleDefect _ → (\current → if current then result else GatheredNothing) <$> chainReadOver svc a (pure ()) (Left False)
                _ → result <$ chainReadOver svc a (pure ()) (Left True)
              (GatherChain a, GatheredNothing) → result <$ chainReadOver svc a (pure ()) (Left False)
              _ → pure result
            markFreed svc
            pure given
          deliver given `finally` (forM_ delivering (\(rid, _) → atomically (endDelivery rid)) >> when holdsGrant (atomically (modifySt svc (\s' → s' {stateDeliveryGrants = stateDeliveryGrants s' - 1}) >> modifyTVar' (serviceEditBank svc) (releaseCredit (gatherGrant task)) >> markFreed svc)))
  where
    endDelivery rid = do
      modifySt svc (\s → s {stateDelivering = Map.delete rid (stateDelivering s)})
      releaseOrphanedSTM svc rid
      markFreed svc
    persists conds = \case
      HandlePause c _ → c `elem` conds
      HandlePausedFor c → c `elem` conds
      _ → False
    release' current = \case
      RunsRead g → endGather current g
      KnowledgeRead q → endQuery current q
      WantedRead q → endQuery current q
      RegionalRead b → endBuild current b
      ProbeRead {} → current
    ownerAlive st = case key of
      GatherRequest rid → requestReads st rid
      GatherJob jid → any (\j → R.jobId j == jid && R.jobPhase j == R.JobRunningPhase) (R.modelJobs (stateModel st))
      GatherChain aid → chainReadAlive st aid

-- ---------------------------------------------------------------------------
-- The slot

-- | Who may take the session's slot.
data Contender
  = -- | An edit: a whole-cell removal, a narrowing or a replacement.
    ContendRemoval !RequestId !ArenaId !EditTarget
  | ContendGrowth !RequestId !ArenaId !GrowthProposal
  | ContendRelease !RequestId !ArenaId
  | ContendDiscovery !ArenaId
  | ContendReclaim !ArenaId
  | -- | The maintenance a replacement of three cells waits for before it begins ('SlotRoom').
    ContendRoom !ArenaId
  | -- | The end of a build whose request no longer wants it.
    ContendAbandon !ArenaId
  | ContendWriteProbe !RequestId !ArenaId ![PageNo]
  deriving stock (Eq, Show)

-- | A piece of internal work's place in the internal rotation: its arena, then reclamation (0) before
-- discovery (1); explicit work has none.
internalPlace ∷ Contender → Maybe (ArenaId, Int)
internalPlace = \case
  ContendReclaim aid → Just (aid, 0)
  ContendAbandon aid → Just (aid, 0)
  ContendDiscovery aid → Just (aid, 1)
  _ → Nothing

-- | The work that may take the slot now, in grant order: the eligible explicit edits (each
-- staged as changing content, staged at the arena's current content revision) in admission
-- order across every arena, and the internal work of every unpaused arena. Reads every
-- explicit edit's eligibility, through the step's 'Host' ('hostFirst'). The fairness rule decides between the two lists.
--
-- A SEALING REPLACEMENT is prepared through the store's one build, a grant per step: its next
-- step while the live build is its own; the end of a live build another request holds; the
-- first step once the store is ready for a build; and before that, the maintenance that makes
-- it ready. It never offers a transaction the store would answer with a wait, and a build no
-- request wants is ended before anything else of its arena takes the slot. Once a discovery
-- batch has ended a request's build, the arena's discovery waits while that request's next
-- build is live and its host eligible.
--
-- A REPLACEMENT OF THREE CELLS of function ground goes the same way, through a build of its own: it begins once the store is ready for
-- one of three cells, which takes maintenance that leaves less held ('ContendRoom'). A discovery batch can take its build, or the room to
-- begin one while it waits for its chunks' analysis, so once a batch has published past it the arena's discovery waits until it has
-- ended, while its host is eligible ('arenaPassed'): it is passed once, not for ever. While the arena's
-- first request waits for a reader's release no request of the arena can move, and none holds its discovery up.
contenders ∷ Host → St → STM [Contender]
contenders host st = do
  -- per-arena admission order: a removal takes the slot only when no earlier data request of its
  -- arena, with an eligible host, is still to commit (a later removal never overtakes an earlier
  -- read or removal, so a stream of later removals cannot keep making an earlier read stale)
  firstPending ← firstPendingOf host st
  explicit ← fmap concat . traverse (eligibleRemoval firstPending) $ sortOn (reqSeq . snd) (Map.toList (stateRequests st))
  -- explicit work WAITS while an accepted removal of a live, unpaused arena has an eligible host,
  -- even when none is ready to take the slot this instant: after every commit the others re-stage
  -- against the new revision, and internal work must not take those gaps beyond its turn
  -- the arenas whose first pending request waits for a reader's release: nothing queued behind it can move either
  let blocked =
        Set.fromList
          [ aid
          | (rid, req) ← Map.toList (stateRequests st)
          , Just aid ← [reqArena req]
          , Map.lookup aid firstPending == Just rid
          , Just arena ← [Map.lookup aid (stateArenas st)]
          , awaitsReader rid req aid arena
          ]
  waiting ← or <$> traverse (waitingRemoval blocked) (Map.toList (stateRequests st))
  held ← fmap Set.fromList . fmap concat . traverse (heldDiscovery blocked) $ Map.toList (stateArenas st)
  -- INTERNAL WORK TAKES ITS TURNS IN ROTATION: over (arena, kind) pairs in a fixed order, starting
  -- after the pair granted last, so reclamation that is always wanted (a stream of removals retires
  -- pages at every commit) cannot keep discovery from its turns, nor one arena's backlog another's
  let ordered = concatMap (internalOf held) (Map.toList (stateArenas st))
      internal = case stateInternalLast st of
        Nothing → ordered
        Just lastPlace → [c | c ← ordered, internalPlace c > Just lastPlace] <> [c | c ← ordered, internalPlace c <= Just lastPlace]
      turn = stateExplicitRun st >= internalTurn
      -- MAINTENANCE THAT ANOTHER TRANSACTION NEEDS FIRST IS ITS PREREQUISITE, NOT A TURN: an arena whose
      -- work answered that maintenance must run first ('MaintenanceFirst', 'HandleWaitReclaim') offers no
      -- other slot work until its maintenance has published, and that maintenance is offered ahead of
      -- every fairness choice
      prerequisite =
        -- a build nobody wants is ended first: its pages are given back before another closure begins
        [ ContendAbandon aid
        | (aid, arena) ← Map.toList (stateArenas st)
        , buildLive (arenaStore arena)
        , isNothing (buildOwnerOf st aid arena)
        , not (integrityPaused arena)
        , selectable SlotAbandon aid arena
        ]
          <> [ ContendReclaim aid
             | (aid, arena) ← Map.toList (stateArenas st)
             , needsMaintenance aid
             , not (integrityPaused arena)
             , selectable SlotReclaim aid arena
             ]
  pure . (prerequisite <>) $ case (explicit, internal) of
    ([], _) | waiting && not turn → []
    ([], _) → internal
    (_, []) → explicit
    (e : _, i : _)
      | turn → [i, e]
      | otherwise → [e, i]
  where
    needsMaintenance aid = Set.member aid (stateNeedsMaintenance st)
    waitingRemoval blocked (rid, req) = case (isEdit req, reqPhase req, reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) of
      (True, phase, Just (aid, arena))
        | notDone phase
        , null (conditions (arenaStore arena))
        , not (needsMaintenance aid)
        , not (Set.member aid blocked) →
            hostEligible host rid req
      _ → pure False
    -- a sealing replacement behind a reader of the pages a switch replaced: nothing but that reader's release
    -- moves it, so neither it nor what its arena queued behind it holds other work up meanwhile
    awaitsReader rid req aid arena = case reqPhase req of
      StagedPhase sg →
        not (buildLive (arenaStore arena)) && case stagedEditEffectOf st rid req sg of
          Just EditSeals → not (buildReady (arenaStore arena)) && idle (aid, SlotReclaim) arena
          Just EditBuilds → not (functionReady (arenaStore arena)) && idle (aid, SlotRoom) arena
          _ → False
      _ → False
    heldDiscovery blocked (aid, arena) = do
      passed ← or <$> sequence [hostEligible host rid req | rid ← Set.toList (arenaPassed arena), Just req ← [Map.lookup rid (stateRequests st)], threeCells (reqCmd req), not (isDone req)]
      if passed && not (Set.member aid blocked) then pure [aid] else heldClosure aid arena
    heldClosure aid arena = case (arenaClosure arena, buildOwnerOf st aid arena) of
      (Just closure, Just (owner, req))
        | closureOvertaken closure → do
            eligible ← hostEligible host owner req
            pure [aid | eligible]
      _ → pure []
    notDone = \case
      Done → False
      _ → True
    eligibleRemoval firstPending (rid, req) = case (reqCmd req, reqPhase req, reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) of
      (_, StagedPhase _, Just (aid, arena))
        | Just (target, effect) ← stagedOffer st rid req
        , editStandsBut st firstPending rid req aid arena
        -- an edit that needs its chunks for this transaction is offered only in hand, every one analysed ('editEnv' plans over them)
        , null (editGroundOf st rid req) || handNeed st rid req == HandRead → do
            eligible ← hostEligible host rid req
            let offered
                  | not (takesBuild effect) = [ContendRemoval rid aid target]
                  | otherwise = sealing rid aid arena target
            pure (if eligible then offered else [])
      -- growth is admissible while paused: it is how a capacity pause is cleared (it changes no content)
      (CGrow _, StagedPhase sg, Just (aid, arena))
        | StagedGrowth proposal ← stagedWork sg
        , creatorFresh arena sg → do
            eligible ← hostEligible host rid req
            pure [ContendGrowth rid aid proposal | eligible]
      -- so is a retry's release of a pending extra
      (CRetry, StagedPhase sg, Just (aid, arena))
        | StagedRelease ← stagedWork sg
        , creatorFresh arena sg → do
            eligible ← hostEligible host rid req
            pure [ContendRelease rid aid | eligible]
      -- and a retry's write probe (a maintenance-class transaction), unless the pause is for integrity
      (CRetry, StagedPhase sg, Just (aid, arena))
        | StagedWriteProbe pages ← stagedWork sg
        , creatorFresh arena sg
        , CondIntegrity `notElem` conditions (arenaStore arena) → do
            eligible ← hostEligible host rid req
            pure [ContendWriteProbe rid aid pages | eligible]
      _ → pure []
    sealing rid aid arena target
      | buildLive (arenaStore arena) = case buildOwnerOf st aid arena of
          Just (owner, _)
            | owner == rid → [ContendRemoval rid aid (if three then TargetFunctionBuild else TargetBuild)]
            -- another request's build, and this one is first in the arena's order now
            | otherwise → [ContendAbandon aid | selectable SlotAbandon aid arena]
          -- nobody's: the prerequisite above ends it
          Nothing → []
      | three = if functionReady (arenaStore arena) then beginning TargetFunction else [ContendRoom aid | selectable SlotRoom aid arena]
      | buildReady (arenaStore arena) = beginning TargetClose
      -- what an earlier build left, or boundary changes that wait for maintenance
      | otherwise = [ContendReclaim aid | selectable SlotReclaim aid arena]
      where
        three = maybe False (threeCells . reqCmd) (Map.lookup rid (stateRequests st))
        beginning first = case target of
          TargetReplace entries → [ContendRemoval rid aid (first entries)]
          _ → []
    internalOf held (aid, arena)
      -- an arena whose maintenance is a prerequisite offers it above and nothing else
      | needsMaintenance aid = []
      | not (null (conditions (arenaStore arena))) = [ContendReclaim aid | reclaimWanted aid arena, not (integrityPaused arena)]
      | otherwise = [ContendReclaim aid | reclaimWanted aid arena] <> [ContendDiscovery aid | discoveryWanted aid arena, not (Set.member aid held)]
    integrityPaused arena = CondIntegrity `elem` conditions (arenaStore arena)
    store = arenaStore
    reclaimWanted aid arena = maintenanceOwed (store arena) && selectable SlotReclaim aid arena
    -- OVER A FUNCTION ARENA, DISCOVERY IS ITS REVEAL CHAIN'S: its plan contends when the chain has one ready
    discoveryWanted aid arena = case arenaGenerator arena of
      Just _ → chainReady st aid
      Nothing → discoveryOwed (store arena) && selectable SlotDiscovery aid arena
    idle key arena = Map.lookup key (stateInternalIdle st) == Just (storeVersion (store arena), oldestPin (store arena))
    -- internal slot work is selectable unless it found nothing to do at this version and pin, or its own run met the fault
    -- that pauses the arena for I/O
    selectable work aid arena =
      not (idle (aid, work) arena) && maybe True (notElem work . faultSetAside) (Map.lookup CondIo (arenaFaults arena))

-- | The first pending data request of each arena whose host is eligible, in admission order: the one request of its arena that may
-- take the slot ('contenders').
firstPendingOf ∷ Host → St → STM (Map.Map ArenaId RequestId)
firstPendingOf host st = foldM firstOf Map.empty (sortOn (reqSeq . snd) (Map.toList (stateRequests st)))
  where
    firstOf acc (rid, req) = case reqArena req of
      Just aid
        | not (Map.member aid acc)
        , dataCmd (reqCmd req)
        , not (isDone req) → do
            eligible ← hostEligible host rid req
            pure (if eligible then Map.insert aid rid acc else acc)
      _ → pure acc
    dataCmd = \case
      CCell {} → True
      CColumn {} → True
      CSurface {} → True
      CGeneratedSurface {} → True
      CRemove {} → True
      CNarrow {} → True
      CReplace {} → True
      COvertaken → True
      CKnowledge {} → True
      CGeneratedKnowledge {} → True
      _ → False

-- | Whether a store has published its last revision or version: every transaction needs one more of each.
historyEnded ∷ Store → Bool
historyEnded store = D.authStore (D.hAuthority (storeHeader store)) == Revision maxBound || storeVersion store == maxBound

-- | What an edit's staging offers for the slot: its target and its effect, when it is staged as advancing the revision (or sealing),
-- at the arena's current revision and store version. Only an edit whose effect is to advance the revision contends for the writer:
-- one the commit will settle stale (its precondition is past) or unchanged never reaches storage, so no storage failure can reach
-- it; nor does one judged at a store version since replaced: it is staged again first.
-- Nor does any once the arena's revisions have run out: the commit settles it superseded ('historyEnded', which it asks too), and neither
-- its own plan nor the maintenance it would wait for could publish.
stagedOffer ∷ St → RequestId → Req → Maybe (EditTarget, EditEffect)
stagedOffer st rid req = case (reqPhase req, reqArena req >>= \aid → Map.lookup aid (stateArenas st)) of
  (StagedPhase sg, Just arena)
    | Just target ← editTarget (arenaPalette arena) (reqCmd req)
    , Just effect ← stagedEditEffectOf st rid req sg
    , effect == EditAdvances || takesBuild effect
    , stagedRevision sg == arenaRevision arena
    , not (storeMoved rid arena (stagedWork sg))
    , not (historyEnded (arenaStore arena)) →
        Just (target, effect)
  _ → Nothing

-- | WHETHER AN EDIT'S ARENA LETS IT TAKE THE SLOT, its staging and its host aside: the arena unpaused and owing no maintenance, and
-- the edit the first pending data request of its arena with an eligible host ('firstPendingOf').
editStandsBut ∷ St → Map.Map ArenaId RequestId → RequestId → Req → ArenaId → Arena → Bool
editStandsBut st firstPending rid req aid arena =
  not (isDone req)
    && Map.lookup aid firstPending `elem` [Nothing, Just rid]
    && null (conditions (arenaStore arena))
    && not (Set.member aid (stateNeedsMaintenance st))

-- | THE EDITS THAT NEED THE HAND and do not have it, in admission order: each asked for chunks, every one of which
-- is held, and is the edit its arena would offer for the slot but for its ground ('stagedOffer', 'editStandsBut', its host
-- eligible). An edit that will settle stale or unchanged never needs it.
editsForHand ∷ Host → St → STM [RequestId]
editsForHand host st = do
  firstPending ← firstPendingOf host st
  fmap concat . forM (sortOn (reqSeq . snd) (Map.toList (stateRequests st))) $ \(rid, req) → case (editGroundOf st rid req, reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) of
    (regions@(_ : _), Just (aid, arena))
      | fmap handRequest (stateReadHand st) /= Just rid
      , isJust (stagedOffer st rid req)
      , editStandsBut st firstPending rid req aid arena
      , all (chunkHeld st aid) regions → do
          eligible ← hostEligible host rid req
          pure [rid | eligible]
    _ → pure []

-- | THE EDIT IN HAND THAT LOST IT: one that stopped being an edit its arena would offer for any reason but a fresh staging (its arena
-- paused, closed or owing maintenance, another request of its arena first, its host no longer eligible), or three cells whose next
-- transaction needs no ground any more (the store must make room before they begin): they wait for the hand again when they need it. Never while the slot
-- runs its plan, whose transaction's end ends the hand; an edit that ended has already given it up ('releaseReq').
editHandLost ∷ Host → St → STM (Maybe RequestId)
editHandLost host st = case stateReadHand st of
  Just hand
    | rid ← handRequest hand
    , Just req ← Map.lookup rid (stateRequests st)
    , not (null (editChunksOf st req))
    , not (planned rid) → case reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st) of
        Nothing → pure (Just rid)
        Just (aid, arena) → do
          firstPending ← firstPendingOf host st
          eligible ← if not (null (editGroundOf st rid req)) && editStandsBut st firstPending rid req aid arena then hostEligible host rid req else pure False
          pure (if eligible then Nothing else Just rid)
  _ → pure Nothing
  where
    planned rid = case stateSlot st of
      Just task | SlotRemoval srid ← slotWork task → srid == rid
      _ → False

-- | Grant the slot: the transaction's worst-case credits are reserved first (Foreground: the
-- protected staging is its own; the cache it needs beside every reader pin is what the edit
-- bank's configuration was validated for), then the run starts planning against the committed
-- store. False when the credits are not available now: the grant waits for the cache the
-- readers' pins hold, which never wait for the slot. A decision of 'hostFirst': the session is the one read after its checks,
-- and nothing is granted while it is closed; @st@ and @adm@ are the state and the bank read after them.
grantSlot ∷ Service → Host → St → Admission → Contender → STM Bool
grantSlot svc host st adm contender = if not (hostOpen host) then pure False else do
  let txn = txnAs False []
      txnAs chain ungrounded aid arena work planner = case A.reserve A.Foreground (A.transactionCredits aid A.worstTransactionCharge) adm of
        Left _ → pure False
        Right (grant, adm') → do
          writeTVar (serviceEditBank svc) adm'
          writeTVar (serviceState svc) st {stateSlot = Just (SlotTask aid work (SlotTxn (Txn.start (arenaStore arena) planner)) (Just grant) WakeNow False (basisOf arena) chain ungrounded)}
          pure True
      -- the store the run is given, as internal work's idle mark records it ('slotBasis')
      basisOf arena = (storeVersion (arenaStore arena), oldestPin (arenaStore arena))
      live aid k = case (stateSlot st, Map.lookup aid (stateArenas st)) of
        (Nothing, Just arena) → k arena
        _ → pure False
      -- a request's run is granted only for a request still held, on the state as it stands after the host's checks
      held rid k = if Map.member rid (stateRequests st) then k else pure False
  case contender of
    -- a growth holds no transaction RAM: its extra is the backend's, charged there
    ContendGrowth rid aid proposal → held rid . live aid $ \arena → do
      writeTVar (serviceState svc) st {stateSlot = Just (SlotTask aid (SlotGrowth rid) (SlotGrow (Growth.startGrowth proposal)) Nothing WakeNow False (basisOf arena) False [])}
      pure True
    ContendRelease rid aid → held rid . live aid $ \arena → do
      writeTVar (serviceState svc) st {stateSlot = Just (SlotTask aid (SlotRelease rid) (SlotGrow Growth.startRelease) Nothing WakeNow False (basisOf arena) False [])}
      pure True
    ContendRemoval rid aid target → held rid . live aid $ \arena → do
      -- the port's test answer for a build step ('serviceBuildRefusal'); only a build step reads it
      refusal ← case target of
        TargetBuild → serviceBuildRefusal svc
        TargetFunctionBuild → serviceBuildRefusal svc
        _ → pure Nothing
      -- an edit's plan over a function arena runs over the environment that calls no function of the game, with its analysed chunks
      -- ('editEnv'); one without every chunk it asked for analysed in hand is not granted. Over a recipe it is the arena's own.
      let request = Map.lookup rid (stateRequests st)
          -- a step of three cells' build that is given no ground may name what its request asked for, and then has it ('slotOver')
          ungrounded = case target of
            TargetFunctionBuild | null (maybe [] (editGroundOf st rid) request) → maybe [] (editChunksOf st) request
            _ → []
      withheld ← serviceGroundWithheld svc
      editEnv withheld st rid arena >>= \case
        Nothing → pure False
        Just env → txnAs False ungrounded aid arena (SlotRemoval rid) $ case target of
          TargetRemove tile → removalPlanner env (arenaStore arena) tile
          TargetNarrow tile mask → narrowingPlanner env (arenaStore arena) tile mask
          TargetReplace entries → replacementPlanner env (arenaStore arena) entries
          TargetClose entries → closurePlanner (arenaEnv arena) (arenaStore arena) entries
          TargetBuild → buildPlanner (maybe id (\why _ → BuildExhausted why NoWork) refusal) (arenaEnv arena) (arenaStore arena)
          TargetFunction entries → functionPlanner env (arenaStore arena) entries
          TargetFunctionBuild → case refusal of
            Just why → buildPlanner (\_ → BuildExhausted why NoWork) env (arenaStore arena)
            Nothing → functionBuildPlanner env (arenaStore arena)
    ContendRoom aid → live aid $ \arena → txn aid arena SlotRoom (functionRoomPlanner (arenaStore arena))
    ContendAbandon aid → live aid $ \arena → txn aid arena SlotAbandon (abandonPlanner (arenaStore arena))
    ContendDiscovery aid → live aid $ \arena → case arenaGenerator arena of
      Nothing → txn aid arena SlotDiscovery (discoveryPlanner (arenaEnv arena) (arenaStore arena))
      -- a reveal chain's plan: only while the parent session admits work, checked in the grant's own transaction; one the close
      -- finds still owed is the close's
      Just _ → chainPlanner svc st aid >>= maybe (pure False) (txnAs True [] aid arena SlotDiscovery)
    ContendReclaim aid → live aid $ \arena → txn aid arena SlotReclaim (maintenancePlanner (arenaStore arena))
    -- a write probe is a transaction: its worst-case credits are reserved like any other's
    ContendWriteProbe rid aid pages → held rid . live aid $ \arena → case A.reserve A.Foreground (A.transactionCredits aid A.worstTransactionCharge) adm of
      Left _ → pure False
      Right (grant, adm') → do
        writeTVar (serviceEditBank svc) adm'
        writeTVar (serviceState svc) st {stateSlot = Just (SlotTask aid (SlotWriteProbe rid) (SlotProbe (WriteProbe.startWriteProbe (arenaStore arena) pages)) (Just grant) WakeNow False (basisOf arena) False [])}
        pure True

-- | Where a step left the slot's transaction, for the owner.
data SlotEnd
  = -- | Still running (the slot is recorded with its new wait).
    SlotGoesOn
  | -- | Every page is written: the owner prepares and makes the decision.
    SlotEligible !SlotTask !TxnId !Plan
  | -- | The transaction ended without publishing; its slot and credits are already released.
    SlotOver !SlotTask !Done
  | -- | A growth obtained its extra: the owner makes the decision that commits it.
    SlotGrowthReady !SlotTask !PreparedGrowth
  | -- | A growth ended without being committed; its slot is already released.
    SlotGrowthOver !SlotTask !Growth.GrowthEnd
  | -- | A retry's write probe ended (its transaction abandoned); its slot and credits are already released.
    SlotWriteProbeOver !SlotTask !WriteProbe.WriteResult

-- | Whether the slot's run goes on, or is cancelled at its next step: its arena is open, its request (if any) is live, its holder
-- has not yielded, its kind of work goes on while the arena is paused, and a reveal chain's plan still holds its work. The
-- owner's chooser steps a run that does not go on at once, so one waiting on a job withdraws it or begins to drain.
slotGoesOn ∷ St → SlotTask → Bool
slotGoesOn st task =
  Map.member aid (stateArenas st) && requestAlive (slotWork task) && not (slotYield task) && maybe False (permittedWhilePaused (slotWork task)) (Map.lookup aid (stateArenas st))
  where
    aid = slotArena task
    requestAlive = \case
      SlotRemoval rid → Map.member rid (stateRequests st)
      SlotGrowth rid → Map.member rid (stateRequests st)
      SlotRelease rid → Map.member rid (stateRequests st)
      SlotWriteProbe rid → Map.member rid (stateRequests st)
      -- a reveal chain's plan whose work broke, or whose staging's chunk left, is cancelled as a removal whose request ended is
      SlotDiscovery → not (slotChain task) || chainPlanValid st aid
      SlotReclaim → True
      SlotRoom → True
      SlotAbandon → True

-- | One step of the slot's transaction: a step of its run, or, when its request or arena has
-- ended, a step of its cancellation (nothing is released until the job in flight has returned).
-- When it ends without publishing, the slot and its credits are released in the transaction that
-- records the end.
stepSlot ∷ Service → IO SlotEnd
stepSlot svc = do
  st ← atomically (readSt svc)
  case stateSlot st of
    Nothing → pure SlotGoesOn
    Just task → case storeOfArena st (slotArena task) of
      Nothing → pure SlotGoesOn
      Just (store, backing) → do
        let aid = slotArena task
            io = Io (serviceStorage svc) backing (classOf (slotWork task))
            -- ONCE ITS ARENA PAUSES, ORDINARY WORK IN FLIGHT STOPS: a removal's or discovery's transaction
            -- is cancelled and drains; reclamation goes on unless the pause is for integrity; a growth or
            -- a pending extra's release goes on (it is how a pause is cleared)
            wanted = slotGoesOn st task
            end store' task' result = do
              atomically $ do
                readSt svc >>= \s0 → sameCommittedSTM aid s0 store'
                modifySt svc (\s → (putStore aid store' s) {stateSlot = Nothing})
                -- an edit's hand ends with its plan's transaction, in the transaction that takes its slot away
                endSlotHand svc task
                forM_ (slotCredit task) $ \g → modifyTVar' (serviceEditBank svc) (releaseCredit g)
                markFreed svc
              pure (result task')
        case slotRun task of
          SlotTxn run → do
            (store', run', progress) ←
              if wanted
                then Txn.advance io (closingOf st aid) store run
                else Txn.cancel io store run
            uninterruptibleMask_ (probePoint (serviceProbe svc) (PointSlotStepped aid (Txn.runPhaseName run')))
            let task' = task {slotRun = SlotTxn run'}
                keep wake = atomically (readSt svc >>= \s0 → sameCommittedSTM aid s0 store' >> modifySt svc (\s → (putStore aid store' s) {stateSlot = Just task' {slotWake = wake}}))
            case progress of
              More → keep WakeNow >> pure SlotGoesOn
              Blocked wait → keep (WakeOn wait) >> pure SlotGoesOn
              ReadyToPublish tid plan → keep WakeNow >> pure (SlotEligible task' tid plan)
              Finished done → end store' task' (\t → SlotOver t done)
          SlotGrow run → do
            (store', run', progress) ←
              if wanted
                then Growth.advanceGrowth io (closingOf st aid) store run
                else Growth.abandonGrowth io store run
            let task' = task {slotRun = SlotGrow run'}
                keep wake = atomically (readSt svc >>= \s0 → sameCommittedSTM aid s0 store' >> modifySt svc (\s → (putStore aid store' s) {stateSlot = Just task' {slotWake = wake}}))
            case progress of
              Growth.GrowthMore → keep WakeNow >> pure SlotGoesOn
              Growth.GrowthBlocked wait → keep (WakeOn wait) >> pure SlotGoesOn
              Growth.GrowthReady prepared → keep WakeNow >> pure (SlotGrowthReady task' prepared)
              Growth.GrowthOver over → end store' task' (\t → SlotGrowthOver t over)
              -- refused for temporary pressure: the run keeps its place and what the backend holds for it,
              -- and steps again once the storage service's capacity has changed, never at once
              Growth.GrowthPressed → do
                mark ← atomically (notePressure svc >> pressureMark svc)
                keep (WakeOn (pressureChanged svc mark)) >> pure SlotGoesOn
          SlotProbe run → do
            (store', run', progress) ←
              if wanted
                then WriteProbe.advanceWriteProbe io (closingOf st aid) store run
                else WriteProbe.cancelWriteProbe io store run
            let task' = task {slotRun = SlotProbe run'}
                keep wake = atomically (readSt svc >>= \s0 → sameCommittedSTM aid s0 store' >> modifySt svc (\s → (putStore aid store' s) {stateSlot = Just task' {slotWake = wake}}))
            case progress of
              WriteProbe.WMore → keep WakeNow >> pure SlotGoesOn
              WriteProbe.WBlocked wait → keep (WakeOn wait) >> pure SlotGoesOn
              WriteProbe.WOver result → end store' task' (\t → SlotWriteProbeOver t result)
  where
    classOf = \case
      SlotRemoval _ → ExplicitWork
      SlotGrowth _ → ExplicitWork
      SlotRelease _ → ExplicitWork
      SlotWriteProbe _ → ExplicitWork
      SlotDiscovery → MaintenanceWork
      SlotReclaim → MaintenanceWork
      -- a request waits for it
      SlotRoom → ExplicitWork
      SlotAbandon → MaintenanceWork

-- ---------------------------------------------------------------------------
-- Closing

-- | A closed arena whose file can be closed now: nothing of it is in flight.
drainReady ∷ St → ArenaId → Bool
drainReady st aid =
  maybe True ((/= aid) . slotArena) (stateSlot st)
    && not (any ((== aid) . gatherArena) (Map.elems (stateGathers st)))

-- | Close a drained arena's file (one bounded native call: nothing of it is in flight, so the
-- close waits for nothing) and return its compile charge. A close that fails is kept by the
-- storage service and reaches the service's end report; a held reservation stays counted on
-- the volume until then.
closeDrained ∷ Service → ArenaId → IO ()
closeDrained svc aid = do
  st ← atomically (readSt svc)
  forM_ (Map.lookup aid (stateClosing st)) $ \c → do
    _ ← closeBacking (serviceStorage svc) (closingBacking c)
    atomically $ do
      modifySt svc $ \s →
        s
          { stateClosing = Map.delete aid (stateClosing s)
          , stateInternalIdle = Map.filterWithKey (\(a, _) _ → a /= aid) (stateInternalIdle s)
          , stateNeedsMaintenance = Set.delete aid (stateNeedsMaintenance s)
          }
      markFreed svc

-- ---------------------------------------------------------------------------
-- The oracle

-- | The backed state's physical truth set beside what is counted, for the suite after every
-- step: an empty list means they agree. It reads the service state, the edit bank and the
-- storage service's own view, never one from the other.
--
-- * Every live arena: the accounting model's revision is the store's committed content revision,
--   and the model retains nothing for it (no history in RAM).
-- * Every arena (live or closing): a reader pin exists exactly when a gather of it does; an
--   active store transaction exists exactly when the session's slot runs one of it.
-- * The compile account's use is the sum of what each arena, closing file and open holds, and
--   never above the account.
-- * The storage service holds a backing for every live arena and every reserved open whose request
--   is live, and at most one more for each closing arena, each reserved open whose request has
--   ended (each closes its file in one bounded call, after which the owner forgets it) and each
--   open whose reservation has finished untaken.
-- * With no task of the owner and no job of the backend, the edit bank's cache and staging hold
--   nothing, and its control holds exactly the storage service's own records: a backing record
--   for each backing, charged closing record, held close and running open, and a kept-failure
--   entry for each kept failure (#663's accounting, read from its snapshot).
backedInvariants ∷ St → Admission → Word64 → Snapshot → [String]
backedInvariants st adm compileBank sn =
  [ "arena " <> show aid <> ": the model's revision " <> show (R.arenaRevision info) <> " is not the store's " <> show (arenaRevision arena)
  | (aid, arena) ← Map.toList (stateArenas st)
  , info ← R.modelArenas (stateModel st)
  , R.arenaId info == aid
  , R.arenaRevision info /= arenaRevision arena
  ]
    <> [ "arena " <> show (R.arenaId info) <> " retains " <> show (R.arenaRetainedBytes info) <> " bytes of history in RAM"
       | info ← R.modelArenas (stateModel st)
       , R.arenaRetainedBytes info /= 0
       ]
    <> [ "arena " <> show aid <> ": " <> show gathers <> " gathers but the oldest pin is " <> show pin
       | (aid, store) ← stores
       , let gathers = length [() | t ← Map.elems (stateGathers st), gatherArena t == aid]
             pin = oldestPin store
       , (gathers == 0) /= (pin == Nothing)
       ]
    <> [ "arena " <> show aid <> ": an active transaction " <> show (fmap avId (activeView store)) <> " that the slot does not run"
       | (aid, store) ← stores
       , activeView store /= Nothing
       , maybe True (\t → slotArena t /= aid || slotTxnId t /= fmap avId (activeView store)) (stateSlot st)
       ]
    <> [ "the slot runs " <> show (slotTxnId t) <> " of arena " <> show (slotArena t) <> " but its store holds " <> show (fmap avId . activeView . fst =<< storeOfArena st (slotArena t))
       | Just t ← [stateSlot st]
       , Just tid ← [slotTxnId t]
       , (fmap avId . activeView . fst =<< storeOfArena st (slotArena t)) /= Just tid
       ]
    <> [ "the compile account holds " <> show (stateCompileUse st) <> " but its holders hold " <> show held
       | stateCompileUse st /= held
       ]
    <> [ "the compile account holds " <> show (stateCompileUse st) <> " of " <> show compileBank
       | stateCompileUse st > compileBank
       ]
    <> [ "the storage service holds " <> show backings <> " backings for " <> show wanted <> " to " <> show (wanted + reserving)
       | backings < wanted || backings > wanted + reserving
       ]
    <> [ "the owner chose " <> Text.unpack w <> " again with nothing changed"
       | w ← stateIdleRepeats st
       ]
    <> [ "the edit bank holds " <> show (A.ledgers adm) <> " with no task and no job and " <> show (stateDeliveryGrants st) <> " deliveries holding a read's credit; the storage service's records need " <> show storageControl <> " of control"
       | idle
       , null (snJobs sn)
       , let lg = A.ledgers adm
       , A.lgCacheRamOnly lg + A.lgStagingForeground lg + A.lgStagingCamera lg /= 0
           || A.lgCacheBacked lg /= delivering
           || A.lgCachePinned lg /= delivering
           || A.lgControlReserved lg /= storageControl
       ]
  where
    slotTxnId t = case slotRun t of
      SlotTxn run → Txn.runTxnId run
      SlotGrow _ → Nothing
      SlotProbe run → WriteProbe.writeProbeTxnId run
    stores = [(aid, arenaStore a) | (aid, a) ← Map.toList (stateArenas st)] <> [(aid, closingStore c) | (aid, c) ← Map.toList (stateClosing st)]
    held =
      sum (map arenaShared (Map.elems (stateArenas st)))
        + sum (map arenaShared (Map.elems (stateRetiring st)))
        + sum (map (openHeld . openPhase) (Map.elems (stateOpens st)))
    openHeld = \case
      OpenQueued → 0
      OpenCompiling _ n → n
      OpenSubmitting _ _ _ _ _ n _ → n
      OpenReserving _ _ _ _ n _ _ → n
      OpenPublishable _ _ n _ _ → n
      OpenUnwinding n _ _ → n
    wanted = Map.size (stateArenas st) + length [() | (rid, t) ← Map.toList (stateOpens st), isPublishable (openPhase t), live rid]
    reserving = Map.size (stateClosing st) + length [() | (rid, t) ← Map.toList (stateOpens st), isReserving rid (openPhase t)]
    live rid = Map.member rid (stateRequests st)
    isPublishable = \case
      OpenPublishable {} → True
      _ → False
    -- a reserved open whose request ended is closing its file ('stepOpen'), like a closing arena
    isReserving rid = \case
      OpenReserving {} → True
      OpenUnwinding {} → True
      OpenPublishable {} → not (live rid)
      _ → False
    backings = length (snBackings sn)
    storageControl =
      fromIntegral (backings + snClosingCharged sn + length (snHeld sn) + length (snOpening sn)) * backingRecordBytes
        + fromIntegral (snEvidence sn) * keptEntryBytes
    idle = Map.null (stateGathers st) && maybe True (const False) (stateSlot st) && Map.null (stateOpens st)
    -- a read whose runs are being delivered still holds its pin credit, pinned and backed, though its gather is gone: with nothing else, the bank holds
    -- exactly those
    delivering = fromIntegral (stateDeliveryGrants st) * A.readerPinnedCacheBytes
