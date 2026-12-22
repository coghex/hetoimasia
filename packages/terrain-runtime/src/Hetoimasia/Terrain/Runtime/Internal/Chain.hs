-- | The reveal chains of the function arenas ("The reveal chain" in the package README): the owner's work that stages the chunks an arena
-- holds and works the obligations their staging queues, so covered air becomes known when touching air connects it to known air.
--
-- == What a chain owes
--
-- Three kinds of work, each read from the arena's own state ('Chain'): the staging of a held chunk not staged since it arrived
-- (the store's 'planChunk'); the staging of a chunk the store records as wanted ('D.queryWanted', read a page at a time by a
-- pinned query), asked for when the arena does not hold it and staged from the held chunk whether or not it was staged before,
-- owed until the store no longer records the want; and the batches of an obligation queued in the store ('planDiscovery'). A
-- chunk that leaves memory before it was staged is owed nothing on that account; a want is the store's and stays owed.
--
-- == One piece in hand
--
-- A piece of chain work is the staging of one chunk or one batch. At most one is in hand in the service ('Piece'), whatever the
-- number of arenas. It takes what it needs in one order: its asks, one at a time and each once the chunk before it is held; each
-- analysed chunk, worked out on a generation worker; then the session's slot, for one transaction a plan, granted as discovery
-- is ('SlotDiscovery'). It waits in hand only for what is in flight and always reports: a load, an analysis, the slot's grant,
-- its plan's transaction. A plan starts with no ground; one that names a chunk it was not given ends with nothing planned
-- ('Txn.NeedsChunk'), and the piece asks for the chunk, has it analysed and plans again with it. A batch that names a third chunk
-- is planned again as one structural update ('singleUpdate'). Anything else ends the piece ('PieceEnd'), in one step that
-- releases its every ask and analysed chunk; its plan, if one runs, is cancelled at the owner's next step. Only its own
-- publication completes it, and the store's answer that a held chunk's staging has nothing to do. When a piece ends, another
-- arena with work ready goes before the same arena goes again.
--
-- == What is current
--
-- Everything in flight is applied in one place for its kind, which first checks it against what started it and, if that is no
-- longer current, records nothing of it: a load's report and an arrival ('Core.applyEvent', 'Core.chainChunkArrived', against
-- the piece's asks), an analysis ('analysisCurrent', the piece's attempt), a plan's result ('chainSlotOver', the piece in hand
-- and not ended; its publication, 'chainPlanValid'), a read of the wanted chunks ('chainReadOver', the store version it pinned
-- and the place it read from).
--
-- == Passes and what a refusal leaves
--
-- Each arena's chain goes through what it owes in passes ('Pass'), in one fixed order: the batch, the held chunks owed their
-- staging, and the store's wanted chunks in the store's order. In a pass each piece is tried at most once. No record is kept per
-- refused piece: the pass keeps the store version it started at and the oldest reader pin at its first plan a reader blocked.
-- When no piece of the pass is left to try, a new pass starts if either has moved; otherwise the chain rests. A chunk that
-- arrives without the piece in hand having asked for it starts its arena's pass afresh. What the pass read of the wanted chunks
-- counts only at the store version it was read at ('WantPage'): once the version moves, the pass reads on after the last wanted
-- chunk it tried. A pause of the arena and storage pressure are gates, not refusals: a try they stop marks nothing, and the pass
-- starts afresh when the pause ends.
--
-- == One line for room
--
-- The first piece refused for room, by a busy ask or an ask the model dropped with no failure of its load, is the head of one
-- line ('LineHead'), which keeps nothing else. While there is a head no chain makes an ask that would have to load a chunk: such
-- a piece is held back, tried like any other piece of its pass. The line moves when the model, as it is, would admit the head's
-- next ask (a dry run of the model's step, its result dropped); the head is then tried first, before any other arena's turn, and
-- its try counts as its arena's turn. When that try ends every arena's pass starts afresh, and the piece is the head again only
-- if room refused it again. A head owed nothing any more, or whose arena pauses, closes or retires, leaves the line, and every
-- pass starts afresh then too.
--
-- == A check is not a try
--
-- Every reading the owner makes to choose its work ('chainSteps') is pure: it takes no slot, asks nothing, releases nothing and
-- commits nothing. The owner's choice is one transaction that waits on the state it reads, so any change a check could see wakes
-- it, and against unchanged state the chains do nothing.
--
-- State, owner, thread, lifetime: the chains, the piece and the line's head are the service's, written in transactions of the
-- service's state by the owner thread, and by the transactions that apply a model event (a port's admission or view demand that
-- drops the piece's ask or fails its load, 'applyEvent') or end an arena (a lease's release, a client's end, the service's close,
-- a worker's guard); an arena's chain ends with the arena ('endChainOf').
module Hetoimasia.Terrain.Runtime.Internal.Chain
  ( chainReady
  , chainPlanner
  , ChainStep (..)
  , chainSteps
  , chainOwnSteps
  , chainReads
  , chainStepSTM
  , chainReadSTM
  , chainSlotOver
  , chainCommitted
  , chainWantsChanged
  , wantedPageSize
  , chainReadOver
  , chainReadAlive
  , chainPlanValid
  , analysisCurrent
  , newAttempt
  , singleUpdate
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM
import Control.Monad (forM_, when)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, isNothing)
import qualified Data.Set as Set
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Handling (..))
import Hetoimasia.Terrain.Runtime.Backed.Txn (Done (..))
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Types
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (conditions, oldestPin, planChunk, planDiscovery, storeHeader, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (Planner)

-- | What a step of the chains does next.
data ChainStep
  = -- | The piece in hand ends.
    EndPiece !PieceEnd
  | -- | The piece in hand asks for a chunk.
    Ask !RegionCoord
  | -- | The piece in hand has a held chunk it named analysed.
    Analyse !RegionCoord
  | -- | The analyses no piece owns and nothing holds are dropped.
    DropOrphans
  | -- | An arena's pause is seen.
    NotePause !ArenaId
  | -- | An arena's pause ended: its pass starts afresh.
    Afresh !ArenaId
  | -- | An arena's pass is done and its store or its oldest pin moved: a new pass starts.
    NextPass !ArenaId
  | -- | The model would admit the head's next ask: the head is tried first.
    MoveLine
  | -- | The head is owed nothing any more (its staging's chunk left memory, or its batch's queue is empty): it leaves the line.
    DropHead
  | -- | A piece of an arena's pass is taken in hand.
    Choose !ArenaId !ChainTarget
  | -- | An arena's pass reads its next page of wanted chunks, after this region ('Nothing': from the first).
    ReadWants !ArenaId !(Maybe RegionCoord)
  deriving stock (Eq, Show)

-- | What an arena's pass offers next: a piece, a page of wanted chunks to read, or nothing left to try.
data Next
  = NextPiece !ChainTarget
  | NextRead !(Maybe RegionCoord)
  | Exhausted

-- | Whether the arena holds the chunk, as the model charges it, and is not evicting it (as the owner's preparation reads it).
held ∷ St → ArenaId → RegionCoord → Bool
held st aid region =
  or
    [ isJust (R.regionChunkBytes r) && not (R.regionEvicting r) && not (R.regionChunkEvicting r)
    | r ← R.modelRegions (stateModel st)
    , R.regionArena r == aid
    , R.regionCoord r == region
    ]

-- | Whether the slot runs a plan of the chains, as its grant recorded ('slotChain').
chainPlanRunning ∷ St → Bool
chainPlanRunning st = maybe False slotChain (stateSlot st)

-- | Whether the slot runs the plan of this arena's piece.
planning ∷ St → ArenaId → Bool
planning st aid = case stateSlot st of
  Just task → slotArena task == aid && slotChain task
  Nothing → False

-- | What the arena's pass offers next, in its fixed order: the batch, the held chunks owed their staging, the wanted chunks read.
-- A page of wanted chunks counts only at the store version it was read at; past it, the pass reads on after the last it tried.
nextOf ∷ Arena → Chain → Next
nextOf arena c
  | queued, not (passBatchTried p) = NextPiece ChainBatch
  | r : _ ← [r | r ← Set.toAscList (chainUnstaged c), Set.notMember r (passTried p)] = NextPiece (ChainStage r)
  -- a wanted chunk the pass tried already (as a staging) is stepped past: its want stays owed, for the next pass
  | Just page ← current, r : _ ← [r | r ← pageChunks page, Set.notMember r (passTried p)] = NextPiece (ChainWant r)
  | Just page ← current, pageLast page = Exhausted
  | passWantsEnd p == Just version = Exhausted
  | chainWantedCount c > 0 = NextRead (wantCursor version p)
  | otherwise = Exhausted
  where
    p = chainPass c
    version = storeVersion (arenaStore arena)
    queued = D.pendingObligations (storeHeader (arenaStore arena)) > 0
    current = passPage p >>= \page → if pageVersion page == version then Just page else Nothing

-- | WHETHER THE LINE MOVES: the model, as it is, would admit the head's next ask. Its asks in order, the chunks at the front that
-- are held, then the first that is not: a dry run of the model's step whose result is dropped. Never while the head's arena is
-- gone or paused (it then leaves the line).
lineMoves ∷ St → LineHead → Bool
lineMoves st h = case Map.lookup aid (stateArenas st) of
  Just arena | null (conditions (arenaStore arena)) → fit (stateModel st) (takeWhile isHeld asks <> take 1 (dropWhile isHeld asks))
  _ → False
  where
    aid = headArena h
    asks = headAsks h
    isHeld = held st aid
    fit _ [] = True
    fit model (region : rest) = case R.step model (R.AskChunk aid region) of
      (model', Right _) → fit model' rest
      (_, Left _) → False

-- | THE STEPS THE CHAINS WOULD TAKE NOW, in the order they are preferred: the piece in hand's; the arenas' bookkeeping; then, with
-- no piece in hand and no plan of the chains in the slot, the head of the line once the line moves, or a piece of the next arena
-- in turn; and the reads of wanted chunks a pass needs. Pure: the one reading both the owner's chooser and the step make, so a
-- step is offered only when it changes something. Nothing while the service closes.
chainSteps ∷ St → [ChainStep]
chainSteps st
  | statePhase st /= Running = []
  | otherwise =
      maybe [] pieceSteps (statePiece st)
        <> [DropOrphans | not (null (orphanAnalyses st))]
        <> [DropHead | Just h ← [stateLineHead st], headOwesNothing h]
        <> concatMap bookkeeping arenas
        <> choice
        <> wantReads
  where
    arenas = [(aid, arena, chainOf st aid) | (aid, arena) ← Map.toList (stateArenas st), isJust (arenaGenerator arena)]
    paused arena = not (null (conditions (arenaStore arena)))
    -- a head the piece in hand is trying settles with that piece's end
    headOwesNothing h = not (beingTried h) && case (Map.lookup (headArena h) (stateArenas st), headTarget h) of
      (Just _, ChainStage region) → Set.notMember region (chainUnstaged (chainOf st (headArena h)))
      (Just arena, ChainBatch) → D.pendingObligations (storeHeader (arenaStore arena)) == 0
      _ → False
    beingTried h = maybe False (\p → (pieceArena p, pieceTarget p) == (headArena h, headTarget h)) (statePiece st)
    hasPiece aid = maybe False ((== aid) . pieceArena) (statePiece st)
    bookkeeping (aid, arena, c)
      | paused arena, not (chainPauseSeen c) = [NotePause aid]
      | not (paused arena), chainPauseSeen c = [Afresh aid]
      | paused arena = []
      | not (hasPiece aid)
      , Exhausted ← nextOf arena c
      , storeVersion (arenaStore arena) /= passVersion (chainPass c) || maybe False (/= oldestPin (arenaStore arena)) (passPin (chainPass c)) =
          [NextPass aid]
      | otherwise = []
    -- ARENAS TAKE TURNS: after the arena whose piece ended last, those after it in order, then it
    inTurn = case stateChainLast st of
      Nothing → arenas
      Just lastAid → sortOn (\(aid, _, _) → aid <= lastAid) arenas
    choice
      | isJust (statePiece st) || chainPlanRunning st = []
      | Just h ← stateLineHead st, lineMoves st h = [MoveLine]
      | otherwise = [Choose aid target | (aid, arena, c) ← inTurn, not (paused arena), NextPiece target ← [nextOf arena c]]
    wantReads =
      [ ReadWants aid after
      | (aid, arena, c) ← inTurn
      , not (paused arena)
      -- a pass a pause stopped is not read on: it starts afresh first ('Afresh')
      , not (chainPauseSeen c)
      , isNothing (chainReadFrom c)
      , Map.notMember (GatherChain aid) (stateGathers st)
      , NextRead after ← [nextOf arena c]
      ]
    pieceSteps p = case Map.lookup aid (stateArenas st) of
      Nothing → end EndGate
      Just arena
        | paused arena → end EndGate
        | Just why ← pieceEnd p → end why
        | ChainStage region ← pieceTarget p, Set.notMember region (chainUnstaged c) → end EndLeft
        | planning st aid → []
        | ChainWant region ← pieceTarget p, region `notElem` pieceAsks p → [Ask region]
        | otherwise → named (pieceNamed p)
      where
        aid = pieceArena p
        c = chainOf st aid
        -- the end waits while the slot's plan of it still holds its ground: the plan is cancelled at the owner's next step
        end why = [EndPiece why | not (slotHoldsGround st aid)]
        -- the chunks the plan named, in order: each asked for, then once held analysed
        named [] = []
        named (region : rest)
          | region `notElem` pieceAsks p = [Ask region]
          | not (held st aid region) = []
          | otherwise = case Map.lookup (aid, region) (stateAnalyses st) of
              Nothing
                | Map.size (stateAnalyses st) < analysedChunkLimit → [Analyse region]
                | otherwise → []
              -- one an ended piece left on a worker is that worker's until it reports, and then dropped
              Just rec | analysisAttempt rec /= pieceAttempt p → []
              Just rec → case analysisPhase rec of
                AnalysisEnded AnalysisMade → named rest
                AnalysisEnded _ → end EndFailed
                _ → []

-- | Whether a live, unpaused function arena has the piece in hand with a plan ready for the slot: not ended, a wanted chunk it
-- stages held, and every chunk the plan named analysed for it. Pure, for the slot's contenders.
chainReady ∷ St → ArenaId → Bool
chainReady st aid = case (Map.lookup aid (stateArenas st), statePiece st) of
  (Just arena, Just p)
    | pieceArena p == aid
    , isJust (arenaGenerator arena)
    , null (conditions (arenaStore arena))
    , isNothing (pieceEnd p)
    , not (planning st aid)
    , targetReady p
    , all (made p) (pieceNamed p) →
        True
  _ → False
  where
    made p region = case Map.lookup (aid, region) (stateAnalyses st) of
      Just rec → analysisAttempt rec == pieceAttempt p && analysisPhase rec == AnalysisEnded AnalysisMade
      Nothing → False
    targetReady p = case pieceTarget p of
      ChainStage region → Set.member region (chainUnstaged (chainOf st aid))
      ChainWant region → region `elem` pieceAsks p && held st aid region
      ChainBatch → True

-- | Whether a plan of the slot over this arena may go on and publish: always over a recipe arena; over a function arena, while it
-- is the piece in hand's, the piece has not ended, and a staging's chunk is still owed its staging. The slot's step cancels a plan
-- that may not go on, and its publication refuses it.
chainPlanValid ∷ St → ArenaId → Bool
chainPlanValid st aid = case Map.lookup aid (stateArenas st) of
  Just arena
    | Just _ ← arenaGenerator arena → case statePiece st of
        Just p | pieceArena p == aid → isNothing (pieceEnd p) && owed p
        _ → False
    | otherwise → True
  Nothing → True
  where
    owed p = case pieceTarget p of
      ChainStage region → Set.member region (chainUnstaged (chainOf st aid))
      _ → True

-- | WHETHER AN ANALYSIS IS THE PIECE IN HAND'S, the one check its claim and its report share: its arena live and not paused, and
-- the piece it was made for in hand, in this arena, naming its chunk, and not ended. Checked in the transaction that claims it
-- and in the one that applies its report: a report after a pause keeps nothing (its charge goes by the existing path).
analysisCurrent ∷ St → ArenaId → RegionCoord → AnalysisRec → Bool
analysisCurrent st aid region rec = live && case statePiece st of
  Just p → pieceArena p == aid && pieceAttempt p == analysisAttempt rec && region `elem` pieceNamed p && isNothing (pieceEnd p)
  Nothing → False
  where
    live = maybe False (null . conditions . arenaStore) (Map.lookup aid (stateArenas st))

-- | The plan of the piece in hand once it is ready ('chainReady'), over the analysed chunks it named: the staging of its chunk, or
-- a batch, under limits of one structural update once its batch named a third chunk. 'Nothing' when it is not ready.
chainPlanner ∷ Service → St → ArenaId → STM (Maybe Planner)
chainPlanner svc st aid
  | not (chainReady st aid) = pure Nothing
  | otherwise = case (Map.lookup aid (stateArenas st), statePiece st) of
      (Just arena, Just p@Piece {pieceGround = PieceGround source _ analysedVar}) → do
        analysed ← readTVar analysedVar
        let ground = foldr D.withChunk D.noGround [gc | region ← pieceNamed p, Just gc ← [Map.lookup region analysed]]
            limits = configDiscovery (serviceConfig svc)
        case (if pieceSingle p then singleUpdate limits else Right limits) of
          Left why → do
            recordDefect svc (OwnerDefect (Text.pack ("the limits of one structural update were refused: " <> show why)))
            pure Nothing
          Right planLimits → do
            -- the environment that calls no function of the game, with no level named: a plan that lacks a level names a chunk, which
            -- the piece asks for, has analysed and plans again with, as for any chunk a plan names
            let env = D.mkFunctionEnvWithSkies planLimits source [] ground
                store = arenaStore arena
            pure . Just $ case pieceTarget p of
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

-- | The chains' own steps, those that take no slot and start no read: the sixth kind in the owner's fairness rule (requirement 6
-- of #905, "The owner's turns").
chainOwnSteps ∷ St → [ChainStep]
chainOwnSteps = filter (\case ReadWants _ _ → False; _ → True) . chainSteps

-- | The reads of the wanted chunks the chains would start now: pinned reads, started with the reads under the gates every read has.
chainReads ∷ St → [(ArenaId, Maybe RegionCoord)]
chainReads st = [(aid, after) | ReadWants aid after ← chainSteps st]

-- | Take the first of the chains' own steps ('chainOwnSteps'), in one transaction, with the passes' bookkeeping that comes before
-- it: while the first step is bookkeeping (a pause noted, a pass started afresh or anew), it is taken and the steps read again,
-- until the first is another step, which is taken too. Whether it changed anything.
--
-- NO STEP OF THE CHAINS WAITS BEHIND BOOKKEEPING: a steady supply of commits or pauses can make bookkeeping ready at every turn
-- the chains get, and the bookkeeping is ordered before the choice of the next piece; taken with the step after it, it never uses
-- the turn up. The order of the steps is the one 'chainSteps' gives. Each bookkeeping step changes what made it ready, and none
-- makes another in the same transaction (nothing commits in it), so there are at most three for each arena.
chainStepSTM ∷ Service → STM Bool
chainStepSTM svc = go False
  where
    go did =
      readSt svc >>= \st → case chainOwnSteps st of
        [] → pure did
        step : _
          | passBookkeeping step → perform step >> go True
          | otherwise → True <$ perform step
    passBookkeeping = \case
      NotePause _ → True
      Afresh _ → True
      NextPass _ → True
      _ → False
    perform = \case
      EndPiece why → endPiece svc why
      Ask region → askFor svc region
      Analyse region → do
        st ← readSt svc
        forM_ (statePiece st) $ \p →
          modifySt svc $ \cur →
            cur
              { stateAnalyses = Map.insert (pieceArena p, region) (AnalysisRec AnalysisUnclaimed (stateNextCall cur) (pieceAttempt p)) (stateAnalyses cur)
              , stateNextCall = stateNextCall cur + 1
              }
      DropOrphans → dropOrphanAnalyses svc
      DropHead → leaveLine svc
      NotePause aid → do
        modifyChain svc aid (\c → c {chainPauseSeen = True})
        -- a head in the paused arena leaves the line
        st ← readSt svc
        when (fmap headArena (stateLineHead st) == Just aid) (leaveLine svc)
      Afresh aid → freshPass svc aid False
      NextPass aid → freshPass svc aid False
      MoveLine → do
        st ← readSt svc
        forM_ (stateLineHead st) $ \h → do
          -- each pass is taken up again from its mark; the head is tried first, so its own pass passes over it
          -- tried before any other piece; every pass starts afresh when its try ends
          takeInHand svc (headArena h) (headTarget h) True
      Choose aid target → do
        -- tried in this pass, whatever the try's end
        modifyChain svc aid (\c → c {chainPass = tried target c})
        takeInHand svc aid target False
      ReadWants _ _ → pure ()

-- | Start a read of an arena's wanted chunks after a place, by @startRead@ (the owner's pinned read under the read gate), if the
-- chains still offer it ('chainReads'), in one transaction. Whether it started.
chainReadSTM ∷ (ArenaId → Maybe RegionCoord → STM Bool) → Service → St → ArenaId → Maybe RegionCoord → STM Bool
chainReadSTM startRead svc st0 aid after = do
  let offered = elem (aid, after) (chainReads st0)
  if not offered
    then pure False
    else
      startRead aid after >>= \case
        -- in the transaction that pins its version: the count is the one at that version, and the read is this pass's
        True → do
          st ← readSt svc
          let version = maybe 0 (storeVersion . arenaStore) (Map.lookup aid (stateArenas st))
          True <$ modifyChain svc aid (\c → c {chainReadFrom = Just (WantRead version after (chainWantedCount c))})
        False → pure False

-- | WHERE THE PASS READS ITS WANTED CHUNKS ON FROM: after the last it tried, or past a page of the store's version now whose
-- chunks left were all tried already, as stagings (their wants stay owed; the pass steps past them). The one cursor the read's
-- offer, its lifetime check and its result's check share.
wantCursor ∷ Word64 → Pass → Maybe RegionCoord
wantCursor version p = case passPage p of
  Just page | pageVersion page == version, not (null (pageChunks page)) → Just (last (pageChunks page))
  _ → passLastWant p

-- | A piece counted as tried in its pass: a held chunk by its one mark; a want by the place the pass reads on after, the page
-- before it dropped (the wanted chunks it stepped past were tried already), and a mark only if its chunk is held now.
tried ∷ ChainTarget → Chain → Pass
tried target c = case target of
  ChainBatch → p {passBatchTried = True}
  ChainStage region → p {passTried = Set.insert region (passTried p)}
  ChainWant region →
    p
      { passTried = if Set.member region (chainUnstaged c) then Set.insert region (passTried p) else passTried p
      , passPage = fmap (\page → page {pageChunks = drop 1 (dropWhile (/= region) (pageChunks page))}) (passPage p)
      , passLastWant = Just region
      }
  where
    p = chainPass c

-- | A new pass of the arena at its store's version now, with nothing tried (and its pause, as seen).
freshPass ∷ Service → ArenaId → Bool → STM ()
freshPass svc aid seen = do
  st ← readSt svc
  forM_ (Map.lookup aid (stateArenas st)) $ \arena →
    modifyChain svc aid (\c → c {chainPass = newPass (storeVersion (arenaStore arena)), chainPauseSeen = seen})
  -- a pass started afresh: the arena's read waiting in the line is a read from the start, and takes a new place ('leaveLine')
  modifySt svc (\s → s {stateReadLine = Map.delete (ReadOfChain aid) (stateReadLine s)})

-- | Take a piece of an arena's work in hand: a new attempt, with ground of its own.
takeInHand ∷ Service → ArenaId → ChainTarget → Bool → STM ()
takeInHand svc aid target headTry = do
  st ← readSt svc
  forM_ (Map.lookup aid (stateArenas st) >>= arenaGenerator) $ \(GenSource source _ chunks) → do
    analysed ← newTVar Map.empty
    attempt ← newAttempt svc
    modifySt svc $ \cur →
      cur
        { statePiece =
            Just
              Piece
                { pieceArena = aid
                , pieceTarget = target
                , pieceNamed = []
                , pieceSingle = False
                , pieceAsks = []
                , pieceEnd = Nothing
                , pieceAttempt = attempt
                , pieceHeadTry = headTry
                , pieceGround = PieceGround source chunks analysed
                }
        }

-- | A new attempt's serial, from the one counter of generation calls and analyses.
newAttempt ∷ Service → STM Word64
newAttempt svc = do
  st ← readSt svc
  modifySt svc (\cur → cur {stateNextCall = stateNextCall cur + 1})
  pure (stateNextCall st)

-- | THE PIECE IN HAND ASKS FOR A CHUNK. While another piece is the head of the line, an ask that would have to load a chunk is not
-- made: the piece is held back. An ask that does not fit is busy and changes nothing: the piece ends, refused for room.
askFor ∷ Service → RegionCoord → STM ()
askFor svc region = do
  st ← readSt svc
  forM_ (statePiece st) $ \p → do
    let aid = pieceArena p
    if not (held st aid region) && isJust (stateLineHead st) && not (pieceHeadTry p)
      then endPiece svc EndHeldBack
      else
        applyEvent svc (R.AskChunk aid region) >>= \case
          Right _ → modifySt svc (\cur → cur {statePiece = fmap (\q → q {pieceAsks = pieceAsks q <> [region]}) (statePiece cur)})
          Left (R.Busy _) → endPiece svc (EndRoom (pieceAsks p <> [region]))
          Left refusal → do
            recordDefect svc (AccountingDefect (Text.pack ("the model refused a chain's ask for " <> show region <> ": " <> show refusal)))
            endPiece svc EndRefused

-- | END THE PIECE IN HAND, in one step: its asks are released (on the model's one list of events that may free room), its
-- analysed chunks released (one a worker has claimed goes when the worker reports), and what its end means for its pass and the
-- line recorded. The head's try settles the line: every pass starts afresh, and the piece is the head again only if room refused
-- it again. Any other piece refused for room is the head if there is none. A reader's refusal is the pass's witness.
endPiece ∷ Service → PieceEnd → STM ()
endPiece svc why = do
  st ← readSt svc
  forM_ (statePiece st) $ \p → do
    let aid = pieceArena p
        target = pieceTarget p
    forM_ (pieceAsks p) $ \region → applyEvent svc (R.ReleaseChunkAsk aid region)
    releaseGround p
    modifySt svc (\cur → cur {statePiece = Nothing, stateChainLast = Just aid})
    dropOrphanAnalyses svc
    case why of
      EndReader pin → modifyChain svc aid (\c → c {chainPass = (chainPass c) {passPin = passPin (chainPass c) <|> Just pin}})
      _ → pure ()
    when (pieceHeadTry p) (leaveLine svc)
    case why of
      EndRoom asks → do
        cur ← readSt svc
        when (isNothing (stateLineHead cur)) $ modifySt svc (\s' → s' {stateLineHead = Just (LineHead aid target asks)})
      _ → pure ()

-- | Release a piece's analysed chunks: its ground emptied. Its analyses' records go by the one place that removes them.
releaseGround ∷ Piece → STM ()
releaseGround p = case pieceGround p of
  PieceGround _ _ analysed → writeTVar analysed Map.empty

-- | Any plan of a function arena committed, in the publication's own transaction: the store's count of wanted chunks moves by the
-- plan's net change of them ('plWanted'). Status read after the publication sees it.
chainWantsChanged ∷ Service → ArenaId → Int → STM ()
chainWantsChanged svc aid change = modifyChain svc aid (\c → c {chainWantedCount = chainWantedCount c + change})

-- | THE PIECE'S OWN PUBLICATION committed, in the publication's own transaction (only the piece's: any other commit of the arena
-- leaves it in hand): a staging's chunk is staged and, if it was wanted, no longer is (only a staging removes a want, and only
-- its own); and the piece ends.
chainCommitted ∷ Service → ArenaId → STM ()
chainCommitted svc aid = do
  st ← readSt svc
  forM_ (statePiece st) $ \p → when (pieceArena p == aid) $ do
    case pieceTarget p of
      ChainStage region → staged region
      ChainWant region → staged region
      -- the head's batch committed (tried as any piece of its pass, its chunks all held): the asks the head recorded are no
      -- longer its batch's, and the line settles as after the head's try
      ChainBatch → forM_ (stateLineHead st) $ \h → when ((headArena h, headTarget h) == (aid, ChainBatch)) (leaveLine svc)
    endPiece svc EndDone
  where
    staged region = do
      modifyChain svc aid (\c → c {chainUnstaged = Set.delete region (chainUnstaged c)})
      settleHead svc aid region

-- | A chunk of the arena was staged: a head that waited to stage it, as a held chunk or as a wanted one, is owed nothing and leaves
-- the line.
settleHead ∷ Service → ArenaId → RegionCoord → STM ()
settleHead svc aid region = do
  st ← readSt svc
  forM_ (stateLineHead st) $ \h →
    when (headArena h == aid && headTarget h `elem` [ChainStage region, ChainWant region]) (leaveLine svc)

-- | What the end of a plan of the chains that did not publish means for the piece in hand, applied only to the piece that started
-- it, still in hand and not ended, checked in this transaction: a result for a piece that has ended, or whose end is recorded
-- (an ask dropped while the plan ran), is dropped whole, the cause @recordCause@ would record (a pause, pressure, maintenance)
-- and a defect of the store included, and the recorded end stands. The slot starts no other plan of the chains until this one is over, so the piece in hand
-- of the arena is the one the plan was granted for. 'Left' a defect to end the owner with.
chainSlotOver ∷ Service → ArenaId → (Word64, Maybe Word64) → STM () → Done → STM (Either Text.Text ())
chainSlotOver svc aid (_, pin) recordCause done = do
  st ← readSt svc
  case statePiece st of
    Just p | pieceArena p == aid, isNothing (pieceEnd p) → recordCause >> case done of
      -- the plan was made against another version, or waits for maintenance first (in either form the store reports it): it is
      -- planned again in hand
      Remake → pure (Right ())
      MaintenanceFirst → pure (Right ())
      Aborted (HandleWaitReclaim _ _) → pure (Right ())
      -- cancelled: the piece ends at its next step if it may not go on, and otherwise waits for the slot again
      Drained → pure (Right ())
      -- storage pressure: the gate that holds every grant opens again
      Aborted (HandleRetryLater _) → pure (Right ())
      -- a pause is a gate, not a refusal
      Aborted (HandlePause _ _) → Right () <$ endPiece svc EndGate
      Aborted (HandlePausedFor _) → Right () <$ endPiece svc EndGate
      -- staging a chunk the store records already changes nothing: it is staged
      NothingToDo
        | ChainStage region ← pieceTarget p → do
            modifyChain svc aid (\c → c {chainUnstaged = Set.delete region (chainUnstaged c)})
            settleHead svc aid region
            Right () <$ endPiece svc EndDone
        | otherwise → Right () <$ endPiece svc EndRefused
      ReaderBlocks _ _ → Right () <$ endPiece svc (EndReader pin)
      -- a defect of the store's transaction ends the owner: only for a result that is current, like any other
      Aborted HandleSerialize → pure (Left "the slot's transaction was refused for another transaction")
      Aborted (HandleDefect why) → pure (Left why)
      -- a limit of the arena's store (a discovery limit, a full edit file) or any other refusal stops the chain's plans as it
      -- stops discovery: nothing known is forgotten, and it is tried again in the next pass
      Aborted _ → Right () <$ endPiece svc EndRefused
      NeedsChunk region
        | region `elem` pieceNamed p → pure (Left ("a chain's plan named a chunk it was given: " <> Text.pack (show region)))
        | ChainBatch ← pieceTarget p, length (pieceNamed p) >= 2, not (pieceSingle p) → do
            -- A BATCH THAT NAMES A THIRD CHUNK IS PLANNED AGAIN AS ONE STRUCTURAL UPDATE: one inspection reads at most the chunk
            -- its obligation belongs to and the one across the face, the two the batch named first, which its first update
            -- reads. The piece keeps its attempt, its asks and its analysed chunks, which go at its end as always (requirements
            -- 2 and 5); a third chunk named by the one update is requirement 4's defect.
            Right () <$ setPiece p {pieceSingle = True}
        | ChainBatch ← pieceTarget p, length (pieceNamed p) >= 2 →
            pure (Left ("one structural update needs a third chunk: " <> Text.pack (show (pieceNamed p <> [region]))))
        | ChainBatch ← pieceTarget p → Right () <$ setPiece p {pieceNamed = pieceNamed p <> [region]}
        | null (pieceNamed p) → Right () <$ setPiece p {pieceNamed = [region]}
        | otherwise → pure (Left ("a staging named a second chunk: " <> Text.pack (show (pieceNamed p <> [region]))))
    _ → pure (Right ())
  where
    setPiece p = modifySt svc (\cur → cur {statePiece = Just p})

-- | THE ONE PLACE A READ OF THE WANTED CHUNKS IS APPLIED, in the transaction that ends the read, checked first: its result is
-- current only while the arena's store is at the version the read pinned and the pass reads on from the place it read from (a
-- page is what the store records at one version from one place). The result is the page, or 'Left' whether the read was refused
-- (otherwise a gate stopped it). A result that is not current records nothing: not its page, its
-- refusal, its pause or its pressure (@recordCause@, the cause of a failed read as any read's). A current page is the pass's; a
-- current refusal ends the pass's wanted chunks as a refusal by the store does, tried again in the next pass; a current gate (a
-- pause, pressure, a cancellation) records its cause and marks nothing, and the read starts again once the gate opens. The store
-- held as many wanted chunks as the read counted at that version, so a read from the first that finds none while it counted
-- some is a defect. Whether the result was current: a defect of a read that is not is dropped with the rest of it.
chainReadOver ∷ Service → ArenaId → STM () → Either Bool D.WantedPage → STM Bool
chainReadOver svc aid recordCause outcome = do
  st ← readSt svc
  let c0 = chainOf st aid
      p0 = chainPass c0
      version = fmap (storeVersion . arenaStore) (Map.lookup aid (stateArenas st))
  case chainReadFrom c0 of
   Nothing → pure False
   Just rd → do
    modifyChain svc aid (\c → c {chainReadFrom = Nothing})
    let current = not (chainPauseSeen c0) && version == Just (readVersion rd) && Just (readFrom rd) == fmap (`wantCursor` p0) version
    current <$ when current (do
      recordCause
      case outcome of
        Right page → do
          modifyChain svc aid (\c → c {chainPass = (chainPass c) {passPage = Just (WantPage (readVersion rd) (D.wantedChunks page) (isNothing (D.wantedAfter page)))}})
          when (isNothing (readFrom rd) && null (D.wantedChunks page) && readCounted rd > 0) $
            recordDefect svc (AccountingDefect (Text.pack ("the store's wanted chunks were read as none while it counted " <> show (readCounted rd))))
        -- refused: the pass's wanted chunks end; stopped by a gate: nothing is marked
        Left refused → when refused (modifyChain svc aid (\c → c {chainPass = (chainPass c) {passWantsEnd = Just (readVersion rd)}})))

-- | WHETHER A READ OF THE WANTED CHUNKS IN FLIGHT IS STILL WORTH FINISHING, the one lifetime check the owner's chooser and the
-- gather's step share: its arena live and not paused, and the read current (the store at the version it pinned, the pass reading
-- on from the place it read from). One that is not is cancelled, keeping its credits until its ticket drains; its result, if it
-- comes, is dropped by 'chainReadOver' all the same.
chainReadAlive ∷ St → ArenaId → Bool
chainReadAlive st aid = case (Map.lookup aid (stateArenas st), chainReadFrom c) of
  (Just arena, Just rd) →
    null (conditions (arenaStore arena))
      && not (chainPauseSeen c)
      && readVersion rd == storeVersion (arenaStore arena)
      && readFrom rd == wantCursor (storeVersion (arenaStore arena)) (chainPass c)
  _ → False
  where
    c = chainOf st aid

-- | The wanted chunks one read of them returns: the bound of the page the chain knows at once.
wantedPageSize ∷ Int
wantedPageSize = 16
