-- | The terrain owner thread: the sole writer of arena contents and the only publisher of
-- committed roots, revisions and request results.
--
-- The owner loops over bounded quanta. Each quantum chooses one piece of work in a
-- transaction ('nextWork'), does its pure computation or its one storage effect outside any
-- transaction, and records the result in a transaction that revalidates what the computation
-- assumed. Waiting for a host's eligibility, for a storage job, for a load or for a caller is
-- waiting in 'nextWork' for a state that changes: ONE blocking transaction composes every
-- source (commands, cancellations, closure, eligibility, every storage job a task waits for),
-- and nothing polls or sleeps. The owner never blocks inside a quantum, so other eligible
-- work and closure are always serviced.
--
-- == Commit order
--
-- Among the eligible commands of one arena, the owner commits in admission order. A command
-- that is not yet eligible does not hold up the others, and a command that is eligible but
-- not yet staged holds up the later ones. Mutations that change content take the session's
-- one mutating transaction ('Hetoimasia.Terrain.Runtime.Internal.Backed.contenders'), granted
-- only to work that can publish the moment its writes complete.
--
-- == Revalidation
--
-- Staged work is tagged with the incarnation and content revision it was read at. It is
-- published only if the arena still has that incarnation and revision; otherwise the owner
-- reads and computes it again. Work is never relabelled with a newer revision.
module Hetoimasia.Terrain.Runtime.Internal.Owner
  ( ownerDefinition
  , terrainComponent
  , handWork
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM
import Control.Exception (Exception, SomeAsyncException, SomeException, evaluate, fromException, mask_, onException, rethrowIO, throwIO, try, tryWithContext, uninterruptibleMask_)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.Int (Int64)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe)
import qualified Data.Sequence as Seq
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Foundation.Log (Component, logError, logInfo, unsafeComponent)
import Hetoimasia.Foundation.Resource (Scoped, composeCleanup)
import Hetoimasia.Foundation.Worker (StopToken, WorkerDefinition, stopRequested, workerDefinition)
import Hetoimasia.Terrain.Cell (Cell (..), Column, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Changes (CellReplacement (..), Changes, narrowedCell)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisMinValue, axisValue, decomposeTile, regionLevels)
import Hetoimasia.Terrain.Generated (Chunks, GeneratedSource, GroundFailure, chunkGround, generatedLowest, holdChunk, holding, packedChunkBytes, statesAir, withSkyLevel)
import Hetoimasia.Terrain.Runtime.Backed.LoadJob (runGeneratedJob)
import qualified Hetoimasia.Terrain.Query as Q
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Palette (Palette)
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId (..), RequestId (..), Revision (..))
import Hetoimasia.Terrain.Resident (Resident, emptyResident)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Handling (..))
import Hetoimasia.Terrain.Runtime.Backed.Txn (Done (..), runDraining, runTicket)
import qualified Hetoimasia.Terrain.Runtime.Backed.Txn as Txn
import Hetoimasia.Terrain.Runtime.Backed.Gather (PackedRuns, gatherDraining, packedRunCount, packedRunList)
import Hetoimasia.Terrain.Runtime.Backed.Surface (columnRunsGathered, surfaceCursorAt, surfaceHighest, surfaceProbe, surfaceProbeTop, surfaceStepDown)
import Hetoimasia.Terrain.Runtime.Backed.Query (queryDraining)
import Hetoimasia.Terrain.Runtime.Backed.Probe (probeDraining)
import Hetoimasia.Terrain.Runtime.Backed.Growth (growthDraining)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionSnapshot (..), snapshotFootprint)
import Hetoimasia.Terrain.Runtime.Backed.Regional (CopiedChunks (..), buildDraining)
import Hetoimasia.Terrain.Runtime.Internal.Backed
import Hetoimasia.Terrain.Runtime.Internal.Chain
import Hetoimasia.Terrain.Runtime.Internal.Content
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Publish
import Hetoimasia.Terrain.Runtime.Internal.Receipts (emptyReceiptTable, observedBy, settleSlot)
import Hetoimasia.Terrain.Runtime.Receipt (EditReceipt (..))
import Hetoimasia.Terrain.Runtime.Internal.Hand (HandNeed (..), handLine, handNeed, handStepSTM)
import Hetoimasia.Terrain.Runtime.Internal.Types
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import qualified Hetoimasia.Terrain.Runtime.Backed.Growth as Growth
import qualified Hetoimasia.Terrain.Runtime.Backed.WriteProbe as WriteProbe
import Hetoimasia.Terrain.Runtime.Backed.Fault (StorageFault (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (ReadMode (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (PreparedGrowth)
import qualified Hetoimasia.Terrain.Runtime.Storage.Internal.Service as Storage
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (maxQueuedJobs)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition (..), GrowthDecision (..), GrowthView (..), TxnId, clearCondition, conditions, growthView, oldestPin, proposeGrowth, storeConfig, storeHeader, storeIdentity, storeRoots, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo, StoreIdentity (siExactCorners))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (TxClass (..), availablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (cfgAllowanceBytes, maxClaimPages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Effects (..), Plan, plEffects)

-- | The component every terrain service record is reported under.
terrainComponent ∷ Component
terrainComponent = unsafeComponent "terrain.runtime"

-- ---------------------------------------------------------------------------
-- The worker

-- | The owner as a worker definition. It captures the service and nothing the
-- application thread holds: never the runtime control.
ownerDefinition ∷ Service → WorkerDefinition ()
ownerDefinition svc =
  workerDefinition "terrain.runtime.owner" (\_ → pure () ∷ Scoped ()) $ \token () → ownerMain svc token

ownerMain ∷ Service → StopToken → IO ()
ownerMain svc token = mask_ $ do
  -- The cleanup covers the owner's whole execution, startup logging included, and
  -- is the last thing it does: nothing of the owner runs after it publishes that
  -- it stopped, so a logger is never used after the service has returned.
  -- THE WHOLE LOOP RUNS MASKED. A storage effect and the record of its ticket, claim or grant are
  -- one step with no interruptible operation between them, so an asynchronous exception reaches
  -- the owner only where it deliberately waits: in 'nextWork''s blocking transaction (and at a test
  -- probe's gate), never between an effect and its record.
  lastIdle <- newIORef Nothing
  outcome <-
    tryWithContext @SomeException $ do
      atomically (modifySt svc (\st → st {stateOwner = OwnerRunning}))
      logInfo logger terrainComponent "terrain owner started" []
      loop lastIdle
      logInfo logger terrainComponent "terrain owner stopped" []
  uninterruptibleMask_ (atomically terminal)
  -- Whatever the owner ended with, any defect the cleanup recorded (a host
  -- callback that failed while every settlement was still being delivered) is
  -- attached to it as cleanup evidence, or becomes the failure itself when the
  -- owner would have returned: supervision sees all of it.
  pending <- atomically (takeUnreportedSTM svc)
  evidence <- forM pending $ \defect →
    tryWithContext @SomeException (throwIO defect) >>= \case
      Left caught → pure ("terrain owner cleanup", caught)
      Right () → throwIO (OwnerDefect "a defect was not thrown")
  combined <- composeCleanup (either Just (const Nothing) outcome) evidence
  forM_ combined rethrowIO
  where
    logger = serviceLogger svc
    loop lastIdle = do
      work <- tryNonAsync (atomically (nextWork svc token)) >>= \case
        Right chosen → pure chosen
        Left failure → do
          -- Choosing work reads every host's eligibility: a callback that throws
          -- is a provider defect, recorded, and the owner ends.
          failWith svc (ProviderDefect (Text.pack ("eligibility callback failed: " <> show failure))) []
      Step continue progressed <- perform svc work
      -- NOTHING READY IS STARVED BY WORK THAT CANNOT PROGRESS: the chooser offers a kind of work only
      -- when the step it chooses would change something. A step that changed nothing and is chosen
      -- again next, with nothing performed between, is a chooser that disagrees with its step: it is
      -- kept for the suite's oracle ('stateIdleRepeats').
      previous <- readIORef lastIdle
      if progressed
        then writeIORef lastIdle Nothing
        else do
          when (previous == Just work) $
            atomically (modifySt svc (\s → s {stateIdleRepeats = take 8 (Text.pack (show work) : stateIdleRepeats s)}))
          writeIORef lastIdle (Just work)
      when continue (loop lastIdle)
    -- Whatever ended the loop, every accepted request leaves the table settled exactly once,
    -- the owner's tasks give their edit-bank credits back and the owner is marked stopped.
    -- Non-blocking bookkeeping, so it is safe under the uninterruptible mask. A job a task
    -- still waited for, and a file a closed arena still held, are the storage service's to
    -- drain and close at the end of its own scope, which outlives the owner.
    terminal = do
      safePointSTM svc
      closeServiceSTM svc
      retireInFlightSTM svc
      retireBackedSTM svc
      modifySt svc (\st → st {stateOwner = OwnerStopped})

-- | The owner's tasks at its terminal step: their credits return to the edit bank and the
-- tasks are forgotten (their windows die with the owner). A gather's credit is its pin (what its
-- read job holds the storage service charged at dispatch). The slot's credit also covers the page
-- images a write job holds: while its run still holds a job, the slot and its credit are KEPT (the
-- storage service drains that job at the end of its own scope, which outlives the owner).
retireBackedSTM ∷ Service → STM ()
retireBackedSTM svc = do
  st <- readSt svc
  forM_ (Map.elems (stateGathers st)) $ \task → modifyTVar' (serviceEditBank svc) (releaseCredit (gatherGrant task))
  let holdsJob = maybe False (slotHoldsJob . slotRun) (stateSlot st)
      -- forced here: the slot is kept in a strict field of a lazy 'Just', and no step of the owner follows to force it, so
      -- a thunk would keep the whole original task (its planner and the ground it holds) alive
      !kept = case stateSlot st of
        Just task | holdsJob → let !task' = detached task in Just task'
        _ → Nothing
  unless holdsJob $ forM_ (stateSlot st >>= slotCredit) $ \g → modifyTVar' (serviceEditBank svc) (releaseCredit g)
  modifySt svc $ \s →
    s
      { stateGathers = Map.empty
      , stateSlot = kept
      , stateOpens = Map.empty
      , stateCompiling = Nothing
      , stateLoadJobs = Map.empty
      , stateDelivering = Map.empty
      , stateDeliveryGrants = 0
      }
  -- a removal's planner is dropped or detached with the slot, so the edit's hand ends with it
  forM_ (stateSlot st) (endSlotHand svc)
  -- the builds and deliveries are forgotten: a regional borrow whose request ended while either ran is
  -- released
  releaseAllOrphansSTM svc
  -- the owner's end goes through the one place that removes analysed chunks' records: a plan the slot ran no longer holds its
  -- ground (its planner is dropped or detached), so its analyses go now; a claimed one stays its worker's
  dropOrphanAnalyses svc
  where
    -- a run kept for its job keeps only that: its planner, and the ground a reveal chain's plan holds, go
    detached task = case slotRun task of
      SlotTxn run → task {slotRun = SlotTxn (Txn.detach run)}
      _ → task

-- | Whether a slot's run holds a job of the storage service (submitted and not yet taken).
slotHoldsJob ∷ SlotRun → Bool
slotHoldsJob = \case
  SlotTxn run → isJust (runTicket run)
  SlotGrow run → isJust (Growth.growthTicket run)
  SlotProbe run → isJust (WriteProbe.writeProbeTicket run)

-- | What a step did: whether the owner goes on, and whether it changed anything.
data Step = Step !Bool !Bool

-- | One piece of owner work.
data Work
  = WCloseSession
  | WStop
  | WVictim !(R.RegionKey, Bool)
  | WAck !R.JobId
  | -- | Give the jobs that waited for a generation call its result.
    WCallEnded !R.RegionKey
  | WPrepare !RequestId
  | WCommit !RequestId
  | WRetry
  | WDispatch
  | -- | Start again the read of a dispatched load whose read was refused for temporary pressure.
    WRegather !R.JobId
  | WReport
  | WOpen !RequestId
  | WGather !GatherFor
  | WSlot
  | WGrant !Contender
  | WDrain !ArenaId
  | -- | A step of the reveal chains that takes no slot and starts no read.
    WChain
  | -- | The start of a reveal chain's read of its arena's wanted chunks after a place: a pinned read, with the backed steps.
    WWanted !ArenaId !(Maybe RegionCoord)
  | -- | The line of reads changed and nothing else is ready: the change, written by the choice, commits before the owner waits.
    WLine
  deriving stock (Eq, Show)

-- | Choose the next quantum, or wait until there is one. A transaction that retries wakes
-- when any state it read changes: a new command, a cancellation, a host's eligibility grant,
-- the parent session's admission, a stop, or a storage job a task waits for.
nextWork ∷ Service → StopToken → STM Work
nextWork svc token = do
  stopping <- stopRequested token
  -- THE HOST'S CHECKS FIRST ('hostFirst'): the choice is made on the state read after every eligibility it consults was asked
  hostFirst svc (choiceChecks svc stopping) (chooseWork svc stopping)

-- | The choices made before any request's eligibility is consulted, in their order.
earlyWork ∷ Bool → Bool → St → Maybe Work
earlyWork open stopping st
  | any (not . defectReported) (stateDefects st) = Just WReport
  | (not open || stopping) && not closing = Just WCloseSession
  | key Seq.:< _ ← Seq.viewl (stateVictims st) = Just (WVictim key)
  | jid : _ ← ackableJobs st = Just (WAck jid)
  | key : _ ← [key | (key, call) ← Map.toList (stateCalls st), CallEnded _ ← [callPhase call]] = Just (WCallEnded key)
  | closing && stateBorrowers st == 0 && stopping && backedIdle st = Just WStop
  | otherwise = Nothing
  where
    closing = statePhase st == Closing

-- | The choice's host checks ('hostFirst'): every eligibility the choice consults on this state, asked as the choice consults
-- them; they decide nothing.
choiceChecks ∷ Service → Bool → Host → St → A.Admission → STM ()
choiceChecks svc stopping host st adm = when (isNothing (earlyWork (hostOpen host) stopping st)) $ do
  storage <- Storage.snapshotOf (serviceStorage svc)
  pressed <- maybe (pure False) (\mark → (== mark) <$> pressureMark svc) (stateStoragePressure st)
  unless (statePhase st == Closing || isJust (stateSlot st) || pressed) (void (grantStuck host st adm storage))
  yieldToGrant <- readsYield host st adm storage
  void (editHandLost host st)
  void (readyForHand svc host st)
  void (pickRequestWork svc host st adm (yieldToGrant || Storage.snQueued storage >= maxQueuedJobs || pressed))
  void (grantNext svc host st adm)

-- | The choice, a decision of 'hostFirst': @st@ and @adm@ are read after its checks, and eligibility is their recorded answer.
chooseWork ∷ Service → Bool → Host → St → A.Admission → STM Work
chooseWork svc stopping host st adm = do
  let closing = statePhase st == Closing
  case earlyWork (hostOpen host) stopping st of
    Just work → pure work
    Nothing → do
      -- THE GRANT IS NOT STARVED BY READS THAT KEEP STARTING: while the slot is free and the first
      -- contender is a transaction that fits now, or waits for credits that pinned reads in flight
      -- hold, no new pinned read starts (no request's gather, no load's dispatch, no chain's read):
      -- the wait is bounded by the reads already in flight, and the grant comes next once it fits. A
      -- refusal no read can cure (nothing in flight) stalls nothing. The reads held keep their places
      -- in the line of reads ('lineUpdate') and start first come, first served once the hold ends.
      --
      -- TEMPORARY PRESSURE FROM THE STORAGE SERVICE NEVER SETTLES A REQUEST OR ENDS THE OWNER, AND IS
      -- NEVER RETRIED AT ONCE. No pinned read starts while the storage service's queue is full (its
      -- first job would be refused). A caller refused for pressure keeps its place and records the
      -- mark ('notePressure'): while the storage service and the edit bank still hold exactly that,
      -- no new storage work starts (no read, load or grant; a pressured open waits on its own wake).
      -- Reading them here wakes the owner when any capacity is taken or returned.
      storage <- Storage.snapshotOf (serviceStorage svc)
      -- a mark seen changed is cleared, so it can never match again
      pressed <- case stateStoragePressure st of
        Nothing → pure False
        Just mark → do
          now <- pressureMark svc
          if now == mark then pure True else False <$ modifySt svc (\s → s {stateStoragePressure = Nothing})
      let queueFull = Storage.snQueued storage >= maxQueuedJobs
      -- A GRANT NOTHING CAN EVER FUND IS LOUD, NEVER A WAIT: the first contender's transaction does
      -- not fit and nothing is in flight that could return what it needs (no pinned read, no slot
      -- work, no storage job). On a bank the service accepts only records nothing bounds (held
      -- closes) can take that room.
      stuck <- if closing || isJust (stateSlot st) || pressed then pure False else grantStuck host st adm storage
      when stuck $
        recordDefect svc . OwnerDefect . Text.pack $
          "the next transaction can never be granted: the edit bank cannot fund it and nothing in flight can (held closes: "
            <> show (length (Storage.snHeld storage))
            <> ")"
      yieldToGrant <- readsYield host st adm storage
      let holdReads = yieldToGrant || queueFull || pressed
      -- THE LINE'S BOOKS ARE KEPT IN THE CHOICE'S OWN TRANSACTION, never as a step: places no longer wanted are dropped and each
      -- read found waiting is given one ('lineUpdate'), and the choice is made by the line as updated. Only when the owner
      -- would otherwise wait is a change of the line the result itself ('WLine'), as a transaction that waits keeps no writes.
      -- AN EDIT IN HAND THAT LOST IT gives it up in the choice's own transaction, its analysed chunk released ('editHandLost')
      lost <- readSt svc >>= editHandLost host
      forM_ lost (endReadHand svc)
      -- the state with the writes above (a pressure mark cleared, a defect recorded): no host check has run since it was read
      stNow <- readSt svc
      let admNow = adm
      -- and so are the places of the knowledge reads and the edits that wait for the hand, in admission order ('handLine'), by the
      -- one rule of readiness ('readyForHand')
      ready <- readyForHand svc host stNow
      let handChange = handLine stNow ready
          handed = maybe stNow (\(line, next) → stNow {stateHandLine = line, stateNextPlace = next}) handChange
      forM_ handChange $ \(line, next) → modifySt svc (\s → s {stateHandLine = line, stateNextPlace = next})
      let lineChange = lineUpdate svc handed admNow holdReads
          cur = maybe handed (\(line, next) → handed {stateReadLine = line, stateNextPlace = next}) lineChange
      forM_ lineChange $ \(line, next) → modifySt svc (\s → s {stateReadLine = line, stateNextPlace = next})
      (prepareWork, commitWork) <- pickRequestWork svc host cur admNow holdReads
      grantWork <- grantNext svc host cur admNow
      -- a load is dispatched when the job the model would pick next can start its pinned read
      -- (only that job's arena needs a pin to spare)
      dispatchFits <-
        if not (stateDispatchIdle cur) && any ((== R.JobQueued) . R.jobPhase) (R.modelJobs (stateModel cur))
          then (== StartNow) <$> nextDispatchStart svc cur admNow holdReads
          else pure False
      -- A WAIT THAT IS SATISFIED IS READY WORK: each backed task is taken in its turn whether it
      -- was ready at once or its wait has been met (a finished job is never left untaken behind
      -- other work); only when nothing at all is ready does the owner block on the waits
      let tasks = backedTasks cur
      readyTasks <- forM tasks $ \case
        Left w → pure (Just w)
        Right (wait, w) → (Just w <$ wait) `orElse` pure Nothing
      -- the chains' own steps (those that take no slot and start no read) are a kind of their own in the fairness rule
      -- (requirement 6 of #905); a read of the wanted chunks is a pinned read, started with the backed steps, under the
      -- gates every read has: not while reads are held, and only when the line of reads lets it start
      let chainWork = if not (null (chainOwnSteps cur)) then Just WChain else Nothing
          wantedReads =
            [ WWanted aid after
            | (aid, after) ← chainReads cur
            , readStart (gathersPerArena (serviceConfig svc)) cur admNow holdReads (ReadOfChain aid) aid == StartNow
            ]
      -- a read's start the line allows is taken within a bounded number of turns: the one read the backed steps
      -- start ranks after the grant and before the steps of work already running, so a steady supply of those cannot
      -- keep it waiting; it is one step, and each arena has at most one wanted read in flight ('chainReadFrom')
      let backedNow = wantedReads <> catMaybes readyTasks
          backedWaits = [(wait, w) | Right (wait, w) ← tasks]
          -- THE FAIRNESS RULE. Staging, commits, retries, load dispatches, the backed
          -- steps and the reveal chains' own steps (those that take no slot and start no
          -- read: a piece taken in hand, an ask, an analysis started, a piece's end, the
          -- bookkeeping of the passes and the line) take turns whenever two or more are
          -- ready: each ready kind gets one quantum in every six, whatever the others are
          -- being fed. Within commits the
          -- per-arena admission order is unchanged, and the model's own round-robin and
          -- aging decide among loads.
          retryWork = if stateFreed cur && retryUseful cur then Just WRetry else Nothing
          -- a dispatched load whose read was refused for temporary pressure keeps its job: its read is
          -- started again, as a dispatch, when a pinned read of its arena can start. So is the read of a load
          -- that has taken the chunk a generation call gave it; one still waiting for its call has no read yet.
          waitingCall = Set.unions (map callWaiting (Map.elems (stateCalls cur)))
          regatherWork =
            listToMaybe
              [ WRegather jid
              | j <- R.modelJobs (stateModel cur)
              , R.jobPhase j == R.JobRunningPhase
              , let jid = R.jobId j
              , not (Set.member jid waitingCall)
              , Just (aid, _, _) <- [Map.lookup jid (stateLoadJobs cur)]
              , readStart (gathersPerArena (serviceConfig svc)) cur admNow holdReads (ReadOfJob jid) aid == StartNow
              ]
          dispatchWork = regatherWork <|> (if dispatchFits then Just WDispatch else Nothing)
          backedReady = listToMaybe (catMaybes [grantWork] <> backedNow)
          inTurn = case stateTurn cur of
            TurnPrepare → [prepareWork, commitWork, retryWork, dispatchWork, backedReady, chainWork]
            TurnCommit → [commitWork, retryWork, dispatchWork, backedReady, chainWork, prepareWork]
            TurnRetry → [retryWork, dispatchWork, backedReady, chainWork, prepareWork, commitWork]
            TurnDispatch → [dispatchWork, backedReady, chainWork, prepareWork, commitWork, retryWork]
            TurnBacked → [backedReady, chainWork, prepareWork, commitWork, retryWork, dispatchWork]
            TurnChain → [chainWork, prepareWork, commitWork, retryWork, dispatchWork, backedReady]
      case listToMaybe (catMaybes inTurn) of
        Just work → pure work
        -- a stuck grant's defect must commit: report it rather than wait (a retry would undo it)
        Nothing
          | stuck → pure WReport
          -- a change of the line must commit before the owner waits: a place found while it sleeps is recorded
          | isJust lineChange || isJust handChange || isJust lost → pure WLine
          | otherwise → foldr orElse retry [wait >> pure work | (wait, work) ← backedWaits]

-- | Whether the job the model would dispatch next can start its pinned read: the dispatch is
-- applied, its arena looked at, and everything it wrote rolled back (an exception caught inside
-- the transaction discards the inner effects). WHILE EVERY LOAD-JOB SLOT IS BUSY the model dispatches nothing, so nothing is
-- looked for. That leaves no load asleep: a slot comes free only when a job ends, which writes the state the owner's choice
-- has read ('applyEvent').
nextDispatchStart ∷ Service → St → A.Admission → Bool → STM ReadStart
nextDispatchStart svc st adm held =
  -- asked of the state the dispatch below steps
  readSt svc >>= \now →
    if not (R.loadSlotFree (stateModel now))
      then pure StartGone
      else
        catchSTM
          ( do
              outcome <- applyEvent svc R.Dispatch
              throwSTM . DispatchPeek $ case outcome of
                Right report
                  | R.Dispatched _ (aid, _) _ _ <- R.reportDecision report → readStart (gathersPerArena (serviceConfig svc)) st adm held ReadOfLoads aid
                _ → StartGone
          )
          (\(DispatchPeek fits) → pure fits)

-- | The answer of 'nextDispatchStart', carried out of the transaction it rolls back.
newtype DispatchPeek = DispatchPeek ReadStart
  deriving stock (Show)

instance Exception DispatchPeek

-- | Nothing of the owner's backed work remains: no open, gather, transaction or closing file.
backedIdle ∷ St → Bool
backedIdle st = Map.null (stateOpens st) && Map.null (stateGathers st) && not (isJust (stateSlot st)) && Map.null (stateClosing st)

-- | The backed steps, in the order they take turns: each ready now ('Left') or once its wait is met.
backedTasks ∷ St → [Either Work (STM (), Work)]
backedTasks st = [t | Just t ← tasks]
  where
    -- the slot and the drains first (one each, bounded), then the opens, then the pinned reads in
    -- turn after the one stepped last
    tasks =
      [slotReady task | Just task ← [stateSlot st]]
        <> [Just (Left (WDrain aid)) | aid ← Map.keys (stateClosing st), drainReady st aid]
        <> [openStep rid task | (rid, task) ← Map.toList (stateOpens st)]
        <> [gatherStep key task | (key, task) ← inTurn (Map.toList (stateGathers st))]
    inTurn gathers = case stateGatherCursor st of
      Nothing → gathers
      Just cursor → let (before, after) = span ((<= cursor) . fst) gathers in after <> before
    wakeOr wake work = case wake of
      WakeNow → Just (Left work)
      WakeOn stm → Just (Right (stm, work))
    alive rid = Map.member rid (stateRequests st)
    openStep rid task = case openPhase task of
      OpenQueued
        | not (alive rid) → Just (Left (WOpen rid))
        | stateCompiling st == Nothing → Just (Left (WOpen rid))
        | otherwise → Nothing
      OpenCompiling {} → Just (Left (WOpen rid))
      OpenSubmitting _ _ _ _ _ _ wake
        | not (alive rid) → Just (Left (WOpen rid))
        | otherwise → wakeOr wake (WOpen rid)
      OpenReserving _ _ _ _ _ _ wake
        | not (alive rid) → Just (Left (WOpen rid))
        | otherwise → wakeOr wake (WOpen rid)
      OpenPublishable {}
        | not (alive rid) → Just (Left (WOpen rid))
        | otherwise → Nothing
      OpenUnwinding _ _ wake → wakeOr wake (WOpen rid)
    -- a task whose owner ended is stepped at once to cancel it; once it drains it waits like any other
    gatherStep key task
      | (not (ownerAlive key) || not (Map.member (gatherArena task) (stateArenas st))) && not (readDraining (gatherRun task)) = Just (Left (WGather key))
      | otherwise = wakeOr (gatherWake task) (WGather key)
    readDraining = \case
      RunsRead g → gatherDraining g
      KnowledgeRead q → queryDraining q
      WantedRead q → queryDraining q
      ProbeRead pr _ _ → probeDraining pr
      RegionalRead b → buildDraining b
    ownerAlive = \case
      GatherRequest rid → requestReads st rid
      GatherJob jid → any (\j → R.jobId j == jid && R.jobPhase j == R.JobRunningPhase) (R.modelJobs (stateModel st))
      GatherChain aid → chainReadAlive st aid
    slotReady task
      -- as on master for every run; a reveal chain's plan whose work no longer holds ('slotGoesOn') is stepped at once too
      | (slotYield task || not (Map.member (slotArena task) (stateArenas st)) || not (slotAlive (slotWork task)) || (slotChain task && not (slotGoesOn st task))) && not (slotDraining (slotRun task)) = Just (Left WSlot)
      | otherwise = wakeOr (slotWake task) WSlot
    slotDraining = \case
      SlotTxn run → runDraining run
      SlotGrow run → growthDraining run
      SlotProbe run → WriteProbe.writeProbeDraining run
    slotAlive = \case
      SlotRemoval rid → alive rid
      SlotGrowth rid → alive rid
      SlotRelease rid → alive rid
      SlotWriteProbe rid → alive rid
      SlotDiscovery → True
      SlotReclaim → True
      SlotRoom → True
      SlotAbandon → True

-- | THE LINE OF READS (requirement 6 of #905, "Reads start first come, first served"): its books, kept in the transactions that
-- decide ('nextWork' writes this change with the work it chooses, and chooses by the line as updated; 'startGatherFor' and the
-- dispatch give a read they find waiting its place), never as a step of their own. Every pinned read the owner would start now,
-- were it not held, is listed: a request's read, the next load's dispatch (one place for all), a dispatched load's read started
-- later, a chain's read of the wanted chunks. One the decision finds waiting ('readStart': held, no pin of its arena, no credit,
-- or behind an older read that can start now) takes a place at the back, and keeps it until it starts ('startGatherFor', or the
-- dispatch) or is no longer listed. 'Nothing' when the line is as it should be: nothing is written, and no one is woken.
lineUpdate ∷ Service → St → A.Admission → Bool → Maybe (Map.Map ReadKey Word64, Word64)
lineUpdate svc st adm held
  | line' == stateReadLine st = Nothing
  | otherwise = Just (line', stateNextPlace st + fromIntegral (length newcomers))
  where
    cap = gathersPerArena (serviceConfig svc)
    model = stateModel st
    waitingCall = Set.unions (map callWaiting (Map.elems (stateCalls st)))
    gathering = Set.fromList [jid | GatherJob jid ← Map.keys (stateGathers st)]
    loads =
      [ (ReadOfLoads, aid)
      | not (stateDispatchIdle st)
      , any ((== R.JobQueued) . R.jobPhase) (R.modelJobs model)
      , Just aid ← [lineArena st ReadOfLoads]
      ]
    regathers =
      [ (ReadOfJob jid, aid)
      | j ← R.modelJobs model
      , R.jobPhase j == R.JobRunningPhase
      , let jid = R.jobId j
      , not (Set.member jid gathering)
      , not (Set.member jid waitingCall)
      , Just (aid, _, _) ← [Map.lookup jid (stateLoadJobs st)]
      ]
    chains = [(ReadOfChain aid, aid) | (aid, _) ← chainReads st]
    wanted = readsOfRequests svc st adm <> loads <> regathers <> chains
    kept = Map.restrictKeys (stateReadLine st) (Set.fromList (map fst wanted))
    -- whatever holds it, the line itself included ('readStart'): an older read that cannot start holds back none that can
    newcomers = [key | (key, aid) ← wanted, Map.notMember key kept, readStart cap st {stateReadLine = kept} adm held key aid == StartWait]
    line' = foldl' (\m (key, place) → Map.insert key place m) kept (zip newcomers [stateNextPlace st ..])

-- | Whether new pinned reads wait for the grant. The first contender (the one 'grantable' grants)
-- is a store transaction, and either its worst-case credits fit now (the grant is made this turn),
-- or they do not fit now but would once every pinned read in flight has returned what it holds: its
-- pin, and its storage jobs' result pages, transfer buffers and records. A grant refused for any
-- other reason (credits held by anything but reads, or no contender at all: an earlier request of
-- its arena still to commit, internal work waiting its turn, a paused arena) holds no read.
-- | Whether the grant goes before a new read: never while the service closes or the slot is held.
readsYield ∷ Host → St → A.Admission → Storage.Snapshot → STM Bool
readsYield host st adm storage = if statePhase st == Closing || isJust (stateSlot st) then pure False else readsYieldToGrant host st adm storage

-- | WHAT HOLDS EVERY NEW PINNED READ, asked again where a read takes its pin ('startGatherFor'): the read gate, or a parent session
-- that no longer admits work (the owner's next choice is the close's). Read in a decision of 'hostFirst', on its host and state.
readGate ∷ Service → Host → St → A.Admission → STM Bool
readGate svc host st adm = (|| not (hostOpen host)) <$> readsHeld svc host st adm

-- | The read gate's host checks ('hostFirst'): the eligibility it consults on this state; they decide nothing.
gateChecks ∷ Service → Host → St → A.Admission → STM ()
gateChecks svc host st adm = void (readGate svc host st adm)

-- | Start a pinned read in a transaction of its own: the read gate's host checks first, then 'startGatherFor' on the state
-- read after them ('hostFirst').
startGather ∷ Service → GatherFor → ArenaId → ReadWhat → STM GatherStart
startGather svc key aid what =
  hostFirst svc (gateChecks svc) $ \host st adm → do
    held <- readGate svc host st adm
    startGatherFor svc held st adm key aid what

-- | THE READ GATE, as the owner's choice reads it, without its side effects: no new pinned read starts while the grant goes first,
-- the storage service's queue is full, or the pressure the owner recorded still holds.
readsHeld ∷ Service → Host → St → A.Admission → STM Bool
readsHeld svc host st adm = if not (hostOpen host) then pure True else do
  -- a closed session holds every read: nothing is asked of the host then (a callback that would throw is the close's, not a defect
  -- of a read the close settles); the session read after the callbacks is the one the decision is given
  storage <- Storage.snapshotOf (serviceStorage svc)
  pressed <- case stateStoragePressure st of
    Nothing → pure False
    Just mark → (== mark) <$> pressureMark svc
  yieldToGrant <- readsYield host st adm storage
  pure (yieldToGrant || Storage.snQueued storage >= maxQueuedJobs || pressed)

readsYieldToGrant ∷ Host → St → A.Admission → Storage.Snapshot → STM Bool
readsYieldToGrant host st adm sn = do
  candidates <- contenders host st
  pure $ case candidates of
    c : _
      | Just aid <- transactionArena c →
          let credits = A.transactionCredits aid A.worstTransactionCharge
           in fitsIn adm credits || (not (Map.null (stateGathers st)) && fitsIn withoutReads (lessReads credits))
    _ → False
  where
    fitsIn a cs = either (const False) (const True) (A.reserve A.Foreground cs a)
    -- the pins come back exactly; what the storage service charged for each read job is credited
    withoutReads = foldr (releaseCredit . gatherGrant) adm (Map.elems (stateGathers st))
    readJobs = [(n, j) | j <- Storage.snJobs sn, Storage.KRead n <- [Storage.jsKind j]]
    resultBytes = sum [fromIntegral n * Storage.resultPageBytes | (n, j) <- readJobs, Storage.jsPhase j < 2 || Storage.jsHoldsResult j]
    bufferBytes = sum [Storage.transferBufferBytes n | (n, j) <- readJobs, Storage.jsPhase j < 2]
    recordBytes = sum [Storage.jsCharge j | (_, j) <- readJobs]
    lessReads = map $ \case
      A.CacheCredit a b k p → A.CacheCredit a (max A.minCacheEntryBytes (b - min b resultBytes)) k p
      A.StagingCredit b → A.StagingCredit (max A.minGrantBytes (b - min b bufferBytes))
      A.ControlCredit b → A.ControlCredit (max A.minGrantBytes (b - min b recordBytes))
    transactionArena = \case
      ContendRemoval _ a _ → Just a
      ContendDiscovery a → Just a
      ContendReclaim a → Just a
      ContendRoom a → Just a
      ContendAbandon a → Just a
      ContendWriteProbe _ a _ → Just a
      ContendGrowth {} → Nothing
      ContendRelease {} → Nothing

-- | Whether the first contender is a transaction that cannot fit and nothing in flight could make
-- room for it: no pinned read, no job of the storage service (the slot is free when this is asked).
grantStuck ∷ Host → St → A.Admission → Storage.Snapshot → STM Bool
grantStuck host st adm sn
  | not (Map.null (stateGathers st)) || not (null (Storage.snJobs sn)) || not (Map.null (stateClosing st)) = pure False
  | otherwise = do
      candidates <- contenders host st
      pure $ case candidates of
        c : _
          | Just aid <- transactionArena c →
              either (const True) (const False) (A.reserve A.Foreground (A.transactionCredits aid A.worstTransactionCharge) adm)
        _ → False
  where
    transactionArena = \case
      ContendRemoval _ a _ → Just a
      ContendDiscovery a → Just a
      ContendReclaim a → Just a
      ContendRoom a → Just a
      ContendAbandon a → Just a
      ContendWriteProbe _ a _ → Just a
      ContendGrowth {} → Nothing
      ContendRelease {} → Nothing

-- | The contender the slot is granted to next, when its credits are available now.
-- | THE GRANT'S ONE DECISION, made by the owner's choice when it proposes a grant and again by the grant's transaction, which
-- grants only the contender it gives: the parent session admits work, the service is not closing, the slot is free, no storage
-- pressure holds, and the first contender is eligible and fits ('grantable'). Read in a decision of 'hostFirst' (and in its
-- checks, to ask the eligibility it consults).
grantNext ∷ Service → Host → St → A.Admission → STM (Maybe Work)
grantNext svc host st adm = do
  pressed <- maybe (pure False) (\mark → (== mark) <$> pressureMark svc) (stateStoragePressure st)
  if not (hostOpen host) || statePhase st == Closing || isJust (stateSlot st) || pressed then pure Nothing else grantable host st adm

grantable ∷ Host → St → A.Admission → STM (Maybe Work)
grantable host st adm = do
  candidates <- contenders host st
  pure $ case candidates of
    c : _ | fits c → Just (WGrant c)
    _ → Nothing
  where
    -- a growth or a release holds no transaction RAM (its extra is the backend's, charged there)
    fits = \case
      ContendGrowth {} → True
      ContendRelease {} → True
      ContendRemoval _ a _ → txnFits a
      ContendDiscovery a → txnFits a
      ContendReclaim a → txnFits a
      ContendRoom a → txnFits a
      ContendAbandon a → txnFits a
      ContendWriteProbe _ a _ → txnFits a
    txnFits a = either (const False) (const True) (A.reserve A.Foreground (A.transactionCredits a A.worstTransactionCharge) adm)

retryUseful ∷ St → Bool
retryUseful st =
  any (not . null . R.viewPending) (R.modelViews (stateModel st))
    || any (\req → needsResubmit req || copyAskWaits req) (Map.elems (stateRequests st))

isDataCmd ∷ Cmd → Bool
isDataCmd = \case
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

needsResubmit ∷ Req → Bool
needsResubmit req = isDataCmd (reqCmd req) && waitingReadmission req && not (isOvertaken (reqCmd req))

-- | Work for the request table: stage whatever has its data (a read or a removal starts its
-- gather; an open its preparation), then commit the next eligible command of each arena in
-- admission order. A removal that changes content is not committed here: it takes the slot.
pickRequestWork ∷ Service → Host → St → A.Admission → Bool → STM (Maybe Work, Maybe Work)
pickRequestWork svc host st adm holdReads = do
  candidates <- fmap catMaybes (forM (Map.elems groups) firstEligible)
  pure
    ( case filter needsPrepare ordered of (rid, _) : _ → Just (WPrepare rid); [] → Nothing
    , case sortOn fst candidates of (_, rid) : _ → Just (WCommit rid); [] → Nothing
    )
  where
    needsPrepare = requestPrepares svc st adm holdReads
    ordered = sortOn (reqSeq . snd) (Map.toList (stateRequests st))
    live = [(rid, req) | (rid, req) <- ordered, not (isDoneReq req)]
    -- per-arena admission order for the commands whose answers depend on the arena's revision; a regional
    -- snapshot is labelled with the version it pinned and orders against nothing: each is its own group
    groups = Map.fromListWith (flip (<>)) [(if isRegionalReq req then Left rid else Right (reqArena req), [(rid, req)]) | (rid, req) <- live]
    isDoneReq req = case reqPhase req of Done → True; _ → False
    open = hostOpen host
    firstEligible [] = pure Nothing
    firstEligible ((rid, req) : rest) = do
      eligible <- hostEligible host rid req
      if not eligible
        then firstEligible rest
        else pure $ case reqPhase req of
          -- a commit is offered only when its arbitration would decide something
          phase | Just offer ← offerOf phase, not (commitWaits st open rid req offer) → Just (reqSeq req, rid)
          Announced | statePhase st == Running, open → Just (reqSeq req, rid)
          _ → Nothing

-- | The requests whose preparation would start a pinned read now, were a pin, its credit and room to spare: the reads of the
-- requests that may wait in the line of reads.
readsOfRequests ∷ Service → St → A.Admission → [(ReadKey, ArenaId)]
readsOfRequests svc st adm =
  [ (ReadOfRequest rid, aid)
  | (rid, req) ← Map.toList (stateRequests st)
  , Just (Just aid) ← [requestReadNeed svc st adm rid req]
  , requestPreparesWith svc st (\_ _ → True) (rid, req)
  ]

-- | THE ONE RULE OF READINESS FOR THE HAND: the knowledge reads and the edits that need the hand and do not have it ('readsForHand',
-- 'editsForHand'), each kept only while its preparation is ready by the preparation's own rule ('requestPreparesWith': not behind
-- the slot or a growth, its phase one that prepares), in admission order. A request is in the line only if its next step could run.
-- That rule is asked with the hand's own decision set aside, as if the hand were free and the request first in its line: the line
-- is what it decides, and a request keeps its place while another holds the hand.
-- The choice writes the line by it, the take decides by it again, and the quiescence reading ('handWork') counts by it. Its host
-- callbacks are the choice's: a caller under 'hostFirst' asks it among its checks first.
readyForHand ∷ Service → Host → St → STM [RequestId]
readyForHand svc host st = do
  edits ← editsForHand host st
  pure
    [ rid
    | (rid, req) ← sortOn (reqSeq . snd) [(r, q) | r ← readsForHand st <> edits, Just q ← [Map.lookup r (stateRequests st)]]
    , requestPreparesWith svc st {stateReadHand = Nothing, stateHandLine = Map.singleton rid 0} (\_ _ → True) (rid, req)
    ]

-- | Whether the owner has a step in hand it could take, by its own predicates: a request ready for the hand ('readyForHand'), or the
-- request in hand with its next step to take ('handNeed'), an edit's only while it keeps its standing ('editHandLost'). Its host
-- callbacks are the choice's: a caller under 'hostFirst' runs it among its checks first.
handWork ∷ Service → Host → St → STM Bool
handWork svc host st = do
  ready ← readyForHand svc host st
  lost ← editHandLost host st
  let inHand = case stateReadHand st of
        Just hand
          | rid ← handRequest hand
          , Just req ← Map.lookup rid (stateRequests st) →
              handNeed st rid req == HandStep && lost /= Just rid
        _ → False
  pure (not (null ready) || inHand)

-- | The knowledge reads and the regional copies that need the hand and do not have it, in admission order: each read asks for a
-- chunk and has no pinned read in flight; each copy's build is at a part that needs its chunks analysed ('copyChunks'). Whether its preparation is ready is the one rule's ('readyForHand').
readsForHand ∷ St → [RequestId]
readsForHand st =
  [ rid
  | (rid, req) ← sortOn (reqSeq . snd) (Map.toList (stateRequests st))
  , (not (null (knowledgeChunks st req)) && Map.notMember (GatherRequest rid) (stateGathers st)) || not (null (copyChunks st rid))
  , fmap handRequest (stateReadHand st) /= Just rid
  ]

-- | Whether a request is prepared now: its preparation is ready and not started, its read (if it starts one) allowed by the line
-- of reads and not held.
requestPrepares ∷ Service → St → A.Admission → Bool → (RequestId, Req) → Bool
requestPrepares svc st adm holdReads = requestPreparesWith svc st notStarted
  where
    notStarted rid req = case requestReadNeed svc st adm rid req of
      Nothing → False
      Just Nothing → True
      Just (Just aid) → readStart (gathersPerArena (serviceConfig svc)) st adm holdReads (ReadOfRequest rid) aid == StartNow

-- | What a request's preparation still needs: 'Nothing' once it has started (an open's task or a read in flight, or a read
-- whose arena is gone), @Just Nothing@ when it starts no pinned read, and @Just (Just aid)@ when it starts one of that arena
-- (a read, a removal's gather, a retry's probe).
requestReadNeed ∷ Service → St → A.Admission → RequestId → Req → Maybe (Maybe ArenaId)
requestReadNeed _ st _ rid req = case reqCmd req of
  -- an outcome already fixed, and a surface with no demand that has nothing left to look at above its sky level or in air below the
  -- stated lowest, need no pin, gather or storage read
  cmd | isDecided cmd || (demandlessCmd cmd && not (looksBeside st rid req)) → Just Nothing
  COpen {} → if Map.member rid (stateOpens st) then Nothing else Just Nothing
  CAttach {} → Just Nothing
  CAttachFrom {} → Just Nothing
  CGrow {} → Just Nothing
  -- a retry with its probe in flight is started work; one that must probe starts it as any read does
  CRetry
    | Map.member (GatherRequest rid) (stateGathers st) → Nothing
    -- only a retry whose preparation re-reads pages starts a pinned read: the one decision 'prepareReq' takes ('retryStep')
    | otherwise → case reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st) of
        Just (aid, arena) | RetryReread {} ← retryStep st rid arena → Just (Just aid)
        _ → Just Nothing
  _
    -- a regional copy's next step in hand, its build in flight, starts no read
    | not (null (copyChunks st rid)) → if handNeed st rid req == HandStep then Just Nothing else Nothing
    | Map.member (GatherRequest rid) (stateGathers st) → Nothing
    -- a knowledge read that waits for the hand, or in hand for an analysis, has nothing to prepare now
    | CGeneratedKnowledge {} ← reqCmd req → case handNeed st rid req of
        HandWaits → Nothing
        HandStep → Just Nothing
        _ → Just <$> reqArena req
    -- an edit's next step in hand starts no read
    | editHandStep st rid req → Just Nothing
    | otherwise → Just <$> reqArena req

-- | Whether an edit's next step is a step in hand ('handStepSTM'): to take the hand, to have one of its chunks analysed, or to settle
-- a failed analysis.
editHandStep ∷ St → RequestId → Req → Bool
editHandStep st rid req = not (null (editGroundOf st rid req)) && handNeed st rid req == HandStep

-- | Whether a request's preparation is ready, @started@ saying whether it has not started yet.
requestPreparesWith ∷ Service → St → (RequestId → Req → Bool) → (RequestId, Req) → Bool
requestPreparesWith _ st notStarted = needsPrepare
  where
    model = stateModel st
    reqInfo = Map.fromList [(R.requestId i, i) | i <- R.modelRequests model]
    needsPrepare (rid, req) = not (behindSlot req) && not (behindGrowth req) && case reqPhase req of
      Waiting → satisfied rid req && notStarted rid req
      -- an edit staged takes its next step in hand, or is staged again once its staging is stale
      StagedPhase sg → (editHandStep st rid req || stale rid sg) && notStarted rid req
      Announced → False
      Done → False
      phase → maybe False (\r → readStale req r && notStarted rid req) (stagedReadOf phase)
    -- while the slot runs a removal, a data request of its arena admitted after it is not prepared:
    -- it could not commit before that removal (per-arena admission order), and what it would stage
    -- now goes stale at that removal's commit. Other arenas, and earlier requests, are unaffected.
    behindSlot req = case stateSlot st of
      Just task
        | SlotRemoval srid ← slotWork task
        , Just slotReq ← Map.lookup srid (stateRequests st) →
            reqArena req == Just (slotArena task) && reqSeq req > reqSeq slotReq && isDataCmd (reqCmd req)
      _ → False
    -- a creator command (growth, retry) of an arena is not prepared while the slot runs a growth or a
    -- pending extra's release of that arena: what it reads (the allowance, the growth state) is still
    -- moving, and its answer must not depend on how far that run has got
    behindGrowth req = isCreatorCommand req && maybe False (growthInSlot st) (reqArena req)
    satisfied rid req = case reqCmd req of
      cmd | isDecided cmd → True
      COpen {} → True
      CAttach {} → True
      CAttachFrom {} → True
      CGrow {} → True
      CRetry → True
      -- a copy's build starts at once; its next step in hand, only with every chunk of its part in memory
      CRegions {} → null (copyChunks st rid) || (reqModel req && maybe False (\aid → all (regionOk aid) (reqDemand req)) (reqArena req))
      CEdited {} → True
      -- A SURFACE'S WALK over a function arena takes its next step when that step's region's part of its demand is resident (and its
      -- chunk held, where the demand asks for it), whatever the regions below it hold; one with no demand settles in its turn
      -- below its demand's levels it reads the stored changes alone, and waits for nothing of the model; nor does its look at and above
      -- its sky level, or below the stated lowest over air, once it is admitted
      CGeneratedSurface _ lo hi _
        | looksBeside st rid req → lo >= hi || reqModel req
        | lo >= hi → True
        | otherwise → case reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st) of
            Just (aid, arena) →
              let (_, top) = surfaceWalk st rid (arenaRevision arena) lo hi
               in top <= lo || (reqModel req && all (regionOk aid) [d | d <- reqDemand req, (\(RegionCoord _ _ rz) → rz == stepRegion top) (R.demandRegion d)])
            Nothing → False
      cmd →
        reqModel req
          -- an edit's demand is made from its command, since its record keeps none; one that cannot be made is not met
          && fromMaybe False ((\aid → all (regionOk aid)) <$> reqArena req <*> awaitedDemand st req)
          && case cmd of
            CRemove {} → maybe False ((== 0) . R.requestResidentDeferred) (Map.lookup rid reqInfo)
            CNarrow {} → maybe False ((== 0) . R.requestResidentDeferred) (Map.lookup rid reqInfo)
            CReplace {} → maybe False ((== 0) . R.requestResidentDeferred) (Map.lookup rid reqInfo)
            _ → True
    -- a demand that asks for its region's chunk is met once the chunk is held too
    regionOk aid d = case R.modelRegion model aid (R.demandRegion d) of
      Just r | not (R.regionEvicting r) → R.coverageSubset (R.demandCoverage d) (R.regionCoverage r) && (chunkHeld st aid (R.demandRegion d) || not (R.demandChunk d))
      _ → False
    stale rid sg = case stagedArena sg of
      Nothing → False
      Just aid → maybe False (\a → arenaRevision a /= stagedRevision sg || storeMoved rid a (stagedWork sg) || not (creatorFresh a sg)) (Map.lookup aid (stateArenas st))
    -- a staged read whose arena has moved past the revisions it was read at is computed again; a regional snapshot never is
    readStale req r = case (readRevisions r, reqArena req >>= \aid → Map.lookup aid (stateArenas st)) of
      (Just at, Just arena) → not (readCurrent arena (reqCmd req) at)
      _ → False

-- ---------------------------------------------------------------------------
-- Performing work

-- | The cancelled jobs whose acknowledgement is the owner's to make now: not while a gather of theirs drains (its delivery
-- acknowledges), and not while they wait for a call in any phase (the owner's giving of its result, or the closing transaction that
-- removes it unclaimed, acknowledges), so a job keeps its credits until its call ends.
ackableJobs ∷ St → [R.JobId]
ackableJobs st =
  [R.jobId j | j <- R.modelJobs (stateModel st), R.jobPhase j == R.JobCancellingPhase, not (Set.member (R.jobId j) gathering), not (Set.member (R.jobId j) held)]
  where
    gathering = Set.fromList [jid | GatherJob jid ← Map.keys (stateGathers st)]
    held = Set.unions [callWaiting call | call ← Map.elems (stateCalls st)]

