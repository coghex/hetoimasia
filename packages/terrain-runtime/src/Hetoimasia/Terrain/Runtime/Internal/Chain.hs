-- | A function arena's reveal chain (D-13, D-15, WGS-13): the owner's work that stages the chunks an arena holds and works the
-- obligations their staging queues, so covered air becomes known when touching air connects it to known air.
--
-- == What the chain owes
--
-- Three kinds of work, each read from the arena's own state ('Chain'): the staging of a held chunk not staged since it arrived
-- (the store's 'planChunk'); the staging of a chunk the store records as wanted ('D.queryWanted', read by a pinned query),
-- asked for when the arena does not hold it and staged from the held chunk whether or not it was staged before, owed until the
-- store no longer records the want; and the batches of an obligation queued in the store ('planDiscovery'). A chunk that leaves
-- memory before it was staged is owed nothing on that account; a want is the store's and stays owed.
--
-- == One piece at a time, each plan one transaction
--
-- The chain works one piece at a time ('ChainWork'). Each plan of it is one transaction of the session's slot, granted as
-- discovery is ('SlotDiscovery': the same fairness after explicit work and the same credits). A plan starts with no ground. One
-- that names a chunk it was not given ends with nothing planned ('Txn.NeedsChunk'); the chain asks for that chunk if the arena
-- does not hold it, has it analysed on a generation worker, and plans again with it. A batch that names a third chunk is planned
-- again as one structural update (the inspection of one connection, which reads at most two chunks: 'singleUpdate'); one
-- structural update that names a third is a defect, reported. A staging names only its own chunk.
--
-- == Asks and analyses
--
-- The chain asks with 'R.AskChunk' and releases with 'R.ReleaseChunkAsk'. It holds an ask on a chunk from when a plan names it,
-- or it is chosen as the wanted chunk to stage, until that work ends: at most three. An ask that does not fit is busy and
-- changes nothing; an ask the model dropped, or whose job failed with the chain among the failed owners, ends the work, which
-- stays owed. The analyses of the service are at most two, one being made counted: the chains take turns at them
-- ('stateAnalysisTurn'), and the analyses of a plan go when its work ends.
--
-- == Trying again
--
-- A PIECE OF WORK THAT COULD NOT GO ON IS PARKED WITH WHAT REFUSED IT, recorded in the transaction that refused it
-- ('ChainRefusal'): the store version a limit of the arena's store refused it at, the reader's pin that blocked it, the asks
-- that did not fit together, the chunk that failed. It stays owed. Every time the owner chooses its work, each owed piece is
-- checked against the state then, by a pure predicate of its refusal ('chainAdmitted'), and only a piece the check admits is
-- tried. A check is not a try: it takes no slot, makes no ask, releases nothing and commits nothing, so a failing check changes
-- nothing and wakes no one, and a change made while work drained is seen by the next check. There is no epoch, counter or mark.
-- The owner's choice is one transaction that waits on the state it reads, so any change a check could see wakes it. Against
-- unchanged state the chain does nothing, so the owner comes to rest with the work still owed. While the arena is paused it plans
-- nothing (D-19), and nothing known is forgotten.
--
-- State, owner, thread, lifetime: the chain is the arena's, written by the owner thread only, in transactions of the service's
-- state; it ends with the arena ('endChainOf').
module Hetoimasia.Terrain.Runtime.Internal.Chain
  ( chainReady
  , chainPlanner
  , ChainAction (..)
  , chainAction
  , chainStepSTM
  , chainSlotOver
  , chainCommitted
  , chainWantsChanged
  , wantedPageSize
  , chainWantedRead
  , chainReadFailed
  , chainPlanValid
  , analysisCurrent
  , singleUpdate
  ) where

import Control.Concurrent.STM
import Control.Monad (forM_, when)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, isNothing)
import Data.Word (Word64)
import qualified Data.Set as Set
import qualified Data.Text as Text
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (heldChunk)
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Handling (..))
import Hetoimasia.Terrain.Runtime.Backed.Txn (Done (..))
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Types
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (acquireReader, conditions, oldestPin, planChunk, planDiscovery, storeHeader, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (Planner)

-- | What a step of a chain does next: end its work (parking it with what refused it, or not), choose a piece of work, read the
-- wanted chunks from the store, ask for a chunk, have a held chunk analysed, or wait for room for an analysis.
data ChainAction
  = EndWork !(Maybe ChainRefusal)
  | Choose !ChainTarget
  | -- | Read the next page of the wanted chunks, after this region ('Nothing': from the first).
    ReadWants !(Maybe RegionCoord)
  | Ask !RegionCoord
  | Analyse !RegionCoord
  | AwaitAnalysisRoom
  deriving stock (Eq, Show)

-- | WHETHER WHAT REFUSED A PIECE OF WORK WOULD ADMIT IT NOW: a pure predicate of the refusal and the current state. A limit of
-- the arena's store, an analysis that failed, a plan with nothing to do or a failed read: the store committed since. A reader's
-- pin: the store committed, or the oldest pin is no longer the one that blocked it. The limit of pending obligations: the store
-- committed (a neighbour's record can take away the staging's need for one), or fewer are pending than when it was refused. Asks: the work's next step would be admitted by the model as it is now, a dry run of
-- 'R.step' whose result is dropped. The work asks its chunks one after another, each once the one before is held, so its next
-- step is the asks of the chunks held at the head of its order, then of the first one not held; it makes none after that one
-- until its load has completed. A failed chunk: it is held now, or the store committed.
chainAdmitted ∷ St → ArenaId → Arena → (RegionCoord → Bool) → ChainRefusal → Bool
chainAdmitted st aid arena isHeld = \case
  RefusedByStore version → committedSince version
  RefusedByReader version pin → committedSince version || pin /= oldestPin (arenaStore arena)
  RefusedAtObligations version pending → committedSince version || D.pendingObligations (storeHeader (arenaStore arena)) < pending
  RefusedAsks regions → fitTogether (stateModel st) (takeWhile isHeld regions <> take 1 (dropWhile isHeld regions))
  RefusedChunk version region → committedSince version || isHeld region
  where
    committedSince version = storeVersion (arenaStore arena) /= version
    fitTogether _ [] = True
    fitTogether model (region : rest) = case R.step model (R.AskChunk aid region) of
      (model', Right _) → fitTogether model' rest
      (_, Left _) → False

-- | Whether the slot runs a plan of the arena's chain.
planning ∷ St → ArenaId → Bool
planning st aid = case stateSlot st of
  Just task → slotArena task == aid && slotWork task == SlotDiscovery
  Nothing → False

-- | Whether there is room for one more analysis for this arena: the service holds fewer than two, and the turn at the two is its
-- own, or free and no other arena waited for it first.
analysisRoom ∷ St → ArenaId → Bool
analysisRoom st aid = Map.size (stateAnalyses st) < analysedChunkLimit && turn
  where
    turn = case stateAnalysisTurn st of
      Just holder → holder == aid
      Nothing → case stateAnalysisWaiting st of
        first : _ → first == aid
        [] → True

-- | Whether a live, unpaused function arena's chain has a plan ready for the slot: its work is not broken, a wanted chunk it
-- stages is asked for, and every chunk the plan named has been analysed. Pure, for the slot's contenders.
chainReady ∷ St → ArenaId → Bool
chainReady st aid = case (Map.lookup aid (stateArenas st), chainWork (chainOf st aid)) of
  (Just arena, Just work)
    | isJust (arenaGenerator arena)
    , null (conditions (arenaStore arena))
    , isNothing (cwBroken work)
    , not (planning st aid)
    , targetReady work
    , all made (cwNamed work) →
        True
  _ → False
  where
    c = chainOf st aid
    made region = case (Map.lookup (aid, region) (stateAnalyses st), chainWork c) of
      (Just rec, Just work) → analysisAttempt rec == cwAttempt work && analysisPhase rec == AnalysisEnded AnalysisMade
      _ → False
    -- a wanted chunk is planned once it is held: an ask released before then would cancel the load it made
    targetReady work = case cwTarget work of
      ChainStage region → Set.member region (chainUnstaged c)
      ChainWant region → Set.member region (cwAsks work) && heldInModel region
      ChainBatch → True
    heldInModel region = or [isJust (R.regionChunkBytes r) | r ← R.modelRegions (stateModel st), R.regionArena r == aid, R.regionCoord r == region]

-- | Whether a plan of the slot over this arena may go on and publish: always over a recipe arena; over a function arena, while
-- its chain's work is the plan's and is not broken (an ask dropped or a chunk that failed), and a staging's chunk is still owed its
-- staging (one that left memory is dropped). The slot's step cancels a plan that may not go on, and its publication refuses it.
chainPlanValid ∷ St → ArenaId → Bool
chainPlanValid st aid = case Map.lookup aid (stateArenas st) of
  Just arena
    | Just _ ← arenaGenerator arena → case chainWork c of
        Nothing → False
        Just work → isNothing (cwBroken work) && targetOwed (cwTarget work)
    | otherwise → True
  Nothing → True
  where
    c = chainOf st aid
    targetOwed = \case
      ChainStage region → Set.member region (chainUnstaged c)
      _ → True

-- | Whether an analysis belongs to the arena's work as it is now: the attempt it was made for is the work's, and the work names
-- its chunk.
analysisCurrent ∷ St → ArenaId → RegionCoord → AnalysisRec → Bool
analysisCurrent st aid region rec = case chainWork (chainOf st aid) of
  Just work → analysisAttempt rec == cwAttempt work && region `elem` cwNamed work
  Nothing → False

-- | The plan of a chain whose work is ready ('chainReady'), over the analysed chunks it named: the staging of its chunk, or a
-- batch, under limits of one structural update once its batch named a third chunk. 'Nothing' when it is not ready.
chainPlanner ∷ Service → St → ArenaId → Arena → STM (Maybe Planner)
chainPlanner svc st aid arena
  | not (chainReady st aid) = pure Nothing
  | otherwise = case (arenaGenerator arena, chainWork (chainOf st aid)) of
      (Just (GenSource source _ chunks), Just work) → do
        analysed ← genAnalysed <$> readTVar chunks
        let ground = foldr D.withChunk D.noGround [gc | region ← cwNamed work, Just gc ← [Map.lookup region analysed]]
            limits = configDiscovery (serviceConfig svc)
        case (if cwSingle work then singleUpdate limits else Right limits) of
          Left why → do
            recordDefect svc (OwnerDefect (Text.pack ("the limits of one structural update were refused: " <> show why)))
            pure Nothing
          Right planLimits → do
            let env = D.mkFunctionEnv planLimits source ground
                store = arenaStore arena
            pure . Just $ case cwTarget work of
              ChainStage region → \window → planChunk env store window region
              ChainWant region → \window → planChunk env store window region
              ChainBatch → planDiscovery env store
      _ → pure Nothing

-- | The configured discovery limits with one structural update a batch (requirement 4 of #905): every other figure as
-- configured, validated by the one checked constructor. No configured limit changes.
singleUpdate ∷ D.DiscoveryLimits → Either D.LimitError D.DiscoveryLimits
singleUpdate l =
  D.mkDiscoveryLimits
    D.DiscoverySpec
      { D.specBatchUpdates = 1
      , D.specInspectedRecords = toInteger (D.limitInspectedRecords l)
      , D.specDeltaRecords = toInteger (D.limitDeltaRecords l)
      , D.specDeltaBytes = toInteger (D.limitDeltaBytes l)
      , D.specScratchBytes = toInteger (D.limitScratchBytes l)
      , D.specPendingObligations = toInteger (D.limitPendingObligations l)
      , D.specRetainedBytes = toInteger (D.limitRetainedBytes l)
      , D.specBoundaryFaces = toInteger (D.limitBoundaryFaces l)
      }

-- | What the next step of an arena's chain would do, if anything: the one decision both the owner's chooser and the step read,
-- so a step is offered only when it changes something. Nothing while the service closes, the arena is not a live function
-- arena, the slot runs the chain's plan, or the chain waits for a load, an analysis, or the admission of every piece it owes.
chainAction ∷ St → ArenaId → STM (Maybe ChainAction)
chainAction st aid = case Map.lookup aid (stateArenas st) of
  Just arena
    | statePhase st == Running
    , Just (GenSource _ _ chunks) ← arenaGenerator arena → do
        held ← genHeld <$> readTVar chunks
        let c = chainOf st aid
            isHeld region = isJust (heldChunk region held)
            paused = not (null (conditions (arenaStore arena)))
            queued = D.pendingObligations (storeHeader (arenaStore arena)) > 0
            -- a piece not parked, or parked with a refusal the state now admits
            admitted target = maybe True (chainAdmitted st aid arena isHeld) (Map.lookup target (chainParked c))
            -- the owed pieces in the order they are preferred: after a staging refused at the limit of pending obligations
            -- the queue drains first; then each unstaged held chunk, the queue, and the first wanted chunk read
            pieces =
              [ChainBatch | chainQueueFirst c, queued]
                <> map ChainStage (Set.toAscList (chainUnstaged c))
                <> [ChainBatch | queued]
                <> map ChainWant (chainWanted c)
                -- a wanted chunk parked on an earlier page is still wanted (only its staging removes its want, and its record
                -- with it): it is tried once its refusal is admitted
                <> [ChainWant region | ChainWant region ← Map.keys (chainParked c), region `notElem` chainWanted c]
            -- THE SCAN OF THE WANTED CHUNKS GOES PAST PARKED ONES: when no piece can be tried, the next page is read in place of the
            -- one known, while the store holds wants, the pages have not reached its last, and a reader can pin the store (a read
            -- that failed, once the store has committed since). Each page is bounded; the scan is not. Past the last page it rests
            -- with the rest owed, each parked want keeping its refusal.
            readFrom = case chainWantedNext c of
              Just after
                | chainWantedCount c > 0
                , maybe True (/= storeVersion (arenaStore arena)) (chainReadParked c)
                , Right _ ← acquireReader (arenaStore arena) →
                    Just after
              _ → Nothing
        pure $ case chainWork c of
          Just work
            -- a plan the slot runs holds its ground until it ends: its work ends after it, whatever happened meanwhile
            | planning st aid → Nothing
            -- PLANS STOP WHILE THE ARENA IS PAUSED (D-19): the work ends and stays owed, and nothing known is forgotten
            | paused → Just (EndWork Nothing)
            | Just refusal ← cwBroken work → Just (EndWork (Just refusal))
            | ChainStage region ← cwTarget work, not (Set.member region (chainUnstaged c)) → Just (EndWork Nothing)
            | ChainWant region ← cwTarget work, not (Set.member region (cwAsks work)) → Just (Ask region)
            | otherwise → named work isHeld (cwNamed work)
          Nothing
            | paused → Nothing
            | Map.member (GatherChain aid) (stateGathers st) → Nothing
            | target : _ ← filter admitted pieces → Just (Choose target)
            | Just after ← readFrom → Just (ReadWants after)
            | otherwise → Nothing
  _ → pure Nothing
  where
    version = maybe 0 (storeVersion . arenaStore) (Map.lookup aid (stateArenas st))
    -- the chunks the plan named, in order: each asked for until it is held, then analysed
    named _ _ [] = Nothing
    named work isHeld (region : rest)
      | not (Set.member region (cwAsks work)) = Just (Ask region)
      | not (isHeld region) = Nothing
      | otherwise = case Map.lookup (aid, region) (stateAnalyses st) of
          Nothing
            | analysisRoom st aid → Just (Analyse region)
            | cwAwaitingAnalysis work → Nothing
            | otherwise → Just AwaitAnalysisRoom
          -- one an earlier attempt left on a worker is that worker's until it reports, and then dropped
          Just rec | analysisAttempt rec /= cwAttempt work → Nothing
          Just rec → case analysisPhase rec of
            AnalysisEnded AnalysisMade → named work isHeld rest
            -- a chunk whose analysis failed fails again until the store changes
            AnalysisEnded (AnalysisFailed _) → Just (EndWork (Just (RefusedByStore version)))
            -- the chunk was not held when its analysis began: tried again once it is held
            AnalysisEnded AnalysisNoChunk → Just (EndWork (Just (RefusedChunk version region)))
            _ → Nothing

-- | Take one step of an arena's chain, in one transaction: what 'chainAction' says. Whether it changed anything. The read of
-- the wanted chunks is started by @startRead@, the owner's pinned read.
chainStepSTM ∷ (ArenaId → Maybe RegionCoord → STM Bool) → Service → ArenaId → STM Bool
chainStepSTM startRead svc aid = do
  st ← readSt svc
  chainAction st aid >>= \case
    Nothing → pure False
    -- a read that did not start changed nothing (the chooser and the step disagree: the suite's oracle sees it)
    Just (ReadWants after) → startRead aid after
    Just action → True <$ perform st action
  where
    perform st = \case
      EndWork refusal → endWork svc aid refusal
      Choose target → do
        attempt ← newAttempt svc
        modifyChain svc aid (\c → c {chainWork = Just (ChainWork target [] False Set.empty Nothing False attempt), chainParked = Map.delete target (chainParked c)})
        -- a wanted chunk is asked for as it is chosen
        case target of
          ChainWant region → askFor region
          _ → pure ()
      -- offered only when the read can start (the owner's chooser checks its credit and the arena's reads)
      ReadWants _ → pure ()
      Ask region → askFor region
      Analyse region → do
        let generator = maybe Nothing arenaGenerator (Map.lookup aid (stateArenas st))
            attempt = maybe 0 cwAttempt (chainWork (chainOf st aid))
        forM_ generator $ \g →
          modifySt svc $ \cur →
            cur
              { stateAnalyses = Map.insert (aid, region) (AnalysisRec g AnalysisUnclaimed (stateNextCall cur) attempt) (stateAnalyses cur)
              , stateNextCall = stateNextCall cur + 1
              , stateAnalysisTurn = Just aid
              , stateAnalysisWaiting = filter (/= aid) (stateAnalysisWaiting cur)
              }
        modifyChain svc aid (\c → c {chainWork = fmap (\w → w {cwAwaitingAnalysis = False}) (chainWork c)})
      -- THE TURN AT THE ANALYSES GOES TO THE ARENAS IN THE ORDER THEY BEGAN TO WAIT for it
      AwaitAnalysisRoom → do
        modifyChain svc aid (\c → c {chainWork = fmap (\w → w {cwAwaitingAnalysis = True}) (chainWork c)})
        modifySt svc (\cur → cur {stateAnalysisWaiting = filter (/= aid) (stateAnalysisWaiting cur) <> [aid]})
    -- AN ASK THAT DOES NOT FIT IS BUSY AND CHANGES NOTHING (D-17): the work ends, owed, until something it depends on changes
    askFor region =
      applyEvent svc (R.AskChunk aid region) >>= \case
        Right _ → modifyChain svc aid (\c → c {chainWork = fmap (\w → w {cwAsks = Set.insert region (cwAsks w)}) (chainWork c)})
        -- every ask of the work, with this one: tried again once they would all be admitted together
        Left (R.Busy _) → do
          asks ← maybe [] cwAskOrder . chainWork . (`chainOf` aid) <$> readSt svc
          endWork svc aid (Just (RefusedAsks (filter (/= region) asks <> [region])))
        Left refusal → do
          recordDefect svc (AccountingDefect (Text.pack ("the model refused a chain's ask for " <> show region <> ": " <> show refusal)))
          version ← maybe 0 (storeVersion . arenaStore) . Map.lookup aid . stateArenas <$> readSt svc
          endWork svc aid (Just (RefusedByStore version))

-- | A new attempt's serial, from the one counter of generation calls and analyses.
newAttempt ∷ Service → STM Word64
newAttempt svc = do
  st ← readSt svc
  modifySt svc (\cur → cur {stateNextCall = stateNextCall cur + 1})
  pure (stateNextCall st)

-- | END A PIECE OF THE CHAIN'S WORK: its asks are released, the analyses of its plan dropped (one a worker has claimed is
-- dropped by the worker's report), and the turn at the analyses given up. With what refused it, the piece is parked: still owed,
-- and tried again only once a check of that refusal admits it.
endWork ∷ Service → ArenaId → Maybe ChainRefusal → STM ()
endWork svc aid refusal = do
  st ← readSt svc
  forM_ (chainWork (chainOf st aid)) $ \work → do
    releaseAsks svc aid work
    dropAnalyses svc aid (cwNamed work)
    -- a staging whose chunk left memory is owed nothing, so it is not parked; the arena's other work goes on
    modifyChain svc aid $ \c →
      c
        { chainWork = Nothing
        , chainParked = case (refusal, cwTarget work) of
            (Just why, target) | owed c target → Map.insert target why (chainParked c)
            _ → chainParked c
        }
    modifySt svc $ \cur →
      cur
        { stateAnalysisTurn = if stateAnalysisTurn cur == Just aid then Nothing else stateAnalysisTurn cur
        , stateAnalysisWaiting = filter (/= aid) (stateAnalysisWaiting cur)
        }

-- | Whether a piece of work is still owed: a staging while its chunk is held unstaged; a wanted chunk or a batch always (the
-- store's).
owed ∷ Chain → ChainTarget → Bool
owed c = \case
  ChainStage region → Set.member region (chainUnstaged c)
  _ → True

-- | Release the asks of a piece of work. Room they freed is the model's: the owner's waiters for capacity are told it was freed,
-- and a parked piece sees it at its next check.
releaseAsks ∷ Service → ArenaId → ChainWork → STM ()
releaseAsks svc aid work = do
  freed ← or <$> mapM (releaseChunkAsk svc aid) (Set.toList (cwAsks work))
  when freed (markFreed svc)

-- | Drop the analyses of some chunks of an arena: the records no worker has claimed, and the analysed chunks themselves.
dropAnalyses ∷ Service → ArenaId → [RegionCoord] → STM ()
dropAnalyses svc aid regions = do
  st ← readSt svc
  modifySt svc $ \cur →
    cur {stateAnalyses = Map.filterWithKey (\(a, r) rec → a /= aid || r `notElem` regions || isClaimed (analysisPhase rec)) (stateAnalyses cur)}
  forM_ (Map.lookup aid (stateArenas st) >>= arenaGenerator) $ \(GenSource _ _ chunks) →
    modifyTVar' chunks (\g → g {genAnalysed = foldr Map.delete (genAnalysed g) regions})
  where
    isClaimed = \case
      AnalysisClaimed _ → True
      _ → False

-- | Any plan of a function arena committed, in the publication's own transaction: the store's count of wanted chunks moves by the
-- plan's net change of them ('effWanted'). A commit that adds wants starts the scan of them again (a new one may come before any
-- read); one that removes its staging's own is followed by 'chainCommitted'. Status read after the publication sees it.
chainWantsChanged ∷ Service → ArenaId → Int → STM ()
chainWantsChanged svc aid change = modifyChain svc aid $ \c →
  let count = chainWantedCount c + change
   in if change > 0
        then c {chainWantedCount = count, chainWanted = [], chainWantedNext = Just Nothing}
        else c {chainWantedCount = count}

-- | A plan of the chain committed, in the publication's own transaction (only the chain's own: a reclamation's publication
-- leaves the chain's work as it is): a staging's chunk is staged and, if it was wanted, no longer is (only a staging removes a
-- want, and it removes only its own); and the work ends.
chainCommitted ∷ Service → ArenaId → STM ()
chainCommitted svc aid = do
  st ← readSt svc
  forM_ (chainWork (chainOf st aid)) $ \work → do
    case cwTarget work of
      ChainStage region → staged region
      ChainWant region → staged region
      ChainBatch → pure ()
    endWork svc aid Nothing
  where
    staged region = modifyChain svc aid $ \c →
      c
        { chainUnstaged = Set.delete region (chainUnstaged c)
        , chainQueueFirst = False
        , chainWanted = filter (/= region) (chainWanted c)
        , chainParked = Map.delete (ChainStage region) (Map.delete (ChainWant region) (chainParked c))
        }

-- | What the end of a plan of the chain that did not publish means for its work. 'Left' a defect to end the owner with.
chainSlotOver ∷ Service → ArenaId → (Word64, Maybe Word64) → Done → STM (Either Text.Text ())
chainSlotOver svc aid (version, pin) done = do
  st ← readSt svc
  case chainWork (chainOf st aid) of
    Nothing → pure (Right ())
    Just work → case done of
      -- the plan was made against another version, or waits for maintenance first: it is planned again
      Remake → pure (Right ())
      MaintenanceFirst → pure (Right ())
      -- cancelled: a broken piece of work waits for a change; a staging whose chunk left is owed nothing
      Drained → Right () <$ endWork svc aid (cwBroken work)
      -- staging a chunk the store records already changes nothing: it is staged
      NothingToDo → case cwTarget work of
        ChainStage region → do
          modifyChain svc aid (\c → c {chainUnstaged = Set.delete region (chainUnstaged c)})
          Right () <$ endWork svc aid Nothing
        _ → Right () <$ endWork svc aid (Just (RefusedByStore version))
      -- a reader's pin: tried again once that pin is released
      ReaderBlocks _ _ → Right () <$ endWork svc aid (Just (RefusedByReader version pin))
      Aborted (HandleRetryLater _) → pure (Right ())
      -- a pause parks nothing: a paused arena plans nothing, and the work is tried once the pause clears
      Aborted (HandlePause _ _) → Right () <$ endWork svc aid Nothing
      Aborted (HandlePausedFor _) → Right () <$ endWork svc aid Nothing
      -- A STAGING REFUSED AT THE LIMIT OF PENDING OBLIGATIONS is parked until the store commits or a batch retires one, and the
      -- queue drains first
      Aborted (HandleCapacity D.CapacityObligations)
        | isStaging (cwTarget work) → do
            let pending = maybe 0 (D.pendingObligations . storeHeader . arenaStore) (Map.lookup aid (stateArenas st))
            when (pending > 0) (modifyChain svc aid (\c → c {chainQueueFirst = True}))
            Right () <$ endWork svc aid (Just (RefusedAtObligations version pending))
      -- a limit of the arena's store (a discovery limit, a full edit file) or any other refusal stops the chain's plans as it
      -- stops discovery (D-19), until the arena's state changes: a commit, a pause's end, a chunk that arrived or left
      Aborted _ → Right () <$ endWork svc aid (Just (RefusedByStore version))
      NeedsChunk region
        | region `elem` cwNamed work → pure (Left ("a chain's plan named a chunk it was given: " <> Text.pack (show region)))
        | ChainBatch ← cwTarget work, length (cwNamed work) >= 2, not (cwSingle work) → do
            -- A BATCH THAT NAMES A THIRD CHUNK IS PLANNED AGAIN AS ONE STRUCTURAL UPDATE: one inspection reads at most the chunk
            -- its obligation belongs to and the one across the face
            -- the first attempt ends here, and its asks go as a failed attempt's do
            releaseAsks svc aid work
            dropAnalyses svc aid (cwNamed work)
            attempt ← newAttempt svc
            modifyChain svc aid (\c → c {chainWork = Just work {cwNamed = [], cwSingle = True, cwAsks = Set.empty, cwAttempt = attempt}})
            pure (Right ())
        | ChainBatch ← cwTarget work, length (cwNamed work) >= 2 →
            pure (Left ("one structural update needs a third chunk: " <> Text.pack (show (cwNamed work <> [region]))))
        | ChainBatch ← cwTarget work → named work region
        | null (cwNamed work) → named work region
        | otherwise → pure (Left ("a staging named a second chunk: " <> Text.pack (show (cwNamed work <> [region]))))
  where
    named work region = Right () <$ modifyChain svc aid (\c → c {chainWork = Just work {cwNamed = cwNamed work <> [region]}})
    isStaging = \case
      ChainBatch → False
      _ → True

-- | The chain's read of a page of the wanted chunks delivered it: it is the page known now, and the scan goes on after its last
-- unless it reached the store's last. The store holds as many as its count says, so a read from the first that finds none while
-- the count says some is a defect.
chainWantedRead ∷ Service → ArenaId → D.WantedPage → STM ()
chainWantedRead svc aid page = do
  st ← readSt svc
  let c0 = chainOf st aid
  modifyChain svc aid (\c → c {chainWanted = D.wantedChunks page, chainWantedNext = Just <$> D.wantedAfter page, chainReadParked = Nothing})
  when (null (D.wantedChunks page) && chainWantedNext c0 == Just Nothing && chainWantedCount c0 > 0) $
    recordDefect svc (AccountingDefect (Text.pack ("the store's wanted chunks were read as none while it counts " <> show (chainWantedCount c0))))

-- | The wanted chunks one read of them returns: the bound of the page the chain knows at once.
wantedPageSize ∷ Int
wantedPageSize = 16

-- | The chain's read of the wanted chunks failed (its cause recorded as any read's): it is parked at this store version, and
-- started again once the store commits.
chainReadFailed ∷ Service → ArenaId → STM ()
chainReadFailed svc aid = do
  st ← readSt svc
  forM_ (Map.lookup aid (stateArenas st)) $ \arena →
    modifyChain svc aid (\c → c {chainReadParked = Just (storeVersion (arenaStore arena))})
