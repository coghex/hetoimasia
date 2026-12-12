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
-- Work that could not go on stays owed, and the chain is marked with the state it could not go on in ('ChainMark'): it tries
-- again only after a chunk of the arena arrived or left, a transaction of the arena committed or the arena's pause changed, or
-- the resource that refused it was returned: a reader's pin released, residency room returned by the model, an edit-bank credit
-- returned. ANOTHER'S TAKING OF ANYTHING WAKES NO CHAIN. Against unchanged state it does nothing, so the owner comes to rest with
-- the work still owed. While the arena is paused it plans nothing (D-19), and nothing known is forgotten.
--
-- ROOM A FAILED ATTEMPT GIVES BACK IS NOT NEW ROOM unless another chain could not go on while the attempt held it: only then does
-- the release wake the chains that wait for room ('endWork'). Two chains that each fail again therefore do not wake each other
-- without end.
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
  , chainWantedRead
  , chainReadFailed
  , chainPlanValid
  , analysisCurrent
  , singleUpdate
  ) where

import Control.Concurrent.STM
import Control.Monad (forM_, unless, when)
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
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (conditions, oldestPin, planChunk, planDiscovery, storeHeader, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (Planner)

-- | What a step of a chain does next: end its work (marked, or not, with the state it could not go on in), choose a piece of
-- work, read the wanted chunks from the store, ask for a chunk, have a held chunk analysed, or wait for room for an analysis.
data ChainAction
  = EndWork !(Maybe ChainBound)
  | Choose !ChainTarget
  | ReadWants
  | Ask !RegionCoord
  | Analyse !RegionCoord
  | AwaitAnalysisRoom
  deriving stock (Eq, Show)

-- | The state a chain that could not go on was in: the arena's committed store version, its pause conditions and its chunk
-- epoch; the resource that refused it, as it was; and the serial it was recorded at.
markOf ∷ St → Arena → Chain → ChainBound → ChainMark
markOf st arena c bound =
  ChainAt
    (storeVersion (arenaStore arena))
    (conditions (arenaStore arena))
    (chainEpoch c)
    (waitOf st arena bound)
    (stateNextCall st)

waitOf ∷ St → Arena → ChainBound → ChainWait
waitOf st arena = \case
  BoundByArena → WaitArena
  BoundByPin → WaitPin (oldestPin (arenaStore arena))
  BoundByRoom → WaitRoom (stateRoomEpoch st)
  BoundByCredit → WaitCredit (stateCreditEpoch st)

-- | WHETHER THE STATE A CHAIN COULD NOT GO ON IN STILL HOLDS: the arena has not changed and the resource that refused it has not
-- been returned. Another arena's or reader's taking of the slot, a pin, a credit or room moves none of it.
markHolds ∷ St → Arena → Chain → ChainMark → Bool
markHolds st arena c = \case
  ChainAt version conds epoch wait _ →
    version == storeVersion (arenaStore arena)
      && conds == conditions (arenaStore arena)
      && epoch == chainEpoch c
      && case wait of
        WaitArena → True
        WaitPin pin → pin == oldestPin (arenaStore arena)
        WaitRoom room → room == stateRoomEpoch st
        WaitCredit credit → credit == stateCreditEpoch st
  ChainNeedsAnalysis → False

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
-- arena, the slot runs the chain's plan, or the chain waits for a load, an analysis or the state it could not go on in.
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
        pure $ case chainWork c of
          Just work
            -- a plan the slot runs holds its ground until it ends: its work ends after it, whatever happened meanwhile
            | planning st aid → Nothing
            -- PLANS STOP WHILE THE ARENA IS PAUSED (D-19): the work ends and stays owed, and nothing known is forgotten
            | paused → Just (EndWork Nothing)
            | Just bound ← cwBroken work → Just (EndWork (Just bound))
            | ChainStage region ← cwTarget work, not (Set.member region (chainUnstaged c)) → Just (EndWork Nothing)
            | ChainWant region ← cwTarget work, not (Set.member region (cwAsks work)) → Just (Ask region)
            | otherwise → named work isHeld (cwNamed work)
          Nothing
            | paused → Nothing
            | Just mark ← chainBlocked c, markHolds st arena c mark → Nothing
            | Map.member (GatherChain aid) (stateGathers st) → Nothing
            -- after a staging refused at the limit of pending obligations, the queue drains first
            | chainQueueFirst c, queued → Just (Choose ChainBatch)
            | Just region ← Set.lookupMin (chainUnstaged c) → Just (Choose (ChainStage region))
            | queued → Just (Choose ChainBatch)
            | Nothing ← chainWanted c → Just ReadWants
            | Just (region : _) ← chainWanted c → Just (Choose (ChainWant region))
            | otherwise → Nothing
  _ → pure Nothing
  where
    -- the chunks the plan named, in order: each asked for until it is held, then analysed
    named _ _ [] = Nothing
    named work isHeld (region : rest)
      | not (Set.member region (cwAsks work)) = Just (Ask region)
      | not (isHeld region) = Nothing
      | otherwise = case Map.lookup (aid, region) (stateAnalyses st) of
          Nothing
            | analysisRoom st aid → Just (Analyse region)
            | chainBlocked (chainOf st aid) == Just ChainNeedsAnalysis → Nothing
            | otherwise → Just AwaitAnalysisRoom
          -- one an earlier attempt left on a worker is that worker's until it reports, and then dropped
          Just rec | analysisAttempt rec /= cwAttempt work → Nothing
          Just rec → case analysisPhase rec of
            AnalysisEnded AnalysisMade → named work isHeld rest
            -- a chunk whose analysis failed fails again until the arena's state changes
            AnalysisEnded _ → Just (EndWork (Just BoundByArena))
            _ → Nothing

-- | Take one step of an arena's chain, in one transaction: what 'chainAction' says. Whether it changed anything. The read of
-- the wanted chunks is started by @startRead@, the owner's pinned read.
chainStepSTM ∷ (ArenaId → STM Bool) → Service → ArenaId → STM Bool
chainStepSTM startRead svc aid = do
  st ← readSt svc
  chainAction st aid >>= \case
    Nothing → pure False
    Just action → True <$ perform st action
  where
    perform st = \case
      EndWork bound → endWork svc aid bound
      Choose target → do
        attempt ← newAttempt svc
        modifyChain svc aid (\c → c {chainWork = Just (ChainWork target [] False Set.empty Nothing attempt), chainBlocked = Nothing})
        -- a wanted chunk is asked for as it is chosen
        case target of
          ChainWant region → askFor region
          _ → pure ()
      ReadWants →
        startRead aid >>= \started →
          -- no credit for its pin now: the chain tries again once a credit is returned or the arena changes
          unless started (block svc aid BoundByCredit)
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
        modifyChain svc aid (\c → c {chainBlocked = Nothing})
      -- THE TURN AT THE ANALYSES GOES TO THE ARENAS IN THE ORDER THEY BEGAN TO WAIT for it
      AwaitAnalysisRoom → do
        modifyChain svc aid (\c → c {chainBlocked = Just ChainNeedsAnalysis})
        modifySt svc (\cur → cur {stateAnalysisWaiting = filter (/= aid) (stateAnalysisWaiting cur) <> [aid]})
    -- AN ASK THAT DOES NOT FIT IS BUSY AND CHANGES NOTHING (D-17): the work ends, owed, until something it depends on changes
    askFor region =
      applyEvent svc (R.AskChunk aid region) >>= \case
        Right _ → modifyChain svc aid (\c → c {chainWork = fmap (\w → w {cwAsks = Set.insert region (cwAsks w)}) (chainWork c)})
        Left (R.Busy _) → endWork svc aid (Just BoundByRoom)
        Left refusal → do
          recordDefect svc (AccountingDefect (Text.pack ("the model refused a chain's ask for " <> show region <> ": " <> show refusal)))
          endWork svc aid (Just BoundByArena)

-- | A new attempt's serial, from the one counter of generation calls and analyses.
newAttempt ∷ Service → STM Word64
newAttempt svc = do
  st ← readSt svc
  modifySt svc (\cur → cur {stateNextCall = stateNextCall cur + 1})
  pure (stateNextCall st)

-- | Mark an arena's chain with the state it could not go on in, and what that work depends on.
block ∷ Service → ArenaId → ChainBound → STM ()
block svc aid bound = do
  st ← readSt svc
  forM_ (Map.lookup aid (stateArenas st)) $ \arena →
    modifyChain svc aid (\c → c {chainBlocked = Just (markOf st arena c bound)})

-- | END A PIECE OF THE CHAIN'S WORK: its asks are released, the analyses of its plan dropped (one a worker has claimed is
-- dropped by the worker's report), and the turn at the analyses given up. Marked with what it depends on ('Just'), the chain does
-- nothing more until that changes.
endWork ∷ Service → ArenaId → Maybe ChainBound → STM ()
endWork svc aid bound = do
  st ← readSt svc
  forM_ (chainWork (chainOf st aid)) $ \work → do
    releaseAsks svc aid work (isNothing bound)
    dropAnalyses svc aid (cwNamed work)
    modifyChain svc aid (\c → c {chainWork = Nothing})
    modifySt svc $ \cur →
      cur
        { stateAnalysisTurn = if stateAnalysisTurn cur == Just aid then Nothing else stateAnalysisTurn cur
        , stateAnalysisWaiting = filter (/= aid) (stateAnalysisWaiting cur)
        }
  forM_ bound (block svc aid)

-- | Release the asks of a piece of work. What they freed is returned room, which wakes the chains waiting for room, when the
-- attempt succeeded, or when another chain could not go on for want of room while the attempt held them (its mark is newer than
-- the attempt). Room a failed attempt took and gave back, with no chain waiting on it meanwhile, wakes no chain; the owner's
-- other waiters are told it was freed either way.
releaseAsks ∷ Service → ArenaId → ChainWork → Bool → STM ()
releaseAsks svc aid work succeeded = do
  freed ← or <$> mapM (releaseChunkAsk svc aid) (Set.toList (cwAsks work))
  when freed $ do
    st ← readSt svc
    markFreed svc
    let waitedMeanwhile =
          or
            [ serial > cwAttempt work
            | (other, c) ← Map.toList (stateChains st)
            , other /= aid
            , Just (ChainAt _ _ _ (WaitRoom _) serial) ← [chainBlocked c]
            ]
    when (succeeded || waitedMeanwhile) (roomReturned svc)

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

-- | A plan of the chain committed, in the publication's own transaction: a staged chunk is staged, what is known of the wanted
-- chunks is brought in step, and the work ends.
--
-- A STAGING ADDS NO WANT: the store's staging of a chunk ('D.stageChunk') removes that chunk's own want and records none, since
-- only a batch settles the pockets that open up or down ('settlePocket', 'visitMember'). So the wanted chunks last read stay
-- known across a staging, less the chunk staged; when that was the one read (a page of one, so others may follow it), they are
-- read again. After a batch they are read again.
chainCommitted ∷ Service → ArenaId → STM ()
chainCommitted svc aid = do
  st ← readSt svc
  forM_ (chainWork (chainOf st aid)) $ \work → do
    case cwTarget work of
      ChainStage region → staged region
      ChainWant region → staged region
      ChainBatch → modifyChain svc aid (\c → c {chainWanted = Nothing})
    endWork svc aid Nothing
  where
    staged region = modifyChain svc aid $ \c →
      c
        { chainUnstaged = Set.delete region (chainUnstaged c)
        , chainQueueFirst = False
        , chainWanted = case chainWanted c of
            Just wanted | region `notElem` wanted → Just wanted
            _ → Nothing
        }

-- | What the end of a plan of the chain that did not publish means for its work. 'Left' a defect to end the owner with.
chainSlotOver ∷ Service → ArenaId → Done → STM (Either Text.Text ())
chainSlotOver svc aid done = do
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
        _ → Right () <$ endWork svc aid (Just BoundByArena)
      -- a reader's pin: it tries again once that pin is released
      ReaderBlocks _ _ → Right () <$ endWork svc aid (Just BoundByPin)
      Aborted (HandleRetryLater _) → pure (Right ())
      -- A STAGING REFUSED AT THE LIMIT OF PENDING OBLIGATIONS stays owed, and the queue drains first; with none queued it waits
      -- for a change
      Aborted (HandleCapacity D.CapacityObligations)
        | isStaging (cwTarget work)
        , maybe False ((> 0) . D.pendingObligations . storeHeader . arenaStore) (Map.lookup aid (stateArenas st)) → do
            modifyChain svc aid (\c → c {chainQueueFirst = True})
            Right () <$ endWork svc aid Nothing
      -- a limit of the arena's store (a discovery limit, a full edit file) or any other refusal stops the chain's plans as it
      -- stops discovery (D-19), until the arena's state changes: a commit, a pause's end, a chunk that arrived or left
      Aborted _ → Right () <$ endWork svc aid (Just BoundByArena)
      NeedsChunk region
        | region `elem` cwNamed work → pure (Left ("a chain's plan named a chunk it was given: " <> Text.pack (show region)))
        | ChainBatch ← cwTarget work, length (cwNamed work) >= 2, not (cwSingle work) → do
            -- A BATCH THAT NAMES A THIRD CHUNK IS PLANNED AGAIN AS ONE STRUCTURAL UPDATE: one inspection reads at most the chunk
            -- its obligation belongs to and the one across the face
            -- the first attempt ends here, and its asks go as a failed attempt's do
            releaseAsks svc aid work False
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

-- | The chain's read of the wanted chunks delivered them.
chainWantedRead ∷ Service → ArenaId → D.WantedPage → STM ()
chainWantedRead svc aid page = modifyChain svc aid (\c → c {chainWanted = Just (D.wantedChunks page)})

-- | The chain's read of the wanted chunks failed (its cause recorded as any read's): the chain tries again once the state
-- changes.
chainReadFailed ∷ Service → ArenaId → STM ()
chainReadFailed svc aid = block svc aid BoundByArena