-- | Take one piece of work. Every step says whether it changed anything: a step chosen by the same
-- predicate its work decides by can be idle only when something it reads outside the owner (a host's
-- eligibility) changed between the choice and the step.
perform ∷ Service → Work → IO Step
perform svc = \case
  WStop → pure (Step False True)
  WCloseSession → atomically (closeServiceSTM svc) >> done
  WVictim key → releaseVictim svc key >> done
  WCallEnded key → callEnded svc key >> done
  WAck jid → do
    -- The choice is asked again in the acknowledging transaction: between the two a worker may have claimed the call the job
    -- waits for (its credits then stay until the worker lets go), or a close may have acknowledged it. Either is no work now.
    acknowledged <- atomically $ do
      st <- readSt svc
      if jid `notElem` ackableJobs st
        then pure False
        else applyEvent svc (R.JobAcknowledged jid) >>= \case
          Right _ → True <$ endJob svc jid
          -- the job is one the model has in its cancelling phase: a refusal is the model's defect, and acknowledging again
          -- could never change it
          Left refusal → False <$ recordDefect svc (AccountingDefect (Text.pack ("the model refused a cancelled job's acknowledgement: " <> show refusal)))
    pure (Step True acknowledged)
  WPrepare rid → takeTurn svc TurnCommit >> Step True <$> prepareReq svc rid
  WCommit rid → takeTurn svc TurnRetry >> Step True <$> commitReq svc rid
  WRetry → takeTurn svc TurnDispatch >> retryPass svc >> done
  WDispatch → takeTurn svc TurnBacked >> Step True <$> dispatchJob svc
  WRegather jid → takeTurn svc TurnBacked >> (Step True <$> regatherJob svc jid)
  WOpen rid → do
    takeTurn svc TurnChain
    before <- atomically (readSt svc)
    stepOpen svc (ops svc) rid
    after <- stateCompiling <$> atomically (readSt svc)
    -- the session's one compilation was charged to the compile account and starts now
    when (stateCompiling before /= Just rid && after == Just rid) (probe svc (PointCompiling rid))
    pure (Step True (Map.member rid (stateOpens before)))
  WGather key → do
    takeTurn svc TurnChain
    present <- atomically $ do
      modifySt svc (\s → s {stateGatherCursor = Just key})
      Map.member key . stateGathers <$> readSt svc
    stepGatherTask svc key (delivered svc key)
    pure (Step True present)
  WSlot → do
    takeTurn svc TurnChain
    present <- isJust . stateSlot <$> atomically (readSt svc)
    slotStep svc
    pure (Step True present)
  WGrant contender → do
    takeTurn svc TurnChain
    -- an internal grant moves the rotation on, in the grant's own transaction
    -- THE HOST'S CHECKS FIRST ('hostFirst'): the eligibility 'grantNext' consults is asked, then the session and the state are
    -- read, and THE TAKE DECIDES on them, by the one decision the choice proposed the grant by ('grantNext'): it grants only the
    -- contender given, and 'grantSlot' checks the session, the slot free, the arena live, the request held and the credits
    granted <- guarded . hostFirst svc (\host st adm → void (grantNext svc host st adm)) $ \host st adm → do
      next <- grantNext svc host st adm
      g <- if next /= Just (WGrant contender) then pure False else grantSlot svc host st adm contender
      forM_ (if g then internalPlace contender else Nothing) $ \place → modifySt svc (\s → s {stateInternalLast = Just place})
      pure g
    when granted . probe svc $ case contender of
      ContendRemoval rid aid _ → PointGranted (Just rid) aid
      ContendGrowth rid aid _ → PointGranted (Just rid) aid
      ContendRelease rid aid → PointGranted (Just rid) aid
      ContendDiscovery aid → PointGranted Nothing aid
      ContendReclaim aid → PointGranted Nothing aid
      ContendRoom aid → PointGranted Nothing aid
      ContendAbandon aid → PointGranted Nothing aid
      ContendWriteProbe rid aid _ → PointGranted (Just rid) aid
    case contender of
      ContendDiscovery aid | granted → probe svc (PointDiscoveryGranted aid)
      _ → pure ()
    pure (Step True granted)
  WDrain aid → do
    takeTurn svc TurnChain
    present <- Map.member aid . stateClosing <$> atomically (readSt svc)
    closeDrained svc aid
    pure (Step True present)
  WChain → do
    takeTurn svc TurnPrepare
    -- the parent session must still admit work, in the step's own transaction: one the close finds still owed is the close's
    stepped <- guarded . hostFirst svc noChecks $ \host _ _ → if not (hostOpen host) then pure False else chainStepSTM svc
    pure (Step True stepped)
  -- the choice wrote the line's change; nothing is left to do
  WLine → done
  WWanted aid after → do
    takeTurn svc TurnChain
    -- the host's checks first (the read gate's, 'hostFirst'), then the state: whether the chains still offer the read
    -- ('chainReadSTM') and the start ('startGatherFor', asking the line) are decided on the state read after them
    started <- guarded . hostFirst svc (gateChecks svc) $ \host st adm → do
      held <- readGate svc host st adm
      chainReadSTM (\a from → (== GatherStarted) <$> startGatherFor svc held st adm (GatherChain a) a (ReadWanted from)) svc st aid after
    pure (Step True started)
  WReport → do
    -- A defect was recorded where nothing could throw (a host callback that failed
    -- inside a closing transaction). The cleanup is committed; now the owner ends
    -- with it, so supervision sees it.
    pending <- atomically (takeUnreportedSTM svc)
    evidence <- forM pending $ \defect →
      tryWithContext @SomeException (throwIO defect) >>= \case
        Left caught → pure ("terrain owner defect", caught)
        Right () → throwIO (OwnerDefect "a defect was not thrown")
    combined <- composeCleanup Nothing evidence
    forM_ combined rethrowIO
    done
  where
    done = pure (Step True True)
    guarded ∷ STM a → IO a
    guarded = guardedSTM svc

