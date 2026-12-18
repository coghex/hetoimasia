-- | The request in hand (D-23 as amended): which knowledge read or edit over a function arena holds analysed chunks, and what it
-- does next.
--
-- What is known of a cell of a function arena is one evaluation of the kernel's query over the analysed chunks its demand asks for,
-- at most four; an edit's plan runs over the chunks of its cells analysed, one or two. At most one request of the service holds any at a time. A
-- read needs the hand when its demand asks for a chunk and all of its demand is in memory, so that it waits in hand for no load and
-- no room. An edit that asked for chunks needs it while it is the edit its arena would offer for the slot but for its ground,
-- every chunk it asked for held ("Hetoimasia.Terrain.Runtime.Internal.Backed".'Hetoimasia.Terrain.Runtime.Internal.Backed.editsForHand'). The
-- requests that need it wait in a line of their own ('handLine'), written by the owner's choice, in admission order; a request that
-- waits there takes no turn.
--
-- In hand, an edit has its chunks analysed on a generation worker, one after another, and is then offered for the slot; its plan
-- runs over 'editEnv'.
-- Its hand ends when its plan's transaction ends, and when it stops being an edit its arena would offer for any reason but a fresh
-- staging; staged again, it keeps the hand and its analysed chunks, which depend on the chunks alone.
--
-- In hand, the read's steps are steps of its request's preparation: it takes the hand, has its chunks analysed one after another on
-- the generation workers, and starts its pinned read once all are made, under the gates and the line every pinned read has. Each
-- step of that read is given the ground here ('groundedRun') and keeps none of it, so the hand's end ('endReadHand') releases every
-- analysed chunk at once, whatever the read still has in flight.
--
-- The chains' piece in hand is another holder with a count and a reservation of its own: neither waits for the other.
module Hetoimasia.Terrain.Runtime.Internal.Hand
  ( HandNeed (..)
  , handNeed
  , handLine
  , handStepSTM
  , readAnalysisCurrent
  , groundedRun
  , knowledgeRun
  , handChunksFor
  , editEnv
  ) where

import Control.Concurrent.STM
import Control.Monad (unless)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, listToMaybe)
import qualified Data.Set as Set
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Residency (ArenaId, RequestId)
import Hetoimasia.Terrain.Runtime.Internal.Chain (newAttempt)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Types

-- | Where a read whose demand is in memory stands with the hand.
data HandNeed
  = -- | It asks for no chunk: it needs no hand.
    HandNone
  | -- | Another read has the hand or goes before it, or an analysis is being made.
    HandWaits
  | -- | Its next step in hand ('handStepSTM'): to take the hand, to have its next chunk analysed, or to settle a failed analysis.
    HandStep
  | -- | In hand, every chunk it asks for analysed: its pinned read may start.
    HandRead
  deriving stock (Eq, Show)

-- | The one decision of a request's standing, made by the owner's choice and again by the transaction that takes the step. For an
-- edit, 'HandRead' is its chunk analysed: it may be offered for the slot.
handNeed ∷ St → RequestId → Req → HandNeed
handNeed st rid req
  | null (handChunksFor st req) = HandNone
  | otherwise = case stateReadHand st of
      Nothing
        | fmap fst (listToMaybe (sortOn snd (Map.toList (stateHandLine st)))) == Just rid → HandStep
        | otherwise → HandWaits
      Just hand
        | handRequest hand /= rid || beingMade st → HandWaits
        | all ((== Just (AnalysisEnded AnalysisMade)) . phaseOf st hand) (handChunks hand) → HandRead
        | otherwise → HandStep

-- | The chunks a request has analysed in hand: a knowledge read's, or those an edit asked for. None for any other request.
handChunksFor ∷ St → Req → [RegionCoord]
handChunksFor st req = knowledgeChunks st req <> editChunksOf st req

-- | Whether an analysis for a read is unclaimed or on a worker, one whose read has ended included: no other starts until it ends.
beingMade ∷ St → Bool
beingMade st = or [True | rec ← Map.elems (stateReadAnalyses st), case analysisPhase rec of AnalysisEnded _ → False; _ → True]

-- | Where the read in hand's analysis of a chunk stands, if it has one.
phaseOf ∷ St → ReadHand → RegionCoord → Maybe AnalysisPhase
phaseOf st hand region = case Map.lookup (handArena hand, region) (stateReadAnalyses st) of
  Just rec | analysisAttempt rec == handAttempt hand → Just (analysisPhase rec)
  _ → Nothing