-- | What the backed steps need of the owner.
ops ∷ Service → OwnerOps
ops svc =
  OwnerOps
    { opsStage = \rid aid rev work → void (stage svc rid aid rev work)
    , opsDefect = \defect → failWith svc defect []
    }

-- | End the owner with a defect of the host or its accounting. The defect is
-- recorded as the one being thrown, the diagnostic is logged under protection,
-- and a failing logger can never replace it: the defect is thrown with the
-- logging failure attached as cleanup evidence.
failWith ∷ Service → Defect → [(Text, Text)] → IO a
failWith svc defect fields = do
  atomically (recordFatalDefect svc defect)
  logged <- tryWithContext @SomeException (logError (serviceLogger svc) terrainComponent "defect" fields)
  thrown <- tryWithContext @SomeException (throwIO defect)
  let primary = either Just (const Nothing) thrown
      evidence = [("diagnostic logging", e) | Left e <- [logged]]
  combined <- composeCleanup primary evidence
  maybe (throwIO defect) rethrowIO combined

-- | Log a diagnostic that must not decide anything: if the logger fails, that is
-- recorded as an unreported defect (so supervision hears of it) and the work goes on.
safeLog ∷ Service → IO () → IO ()
safeLog svc action =
  tryNonAsync action >>= \case
    Right () → pure ()
    Left failure → atomically (recordDefect svc (OwnerDefect (Text.pack ("diagnostic logging failed: " <> show failure))))

-- | Record whose turn is next.
-- | A transaction of the owner's that reads what a host gives (eligibility, the parent session's admission): one that throws is a
-- provider defect, recorded as the choice records one, and the owner ends.
guardedSTM ∷ Service → STM a → IO a
guardedSTM svc stm =
  tryNonAsync (atomically stm) >>= \case
    Right a → pure a
    Left failure → failWith svc (ProviderDefect (Text.pack ("eligibility callback failed: " <> show failure))) []

takeTurn ∷ Service → Turn → IO ()
takeTurn svc next = atomically (modifySt svc (\st → st {stateTurn = next}))

probe ∷ Service → Point → IO ()
probe svc = probePoint (serviceProbe svc)

tryNonAsync ∷ IO a → IO (Either SomeException a)
tryNonAsync action =
  try action >>= \case
    Left failure | Just (_ ∷ SomeAsyncException) <- fromException failure → throwIO failure
    result → pure result

-- | Release a committed victim (its detail and chunk, or its chunk alone), then tell the model.
releaseVictim ∷ Service → (R.RegionKey, Bool) → IO ()
releaseVictim svc victim@((aid, region), _) = do
  probe svc (PointVictim aid region)
  atomically $ do
    modifySt svc $ \st →
      st
        { stateVictims = case Seq.viewl (stateVictims st) of
            k Seq.:< rest | k == victim → rest
            _ → stateVictims st
        }
    releaseVictimSTM svc victim
    markFreed svc

-- ---------------------------------------------------------------------------
-- Load jobs

-- | Start the next queued load job: the model dispatches it (it holds a load-job slot from
-- now to its report) and its region's columns are gathered from the committed store; the
-- job's work runs when they have been read.
dispatchJob ∷ Service → IO Bool
dispatchJob svc = do
  idleBefore <- stateDispatchIdle <$> atomically (readSt svc)
  -- The job's record (made when the model admitted it) is marked running in the transaction that
  -- dispatches it: it holds a load-job slot from now to its report. 'PointJob' is reported in
  -- dispatch order, as the job is about to run; its pinned read of the store starts after it.
  -- the dispatch reads the parent session's admission, the host's: a callback that throws is a provider defect, as in the choice
  dispatched <- guardedSTM svc $ do
   -- THE HOST'S CHECKS FIRST ('hostFirst'): the read gate's eligibility is asked, then the session and the state are read.
   -- Nothing is dispatched once the service stops admitting, its parent session included (a queued job is the close's to
   -- settle, with its credits, and no call is made for it: 'chunkFor' runs only here).
   hostFirst svc (\host st adm → void (readsHeld svc host st adm)) $ \host st0 adm → do
    let open = hostOpen host && statePhase st0 == Running
    held <- readsHeld svc host st0 adm
    -- THE TAKE DECIDES, by the one decision the choice proposed the dispatch by ('readStart' for the loads' shared place)
    start <- nextDispatchStart svc st0 adm held
    if not open then modifySt svc (\st → st {stateDispatchIdle = True}) >> pure Nothing
    else if start /= StartNow then do
      -- the job the model would pick cannot start its read now: nothing is dispatched (the next look comes when a pin or a
      -- credit is returned); a wait is recorded where it is found, the loads' shared place given if they have none
      when (start == StartWait && Map.notMember ReadOfLoads (stateReadLine st0)) $
        modifySt svc (\st → st {stateReadLine = Map.insert ReadOfLoads (stateNextPlace st) (stateReadLine st), stateNextPlace = stateNextPlace st + 1})
      pure Nothing
    else do
     outcome <- applyEvent svc R.Dispatch
     case outcome of
       Right report
         | R.Dispatched jid (aid, region) cover loadsChunk <- R.reportDecision report → do
             -- a dispatch takes the place the loads not yet dispatched share in the line of reads; the dispatched load's read
             -- keeps it only when the dispatch goes straight to that read (the dispatch and the read are one start, and the read
             -- is asked of the line again when it starts). A load that waits for its chunk's call gives the place up: its read
             -- joins the line when the call hands it the chunk.
             let place = Map.lookup ReadOfLoads (stateReadLine st0)
                 straight = modifySt svc (\st → st {stateReadLine = maybe id (Map.insert (ReadOfJob jid)) place (stateReadLine st)})
             modifySt svc (\st → st {stateReadLine = Map.delete ReadOfLoads (stateReadLine st)})
             startJobWork svc jid cover
             case checkPieces region cover of
               Left why → pure (Just (jid, aid, region, Left why))
               Right () → do
                 modifySt svc (\st → st {stateLoadJobs = Map.insert jid (aid, region, cover) (stateLoadJobs st)})
                 st1 <- readSt svc
                 case (loadsChunk, Map.lookup aid (stateArenas st1) >>= arenaGenerator) of
                   (True, Just generator) → do
                     path <- chunkFor svc jid (aid, region) generator
                     -- the chunk had arrived and been handed out: the read starts now
                     forM_ (path cover) $ \_ → straight
                     pure (Just (jid, aid, region, Right (path cover)))
                   _ → straight >> pure (Just (jid, aid, region, Right (Just cover)))
       _ → modifySt svc (\st → st {stateDispatchIdle = True}) >> pure Nothing
  forM_ dispatched $ \(jid, aid, region, planned) → do
    probe svc (PointJob aid region)
    started <- case planned of
      Left why → pure (Left why)
      -- a load that waits for its chunk's call starts its read once the call has given its chunk
      Right Nothing → pure (Right ())
      Right (Just cover) → startedLoad <$> guardedSTM svc (startGather svc (GatherJob jid) aid (ReadLoad region cover))
    forM_ (either Just (const Nothing) started) $ \why → do
      defect <- atomically (forgetLoad svc jid >> finishJob svc jid (Left (SourceFailure (Text.pack why))))
      forM_ defect $ \text → failWith svc (AccountingDefect text) []
  idleAfter <- stateDispatchIdle <$> atomically (readSt svc)
  pure (isJust dispatched || idleAfter /= idleBefore)

-- | Start again the pinned read of a dispatched load that waits in the line (the job kept its load-job slot and its charges):
-- it starts, or waits again; only a read that is gone (its arena closed, its job ended) or bad pieces end the job.
regatherJob ∷ Service → R.JobId → IO Bool
regatherJob svc jid = do
  st <- atomically (readSt svc)
  -- whether it changed anything, as every take reports: a read it finds waiting changes nothing the choice did not see
  case Map.lookup jid (stateLoadJobs st) of
    Nothing → pure False
    Just (aid, region, cover) → do
      started <- case checkPieces region cover of
        Left why → pure (Left why)
        Right () →
          ( \case
              GatherWaits → Right False
              other → True <$ startedLoad other
          )
            <$> guardedSTM svc (startGather svc (GatherJob jid) aid (ReadLoad region cover))
      case started of
        Right changed → pure changed
        Left why → do
          defect <- atomically (forgetLoad svc jid >> finishJob svc jid (Left (SourceFailure (Text.pack why))))
          forM_ defect $ \text → failWith svc (AccountingDefect text) []
          pure True

-- | A dispatched load's read: started, or waiting in the line as a read to start again ('WRegather'), or failed.
startedLoad ∷ GatherStart → Either String ()
startedLoad = \case
  GatherStarted → Right ()
  GatherWaits → Right ()
  GatherRefused → Left "the arena of a dispatched load closed, or the load ended"

-- | ONE CALL PER CHUNK. A dispatched load of a function arena that loads its region's chunk waits for the region's call, if there
-- is one, whatever its phase; or takes the chunk that has arrived for the region and been handed out, if one has (it becomes one of
-- the chunk's takers and its read starts now); or creates the region's call and waits for it. It runs only in the dispatch
-- transaction, which finds the service admitting, its parent session included, so the close or a worker takes every call. Returns
-- whether the job's read starts now.
chunkFor ∷ Service → R.JobId → R.RegionKey → Generator → STM (R.Coverage → Maybe R.Coverage)
chunkFor svc jid key@(_, region) generator@(GenSource _ _ chunks) = do
  st <- readSt svc
  arrived <- Map.member region . genArrived <$> readTVar chunks
  case () of
   _
    -- the region's call, whatever its phase: one that has ended (its chunk may have arrived) gives this job its result with the
    -- others' when the owner hands it out, so no job takes an arrival that hand-out has not counted
    | Just call <- Map.lookup key (stateCalls st) → do
        modifySt svc (\cur → cur {stateCalls = Map.insert key call {callWaiting = Set.insert jid (callWaiting call)} (stateCalls cur)})
        pure (const Nothing)
    | arrived → do
        modifySt svc (\cur → cur {stateTakers = Map.insertWith Set.union key (Set.singleton jid) (stateTakers cur)})
        pure Just
    | otherwise → do
        modifySt svc (\cur → cur {stateCalls = Map.insert key (CallRec generator CallUnclaimed (Set.singleton jid) (stateNextCall cur)) (stateCalls cur), stateNextCall = stateNextCall cur + 1})
        pure (const Nothing)

-- | A call has ended: its jobs are given its result. A cancelled job is acknowledged. On a failure each running job fails with it
-- and nothing is kept. On success the running jobs take the arrived chunk, and each one's read starts as a refused read's does
-- ('WRegather'), when a pinned read of its arena can; with none, the chunk is discarded.
callEnded ∷ Service → R.RegionKey → IO ()
callEnded svc key@(aid, region) = do
  (taken, defects) <- atomically $ do
    st <- readSt svc
    case Map.lookup key (stateCalls st) of
      Just call | CallEnded result <- callPhase call → do
        modifySt svc (\cur → cur {stateCalls = Map.delete key (stateCalls cur)})
        let phaseOf jid = listToMaybe [R.jobPhase j | j <- R.modelJobs (stateModel st), R.jobId j == jid]
            waiting = Set.toList (callWaiting call)
            cancelled = [jid | jid <- waiting, phaseOf jid /= Just R.JobRunningPhase]
            live = [jid | jid <- waiting, phaseOf jid == Just R.JobRunningPhase]
        mapM_ (acknowledgeEnded svc) cancelled
        case result of
          Just failure → do
            (,) False . catMaybes <$> mapM (\jid → finishJob svc jid (Left (Generator failure))) live
          Nothing
            | null live → do
                case callGenerator call of
                  GenSource _ _ chunks → when (Map.notMember key (stateTakers st)) (modifyTVar' chunks (\c → c {genArrived = Map.delete region (genArrived c)}))
                pure (False, [])
            | otherwise → do
                modifySt svc (\cur → cur {stateTakers = Map.insertWith Set.union key (Set.fromList live) (stateTakers cur), stateDispatchIdle = False})
                pure (True, [])
      _ → pure (False, [])
  when taken (probe svc (PointChunkTaken aid region))
  forM_ defects $ \why → failWith svc (AccountingDefect why) []

forgetLoad ∷ Service → R.JobId → STM ()
forgetLoad svc jid = modifySt svc (\st → st {stateLoadJobs = Map.delete jid (stateLoadJobs st)})

-- | Report a job's outcome and keep its detail if it was published. Returns an
-- accounting defect when the model refuses what a valid job reported.
-- | Report a job's outcome and keep its detail if it was published; a failed job settles the
-- requests it serves with its failure, as typed (a storage pause is the storage fault, never a
-- source failure). Returns an accounting defect when the model refuses what a valid job reported.
--
-- A REGIONAL COPY ASKS FOR CHUNKS AND NO CELL, and its ask may wait on a job another request made to load cells with the chunk. Where
-- such a job fails for its cells (a page that could not be read, not the generator), the failure is none of the copy's: its ask is made
-- again in this transaction, and its own reads decide what of it is unavailable. The job its ask makes then loads no cell and
-- reads no page, so it cannot fail so again.
finishJob ∷ Service → R.JobId → Either Failure (Palette, Resident, R.Cost, Word64) → STM (Maybe Text)
finishJob svc jid result = do
  -- The job's report ends its record, in the same transaction as the report.
  endJobWork svc jid
  st <- readSt svc
  let aid = maybe Nothing (\(a, _, _) → Just a) (Map.lookup jid (stateLoadJobs st))
      loadedCells = maybe False (\(_, _, cover) → R.coverageColumns cover > 0) (Map.lookup jid (stateLoadJobs st))
      cancelling = not (null [() | j <- R.modelJobs (stateModel st), R.jobId j == jid, R.jobPhase j == R.JobCancellingPhase])
      -- the job as the model holds it before its report removes it: its arena, region and effective revision, whether or not its
      -- load record is already forgotten
      modelJob = listToMaybe [j | j <- R.modelJobs (stateModel st), R.jobId j == jid]
      -- the arrived chunk this job took, if it took one
      taken = listToMaybe [key | (key, jobs) <- Map.toList (stateTakers st), Set.member jid jobs]
  arrival <- case taken of
    Just (a, region) | Just (GenSource _ _ chunks) <- (Map.lookup a (stateArenas st) <|> Map.lookup a (stateRetiring st)) >>= arenaGenerator →
      fmap (\chunk → (a, region, fromIntegral (packedChunkBytes chunk))) . Map.lookup region . genArrived <$> readTVar chunks
    _ → pure Nothing
  forgetLoad svc jid
  outcome <-
    if cancelling
      then Nothing <$ applyEvent svc (R.JobAcknowledged jid)
      else case result of
        Left why → do
          applyEvent svc (R.JobFailed jid) >>= \case
            Right report | R.JobFailedFor _ owners _ _ <- R.reportDecision report → do
              -- THE VIEWS THE MODEL FAILED keep the failure, in this transaction (#982): exactly the views the report names, never
              -- those inferred from the region, the call's waiters or a view's pending regions
              forM_ modelJob $ \j → recordViewFailures svc (R.jobArena j) (R.jobRegion j) (R.jobRevision j) why [v | R.OwnerView v <- owners]
              forM_ [rid | R.OwnerRequest rid <- owners] $ \rid → do
                let copies = case reqCmd <$> Map.lookup rid (stateRequests st) of Just (CRegions {}) → True; _ → False
                    ofCells = loadedCells && (case why of Generator _ → False; _ → True)
                if copies && ofCells then askCopyAgainSTM svc rid else terminate svc rid (Failed why)
            _ → pure ()
          pure Nothing
        Right (palette, resident, cost, credit) →
          -- a job that took an arrived chunk reports its bytes; any other reports none
          applyEvent svc (R.JobCompleted jid cost (maybe 0 (\(_, _, bytes) → bytes) arrival)) >>= \case
            Right report
              | R.Published {} <- R.reportDecision report → do
                  forM_ aid $ \a →
                    modifySt svc $ \s →
                      s {stateArenas = Map.adjust (\x → x {arenaPalette = palette, arenaResident = resident, arenaShrunk = maybe id (\j → keepCredit (R.jobRegion j) credit) modelJob (arenaShrunk x), arenaGeneration = bumpGeneration (arenaGeneration x)}) a (stateArenas s)}
                  forM_ arrival $ \(a, region, _) → publishChunk svc (a, region)
                  pure Nothing
              | otherwise → pure Nothing
            Left refusal → do
              let why = Text.pack ("job completion refused: " <> show refusal)
              recordFatalDefect svc (AccountingDefect why)
              pure (Just why)
  -- a job that took a chunk it did not publish no longer has it
  endJob svc jid
  pure outcome

-- | A completion the model now charges the region's chunk for publishes the arrived chunk: the arena holds it, and its takers no
-- longer have it apart. A completion that left the chunk uncharged publishes nothing.
publishChunk ∷ Service → R.RegionKey → STM ()
publishChunk svc key@(aid, region) = do
  st <- readSt svc
  let charged = not (null [() | r <- R.modelRegions (stateModel st), R.regionArena r == aid, R.regionCoord r == region, isJust (R.regionChunkBytes r)])
  when charged $
    forM_ (Map.lookup aid (stateArenas st) >>= arenaGenerator) $ \(GenSource _ _ chunks) → do
      arrived <- Map.member region . genArrived <$> readTVar chunks
      modifyTVar' chunks $ \c → case Map.lookup region (genArrived c) of
        Just chunk → c {genHeld = holdChunk chunk (genHeld c), genArrived = Map.delete region (genArrived c)}
        Nothing → c
      modifySt svc (\cur → cur {stateTakers = Map.delete key (stateTakers cur)})
      -- ANY LOAD REVEALS: a chunk that arrives is owed its staging by the arena's reveal chain
      when arrived (chainChunkArrived svc aid region)

-- ---------------------------------------------------------------------------
-- Gathers delivered

-- | What a finished gather gives its owner: a request's staging, or a load job's work.
delivered ∷ Service → GatherFor → Gathered → IO ()
delivered svc key gathered = (case key of GatherRequest rid → probe svc (PointGathered rid); _ → pure ()) >> case (key, gathered) of
  -- A CHAIN'S READ OF THE WANTED CHUNKS: applied to its pass in the transaction that ended the read ('Backed'); a defect is the
  -- owner's to fail on
  (GatherChain _, GatheredWanted _) → pure ()
  (GatherChain _, GatheredFailed (HandleDefect why)) → failWith svc (OwnerDefect why) []
  (GatherChain _, GatheredFailed _) → pure ()
  (GatherChain _, GatheredNothing) → pure ()
  (GatherChain aid, _) → failWith svc (OwnerDefect (Text.pack ("a chain's read of the wanted chunks answered something else: " <> show aid))) []
  (_, GatheredWanted _) → failWith svc (OwnerDefect "a read that was not a chain's answered the wanted chunks") []
  (_, GatheredNothing) → case key of
    GatherJob jid → atomically $ do
      -- a cancelled job's gather has drained: only now is its cancellation acknowledged
      st <- readSt svc
      when (any (\j → R.jobId j == jid && R.jobPhase j == R.JobCancellingPhase) (R.modelJobs (stateModel st))) $ do
        void (applyEvent svc (R.JobAcknowledged jid))
        endJob svc jid
    GatherRequest _ → pure ()
  (GatherRequest rid, GatheredRuns runs revision (peak, pin, cap, asked) readAt) → probe svc (PointGatherWindow rid peak pin (packedRunCount runs) cap [(lo, hi) | (_, lo, hi) ← asked]) >> probe svc (PointGatheredRuns rid (packedRunCount runs)) >> stageFromRuns svc rid runs revision readAt
  (GatherRequest rid, GatheredFailed handling) → handleRequest svc rid handling
  (GatherRequest rid, GatheredKnowledge known content knowledge) → do
    st <- atomically (readSt svc)
    forM_ (Map.lookup rid (stateRequests st) >>= reqArena) $ \aid →
      void $ stageWith svc rid (Just aid) content knowledge Nothing (StagedAnswer (AKnowledge (KnowledgeAnswer aid content knowledge known)))
  -- THE ONE EVALUATION NAMED A CHUNK ITS DEMAND DOES NOT ASK FOR: the demand is fixed at admission (a regional copy's part names every
  -- chunk its tiles read), so this is the owner's defect. The
  -- read settles with it and the defect is recorded.
  (GatherRequest rid, GatheredNeedsChunk region) → do
    let why = Text.pack ("a read needed a chunk its demand does not ask for: " <> show region)
    atomically (terminate svc rid (Failed (HostFailure why)))
    failWith svc (OwnerDefect why) [("request", Text.pack (show rid))]
  (GatherJob jid, GatheredNeedsChunk {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read named a chunk: " <> show jid))) []
  (GatherRequest rid, GatheredChanges {}) → failWith svc (OwnerDefect (Text.pack ("a request's read answered a load's overlay: " <> show rid))) []
  (GatherJob jid, GatheredRuns {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read kept packed runs: " <> show jid))) []
  (GatherJob jid, GatheredKnowledge {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read answered knowledge: " <> show jid))) []
  -- A REGIONAL SNAPSHOT'S BUILD HAS DRAINED its pin (released in the transaction that removed it): the
  -- copied value, fully evaluated so it keeps no page, window or reader alive, is staged labelled with
  -- the identities of the version it read. It is never recomputed: a root committed since it was pinned
  -- is wholly excluded, and staleness is its consumer's to judge.
  (GatherRequest rid, GatheredRegions copies chunks content knowledge generation) → do
    st <- atomically (readSt svc)
    forM_ (Map.lookup rid (stateRequests st)) $ \req → case (reqCmd req, reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) of
      (CRegions _ hid, Just (aid, arena)) | Just snapshot <- snapshotOver aid arena → do
        footprint <- evaluate (snapshotFootprint snapshot)
        case Map.lookup hid (stateRegional st) of
          Just rec
            | footprint <= regionalReserved rec →
                void $ stageWith svc rid (Just aid) content knowledge Nothing (StagedAnswer (ARegions (RegionBorrow (serviceTag svc) hid snapshot)))
          other → do
            let why = Text.pack ("a regional snapshot holds " <> show footprint <> " bytes beyond its reservation " <> show (fmap regionalReserved other))
            atomically (terminate svc rid (Failed (HostFailure why)))
            failWith svc (AccountingDefect why) [("request", Text.pack (show rid))]
      _ → pure ()
    where
      -- over the recipe, or over the function's source with the chunks the build copied: the arena's own, shared
      snapshotOver aid arena = case (arenaRecipe arena, chunks) of
        (Just source, _) → Just (RegionSnapshot aid content knowledge generation source (arenaPalette arena) (Map.fromList copies))
        (Nothing, Just (CopiedChunks source held)) → Just (GeneratedSnapshot aid content knowledge generation source held (arenaPalette arena) (Map.fromList copies))
        _ → Nothing
  (GatherJob jid, GatheredRegions {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read answered a regional snapshot: " <> show jid))) []
  -- WHETHER SOME REGIONS WERE EDITED: the pin is released; the answer, labelled with the content revision of the version it read,
  -- decides the request whatever has committed since, like a regional snapshot's. Its host's preparation of the answer
  -- ('endpointPrepare') is evaluated here, outside every transaction, as a staged answer's is ('stageWith'), and one that throws is a
  -- provider defect. The request's own record, which holds nothing else, takes one form of the delivery: the host's prepared
  -- settlement when it prepares one, the answer otherwise; and the number of regions the build counted. Its host is told it is ready
  -- ('announce'): no staged record is made for it. No region is loaded, discovered or made resident by it.
  (GatherRequest rid, GatheredEdited regions edited content _) → do
    st <- atomically (readSt svc)
    forM_ (Map.lookup rid (stateRequests st)) $ \req → case (reqCmd req, reqPhase req, reqArena req) of
      (CEdited {}, Waiting, Just aid) → do
        let !answer = editedAnswer aid content edited
        tryNonAsync (maybe (pure (DeliverAnswer answer)) (\settle → DeliverPrepared <$> evaluate (settle (AEdited answer))) (endpointPrepare (reqEndpoint req))) >>= \case
          Left failure → failWith svc (ProviderDefect (Text.pack ("settlement preparation failed: " <> show failure))) [("request", Text.pack (show rid))]
          Right delivery → do
            case delivery of
              DeliverPrepared _ → probe svc (PointPrepared rid)
              DeliverAnswer _ → pure ()
            let prepared = case delivery of
                  DeliverPrepared _ → True
                  DeliverAnswer _ → False
            atomically $ modifySt svc $ \s → s {stateRequests = Map.adjust (\r → case (reqCmd r, reqPhase r) of (CEdited {}, Waiting) → r {reqCmd = CEditedRead (editedUnits prepared regions) delivery}; _ → r) rid (stateRequests s)}
            void (announce svc rid)
      _ → pure ()
  (GatherJob jid, GatheredEdited {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read answered whether regions were edited: " <> show jid))) []
  (GatherJob jid, GatheredProbe {}) → failWith svc (OwnerDefect (Text.pack ("a load job's read answered a probe: " <> show jid))) []
  (GatherRequest rid, GatheredProbe probed passed basis) → finishRetry svc rid (if passed then probed else []) basis
  (GatherJob jid, GatheredChanges changes count revision) → do
    st <- atomically (readSt svc)
    case Map.lookup jid (stateLoadJobs st) of
      Nothing → pure ()
      Just (aid, region, cover) → do
        probe svc (PointLoadGathered aid region count (fromIntegral (R.coverageColumns cover)))
        -- The runs are those of the version the gather pinned. A commit since then changed only
        -- the columns of its own cell, and the model cancels a job of that cell's region (its
        -- result is then discarded by 'finishJob'); a job of any other region read columns no
        -- commit changed, which the model's restamp says too.
        result <- case Map.lookup aid (stateArenas st) of
          Just arena → let credit = Map.findWithDefault 0 region (arenaShrunk arena) in case arenaGround arena of
            RecipeSource source → evaluate ((\(palette, resident, cost) → (palette, resident, cost, credit)) <$> runJob source changes (arenaPalette arena) (arenaResident arena) region cover)
            -- over a function: the chunks the arena holds and the one this job took, read with the sky level its read's caller
            -- asked; a job that keeps none (one created for a view, or for a read that needed none) makes its cells from the chunk
            -- and the stated levels alone ('chunkGround'). No function of the game runs here.
            FunctionSource (GenSource source _ chunks) → do
              held <- atomically (readTVar chunks)
              let withArrival = maybe id holdChunk (Map.lookup region (genArrived held)) (genHeld held)
                  ground = maybe chunkGround (withSkyLevel . toInteger) (R.jobSky jid (stateModel st)) (holding source withArrival)
              evaluate (runGeneratedJob (arenaExactCorners arena) credit ground changes (arenaPalette arena) (arenaResident arena) region cover)
          Nothing → pure (Left "arena closed while its load ran")
        _ <- pure revision
        defect <- atomically (finishJob svc jid (either (Left . SourceFailure . Text.pack) Right result))
        forM_ defect $ \why → failWith svc (AccountingDefect why) []
  (GatherJob jid, GatheredFailed handling) → do
    st <- atomically (readSt svc)
    let aid = (\(a, _, _) → a) <$> Map.lookup jid (stateLoadJobs st)
    case handling of
      HandlePause condition fault → atomically $ do
        forM_ aid $ \a → pauseArena svc a condition fault
        void (finishJob svc jid (Left (StorageFailed fault)))
      HandleClosing → void (atomically (finishJob svc jid (Left (SourceFailure "arena closed while its load ran"))))
      -- temporary pressure: the job keeps its slot and charges, and its read is started again
      -- ('WRegather') once the storage service's capacity has changed
      HandleRetryLater _ → atomically (notePressure svc)
      HandleDefect why → failWith svc (OwnerDefect why) []
      other → failWith svc (OwnerDefect (Text.pack ("a load's read ended unexpectedly: " <> show other))) []

-- | A request's runs were read: compute its staging from the source and those runs, and stage it.
stageFromRuns ∷ Service → RequestId → PackedRuns → Revision → Word64 → IO ()
stageFromRuns svc rid runs revision readAt = do
  st <- atomically (readSt svc)
  forM_ (Map.lookup rid (stateRequests st)) $ \req →
    forM_ (reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) $ \(aid, arena) →
      -- runs read at a version the arena has moved past are read again
      when (arenaRevision arena == revision) $ case arenaGround arena of
      -- OVER A FUNCTION, a cell or a column is answered from the stored changes it read and the chunks the arena holds, which
      -- hold every chunk the read named while its interest keeps them; no function of the game runs here
      FunctionSource (GenSource source _ chunks) → do
         held <- genHeld <$> readTVarIO chunks
         case reqCmd req of
          -- A COLUMN BUILDS NO OVERLAY, as over a recipe: its answer is folded from the packed runs and the chunks
          cmd@(CColumn column range sky _) → answer req aid (generatedColumnAnswer config aid revision source held column range sky (columnRunsGathered runs) cmd)
          _ → case changesOfRuns config (editing (reqCmd req)) runs of
           Left why → atomically (terminate svc rid (Failed (HostFailure ("the runs a read gathered are not valid changes: " <> why))))
           Right changes → case reqCmd req of
             CGeneratedSurface column lo hi sky → case surfaceStand st rid req of
               Just (LooksAbove window) → lookAbove aid source held changes column lo hi sky window
               Just (LooksBelow window) → lookBelow aid source held changes column lo sky window
               _ → walkStep st aid source held changes column lo hi sky
             -- AN EDIT is staged from the stored changes it read and the chunks the arena holds, by the kernel's edit over function
             -- ground read with the stated levels alone ('chunkGround'), by a recipe arena's rules of staging
             CRemove tile _ → stageEdit aid StagedEdit (judgeRemovalOver (changeLimitsOf config) (chunkGround (holding source held)) changes tile)
             CNarrow tile observed target _ → stageEdit aid StagedEdit (judgeNarrowingOver (changeLimitsOf config) (chunkGround (holding source held)) changes tile (observedBy (arenaPalette arena) observed) target)
             -- a replacement is judged stale, unchanged or advancing, never sealing, and only the verdict is kept, as over a recipe
             CReplace request →
               stageEdit aid (`StagedReplacement` readAt) ((\verdict → verdict `seq` Right verdict) <$> judgeReplacementOver (chunkGround (holding source held)) changes (requestedCells arena request))
             cmd → answer req aid (generatedAnswer aid revision source held changes cmd)
      RecipeSource source → do
       let
           -- a surface starts with a read that finds the column's last run, and then reads windows from the level above which
           -- nothing is occupied (see below)
           -- a window belongs to the content revision its predecessor was read at: a version committed since starts the read over
           probing = isNothing (surfaceCursor st rid revision)
           window = surfaceWindow st
       -- the runs are folded one at a time from their packed bytes (each use decodes afresh, so no list of them is held between the uses below)
       case reqCmd req of
        -- A SURFACE IS ANSWERED ONLY ON WHAT WAS READ. Its first read finds the column's last run: every level above
        -- that run's end and above the source's top reads the source, which is air there, so the highest occupied cell
        -- is below the higher of the two. Windows are then read downward from it. The highest solid cell is found inside
        -- the window the gather read (nothing above it is occupied), or THE WINDOW MOVES DOWN: the next
        -- read is a window twice as deep, at most 'limitRangeLevels', and keeps nothing of this one. IT STEPS OVER A GAP
        -- NO RUN COVERS to the next level that can be occupied: the source's highest occupied cell below the window or
        -- the end of the nearest run below it, whichever is higher (the gather keeps that run, 'startGatherFloored'). A
        -- run reaching into the window from below starts the next window at its own start, so the run below IT is the one
        -- the next read finds. A level between them is a source level no run changes, so it is occupied only if the
        -- source says so. So the reads grow with the runs and the source's occupied cells met, never with the width of an
        -- empty gap. It builds no overlay: the highest cell is folded from the packed runs and the source ('surfaceHighest').
        CSurface column
          | probing
          , Just top ← surfaceProbeTop source column runs →
              -- only for a request still live: one cancelled or ended meanwhile keeps nothing
              atomically $ modifySt svc $ \s → case Map.lookup rid (stateRequests s) of
                Just q | (case reqPhase q of Done → False; _ → True) →
                  let first = min surfaceWindowLevels (max 1 (fromIntegral (Q.limitRangeLevels (configQueryLimits config))))
                      !floorAt = top - first
                      !ceilingAt = top
                   in s
                        { stateSurfaceWindow = Map.insert rid (revision, (floorAt, ceilingAt)) (stateSurfaceWindow s)
                        , stateRequests = Map.adjust (\q' → q' {reqPhase = Waiting}) rid (stateRequests s)
                        }
                _ → s
          | otherwise →
              let ceiling' = if probing then Nothing else snd <$> window column
               -- the answer is evaluated before anything holds it: it keeps none of the runs
               in case surfaceHighest source column ceiling' runs of
                Left why → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("the runs a surface read gathered are not ones it answers: " <> show why)))))
                Right found → found `seq` case window column of
                     Just (lo, _)
                       | not probing
                       , Just top ← surfaceStepDown (axisValue . Q.occupiedLevel <$> found) lo runs →
                           atomically $ modifySt svc $ \s → case (Map.lookup rid (stateRequests s), surfaceWindow s column) of
                             (Just q, Just (lo', hi')) | (case reqPhase q of Done → False; _ → True) →
                               let deeper = max 1 (min (fromIntegral (Q.limitRangeLevels (configQueryLimits config))) (2 * (hi' - lo')))
                                   !top' = min lo' top
                                   !floorAt = top' - deeper
                                in s
                                     { stateSurfaceWindow = Map.insert rid (revision, (floorAt, top')) (stateSurfaceWindow s)
                                     , stateRequests = Map.adjust (\q' → q' {reqPhase = Waiting}) rid (stateRequests s)
                                     }
                             _ → s
                     _ → answer req aid (surfaceAnswer aid revision column found)
        -- A COLUMN BUILDS NO OVERLAY EITHER: its answer is folded from the packed runs and the source
        CColumn column range _ _ → answer req aid (columnAnswer config aid revision source column range (columnRunsGathered runs))
        cmd → case changesOfRuns config (editing cmd) runs of
          Left why → atomically (terminate svc rid (Failed (HostFailure ("the removed runs a read gathered are not valid changes: " <> why))))
          -- The preparation runs under the request's credits (R1): from here to its safe point nothing the
          -- request holds is released, whoever cancels it or closes its arena meanwhile.
          Right changes → case cmd of
            CRemove tile _ →
              running svc rid (tryNonAsync (probe svc (PointStaging rid) >> evaluate (judgeRemoval (changeLimitsOf config) source changes tile))) >>= \case
                Nothing → pure ()
                Just (Left failure) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation failed: " <> show failure)))))
                Just (Right (Left why)) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation refused: " <> why)))))
                Just (Right (Right verdict)) → void $ stage svc rid (Just aid) revision (StagedEdit verdict)
            -- A NARROWING is staged from the cell as the runs it read leave it. When that is not the cell the caller observed it
            -- stages as no change, and settles stale_view in the arbitration, in admission order, once every earlier edit of the
            -- arena has committed (it is staged again against the revision they leave).
            CNarrow tile observed target _ →
              running svc rid (tryNonAsync (probe svc (PointStaging rid) >> evaluate (judgeNarrowing (changeLimitsOf config) source changes tile (observedBy (arenaPalette arena) observed) target))) >>= \case
                Nothing → pure ()
                Just (Left failure) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation failed: " <> show failure)))))
                Just (Right (Left why)) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation refused: " <> why)))))
                Just (Right (Right verdict)) → void $ stage svc rid (Just aid) revision (StagedEdit verdict)
            -- A REPLACEMENT is judged on the cells as the runs it read leave them, and only the verdict is kept: the
            -- arbitration settles one that is stale, unchanged or refused, and the slot plans one that advances
            CReplace request →
              running svc rid (tryNonAsync (probe svc (PointStaging rid) >> evaluate (judgeReplacement source changes (requestedCells arena request)))) >>= \case
                Nothing → pure ()
                Just (Left failure) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation failed: " <> show failure)))))
                Just (Right verdict) → void $ stage svc rid (Just aid) revision (StagedReplacement verdict readAt)
            _ → answer req aid (readAnswer aid revision source changes cmd)
  where
    config = serviceConfig svc
    editing = \case
      CRemove {} → True
      CNarrow {} → True
      CReplace {} → True
      _ → False
    -- an edit over a function arena, prepared under the request's credits: a read that lacks a chunk the edit's interest keeps is
    -- the service's defect, the edit settling with it
    -- the preparation itself is forced under the credits too, as deep as a recipe's ('judgeRemoval'): the read's result and the
    -- kernel's decision on it
    stageEdit ∷ ArenaId → (a → StagedWork) → Either GroundFailure (Either String a) → IO ()
    stageEdit aid staged work =
      running svc rid (tryNonAsync (probe svc (PointStaging rid) >> evaluate work >>= traverse evaluate)) >>= \case
        Nothing → pure ()
        Just (Left failure) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation failed: " <> show failure)))))
        Just (Right (Left lacking)) → do
          let why = Text.pack ("an edit's staging lacked a chunk its interest keeps: " <> show lacking)
          atomically (terminate svc rid (Failed (HostFailure why)))
          failWith svc (OwnerDefect why) [("request", Text.pack (show rid))]
        Just (Right (Right (Left why))) → atomically (terminate svc rid (Failed (HostFailure (Text.pack ("preparation refused: " <> why)))))
        Just (Right (Right (Right prepared))) → void $ stage svc rid (Just aid) revision (staged prepared)
    -- publish a read's answer, computed under the request's credits (the surface window it kept is dropped with it)
    answer req aid work =
      running svc rid (atomically (modifySt svc (\s → s {stateSurfaceWindow = Map.delete rid (stateSurfaceWindow s)})) >> probe svc (PointCaptured rid aid revision) >> evaluate work) >>= \case
        Nothing → pure ()
        Just (Left failure) → atomically (terminate svc rid (Failed failure))
        Just (Right (result, demands))
          -- the demand this answer needs differs from the one admitted (a surface whose top the
          -- removals lowered): the request is admitted again with the demand its gather found
          | demands /= reqDemand req → atomically $ do
              modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqDemand = demands}) rid (stateRequests s)})
              readmitSTM svc rid
          | otherwise → void $ stage svc rid (Just aid) revision (StagedAnswer result)
    -- ONE STEP OF A SURFACE'S WALK over a function arena, computed under the request's credits: the highest solid cell of the step's
    -- levels. Found, the request is admitted again for the one tile of its answer, in one transaction: its range becomes that tile,
    -- which was in the demand it held, and the regions below are asked for by it no longer; a request whose range is already that
    -- tile stages its answer. Not found, the walk goes on down from the step's floor, or, at the bottom of its range, stages the
    -- answer of no cell with the demand it holds.
    --
    -- AT THE BOTTOM OF A RANGE THAT ENDS AT THE LEVEL UNDER THE STATED LOWEST it READS ON DOWN: below that level only a stored change
    -- can differ from the named material, so each step reads the stored changes of the one level under the last, with no region,
    -- chunk, job or room asked of the model. A level no change covers, or a change leaves solid, is the answer; one a change leaves
    -- empty sends the walk on from the bottom of that change, so a run of removed cells is crossed in one step. Found there, below
    -- its demand, the read gives up its demand in one transaction, holding none as a surface read whose demand is empty holds none,
    -- and stages its answer; at the lowest supported level it stages the answer of no cell with the demand it holds.
    --
    -- WHERE THE SOURCE STATES AIR BELOW its lowest level, the range ends at that level, and the read goes on with its look below
    -- ('lookBelow') instead.
    walkStep ∷ St → ArenaId → GeneratedSource s → Chunks s → Changes → Column → Int64 → Int64 → ReadSky → IO ()
    walkStep st aid source held changes column lo hi sky = do
      let (_, top) = surfaceWalk st rid revision lo hi
          floorAt = surfaceStepFloor lo top
      -- the cursor is spent once the step runs, as a recipe surface's window is: only a step that goes on down writes another
      running svc rid (atomically (modifySt svc (\s → s {stateSurfaceWindow = Map.delete rid (stateSurfaceWindow s)})) >> probe svc (PointCaptured rid aid revision) >> evaluate (surfaceStep source held changes column sky floorAt top)) >>= \case
        Nothing → pure ()
        Just (Left failure) → atomically (terminate svc rid (Failed failure))
        Just (Right (Just found))
          | level < lo → answerOutside aid column lo sky found
          | (lo, hi) == (level, level + 1) → void $ stage svc rid (Just aid) revision (StagedAnswer (ASurface (SurfaceAnswer aid revision (Just found))))
          | otherwise → atomically $ do
              cur <- readSt svc
              case Map.lookup rid (stateRequests cur) of
                Just q | Done <- reqPhase q → pure ()
                Just q → do
                  -- the walk goes on over that one tile, with no look above its sky level again at this revision
                  modifySt svc $ \s →
                    s
                      { stateRequests = Map.insert rid q {reqCmd = CGeneratedSurface column level above sky} (stateRequests s)
                      , stateSurfaceWindow = Map.insert rid (revision, (level, above)) (stateSurfaceWindow s)
                      }
                  readmitSTM svc rid
                Nothing → pure ()
          where
            -- both ends are evaluated here: the stored cursor holds two numbers, nothing of the answer they came from
            !level = axisValue (Q.occupiedLevel found)
            !above = level + 1
        Just (Right Nothing)
          | floorAt > lo → goOn floorAt
          | Just window ← windowBelow source floorAt → windowAt window
          | Just next ← below floorAt → goOn next
          | otherwise → void $ stage svc rid (Just aid) revision (StagedAnswer (ASurface (SurfaceAnswer aid revision Nothing)))
      where
        -- the walk goes on with the levels under @next@, those of its range or, below it, every level down to the lowest supported
        goOn next = windowAt (if next > lo then lo else lowestI, next)
        lowestI = fromInteger axisMinValue
        -- where the walk reads on from, having found no solid cell from its range's top down to @floorAt@: the range's bottom, where
        -- that is the level under the stated lowest; below it, the bottom of the change that leaves @floorAt@ empty. Never below
        -- the lowest supported level.
        below floorAt
          | floorAt <= lowestI = Nothing
          | floorAt == lo, toInteger lo + 1 /= generatedLowest source = Nothing
          | floorAt == lo = Just lo
          | otherwise = case [toInteger (zRangeLo range) | (range, _) <- columnRunsGathered runs, zRangeLo range <= toInteger floorAt, toInteger floorAt < zRangeHi range] of
              start : _ | start > toInteger lowestI → Just (fromInteger start)
              _ → Nothing
    -- THE ANSWER OUTSIDE A SURFACE'S DEMAND, below its levels or at or above its sky level: the demand given up and the command
    -- left with none, in one transaction at the revision the step read, and then staged; one a commit has passed meanwhile is
    -- admitted again by that commit
    answerOutside aid column lo sky found = do
      gaveUp <- atomically $ do
        cur <- readSt svc
        case (Map.lookup rid (stateRequests cur), Map.lookup aid (stateArenas cur)) of
          (Just q, Just arena)
            | (case reqPhase q of Done → False; _ → True)
            , arenaRevision arena == revision → do
                when (reqModel q) (withdrawRecord svc rid q)
                modifySt svc (\s → s {stateRequests = Map.insert rid q {reqCmd = CGeneratedSurface column lo lo sky, reqModel = False, reqDemand = []} (stateRequests s)})
                pure True
          _ → pure False
      when gaveUp . void $ stage svc rid (Just aid) revision (StagedAnswer (ASurface (SurfaceAnswer aid revision (Just found))))
    -- a surface read goes on with this window at the revision it read, for a request still live
    windowAt window = atomically $ modifySt svc $ \s → case Map.lookup rid (stateRequests s) of
      Just q | (case reqPhase q of Done → False; _ → True) →
        s
          { stateSurfaceWindow = Map.insert rid (revision, window) (stateSurfaceWindow s)
          , stateRequests = Map.adjust (\q' → q' {reqPhase = Waiting}) rid (stateRequests s)
          }
      _ → s
    -- A SURFACE READ'S LOOK AT AND ABOVE ITS COLUMN'S SKY LEVEL, before its walk, over a function arena: there the ground is air, so
    -- a solid cell is a stored change, read with no region, chunk, job or room asked of the model, under the request's own charge.
    -- Its first read finds the column's last run ('surfaceProbe'); while that ends above the sky level, it reads the levels under
    -- that end, at most a region's height and none under the sky level, from the top down, each read stepping over a gap no run
    -- covers to the nearest run below it ('surfaceStepDown'). The highest solid cell found is the answer, however high it was placed,
    -- and the read gives up its demand in one transaction ('answerOutside'); with none, its walk goes on from the top of its demand,
    -- or, with no demand over air stated below, its look below ('lookBelow').
    lookAbove ∷ ArenaId → GeneratedSource s → Chunks s → Changes → Column → Int64 → Int64 → ReadSky → Maybe (Int64, Int64) → IO ()
    lookAbove aid source held changes column lo hi sky window = do
      let skyTop = snd (surfaceLevels source sky)
          -- the first read is the one with no window, whatever levels a later window names
          probing = isNothing window
          from = fst (fromMaybe surfaceProbe window)
          to = snd (fromMaybe surfaceProbe window)
          -- the levels read are at or above the sky level, where the ground asks for no chunk
          found
            | probing = Right Nothing
            | otherwise = surfaceStep source held changes column sky from to
          -- every run counts, one that only names a void included: the levels above the end of the last one are the ground's air
          next
            | probing = case [end | (_, _, end, _) <- packedRunList runs] of
                [] → Nothing
                ends → Just (maximum ends)
            | otherwise = surfaceStepDown Nothing from runs
      running svc rid (atomically (modifySt svc (\s → s {stateSurfaceWindow = Map.delete rid (stateSurfaceWindow s)})) >> probe svc (PointCaptured rid aid revision) >> evaluate found) >>= \case
        Nothing → pure ()
        Just (Left failure) → atomically (terminate svc rid (Failed failure))
        Just (Right (Just occupied)) → answerOutside aid column lo sky occupied
        Just (Right Nothing) → case next of
          Just top | top > skyTop → windowAt (max skyTop (top - regionLevelsI), top)
          -- nothing at or above the sky level: the walk, from the top of its levels, or with none the look below
          _ → windowAt (fromMaybe (lo, hi) (if lo >= hi then windowBelow source hi else Nothing))
    -- A SURFACE READ'S LOOK BELOW THE STATED LOWEST LEVEL, last, where the source states air there: a solid cell is a stored change,
    -- read as the look above reads one, with no region, chunk, job or room asked of the model and the extent playing no part. It
    -- goes down to the lowest supported level, at most a region's height a read, stepping over a gap no run covers. The highest
    -- solid cell found is the answer, and the read gives up its demand ('answerOutside'); with no run left below, it stages the
    -- answer of no cell with the demand it holds.
    lookBelow ∷ ArenaId → GeneratedSource s → Chunks s → Changes → Column → Int64 → ReadSky → (Int64, Int64) → IO ()
    lookBelow aid source held changes column lo sky (from, to) =
      running svc rid (atomically (modifySt svc (\s → s {stateSurfaceWindow = Map.delete rid (stateSurfaceWindow s)})) >> probe svc (PointCaptured rid aid revision) >> evaluate (surfaceStep source held changes column sky from to)) >>= \case
        Nothing → pure ()
        Just (Left failure) → atomically (terminate svc rid (Failed failure))
        Just (Right (Just occupied)) → answerOutside aid column lo sky occupied
        Just (Right Nothing) → case surfaceStepDown Nothing from runs >>= windowBelow source of
          Just window → windowAt window
          Nothing → void $ stage svc rid (Just aid) revision (StagedAnswer (ASurface (SurfaceAnswer aid revision Nothing)))
    -- the levels a surface read reads now: [lo, hi)
    surfaceWindow s column = case commandRanges (surfaceCursor s rid revision) (CSurface column) of
      [(_, lo, hi)] → Just (lo, hi)
      _ → Nothing


-- | Where a surface's walk over a function arena stands: the levels @[lo, top)@ it has still to read, from the cursor its last step
-- left at this revision, or its whole range @[lo, hi)@.
surfaceWalk ∷ St → RequestId → Revision → Int64 → Int64 → (Int64, Int64)
surfaceWalk st rid revision lo hi = fromMaybe (lo, hi) (surfaceCursor st rid revision)

-- | WHERE A SURFACE READ OVER A FUNCTION ARENA STANDS at its arena's revision: looking at and above its column's sky level, with the
-- levels @[from, to)@ it reads next, walking its demand's levels, or, where the source states air there, looking below the stated
-- lowest level, with the levels it reads next. With no window at this revision it looks above first, from
-- the column's last run ('surfaceProbe'), and that first read is told apart by having no window, never by the levels it reads; a
-- window above the sky level is a look above, one at or under the stated lowest level of a source that states air below it a look
-- below; any other is the walk's. 'Nothing' for any other request.
data SurfaceStand = LooksAbove !(Maybe (Int64, Int64)) | LooksBelow !(Int64, Int64) | Walks

surfaceStand ∷ St → RequestId → Req → Maybe SurfaceStand
surfaceStand st rid req = case (reqCmd req, reqArena req >>= \aid → Map.lookup aid (stateArenas st)) of
  (CGeneratedSurface _ _ _ sky, Just arena)
    | Just (GenSource source _ _) ← arenaGenerator arena →
        Just $ case surfaceCursor st rid (arenaRevision arena) of
          Nothing → LooksAbove Nothing
          Just window@(_, to) | to > snd (surfaceLevels source sky) → LooksAbove (Just window)
          Just window@(_, to) | statesAir source, toInteger to <= generatedLowest source → LooksBelow window
          Just _ → Walks
  _ → Nothing

-- | The levels a surface read's look below reads next, given the level everything at and above is settled: at most a region's height
-- under it and under the stated lowest, none below the lowest supported level. 'Nothing' where the source states a full block
-- below, above the stated lowest, and where no level is left.
windowBelow ∷ GeneratedSource s → Int64 → Maybe (Int64, Int64)
windowBelow source top
  | statesAir source, toInteger top <= generatedLowest source, top > bottom = Just (max bottom (top - regionLevelsI), top)
  | otherwise = Nothing
  where
    bottom = fromInteger axisMinValue

-- | Whether a surface read over a function arena reads next beside its demand, from the stored changes alone: at and above its sky
-- level, or in the air stated below the lowest level.
looksBeside ∷ St → RequestId → Req → Bool
looksBeside st rid req = case surfaceStand st rid req of
  Just (LooksAbove _) → True
  Just (LooksBelow _) → True
  _ → False

-- | The floor of a walk's step whose levels end at @top@, over a demand whose levels start at @lo@: the floor of the region holding
-- the level under @top@, not below @lo@; below @lo@, where it reads on under the stated lowest through the named material, the one
-- level under @top@.
surfaceStepFloor ∷ Int64 → Int64 → Int64
surfaceStepFloor lo top
  | top <= lo = top - 1
  | otherwise = max lo (stepRegion top * regionLevelsI)

-- | The vertical region of a walk's next step: the one holding the level under @top@.
stepRegion ∷ Int64 → Int64
stepRegion top = (top - 1) `div` regionLevelsI

regionLevelsI ∷ Int64
regionLevelsI = fromIntegral regionLevels

-- | The window a surface read goes on with ('surfaceCursorAt'): the revision a window was made at is the one its predecessor was read at.
surfaceCursor ∷ St → RequestId → Revision → Maybe (Int64, Int64)
surfaceCursor st rid revision = surfaceCursorAt revision (Map.lookup rid (stateSurfaceWindow st))

-- | Run one request's preparation under its credits (R1). From here to the safe point at its end,
-- nothing the request holds is released, whoever cancels it, releases its lease or closes its arena
-- meanwhile; those releases are deferred to the safe point, which is also reached when an exception
-- ends the preparation. Nothing when the request was already gone.
running ∷ Service → RequestId → IO a → IO (Maybe a)
running svc rid work = do
  began <- atomically (beginRunning svc rid)
  if not began
    then pure Nothing
    else do
      result <- work `onException` atomically (safePointSTM svc)
      atomically (safePointSTM svc)
      pure (Just result)

-- | What a request's failed read means for it.
handleRequest ∷ Service → RequestId → Handling → IO ()
handleRequest svc rid = \case
  HandlePause condition fault → atomically $ do
    st <- readSt svc
    forM_ (Map.lookup rid (stateRequests st)) $ \req → do
      forM_ (reqArena req) $ \aid → pauseArena svc aid condition fault
      -- a retry's probe that met a failure of another cause recorded it as that cause's pause: the
      -- retry's basis has moved, and it is prepared again against what is recorded now
      unless (isCreatorCommand req) (terminate svc rid (Failed (StorageFailed fault)))
  HandleDomain fault → atomically (terminate svc rid (Failed (StorageFailed fault)))
  HandleClosing → pure ()
  -- temporary pressure: the request keeps its place (still waiting) and is prepared again once the
  -- storage service's capacity has changed
  HandleRetryLater _ → atomically (notePressure svc)
  HandleDefect why → failWith svc (OwnerDefect why) []
  other → failWith svc (OwnerDefect (Text.pack ("a request's read ended unexpectedly: " <> show other))) []

-- ---------------------------------------------------------------------------
-- Staging and committing requests

-- | Start the staging of a request: an open's preparation, an attach's arbitration, or the
-- gather of the runs a read or a removal reads.
-- | Prepare a request: stage what it needs no read for, or start its read. Answers whether anything
-- was staged, settled or started.
prepareReq ∷ Service → RequestId → IO Bool
prepareReq svc rid = do
  probe svc (PointPreparing rid)
  st <- atomically (readSt svc)
  let withArena req k = maybe (pure False) k (reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st))
      -- a read the line holds back is still to prepare: the owner chooses again
      started aid what = (== GatherStarted) <$> guardedSTM svc (startGather svc (GatherRequest rid) aid what)
  case Map.lookup rid (stateRequests st) of
   Nothing → pure False
   Just req → case reqCmd req of
    COpen _ source exact _ store → not (Map.member rid (stateOpens st)) <$ atomically (beginOpen svc rid source exact store)
    CAttach {} → stage svc rid Nothing (Revision 0) StagedControl
    CAttachFrom {} → stage svc rid Nothing (Revision 0) StagedControl
    -- an outcome the command already decides needs no read: its host is told it is ready, with nothing staged for it
    cmd | isDecided cmd → announce svc rid
    CGrow bytes → withArena req $ \(aid, arena) →
      -- the store's pure proposal against the allowance as it is now: equal is an idempotent success,
      -- smaller is storage_size_not_increased, larger takes the slot when the host is eligible
      case proposeGrowth (arenaStore arena) (toInteger bytes) of
        GrowthNoOp → stageCreator svc rid aid arena (StagedAnswer (AGrown (GrowAnswer aid bytes False)))
        GrowthNotIncreased → True <$ atomically (terminate svc rid (Failed (StorageFailed (FaultSizeNotIncreased (cfgAllowanceBytes (storeConfig (arenaStore arena))) bytes))))
        GrowthInvalid why → True <$ atomically (terminate svc rid (Failed (HostFailure (Text.pack ("an admitted growth became invalid: " <> show why)))))
        GrowthProposed proposal → stageCreator svc rid aid arena (StagedGrowth proposal)
    CRetry → withArena req $ \(aid, arena) → case retryStep st rid arena of
     RetryRelease → stageCreator svc rid aid arena StagedRelease
     RetryWriteProbe writes → stageRetry svc rid aid arena (StagedWriteProbe writes)
     RetrySettle certifiable basis → True <$ finishRetry svc rid certifiable basis
     RetryReread pages certifiable basis → started aid (ReadPages pages certifiable basis)
    CKnowledge tile → maybe (pure False) (\aid → started aid (ReadKnowledge tile)) (reqArena req)
    -- over a function: the read's next step in hand, or, with every chunk it asks for analysed or none to ask for, its pinned read
    CGeneratedKnowledge tile skies _ → withArena req $ \(aid, _) →
      case handNeed st rid req of
        HandWaits → pure False
        -- an analysis is created only in a transaction that finds the service and its parent session open
        HandStep → handStep
        _ → started aid (ReadGeneratedKnowledge tile skies)
    -- an edit's next step in hand: it takes the hand, has its chunk analysed, or settles a failed analysis
    _ | editHandStep st rid req → handStep
    -- a copy's next step in hand, its build in flight: it takes the hand, has a chunk analysed, or settles a failed analysis
    CRegions {} | Map.member (GatherRequest rid) (stateGathers st) → if handNeed st rid req == HandStep then handStep else pure False
    CRegions regions _ → maybe (pure False) (\aid → started aid (ReadRegions regions)) (reqArena req)
    CEdited units regions →
      let prepares = isJust (endpointPrepare (reqEndpoint req))
       in maybe (pure False) (\aid → started aid (ReadEdited prepares (units - fromEnum prepares) regions)) (reqArena req)
    -- a surface over a function first looks at and above its sky level, reading the stored changes there, each read finding the
    -- nearest run below its levels too ('lookAbove'); then it reads the stored changes of its walk's next step, one region's levels,
    -- and below its demand's levels one level at a time. Where the source states air below its lowest level it reads the stored
    -- changes there last, as above its sky level ('lookBelow'). One with no demand and nothing to look at below is answered with no
    -- cell, as the kernel answers it, and reads nothing more
    cmd@(CGeneratedSurface column lo hi _) → withArena req $ \(aid, arena) →
      let (_, top) = surfaceWalk st rid (arenaRevision arena) lo hi
          ranges = [(column, surfaceStepFloor lo top, top)]
          -- a look keeps the nearest run below its levels too
          looks (from, to) = let window = [(column, from, to)] in started aid (ReadSurface window (keepCap window (CSurface column)))
       in case surfaceStand st rid req of
            Just (LooksAbove look) → looks (fromMaybe surfaceProbe look)
            Just (LooksBelow look) → looks look
            _
              | lo >= hi → stage svc rid (Just aid) (arenaRevision arena) (StagedAnswer (ASurface (SurfaceAnswer aid (arenaRevision arena) Nothing)))
              | otherwise → started aid (ReadRuns ranges (keepCap ranges cmd))
    cmd → withArena req $ \(aid, arena) →
      let ranges = commandRanges (surfaceCursor st rid (arenaRevision arena)) cmd
       in started aid ((case cmd of CSurface {} → ReadSurface; _ → ReadRuns) ranges (keepCap ranges cmd))
  where
    -- a step in hand is taken only in a transaction that finds the service and its parent session open. EVERY STEP IN HAND IS DECIDED
    -- AGAIN BY THE CHOICE'S OWN PREDICATES, its host's eligibility asked first: a request takes the hand only while the one rule of
    -- readiness names it ('readyForHand'), and an edit in hand goes on only while 'editHandLost' does not name it; one that lost its
    -- standing since the choice has its hand ended in this transaction, and nothing of it is queued
    handStep = guardedSTM svc . hostFirst svc stepChecks $ \host now _ →
      if not (hostOpen host) || statePhase now /= Running
        then pure False
        else case stepOf now of
          Taking → readyForHand svc host now >>= \ready → if rid `elem` ready then handStepSTM svc rid else pure False
          EditInHand →
            editHandLost host now >>= \case
              Just lost | lost == rid → True <$ endReadHand svc rid
              _ → handStepSTM svc rid
          ReadInHand → handStepSTM svc rid
      where
        stepOf now
          | fmap handRequest (stateReadHand now) /= Just rid = Taking
          | maybe False isEdit (Map.lookup rid (stateRequests now)) = EditInHand
          | otherwise = ReadInHand
        stepChecks host now _ = case stepOf now of
          Taking → void (readyForHand svc host now)
          EditInHand → void (editHandLost host now)
          ReadInHand → pure ()

-- | What a step in hand is: taking the hand, or going on in it as an edit or as a read (a knowledge read or a regional copy).
data HandTake = Taking | EditInHand | ReadInHand

-- | Tell the host of a request whose command decides its outcome ('isDecided') that it is ready. A readiness callback that
-- fails is a provider defect, as for any staged work ('stage').
announce ∷ Service → RequestId → IO Bool
announce svc rid =
  tryNonAsync (atomically tell) >>= \case
    Right told → pure told
    Left failure → failWith svc (ProviderDefect (Text.pack ("readiness callback failed: " <> show failure))) [("request", Text.pack (show rid))]
  where
    tell = do
      st ← readSt svc
      case Map.lookup rid (stateRequests st) of
        Just req | Waiting ← reqPhase req, isDecided (reqCmd req) → do
          modifySt svc (\s → s {stateRequests = Map.insert rid req {reqPhase = Announced} (stateRequests s)})
          endpointReady (reqEndpoint req)
          pure True
        _ → pure False

-- | Publish staged work and tell the host it is ready. Work whose arena has moved
-- on since it was computed is dropped; the owner computes it again. A readiness
-- callback that fails is a provider defect: nothing is staged, the defect is
-- recorded, and the owner ends, settling every request once.
stage ∷ Service → RequestId → Maybe ArenaId → Revision → StagedWork → IO Bool
stage svc rid aid rev work = do
  st <- atomically (readSt svc)
  let knowledge = maybe (Revision 0) (D.authKnowledge . arenaAuthority) (aid >>= \a → Map.lookup a (stateArenas st))
  stageWith svc rid aid rev knowledge Nothing work

-- | Stage a creator command's work (a growth, a retry) with the arena's allowance and growth state
-- as its preparation read them, from the arena as it was then: published only if they still hold,
-- and stale (prepared again) once either moves.
stageCreator ∷ Service → RequestId → ArenaId → Arena → StagedWork → IO Bool
stageCreator svc rid aid arena = stageWith svc rid (Just aid) (arenaRevision arena) (D.authKnowledge (arenaAuthority arena)) (Just (creatorBasisOf arena))

-- | Stage a retry's certifying work (its write probe, its answer) on its certification's basis
-- ('retryBasisOf'): any failure recorded since makes it stale.
stageRetry ∷ Service → RequestId → ArenaId → Arena → StagedWork → IO Bool
stageRetry svc rid aid arena = stageWith svc rid (Just aid) (arenaRevision arena) (D.authKnowledge (arenaAuthority arena)) (Just (retryBasisOf arena))

-- | 'stage' with the knowledge revision the work was read at and, for a creator command, the basis
-- its preparation read.
stageWith ∷ Service → RequestId → Maybe ArenaId → Revision → Revision → Maybe CreatorBasis → StagedWork → IO Bool
stageWith svc rid aid rev knowledge basis work0 =
  tryNonAsync prepare >>= \case
    Left failure →
      failWith svc (ProviderDefect (Text.pack ("settlement preparation failed: " <> show failure))) [("request", Text.pack (show rid))]
    Right settlement → do
      when (isJust settlement) (probe svc (PointPrepared rid))
      -- A REGIONAL SNAPSHOT'S FOOTPRINT IS EVALUATED HERE, before it is staged: the staged read keeps it as one value, which its charge
      -- becomes at settlement, so neither host's record needs the snapshot to settle it
      footprint ← case work of
        StagedAnswer (ARegions (RegionBorrow _ _ snapshot)) → Just <$> evaluate (snapshotFootprint snapshot)
        _ → pure Nothing
      tryNonAsync (atomically (publish' settlement footprint)) >>= \case
        Right staged → pure staged
        Left failure → do
          failWith svc (ProviderDefect (Text.pack ("readiness callback failed: " <> show failure))) [("request", Text.pack (show rid))]
  where
    -- the answer staged, through the test seam on answers ('probeAnswer', the identity in production)
    work = case work0 of
      StagedAnswer answer → StagedAnswer (probeAnswer (serviceProbe svc) answer)
      other → other
    -- AN ANSWER'S SETTLEMENT IS PREPARED HERE, OUTSIDE EVERY TRANSACTION: a host's preparation of the
    -- answer ('endpointPrepare') is evaluated before the answer is staged, so the arbitration's transaction
    -- runs only the prepared settlement and never the host's pure work on the answer. A preparation that
    -- throws is a provider defect, as a readiness callback that throws is. The endpoint is the request's
    -- own and never changes; a request that has ended meanwhile is not staged.
    prepare = case work of
      StagedAnswer answer → do
        st <- atomically (readSt svc)
        pure (Map.lookup rid (stateRequests st) >>= endpointPrepare . reqEndpoint) >>= traverse (\settle → evaluate (settle answer))
      _ → pure Nothing
    publish' settlement footprint = do
        st <- readSt svc
        fmap (fromMaybe False) . forM (Map.lookup rid (stateRequests st)) $ \req → do
          let arena = aid >>= \a → Map.lookup a (stateArenas st)
              fresh = case aid of
                Nothing → True
                -- a regional snapshot is labelled with the version it read: it needs only its arena live
                Just _ | regionalWork' work → isJust arena
                Just _ → maybe False (\x → arenaRevision x == rev && not (storeMoved rid x work) && D.authKnowledge (arenaAuthority x) == knowledge && maybe True (basisFresh x) basis) arena
              pending = case reqPhase req of Done → False; _ → True
              -- a read keeps its answer in its phase, with one form of its delivery, and drops its demand ('ReqPhase'); other work is
              -- kept as it was prepared
              staged = case work of
                StagedAnswer answer | isRead (reqCmd req) → stagedReadReq (stagedReadPhase rev knowledge answer settlement footprint) req
                _ → req {reqPhase = StagedPhase (Staged aid rev basis work settlement)}
          when (fresh && pending) $ do
            modifySt svc (\s → s {stateRequests = Map.insert rid staged (stateRequests s)})
            -- a knowledge read's answer ends its hand: every analysed chunk it held is released. An edit staged again keeps its own.
            unless (isEdit req) (endReadHand svc rid)
            -- A failing readiness callback abandons this transaction: the work stays
            -- unstaged and cannot commit. The caller treats it as a provider defect.
            endpointReady (reqEndpoint req)
          pure (fresh && pending)

-- | Offer staged work to the arbitration.
commitReq ∷ Service → RequestId → IO Bool
commitReq svc rid = do
  probe svc (PointBeforeCommit rid)
  attempt <- tryNonAsync (atomically (commitTx svc rid))
  case attempt of
    Right (CommitOpened a) → do
      safeLog svc (logInfo (serviceLogger svc) terrainComponent "arena opened" [("arena", Text.pack (show a))])
      pure True
    Right (CommitUnchanged rev) → do
      probe svc (PointCommitted rid rev)
      pure True
    Right CommitSettled → pure True
    Right (CommitDefect why) → do
      atomically (terminate svc rid (Failed (HostFailure why)))
      failWith svc (AccountingDefect why) [("request", Text.pack (show rid))]
    Right CommitWaiting → pure False
    Left failure → do
      -- A host callback failed inside the arbitration. Nothing was committed
      -- (the transaction was abandoned); the request ends without a second
      -- call into the host and the defect reaches supervision.
      atomically $ do
        st <- readSt svc
        forM_ (Map.lookup rid (stateRequests st)) (releaseReq svc rid)
      failWith svc (ProviderDefect (Text.pack ("settlement callback failed: " <> show failure))) [("request", Text.pack (show rid))]

-- | What the arbitration did with a request.
data CommitResult
  = -- | an open installed a new arena
    CommitOpened !ArenaId
  | -- | an edit that changes nothing committed, at the revision it found
    CommitUnchanged !Revision
  | -- | any other settlement, successful or failed
    CommitSettled
  | CommitWaiting
  | CommitDefect !Text

-- | The arbitration of a request that publishes no new store root: a read's answer, an open,
-- an attach, and a removal of air (which changes nothing). One transaction decides the commit
-- and the cancellation, the parent session's admission and the arena's closure that race with
-- it; a host callback runs last, so a failure anywhere abandons the whole transaction.
commitTx ∷ Service → RequestId → STM CommitResult
commitTx svc rid = hostFirst svc (\host st _ → void (asked host st)) $ \host st _ →
  -- THE HOST'S CHECKS FIRST ('hostFirst'): the host's callback ran before the state was read, and may have released a lease,
  -- acknowledged a receipt or closed the arena: the commit is decided on the state read after it, and not at all for a request
  -- the callback ended
  asked host st >>= \case
    Just (req, Just offer) → commitStaged svc st rid req offer
    Just (req, Nothing) → settleDecided svc rid req
    Nothing → pure CommitWaiting
  where
    -- the request, when the arbitration would decide something for it and its host is eligible: staged and not waiting, or
    -- announced in a session that admits work
    asked host st = case Map.lookup rid (stateRequests st) of
      Just req
        | Just offer <- offerOf (reqPhase req), not (commitWaits st (hostOpen host) rid req offer) →
            (\eligible → if eligible then Just (req, Just offer) else Nothing) <$> hostEligible host rid req
        | Announced <- reqPhase req, statePhase st == Running, hostOpen host →
            (\eligible → if eligible then Just (req, Nothing) else Nothing) <$> hostEligible host rid req
      _ → pure Nothing

-- | Settle a request whose command decides its outcome ('isDecided'), in the arbitration, as every request settles: a failure
-- ends the request, and a replayed receipt is kept as an untaken result until its holder takes it (nothing was changed, so
-- there is no record in the model to give back). Delivered, the answer is the host's: the untaken record keeps none of it.
settleDecided ∷ Service → RequestId → Req → STM CommitResult
settleDecided svc rid req = case reqCmd req of
  CReplayed op incarnation revision changed → do
    modifySt svc (\s → s {stateRequests = Map.insert rid req {reqCmd = CAnswered, reqPhase = Done, reqModel = False} (stateRequests s)})
    endpointSettle (reqEndpoint req) (Succeeded (AReplaced (ReplaceAnswer op incarnation revision changed)))
    pure CommitSettled
  -- whether some regions were edited, read at the version it pinned: delivered (through the host's prepared settlement when it
  -- prepared one), the answer is the host's, and the record keeps only how many regions it answered for until it is taken
  CEditedRead units delivery → do
    modifySt svc (\s → s {stateRequests = Map.insert rid req {reqCmd = CEditedSettled units, reqPhase = Done} (stateRequests s)})
    case delivery of
      DeliverAnswer answer → endpointSettle (reqEndpoint req) (Succeeded (AEdited answer))
      DeliverPrepared prepared → preparedSettle prepared
    pure CommitSettled
  CConflicted → failed IdentityConflict
  cmd | isOvertaken cmd → failed StaleView
  _ → pure CommitWaiting
  where
    failed failure = do
      terminateWith False svc rid (Failed failure)
      pure CommitSettled

-- | Whether the arbitration of this staged request would wait, its host's eligibility apart. The
-- chooser ('pickRequestWork') and the arbitration ('commitTx') ask this same question, so a commit
-- is chosen only when its arbitration decides something: it settles, fails, or installs.
commitWaits ∷ St → Bool → RequestId → Req → Offer → Bool
commitWaits st open rid req offer
  | statePhase st /= Running || not open = True
  | otherwise = case offer of
      -- a regional snapshot settles with the version it read, whatever has committed since; another read only while it is current
      OfferRead r → case (readRevisions r, reqArena req >>= \aid → Map.lookup aid (stateArenas st)) of
        (Nothing, _) → False
        (Just at, Just arena) → not (readCurrent arena (reqCmd req) at)
        (Just _, Nothing) → True
      OfferWork sg → workWaits st rid req sg

-- | 'commitWaits' of staged work other than a read's answer.
workWaits ∷ St → RequestId → Req → Staged → Bool
workWaits st rid req sg = case (reqCmd req, stagedWork sg) of
  -- a source that failed to intern (its preparation, before it was staged) settles at once; otherwise
  -- the open waits for its preparation, and opens publish in the order their incarnations were allocated
  (COpen {}, StagedOpen prepared)
    | Left _ <- prepared → False
    | otherwise → maybe True (\(aid, _, _, _, _) → not (openOrderAllows st aid)) (openReady st rid)
  (CAttach {}, StagedControl) → False
  (CAttachFrom {}, StagedControl) → False
  -- an edit that changes content takes the slot, while its arena takes any more history; one of air commits here
  (CRemove {}, StagedEdit _) → takesSlot || not fresh
  (CNarrow {}, StagedEdit _) → takesSlot || not fresh
  (CReplace {}, StagedReplacement _ _) → takesSlot || not fresh
  (_, StagedAnswer _) → not fresh
  (CRetry, StagedRetry _) → not fresh
  -- a growth or a release takes the slot
  _ → True
  where
    takesSlot = maybe False (\effect → effect == EditAdvances || takesBuild effect) (stagedEditEffectOf st rid req sg) && not ended
    ended = maybe False (historyEnded . arenaStore) (stagedArena sg >>= \aid → Map.lookup aid (stateArenas st))
    fresh = case stagedArena sg >>= \aid → Map.lookup aid (stateArenas st) of
      Just arena → arenaRevision arena == stagedRevision sg && not (storeMoved rid arena (stagedWork sg)) && creatorFresh arena sg
      Nothing → False

-- | What a request offers the arbitration: prepared work, or a read's staged answer.
data Offer = OfferWork !Staged | OfferRead !StagedRead

-- | What a phase offers the arbitration, if anything is staged in it.
offerOf ∷ ReqPhase → Maybe Offer
offerOf = \case
  StagedPhase sg → Just (OfferWork sg)
  phase → OfferRead <$> stagedReadOf phase

-- | Whether a read staged at these content and knowledge revisions is current on the arena as it is: its content revision holds,
-- and, of a cell's knowledge, its knowledge revision too.
readCurrent ∷ Arena → Cmd → (Revision, Revision) → Bool
readCurrent arena cmd (content, knowledge) =
  arenaRevision arena == content && case cmd of
    CKnowledge {} → D.authKnowledge (arenaAuthority arena) == knowledge
    CGeneratedKnowledge {} → D.authKnowledge (arenaAuthority arena) == knowledge
    _ → True

commitStaged ∷ Service → St → RequestId → Req → Offer → STM CommitResult
commitStaged svc st rid req = \case
  OfferRead r → commitRead svc st rid req r
  OfferWork sg → commitPrepared svc st rid req sg

-- | THE SETTLEMENT OF A STAGED READ: with its one delivery, the answer through the endpoint or the host's prepared settlement, which
-- ran its pure work before it was staged ('stageWith'). A read whose arena has moved past it is not offered: the owner computes it
-- again against the current revision. A regional snapshot settles with the version it read, and in this one transaction its result
-- becomes the service's untaken result and its charge shrinks from the admission's reservation to the footprint its staged read
-- keeps (never less), which it keeps until its release.
commitRead ∷ Service → St → RequestId → Req → StagedRead → STM CommitResult
commitRead svc st rid req r = case (reqCmd req, readRevisions r, readFootprint r) of
  (CRegions _ hid, Nothing, Just footprint) → do
    modifySt svc $ \s →
      s
        { stateRequests = Map.insert rid (settledRead req) (stateRequests s)
        , stateRegional = Map.adjust (\g → g {regionalFootprint = Just footprint}) hid (stateRegional s)
        , stateWork = (stateWork s) {rwRegional = Map.adjust (\(n, _) → (n, footprint)) hid (rwRegional (stateWork s))}
        }
    markFreed svc
    settle
    pure CommitSettled
  (cmd, Just at, _)
    | Just arena ← reqArena req >>= \aid → Map.lookup aid (stateArenas st)
    , readCurrent arena cmd at → do
        modifySt svc (\s → s {stateRequests = Map.insert rid (settledRead req) (stateRequests s)})
        settle
        pure CommitSettled
  _ → pure CommitWaiting
  where
    settle = either preparedSettle (endpointSettle (reqEndpoint req) . Succeeded) (readDelivery r)

-- | The arbitration of staged work other than a read's answer.
commitPrepared ∷ Service → St → RequestId → Req → Staged → STM CommitResult
commitPrepared svc st rid req sg = case (reqCmd req, stagedWork sg) of
  (COpen name source _ cid _, StagedOpen prepared) → commitOpen name source cid prepared
  (CAttach name cid, StagedControl) → commitAttach name cid
  (CAttachFrom source cid, StagedControl) → commitAttachFrom source cid
  -- AN EDIT IS DISPATCHED ON ITS EFFECT, the same 'editEffect' the staged-effect query answers: one that advances the revision takes the
  -- slot (the storage writer), step by step for one whose closure the store must build first; one the commit will settle stale (its
  -- precondition is past, or an observed cell is not the cell now) settles here, in the host-granted arbitration, and never reaches
  -- storage; one that changes nothing commits unchanged
  (CRemove {}, StagedEdit _) → commitEdit
  (CNarrow {}, StagedEdit _) → commitEdit
  (CReplace {}, StagedReplacement _ _) → commitEdit
  (_, StagedAnswer answer) → withFresh $ \_ _ → do
    modifySt svc (\s → s {stateRequests = Map.insert rid (settledRead req) (stateRequests s)})
    settleAnswer answer
    pure CommitSettled
  (CRetry, StagedRetry certified) → withFresh (commitRetry certified)
  _ → pure CommitWaiting
  where
    ep = reqEndpoint req
    tag = serviceTag svc
    -- AN ANSWER'S SETTLEMENT, IF ITS HOST PREPARES ONE, WAS PREPARED BEFORE IT WAS STAGED ('stageWith'): the
    -- host's pure work on the answer is done, and the arbitration runs only the prepared transaction
    settleAnswer answer = maybe (endpointSettle ep (Succeeded answer)) preparedSettle (stagedSettlement sg)
    -- Staged work for a superseded revision is not offered: the owner computes
    -- it again against the current one.
    withFresh k = case stagedArena sg >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st) of
      Just (aid, arena) | arenaRevision arena == stagedRevision sg, not (storeMoved rid arena (stagedWork sg)), creatorFresh arena sg → k aid arena
      _ → pure CommitWaiting
    -- the palette was interned and evaluated before the open was staged ('preparePalette'): installed here
    commitOpen name source cid prepared = case (openReady st rid, prepared) of
      (_, Left why) → settleFailure (SourceFailure (Text.pack (show why)))
      (Nothing, _) → pure CommitWaiting
      (Just (aid, env, shared, backing, store), Right palette)
        | not (openOrderAllows st aid) → pure CommitWaiting
        | stateNextLease st == maxBound → settleFailure (HostFailure "identities exhausted")
        | otherwise → do
            let lid = stateNextLease st
            applyEvent svc ((case siExactCorners (storeIdentity store) of AcceptExactCorners → R.OpenExactArena; RefuseExactCorners → R.OpenArena) aid (arenaRevisionOf store)) >>= \case
              Left refusal → pure (CommitDefect (Text.pack ("open refused: " <> show refusal)))
              Right _ → do
                let arena =
                      Arena
                        { arenaName = name
                        , arenaGround = source
                        , arenaPalette = palette
                        , arenaResident = emptyResident
                        , arenaShrunk = Map.empty
                        , arenaStore = store
                        , arenaBacking = backing
                        , arenaEnv = env
                        , arenaShared = shared
                        , arenaFaults = Map.empty
                        , arenaGeneration = 0
                        , arenaCreator = cid
                        , arenaLeases = Set.singleton lid
                        , arenaReceipts = emptyReceiptTable
                        , arenaClosure = Nothing
                        , arenaPassed = Set.empty
                        }
                modifySt svc $ \s →
                  s
                    { stateNextLease = lid + 1
                    , stateArenas = Map.insert aid arena (stateArenas s)
                    , stateLeases = Map.insert lid (LeaseRec cid aid True True) (stateLeases s)
                    , stateClients = Map.adjust (\c → c {clientLeases = Set.insert lid (clientLeases c)}) cid (stateClients s)
                    , stateNames = Map.insert name (ClaimLive aid) (stateNames s)
                    , stateRequests = Map.delete rid (stateRequests s)
                    , stateOpens = Map.delete rid (stateOpens s)
                    }
                endpointSettle ep (Succeeded (AOpened (ArenaLease tag lid)))
                pure (CommitOpened aid)
    arenaRevisionOf store = D.authContent (D.hAuthority (storeHeader store))
    commitAttach name cid = case Map.lookup name (stateNames st) of
      Just (ClaimLive aid)
        | Just arena <- Map.lookup aid (stateArenas st)
        , Map.member cid (stateClients st)
        , stateNextLease st /= maxBound → do
            let lid = stateNextLease st
            modifySt svc $ \s →
              s
                { stateNextLease = lid + 1
                , stateLeases = Map.insert lid (LeaseRec cid aid (arenaCreator arena == cid) True) (stateLeases s)
                , stateClients = Map.adjust (\c → c {clientLeases = Set.insert lid (clientLeases c)}) cid (stateClients s)
                , stateArenas = Map.adjust (\a → a {arenaLeases = Set.insert lid (arenaLeases a)}) aid (stateArenas s)
                , stateRequests = Map.delete rid (stateRequests s)
                }
            endpointSettle ep (Succeeded (AAttached (ArenaLease tag lid)))
            pure CommitSettled
      -- A pending open is not visible until it has settled, and an absent name is absent.
      _ → settleFailure NotFound
    -- The destination lease is issued only while the source is still a live owner lease of a live arena (an expired grant is not_found),
    -- and is never an owner lease, whoever asks: releasing it ends its client's interest only.
    commitAttachFrom source cid = case Map.lookup source (stateLeases st) of
      Just ls
        | leaseLive ls
        , leaseOwner ls
        , Map.member (leaseArena ls) (stateArenas st)
        , Map.member cid (stateClients st)
        , stateNextLease st /= maxBound → do
            let lid = stateNextLease st
                aid = leaseArena ls
            modifySt svc $ \s →
              s
                { stateNextLease = lid + 1
                , stateLeases = Map.insert lid (LeaseRec cid aid False True) (stateLeases s)
                , stateClients = Map.adjust (\c → c {clientLeases = Set.insert lid (clientLeases c)}) cid (stateClients s)
                , stateArenas = Map.adjust (\a → a {arenaLeases = Set.insert lid (arenaLeases a)}) aid (stateArenas s)
                , stateRequests = Map.delete rid (stateRequests s)
                }
            endpointSettle ep (Succeeded (AAttached (ArenaLease tag lid)))
            pure CommitSettled
      _ → settleFailure NotFound
    settleFailure failure = do
      terminateWith False svc rid (Failed failure)
      pure CommitSettled
    commitEdit = withFresh $ \aid arena → case editEffect (reqCmd req) (stagedWork sg) aid arena of
      Just EditStale → settleFailure StaleView
      Just EditUnchanged → commitAir aid arena
      -- no transaction of the arena can publish again, the maintenance this one may wait for included: it settles as its own plan
      -- would be refused, and waits for nothing
      Just _ | historyEnded (arenaStore arena) → settleFailure (Superseded "the arena's revisions are exhausted")
      Just EditAdvances → pure CommitWaiting
      -- the store's build, of its closure or of three cells, takes the slot, step by step
      Just EditSeals → pure CommitWaiting
      Just EditBuilds → pure CommitWaiting
      Nothing → pure CommitWaiting
    -- An edit that changes nothing (removing air, a replacement whose cells are already final) writes no history, no
    -- obligation and no revision; the reservations return and the result is kept until it is taken.
    commitAir aid arena = do
         -- the table as it stands now: the host's eligibility callback ran earlier in this transaction and may have acknowledged
         -- another operation, which a settlement of the table read before it would put back
         current ← readSt svc
         case settledReceipt (maybe (arenaReceipts arena) arenaReceipts (Map.lookup aid (stateArenas current))) of
          Left why → pure (CommitDefect why)
          Right table → do
            withdrawRecord svc rid req
            -- an unchanged success commits its receipt in this same transaction, with the revision it found
            modifySt svc $ \s →
              s
                { stateRequests = Map.insert rid (settledEdit req) (stateRequests s)
                , stateArenas = maybe (stateArenas s) (\t → Map.adjust (\a → a {arenaReceipts = t}) aid (stateArenas s)) table
                }
            endpointSettle ep . Succeeded $ case (reqCmd req, reqReceipt req) of
              (CReplace {}, Just op) → AReplaced (ReplaceAnswer op aid (arenaRevision arena) False)
              _ → ARemoved (RemoveAnswer aid (arenaRevision arena) False)
            pure (CommitUnchanged (arenaRevision arena))
      where
        settledReceipt held = case reqReceipt req of
          Nothing → Right (Just held)
          Just claim → case settleSlot rid claim (EditReceipt aid (arenaRevision arena) False) held of
            Nothing → Left "an unchanged edit's receipt slot is not its reservation"
            Just table → Right (Just table)
    -- RECOVERY IS DECIDED LIKE PUBLICATION: the conditions the probe certified, and the capacity pause
    -- when the supported next transaction fits beside the protected reserve, are cleared HERE, in the
    -- arbitration that settles the retry (its host eligible, its basis and every fault's generation
    -- unchanged since the probe started); a failing settlement abandons the clearing with it
    commitRetry certified aid arena = do
      let store = arenaStore arena
          fits = availablePages (storeConfig store) Ordinary (storeRoots store) >= fromIntegral maxClaimPages
          cleared = [c | c ← conditions store, c `elem` certified || (c == CondCapacity && fits)]
          store' = foldr clearCondition store cleared
      sameCommittedSTM aid st store'
      modifySt svc $ \x →
        x
          { -- only the store and the faults, onto the arena as it stands: the host's eligibility callback ran in this transaction
            stateArenas = Map.adjust (\a → a {arenaStore = store', arenaFaults = foldr Map.delete (arenaFaults a) cleared}) aid (stateArenas x)
          , stateRequests = Map.insert rid req {reqPhase = Done} (stateRequests x)
          }
      when (not (null cleared)) (markFreed svc)
      let untilClosed = [c | c ← conditions store', Just r ← [Map.lookup c (arenaFaults arena)], faultIncomplete r]
      endpointSettle ep (Succeeded (ARetried (RetryAnswer aid cleared (conditions store') untilClosed)))
      pure CommitSettled

-- | Retry what waits for capacity: pending camera demand, then requests that
-- are waiting to be admitted again, in admission order.
retryPass ∷ Service → IO ()
retryPass svc = atomically $ do
  modifySt svc (\st → st {stateFreed = False})
  void (applyEvent svc R.Service)
  modifySt svc (\st → st {stateDispatchIdle = False})
  st <- readSt svc
  -- each request that waits for room in admission order, a regional copy's ask for a part's chunks among them
  forM_ (sortOn (reqSeq . snd) (Map.toList (stateRequests st))) $ \(rid, req) →
    if copyAskWaits req then askCopyAgainSTM svc rid else when (needsResubmit req) (readmitSTM svc rid)

-- ---------------------------------------------------------------------------
-- The slot

-- | One step of the slot's transaction, and what follows from where it stopped.
slotStep ∷ Service → IO ()
slotStep svc =
  stepSlot svc >>= \case
    SlotGoesOn → pure ()
    SlotEligible task tid plan → publishSlot svc task tid plan
    SlotOver task done → slotOver svc task done
    SlotGrowthReady task prepared → publishGrowth svc task prepared
    SlotGrowthOver task over → growthOver svc task over
    SlotWriteProbeOver task result → writeProbeOver svc task result

-- | Every page of the slot's transaction is written: prepare the decision outside any
-- transaction, force it, and make it.
publishSlot ∷ Service → SlotTask → TxnId → Plan → IO ()
publishSlot svc task tid plan = do
  st <- atomically (readSt svc)
  let aid = slotArena task
  case Map.lookup aid (stateArenas st) of
    -- the arena closed: the next step cancels the run
    Nothing → pure ()
    Just arena → do
      for <- case slotWork task of
        SlotDiscovery → pure (Just ForBatch)
        SlotReclaim → pure (Just ForBatch)
        SlotRoom → pure (Just ForBatch)
        SlotAbandon → pure (Just ForBatch)
        SlotGrowth _ → failWith svc (OwnerDefect "a growth reached a store transaction's publication") []
        SlotRelease _ → failWith svc (OwnerDefect "a release reached a store transaction's publication") []
        SlotWriteProbe _ → failWith svc (OwnerDefect "a write probe reached a store transaction's publication") []
        SlotRemoval rid → case Map.lookup rid (stateRequests st) of
          Just req
            | Just (precondition, cells, settled) <- editOf st req
            , StagedPhase sg <- reqPhase req
            , Just effect <- stagedEditEffectOf st rid req sg →
              if not (effTerrain (plEffects plan))
                then
                  if takesBuild effect
                    -- a step of the store's build, of a closure or of three cells: records no reader sees
                    then pure (Just (ForPrivate rid))
                    else failWith svc (OwnerDefect "an edit staged as a change planned no change of terrain") []
                else do
                  let newContent = D.authContent (effAuthority (plEffects plan))
                      regions = Set.toList (Set.fromList [fst (decomposeTile tile) | (tile, _) <- cells])
                      -- the cells are patched in one at a time; each region's accounted bytes before and after are summed
                      patch (palette, resident, sizes) (tile, left) = do
                        (palette', resident', was, now) <- rebuildCell palette resident tile left
                        Right (palette', resident', Map.insertWith (\(a, b) (c, d) -> (a + c, b + d)) (fst (decomposeTile tile)) (was, now) sizes)
                  rebuilt <- evaluate (foldM patch (arenaPalette arena, arenaResident arena, Map.empty) cells)
                  case (rebuilt, traverse (\region -> (,) region <$> regionGenerationOf st aid region) regions) of
                    (Right (palette, resident, sizes), Just generations) → do
                      _ <- evaluate palette
                      _ <- evaluate resident
                      edited <- forM generations $ \(region, g) -> do
                        let (was, now) = Map.findWithDefault (0, 0) region sizes
                            (growth, shrunk) = chargeEdit (Map.findWithDefault 0 region (arenaShrunk arena)) was now
                        charged <- evaluate growth
                        credit <- evaluate shrunk
                        pure (EditedRegion region g charged credit)
                      pure (Just (ForEdit rid precondition (settled newContent) edited palette resident))
                    (Left why, _) → failWith svc (OwnerDefect (Text.pack ("an edited cell's segment could not be rebuilt: " <> why))) []
                    (_, Nothing) → failWith svc (OwnerDefect "an edit's region is not resident at its decision") []
          -- the request ended: the next step cancels the run
          _ → pure Nothing
      forM_ for $ \decisionFor →
        case prepareDecision aid (arenaStore arena) tid plan decisionFor of
          Left why → failWith svc (OwnerDefect why) []
          Right decision → do
            _ <- evaluate (decNext decision)
            let switching = case decisionFor of
                  ForPrivate _ → Nothing
                  _ → removalOf (slotWork task)
            forM_ switching (probe svc . PointBeforeCommit)
            verdict <- tryNonAsync (atomically (decide svc (slotCredit task) decision))
            case verdict of
              Right (Committed authority) → do
                forM_ switching $ \rid → probe svc (PointCommitted rid (D.authContent authority))
                when (slotWork task == SlotDiscovery) (probe svc (PointDiscoveryCommitted (slotArena task)))
              Right Checkpointed → forM_ (removalOf (slotWork task)) $ \rid → probe svc (PointCheckpointed rid (slotArena task))
              Right LostToEnd → pure ()
              Right NotEligible → yieldSlot Nothing
              Right PausedFirst → yieldSlot Nothing
              Right StagingMoved → yieldSlot (removalOf (slotWork task))
              Left failure → do
                -- a host callback failed inside the decision, or the model refused an event the
                -- checks admitted: nothing was written, and the defect reaches supervision
                forM_ (removalOf (slotWork task)) $ \rid → atomically $ do
                  s <- readSt svc
                  forM_ (Map.lookup rid (stateRequests s)) (releaseReq svc rid)
                failWith svc (ProviderDefect (Text.pack ("the publication decision failed: " <> show failure))) []
  where
    -- the precondition, the cells an edit leaves and the answer at the revision it commits, of a whole-cell removal, a
    -- narrowing or a replacement
    editOf st req = case reqCmd req of
      CRemove tile precondition → Just (precondition, [(tile, Air)], \rev → ARemoved (RemoveAnswer (slotArena task) rev True))
      CNarrow tile observed target precondition →
        (\left → (precondition, [(tile, left)], \rev → ANarrowed (RemoveAnswer (slotArena task) rev True)))
          <$> (Map.lookup (slotArena task) (stateArenas st) >>= \arena → observedBy (arenaPalette arena) observed >>= \expected → narrowedCell expected target)
      CReplace request →
        (\op arena → (Just (replacePrecondition request), [(replaceTile e, replaceFinal e) | e <- requestedCells arena request], \rev → AReplaced (ReplaceAnswer op (slotArena task) rev True)))
          <$> reqReceipt req <*> Map.lookup (slotArena task) (stateArenas st)
      _ → Nothing
    removalOf = \case
      SlotRemoval rid → Just rid
      SlotGrowth rid → Just rid
      SlotRelease rid → Just rid
      SlotWriteProbe _ → Nothing
      SlotDiscovery → Nothing
      SlotReclaim → Nothing
      SlotRoom → Nothing
      SlotAbandon → Nothing
    -- the holder gives the slot up: its transaction is aborted with no write by the next steps,
    -- and a request whose staging moved is staged again
    yieldSlot restage = atomically $ do
      modifySt svc (\s → s {stateSlot = fmap (\t → t {slotYield = True}) (stateSlot s)})
      forM_ restage $ \rid → modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)})
    regionGenerationOf st aid region =
      case [R.regionGeneration r | r ← R.modelRegions (stateModel st), R.regionArena r == aid, R.regionCoord r == region] of
        g : _ → Just g
        [] → Nothing

-- | The slot's transaction ended without publishing (its slot and credits are already
-- released): what that means for its work.
slotOver ∷ Service → SlotTask → Done → IO ()
slotOver svc task done = do
  let aid = slotArena task
      -- at what the plan was given, never at the store's state now: a reader's release while the plan ran
      -- is a change it did not see, and the work is offered again
      markIdle = atomically $ modifySt svc $ \s →
        if Map.member aid (stateArenas s)
          then s {stateInternalIdle = Map.insert (aid, slotWork task) (slotBasis task) (stateInternalIdle s)}
          else s
      needsMaintenance = atomically (modifySt svc (\s → s {stateNeedsMaintenance = Set.insert aid (stateNeedsMaintenance s)}))
      setAside work = atomically $ modifySt svc $ \s →
        let onRecord record = record {faultSetAside = work : filter (/= work) (faultSetAside record)}
         in s {stateArenas = Map.adjust (\a → a {arenaFaults = Map.adjust onRecord CondIo (arenaFaults a)}) aid (stateArenas s)}
  -- a reveal chain's plan, as its grant recorded: what its result means is the chain's even once the arena is gone
  let chain = slotChain task
  retired <- atomically $ do
    -- the analyses a chain's plan held until now go, if no piece owns them
    when chain (dropOrphanAnalyses svc)
    isNothing . Map.lookup aid . stateArenas <$> readSt svc
  case (slotWork task, done) of
    (SlotWriteProbe _, _) → failWith svc (OwnerDefect "a write probe reached a store transaction's end") []
    -- A CHAIN'S PLAN OF AN ARENA THAT RETIRED WHILE IT RAN (its last lease released between the plan's step and here): its
    -- result is the chain's, and goes with it. Its slot and credits are already released, its analyses dropped above, and its
    -- chain and piece ended with the arena. A recipe discovery's result is handled as it always was.
    (SlotDiscovery, _) | chain, retired → pure ()
    -- A PLAN OF A FUNCTION ARENA'S REVEAL CHAIN that did not publish: what it means is the chain's, applied only to the piece that
    -- started it while that piece is in hand and not ended, checked in the transaction that applies it, with the cause of a
    -- refusal recorded as any transaction's (a pause, pressure, maintenance first) in that same transaction. A result for a piece
    -- that has ended is dropped whole, a defect of the store's transaction included; a current one's defect ends the owner.
    (SlotDiscovery, _) | chain → do
      let recordCause = case done of
            MaintenanceFirst → markMaintenance
            Aborted (HandlePause condition fault) → pauseArena svc aid condition fault
            Aborted (HandleRetryLater _) → notePressure svc
            Aborted (HandleWaitReclaim _ _) → markMaintenance
            Aborted HandleExhausted → modifySt svc $ \s → case Map.lookup aid (stateArenas s) of
              Just arena → s {stateInternalIdle = foldr (\k → Map.insert (aid, k) (storeVersion (arenaStore arena), oldestPin (arenaStore arena))) (stateInternalIdle s) [SlotDiscovery, SlotReclaim, SlotRoom, SlotAbandon]}
              Nothing → s
            -- the others record nothing for work that is not a removal
            _ → pure ()
          markMaintenance = modifySt svc (\s → s {stateNeedsMaintenance = Set.insert aid (stateNeedsMaintenance s)})
      atomically (chainSlotOver svc aid (slotBasis task) recordCause done) >>= either (\why → failWith svc (OwnerDefect why) [("arena", Text.pack (show aid))]) pure
    -- A STEP OF THREE CELLS' BUILD THAT WAS GIVEN NO GROUND AND NAMED A CHUNK ITS REQUEST ASKED FOR: the build stays as it is, and its
    -- request waits for the hand, to have the step planned again in a fresh driver with every chunk it asked for ('editGroundOf'). Nothing
    -- where the request has ended or its build is gone.
    (SlotRemoval rid, NeedsChunk region)
      | region `elem` slotUngrounded task →
          atomically . modifySt svc $ \s →
            s {stateArenas = Map.adjust (\a → if ownsBuild rid a then a {arenaClosure = fmap (\c → c {closureGround = True}) (arenaClosure a)} else a) aid (stateArenas s)}
    -- ANY OTHER EDIT'S PLAN THAT NAMED A CHUNK it was not given (over a function arena; a recipe's names none) is the service's defect:
    -- the edit settles with it, nothing is published, and the defect is recorded
    (SlotRemoval rid, NeedsChunk region) → do
          let why = Text.pack ("an edit's plan named a chunk it was not given: " <> show region)
          atomically (terminate svc rid (Failed (HostFailure why)))
          failWith svc (OwnerDefect why) [("request", Text.pack (show rid))]
    -- a plan that is not a chain's, which reads a recipe's arena, suspended on a chunk: the defect it always was, handled as any
    -- aborted run's
    (_, NeedsChunk region) → aborted aid (slotWork task) (Txn.unsuppliedDefect region)
    (_, Drained) → pure ()
    (_, Remake) → pure ()
    (_, MaintenanceFirst) → needsMaintenance
    -- internal work that does not fit stays pending, offered again when the committed version moves
    (SlotDiscovery, Aborted HandleCapacity {}) → markIdle
    (SlotReclaim, Aborted HandleCapacity {}) → markIdle
    -- a fold stages no discovery, whose limits alone answer so: were it idle for this, the request it makes room for would wait for nothing
    (SlotRoom, Aborted HandleCapacity {}) → failWith svc (OwnerDefect "maintenance three cells wait for met a discovery limit") [("arena", Text.pack (show aid))]
    (SlotAbandon, Aborted HandleCapacity {}) → markIdle
    -- internal work stays permitted under the I/O pause its own failure brings: it is set aside on that pause's record
    -- ('faultSetAside'), never run again against the same fault
    (work, Aborted handling@(HandlePause CondIo _))
      | isNothing (removalOf work) → aborted aid work handling >> setAside work
    (_, Aborted handling) → aborted aid (slotWork task) handling
    (SlotRemoval rid, NothingToDo) →
      -- the store says there is nothing to plan (the cell is air, or the build ended): the edit is staged again from
      -- what the store holds now
      atomically (modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)}))
    (SlotRemoval _, ReaderBlocks _ _) → failWith svc (OwnerDefect "a removal's plan waited for a reader") []
    (SlotGrowth _, _) → failWith svc (OwnerDefect "a growth reached a store transaction") []
    (SlotRelease _, _) → failWith svc (OwnerDefect "a release reached a store transaction") []
    (SlotDiscovery, NothingToDo) → markIdle
    (SlotDiscovery, ReaderBlocks _ _) → markIdle
    -- ending a build plans only its header: no live build is nothing to do, and no reader is waited for
    (SlotAbandon, NothingToDo) → markIdle
    (SlotAbandon, ReaderBlocks _ _) → failWith svc (OwnerDefect "the end of a build waited for a reader") []
    -- maintenance another transaction needs first, with nothing to do, is an INCONSISTENCY, never a wait.
    -- 'MaintenanceFirst' comes only from the protocol's NeedMaintenance (an ordinary plan whose loose list
    -- would pass looseCap at the smallest unit), 'HandleWaitReclaim' only from RetirementBacklog (an
    -- ordinary plan whose retired pages would pass maxRetiredPages), and a commit marks the arena only
    -- when it leaves more boundary changes held than the next edit needs room beside; while the arena is
    -- marked nothing else of it takes the slot, so only its own maintenance can lower any of the figures,
    -- and maintenance then folds the changes or drains a loose list past its soft cap first, or meets a
    -- non-empty retirement tree, whose oldest entry it reclaims or finds held by a reader (ReaderBlocks).
    -- NothingToDo needs no retirement entry, a loose list within its soft cap and room for an edit's
    -- changes: the contradiction of what marked the arena.
    (SlotReclaim, NothingToDo) → do
      marked <- Set.member aid . stateNeedsMaintenance <$> atomically (readSt svc)
      if marked
        then failWith svc (OwnerDefect "maintenance another transaction needs first had nothing to do") [("arena", Text.pack (show aid))]
        else markIdle
    (SlotReclaim, ReaderBlocks _ _) → markIdle
    -- it is granted only while the store is not ready for three cells, which something of the store's own keeps so: nothing to do about
    -- it is the same contradiction
    (SlotRoom, NothingToDo) → failWith svc (OwnerDefect "maintenance three cells wait for had nothing to do") [("arena", Text.pack (show aid))]
    (SlotRoom, ReaderBlocks _ _) → markIdle
  where
    aborted aid work = \case
      HandlePause condition fault → atomically (pauseArena svc aid condition fault)
      HandlePausedFor condition → atomically $ do
        s <- readSt svc
        forM_ (removalOf work) $ \rid →
          forM_ (Map.lookup aid (stateArenas s) >>= Map.lookup condition . arenaFaults) $ \record →
            terminate svc rid (Failed (StorageFailed (faultOf record)))
      HandleDomain fault → atomically (forM_ (removalOf work) $ \rid → terminate svc rid (Failed (StorageFailed fault)))
      -- temporary pressure: the transaction ended with no write; its work keeps its place (a removal
      -- stays staged and eligible) and is granted again only once the storage service's capacity has
      -- changed, never at once
      HandleRetryLater _ → atomically (notePressure svc)
      HandleReplan → pure ()
      HandleWaitReclaim _ _ → atomically (modifySt svc (\s → s {stateNeedsMaintenance = Set.insert aid (stateNeedsMaintenance s)}))
      HandleClosing → pure ()
      -- the edit does not fit what the arena can hold pending: it alone settles, with nothing written (internal work
      -- refused so stays pending, above). Its grant counts toward internal work's turn, so edits queued behind it cannot
      -- keep the discovery that makes room from the writer
      HandleCapacity capacity →
        forM_ (removalOf work) $ \rid → atomically $ do
          modifySt svc (\s → s {stateExplicitRun = stateExplicitRun s + 1})
          terminate svc rid (Failed (AtCapacity capacity))
      -- a revision or the store's version would wrap: the arena takes no further history. A removal
      -- that passed admission settles as superseded; internal work of the arena stops (it is offered
      -- again only when the committed version moves, which it can no longer do)
      HandleExhausted → case removalOf work of
        Just rid → atomically (terminate svc rid (Failed (Superseded "the arena's revisions are exhausted")))
        Nothing → atomically $ modifySt svc $ \s → case Map.lookup aid (stateArenas s) of
          Just arena → s {stateInternalIdle = foldr (\k → Map.insert (aid, k) (storeVersion (arenaStore arena), oldestPin (arenaStore arena))) (stateInternalIdle s) [SlotDiscovery, SlotReclaim, SlotRoom, SlotAbandon]}
          Nothing → s
      HandleSerialize → failWith svc (OwnerDefect "the slot's transaction was refused for another transaction") []
      HandleDefect why → failWith svc (OwnerDefect why) []
    removalOf = \case
      SlotRemoval rid → Just rid
      SlotGrowth rid → Just rid
      SlotRelease rid → Just rid
      SlotDiscovery → Nothing
      SlotReclaim → Nothing
      SlotRoom → Nothing
      SlotAbandon → Nothing
      SlotWriteProbe _ → Nothing

-- | A retry's write probe ended (its transaction abandoned, its slot and credits released). Its result
-- is kept for the retry against the basis the retry was staged on, and the retry is prepared again;
-- the probe's own failure is classified as any transaction's (temporary pressure waits for capacity, a
-- defect reaches supervision, a closure ends it, a failure of another cause is recorded as its pause).
writeProbeOver ∷ Service → SlotTask → WriteProbe.WriteResult → IO ()
writeProbeOver svc task result = case slotWork task of
  SlotWriteProbe rid → do
    let aid = slotArena task
        again = modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)})
    case result of
      WriteProbe.WriteRefused handling → case handling of
        HandleRetryLater _ → atomically (notePressure svc >> again)
        HandleDefect why → failWith svc (OwnerDefect why) []
        HandleClosing → pure ()
        HandlePause condition fault → atomically (pauseArena svc aid condition fault >> again)
        HandleDomain fault → atomically (terminate svc rid (Failed (StorageFailed fault)))
        other → failWith svc (OwnerDefect (Text.pack ("a write probe ended " <> show other))) []
      _ → atomically $ do
        s <- readSt svc
        forM_ (Map.lookup rid (stateRequests s)) $ \req → case reqPhase req of
          StagedPhase sg
            | Just basis <- stagedBasis sg →
                modifySt svc (\x → x {stateWriteProbed = Map.insert rid (basis, result == WriteProbe.WriteCertified) (stateWriteProbed x)})
          _ → pure ()
        again
  _ → failWith svc (OwnerDefect "a write probe ended in a slot that was not a write probe's") []

-- | A growth obtained its extra: the decision commits the store's cap, the backend's cap and the
-- creator's answer in one transaction, or finds the request ended or no longer eligible (the
-- extra is then given back by the next steps).
publishGrowth ∷ Service → SlotTask → PreparedGrowth → IO ()
publishGrowth svc task prepared = do
  st <- atomically (readSt svc)
  forM_ ((,) <$> growthRequest (slotWork task) <*> Map.lookup (slotArena task) (stateArenas st)) $ \(rid, arena) →
    case prepareGrowthDecision (slotArena task) (arenaStore arena) rid prepared of
      Left why → failWith svc (OwnerDefect why) []
      Right decision → do
        _ <- evaluate (decNext decision)
        forM_ (growthRequest (slotWork task)) (probe svc . PointBeforeCommit)
        tryNonAsync (atomically (decide svc Nothing decision)) >>= \case
          Right (Committed _) → pure ()
          Right Checkpointed → failWith svc (OwnerDefect "a growth's decision answered as a build step's") []
          Right LostToEnd → pure ()
          Right NotEligible → yield
          Right StagingMoved → yield
          -- a growth publishes while its arena is paused (it is how capacity is cleared)
          Right PausedFirst → failWith svc (OwnerDefect "a growth's decision answered that its arena is paused") []
          Left failure → do
            atomically $ do
              s <- readSt svc
              forM_ (Map.lookup rid (stateRequests s)) (releaseReq svc rid)
            failWith svc (ProviderDefect (Text.pack ("the publication decision failed: " <> show failure))) []
  where
    growthRequest = \case
      SlotGrowth rid → Just rid
      SlotRelease rid → Just rid
      _ → Nothing
    yield = atomically (modifySt svc (\s → s {stateSlot = fmap (\t → t {slotYield = True}) (stateSlot s)}))