-- | The line for the hand as it should be, given the reads that need the hand now and do not have it, in admission order: each keeps
-- its place, one with none takes one at the back, and a read no longer ready loses its own. With it, the next place. 'Nothing' when
-- the line is as it should be, so nothing is written and no one is woken.
handLine ∷ St → [RequestId] → Maybe (Map.Map RequestId Word64, Word64)
handLine st ready
  | line' == stateHandLine st = Nothing
  | otherwise = Just (line', stateNextPlace st + fromIntegral (length newcomers))
  where
    kept = Map.restrictKeys (stateHandLine st) (Set.fromList ready)
    newcomers = filter (`Map.notMember` kept) ready
    line' = foldr (uncurry Map.insert) kept (zip newcomers [stateNextPlace st ..])

-- | A read's next step in hand, in one transaction, decided on this state by 'handNeed': it takes the hand if it is free and has its
-- next chunk analysed, unless an analysis of an earlier hand is still on its worker; or it settles with the failure an analysis
-- ended with, which ends the hand. Whether it did anything.
handStepSTM ∷ Service → RequestId → STM Bool
handStepSTM svc rid = do
  st ← readSt svc
  case Map.lookup rid (stateRequests st) of
    Just req
      | HandStep ← handNeed st rid req
      , Just aid ← reqArena req
      , Just (GenSource source _ chunks) ← Map.lookup aid (stateArenas st) >>= arenaGenerator →
          case stateReadHand st of
            Nothing → do
              attempt ← newAttempt svc
              ground ← PieceGround source chunks <$> newTVar Map.empty
              let hand = ReadHand rid aid (handChunksFor st req) attempt ground
              modifySt svc (\cur → cur {stateReadHand = Just hand, stateHandLine = Map.delete rid (stateHandLine cur)})
              True <$ analyseNext hand
            Just hand → case [(region, result) | region ← handChunks hand, Just (AnalysisEnded result) ← [phaseOf st hand region], result /= AnalysisMade] of
              (_, AnalysisFailed failure) : _ → True <$ terminate svc rid (Failed (Generator failure))
              -- the read's interest keeps its chunks in memory: one that left is the accounting's defect
              (region, _) : _ → do
                let why = Text.pack ("a chunk a request in hand holds left memory before it was analysed: " <> show region)
                recordDefect svc (AccountingDefect why)
                True <$ terminate svc rid (Failed (HostFailure why))
              [] → True <$ analyseNext hand
    _ → pure False
  where
    analyseNext hand = do
      st ← readSt svc
      unless (beingMade st) $
        case [region | region ← handChunks hand, not (isJust (phaseOf st hand region))] of
          region : _ →
            modifySt svc $ \cur →
              cur
                { stateReadAnalyses = Map.insert (handArena hand, region) (AnalysisRec AnalysisUnclaimed (stateNextCall cur) (handAttempt hand)) (stateReadAnalyses cur)
                , stateNextCall = stateNextCall cur + 1
                }
          [] → pure ()

-- | WHETHER AN ANALYSIS IS THE READ IN HAND'S, the one check its claim and its report share: its arena live, and the read it was made
-- for in hand, in this arena, asking for its chunk. A pause ends no read, so it ends no analysis of one.
readAnalysisCurrent ∷ St → ArenaId → RegionCoord → AnalysisRec → Bool
readAnalysisCurrent st aid region rec = Map.member aid (stateArenas st) && case stateReadHand st of
  Just hand → handArena hand == aid && handAttempt hand == analysisAttempt rec && region `elem` handChunks hand
  Nothing → False

-- | The evaluation a knowledge read of a function arena makes with no chunk supplied, the sky answered from the levels it keeps: the
-- whole answer of a read that asks for no chunk, and what a pinned read holds between its steps. 'Nothing' over a recipe's arena.
knowledgeRun ∷ Arena → TileCoord → KnowledgeSkies → Maybe (D.Provider → D.Observed D.CellKnowledge)
knowledgeRun arena tile skies = case arenaGenerator arena of
  Just (GenSource source _ _) → Just (queryOver (D.mkFunctionEnvWithSkies (D.envLimits (arenaEnv arena)) source (namedSkies tile skies) D.noGround) tile)
  Nothing → Nothing

-- | The same evaluation with the analysed chunks of the read in hand, when the request is that read: what each step of its pinned read
-- is given, read in the transaction that finds the read still wanted.
groundedRun ∷ St → RequestId → STM (Maybe (D.Provider → D.Observed D.CellKnowledge))
groundedRun st rid = case (stateReadHand st, Map.lookup rid (stateRequests st)) of
  (Just hand, Just req)
    | handRequest hand == rid
    , CGeneratedKnowledge tile skies _ ← reqCmd req
    , Just arena ← Map.lookup (handArena hand) (stateArenas st)
    , PieceGround source _ analysedVar ← handGround hand → do
        analysed ← readTVar analysedVar
        let ground = foldr D.withChunk D.noGround (Map.elems analysed)
        pure (Just (queryOver (D.mkFunctionEnvWithSkies (D.envLimits (arenaEnv arena)) source (namedSkies tile skies) ground) tile))
  _ → pure Nothing

-- | THE ENVIRONMENT AN EDIT'S PLAN RUNS OVER: a recipe arena's own; over a function arena the one that calls no function of the game
-- ('D.mkFunctionEnvWithSkies'), with no level named, and the edit's analysed chunks supplied, every one it asked for, read from its
-- hand in the transaction that grants the slot. 'Nothing' for an edit that asked for chunks and has not every one analysed in hand.
editEnv ∷ St → RequestId → Arena → STM (Maybe D.Env)
editEnv st rid arena = case (arenaGenerator arena, Map.lookup rid (stateRequests st)) of
  (Nothing, _) → pure (Just (arenaEnv arena))
  (Just (GenSource source _ _), Just req)
    | null (editChunksOf st req) → pure (Just (D.mkFunctionEnvWithSkies limits source [] D.noGround))
  (Just _, Just req)
    | Just hand ← stateReadHand st
    , handRequest hand == rid
    , PieceGround source _ analysedVar ← handGround hand → do
        analysed ← readTVar analysedVar
        pure $ case traverse (`Map.lookup` analysed) (editChunksOf st req) of
          Just chunks → Just (D.mkFunctionEnvWithSkies limits source [] (foldr D.withChunk D.noGround chunks))
          Nothing → Nothing
  _ → pure Nothing
  where
    limits = D.envLimits (arenaEnv arena)

queryOver ∷ D.Env → TileCoord → D.Provider → D.Observed D.CellKnowledge
queryOver env tile provider = D.queryCell env provider tile