-- | A growth ended without being committed (its slot is already released): its request settles
-- with the failure, or contends again when the owner gave it up for its host's eligibility.
growthOver ∷ Service → SlotTask → Growth.GrowthEnd → IO ()
growthOver svc task over = probe svc (PointGrowthEnded (slotArena task)) >> case slotWork task of
  SlotGrowth rid → case over of
    Growth.GrowthFailedWith handling → case handling of
      HandleDomain fault → atomically (terminate svc rid (Failed (StorageFailed fault)))
      HandleReplan → atomically (modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)}))
      -- temporary pressure: the growth keeps its place (prepared again) once the storage service's
      -- capacity has changed
      HandleRetryLater _ → atomically (notePressure svc >> modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)}))
      HandleClosing → pure ()
      HandleDefect why → failWith svc (OwnerDefect why) []
      other → failWith svc (OwnerDefect (Text.pack ("a growth ended unexpectedly: " <> show other))) []
    Growth.GrowthWithdrawn → pure ()
    Growth.GrowthLeftPending _ → pure ()
    Growth.GrowthPendingReleased → failWith svc (OwnerDefect "a growth ended as a release-only run") []
  -- a retry's release: released, the retry goes on (prepared again); failed, the retry settles with the
  -- failure and the extra stays pending, charged and visible
  SlotRelease rid → case over of
    Growth.GrowthPendingReleased → atomically (modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)}))
    Growth.GrowthFailedWith handling → case handling of
      HandleDomain fault → atomically (terminate svc rid (Failed (StorageFailed fault)))
      -- temporary pressure: the retry keeps its place (prepared again, so it releases again) once the
      -- storage service's capacity has changed
      HandleRetryLater _ → atomically (notePressure svc >> modifySt svc (\s → s {stateRequests = Map.adjust (\q → q {reqPhase = Waiting}) rid (stateRequests s)}))
      HandleClosing → pure ()
      HandleDefect why → failWith svc (OwnerDefect why) []
      other → failWith svc (OwnerDefect (Text.pack ("a pending release ended unexpectedly: " <> show other))) []
    Growth.GrowthWithdrawn → pure ()
    Growth.GrowthLeftPending _ → pure ()
  _ → failWith svc (OwnerDefect "a growth ended in a slot that was not a growth's") []

-- | Finish an explicit retry's preparation: stage the conditions its probe certified gone. NOTHING IS
-- CLEARED HERE: recovery is decided like publication, by the retry's arbitration ('commitRetry'), in
-- the transaction that settles it. Never re-runs a failed edit.
--
-- The proposal stands on the allowance, the growth state and every recorded fault's generation the
-- retry's preparation read. A result that arrives while the slot runs a growth or release of the
-- arena, or after any of them moved, is dropped: the request is still waiting, and it is prepared
-- again (after that run, against what is recorded then).
finishRetry ∷ Service → RequestId → [Condition] → CreatorBasis → IO ()
finishRetry svc rid certified basis = do
  current <- atomically $ do
    s <- readSt svc
    pure $ case Map.lookup rid (stateRequests s) >>= reqArena >>= \aid → (,) aid <$> Map.lookup aid (stateArenas s) of
      Just (aid, arena) | not (growthInSlot s aid), basisFresh arena basis → Just (aid, arena)
      _ → Nothing
  atomically (modifySt svc (\s → s {stateWriteProbed = Map.delete rid (stateWriteProbed s)}))
  forM_ current $ \(aid, arena) → stageRetry svc rid aid arena (StagedRetry certified)

-- | Whether the slot runs a growth or a pending extra's release of the arena.
growthInSlot ∷ St → ArenaId → Bool
growthInSlot st aid = case stateSlot st of
  Just task → slotArena task == aid && case slotWork task of
    SlotGrowth _ → True
    SlotRelease _ → True
    _ → False
  Nothing → False

-- | What a retry of a paused arena reads again: the pages an I/O or integrity pause recorded (an
-- integrity page must read back valid), and the conditions they would certify. A pause that recorded
-- none cannot be certified and stays.
--
-- A condition is probed only when its record is complete (every failure kept) and every failure in
-- it is a read: a write that failed is not re-tested by a read, so a condition with a failed write
-- is never certified by this probe and stays.
-- | WHAT A RETRY'S PREPARATION DOES NEXT, decided in one place for 'prepareReq' and for the line of reads (only a re-read is a
-- pinned read). An extra an earlier growth left pending is released first, under the slot; the retry then goes on with a
-- bounded revalidation of what paused the arena: the recorded writes are written again first (a write probe under the slot),
-- then the recorded reads read again; capacity is checked when the retry is arbitrated. The answer stands on the basis read here.
--
-- NO WRITE PROBE WHILE INTEGRITY IS RECORDED (a store that read back invalid takes no write): the retry re-reads what it can
-- certify without one (integrity's pages, the read-only conditions'), and SETTLES naming what remains; a condition with a write
-- is probed by a later retry, once integrity has cleared. A failure recorded after a write probe was staged moves a generation of
-- the basis, so that staging is stale and the retry is prepared again under this rule. So every retry settles: it stages a
-- release, a write probe the slot can take, a re-read, or its answer.
data RetryStep
  = RetryRelease
  | RetryWriteProbe ![PageNo]
  | RetryReread ![(PageNo, ReadMode)] ![Condition] !CreatorBasis
  | RetrySettle ![Condition] !CreatorBasis

retryStep ∷ St → RequestId → Arena → RetryStep
retryStep st rid arena
  | gvReleasing (growthView (arenaStore arena)) = RetryRelease
  | (_ : _, Nothing) ← (writes, written), not integrityHeld = RetryWriteProbe writes
  | null pages = RetrySettle certifiable basis
  | otherwise = RetryReread pages certifiable basis
  where
    basis = retryBasisOf arena
    (probed, writes) = retryProbe arena
    written = Map.lookup rid (stateWriteProbed st) >>= \(b, ok) → if b == basis then Just ok else Nothing
    integrityHeld = CondIntegrity `elem` conditions (arenaStore arena)
    -- a condition with a write is certifiable only when its write probe passed
    certifiable = [c | (c, hasWrite, _) ← probed, not hasWrite || written == Just True]
    pages = [page | (c, _, ps) ← probed, c `elem` certifiable, page ← ps]

retryProbe ∷ Arena → ([(Condition, Bool, [(PageNo, ReadMode)])], [PageNo])
retryProbe arena = (probed, writes)
  where
    store = arenaStore arena
    complete =
      [ (c, record)
      | c ← [CondIo, CondIntegrity]
      , c `elem` conditions store
      , Just record ← [Map.lookup c (arenaFaults arena)]
      , not (faultIncomplete record)
      , not (null (faultEntries record))
      ]
    -- each certifiable condition: whether a write of it failed, and the pages to read again
    probed =
      [ (c, not (null [() | FaultEntry FaultWrite _ ← faultEntries record]), [(page, if c == CondIntegrity then ReadValidated else ReadProbe) | FaultEntry FaultRead page ← faultEntries record])
      | (c, record) ← complete
      ]
    writes = [page | (_, record) ← complete, FaultEntry FaultWrite page ← faultEntries record]

-- | A read whose answer, once staged, is kept in its phase ('ReqPhase'): a cell, a column, a surface, a cell's knowledge or a regional
-- snapshot.
isRead ∷ Cmd → Bool
isRead = \case
  CRegions {} → True
  cmd → isJust (readRegions cmd)

-- | Whether staged work is a regional snapshot's answer.
regionalWork' ∷ StagedWork → Bool
regionalWork' = \case
  StagedAnswer (ARegions _) → True
  _ → False
