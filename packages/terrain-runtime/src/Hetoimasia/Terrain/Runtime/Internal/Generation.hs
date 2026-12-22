-- | The generation workers: the only threads that call a function arena's chunk function, and the only threads that work out a
-- held chunk's pockets, for its arena's reveal chain or for the knowledge read in hand, which calls the sky-level function.
-- Nothing of the game runs on the owner or inside a transaction ("Where the game runs" in the package README).
--
-- A worker packs one chunk or analyses one at a time. It claims the oldest call the owner's dispatch created ('stateCalls') or
-- analysis a chain ('stateAnalyses') or the knowledge read in hand ('stateReadAnalyses') asked for, in creation order. A call it packs with 'packChunk', evaluates the whole result,
-- and reports it in one transaction: the chunk is written to its arena's arrivals, or the typed failure is kept, for the owner to
-- give the jobs that wait. An analysis it works out from the chunk its arena holds ('D.groundChunk'), evaluates whole, and
-- reports in one transaction: the analysed chunk is written to the ground of the piece of chain work in hand while that piece is
-- the one it was made for and names it (or of the knowledge read in hand, by the same rule), and dropped otherwise; a sky-level function that throws ends it with the typed failure a throwing chunk has, its text logged.
-- A call or an analysis is created, and a worker claims one, only in a transaction that finds the service open, so every one is
-- taken by the close or by a worker, never both and never neither.
--
-- == The one guard
--
-- Every exit of a worker, whatever ends it, runs one guard: a release registered in the worker's scoped startup before it
-- acknowledges, as the inbox adapter registers its abort ("Hetoimasia.Runtime.Inbox"), so it runs before the worker's completion
-- is published. In one transaction it closes the service as 'closeServiceSTM' does (nothing changes where it is already closed)
-- and lets go of the call or the analysis the worker had claimed, which then has no result: the jobs that waited for a call are
-- acknowledged and their credits return, and an analysis is removed. Nothing is left to a handler in the loop. A stop is read between calls, so one that arrives during a call
-- takes effect when the call returns; an exception ends the worker wherever it arrives, and the guard runs.
--
-- An exit before the guard is registered (at the startup gate, 'PointGenerationStartup') belongs to the service's construction:
-- the service is built only once every worker has acknowledged, so the construction fails, closes the service and stops and
-- joins the workers it had started ("Hetoimasia.Terrain.Runtime".'Hetoimasia.Terrain.Runtime.withTerrainService').
--
-- == State
--
-- A worker keeps nothing of its own: the call it holds is the call the service's state records as claimed by its index. It reads
-- and writes the service's state and a function arena's chunks ('Generator') only in transactions, and calls the game only
-- outside them.
module Hetoimasia.Terrain.Runtime.Internal.Generation
  ( generationDefinition
  , generationComponent
  , tryNonAsync
  , logThrown
  ) where

import Control.Concurrent.STM
import Control.DeepSeq (force)
import Control.Exception (SomeAsyncException, SomeException, evaluate, fromException, throwIO, try, uninterruptibleMask_)
import Control.Monad (forM_, void, when)
import Control.Monad.IO.Class (liftIO)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Foundation.Log (Component, Logger, logWarning, unsafeComponent)
import Hetoimasia.Foundation.Resource (allocResource)
import Hetoimasia.Foundation.Worker (WorkerDefinition, stopRequested, workerDefinition)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Generated (GeneratedSource, PackedChunk, heldChunk, packChunk)
import Hetoimasia.Terrain.Residency (RegionKey)
import Hetoimasia.Terrain.Runtime.Internal.Chain (analysisCurrent)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Hand (readAnalysisCurrent)
import Hetoimasia.Terrain.Runtime.Internal.Types

-- | The component a generation worker's records are reported under.
generationComponent ∷ Component
generationComponent = unsafeComponent "terrain.runtime.generation"

-- | A generation worker, by its index. It captures the service and nothing else.
generationDefinition ∷ Service → Int → WorkerDefinition ()
generationDefinition svc index = workerDefinition (Text.pack ("terrain.runtime.generation." <> show index)) startup run
  where
    startup _ = do
      -- the test seam's gate: an exit here comes before the guard, and fails the service's construction
      liftIO (probePoint (serviceProbe svc) (PointGenerationStartup index))
      -- THE ONE GUARD, registered before the worker acknowledges: released on every exit, before the completion is published
      allocResource (pure ()) (\() → uninterruptibleMask_ (atomically (guardSTM svc index)))
    run token () = loop
      where
        loop =
          atomically ((Nothing <$ (stopRequested token >>= check)) `orElse` (Just <$> claimSTM svc index)) >>= \case
            Nothing → pure ()
            Just (Left (key, generator)) → packCall svc index key generator >> loop
            Just (Right (whose, key, input)) → analyseCall svc index whose key input >> loop

-- | Claim the oldest call or analysis no worker has claimed (the least serial of either), in a transaction that finds the service
-- open, its parent session included (one left unclaimed is the closing transaction's to settle); retry while there is none. A
-- call is 'Left', an analysis 'Right'.
claimSTM ∷ Service → Int → STM (Either (RegionKey, Generator) (AnalysisOf, RegionKey, AnalysisInput))
claimSTM svc index = do
  st ← admitting svc >>= either (const retry) pure
  let calls = [(callSerial call, Left (key, call)) | (key, call) ← Map.toList (stateCalls st), CallUnclaimed ← [callPhase call]]
      -- only an analysis the piece in hand still needs: its piece current ('analysisCurrent': this attempt, naming the chunk, not
      -- ended) and its arena live and not paused; any other is left unclaimed for the one place that removes records
      analyses =
        [ (analysisSerial rec, Right (OfChain, key, rec, ground))
        | (key@(aid, region), rec) ← Map.toList (stateAnalyses st)
        , AnalysisUnclaimed ← [analysisPhase rec]
        , analysisCurrent st aid region rec
        , Just ground ← [pieceGround <$> statePiece st]
        ]
          -- and only one the knowledge read in hand still needs
          <> [ (analysisSerial rec, Right (OfRead, key, rec, handGround hand))
             | (key@(aid, region), rec) ← Map.toList (stateReadAnalyses st)
             , AnalysisUnclaimed ← [analysisPhase rec]
             , readAnalysisCurrent st aid region rec
             , Just hand ← [stateReadHand st]
             ]
  case sortOn fst (calls <> analyses) of
    [] → retry
    (_, Left (key, call)) : _ → do
      modifySt svc (\cur → cur {stateCalls = Map.insert key call {callPhase = CallClaimed index} (stateCalls cur)})
      -- built before the claim commits, as every hand-off is: the worker gets the generator, not a selection from the record
      let generator = callGenerator call
      generator `seq` pure (Left (key, generator))
    (_, Right (whose, key@(_, region), rec, PieceGround source chunks analysed)) : _ → do
      modifySt svc (modifyAnalyses whose (Map.insert key rec {analysisPhase = AnalysisClaimed index}))
      -- THE WORKER IS HANDED ONLY WHAT IT USES: the one packed chunk, read here, the source, and where the result goes; never the
      -- arena's chunks, which its retirement must be free to let go of while the worker is held in the sky-level function
      held ← heldChunk region . genHeld <$> readTVar chunks
      -- BUILT BEFORE THE CLAIM COMMITS: the input to weak head normal form, so its strict fields force the lookup here, and the
      -- worker holds the one packed chunk, never an unevaluated lookup that keeps the arena's table reachable
      let input = AnalysisInput source held analysed
      input `seq` pure (Right (whose, key, input))

-- | Whose an analysis is: the piece of chain work in hand's ('stateAnalyses') or the knowledge read in hand's ('stateReadAnalyses').
-- The two are counted apart and never wait for each other's.
data AnalysisOf = OfChain | OfRead

analysesOf ∷ AnalysisOf → St → Map.Map RegionKey AnalysisRec
analysesOf = \case
  OfChain → stateAnalyses
  OfRead → stateReadAnalyses

modifyAnalyses ∷ AnalysisOf → (Map.Map RegionKey AnalysisRec → Map.Map RegionKey AnalysisRec) → St → St
modifyAnalyses whose f st = case whose of
  OfChain → st {stateAnalyses = f (stateAnalyses st)}
  OfRead → st {stateReadAnalyses = f (stateReadAnalyses st)}

-- | Whether what an analysis was made for is still in hand and names its chunk.
currentOf ∷ AnalysisOf → St → RegionKey → AnalysisRec → Bool
currentOf whose st (aid, region) rec = case whose of
  OfChain → analysisCurrent st aid region rec
  OfRead → readAnalysisCurrent st aid region rec

-- | The one place that removes each one's records.
dropOrphansOf ∷ AnalysisOf → Service → STM ()
dropOrphansOf = \case
  OfChain → dropOrphanAnalyses
  OfRead → dropOrphanReadAnalyses

-- | What a worker is handed at an analysis's claim: the source, the one packed chunk it analyses ('Nothing' when the chunk had
-- left memory), and where the made analysis is written (the piece's analysed chunks).
data AnalysisInput = ∀ s. AnalysisInput !(GeneratedSource s) !(Maybe (PackedChunk s)) !(TVar (Map.Map RegionCoord (D.GroundChunk s)))

-- | Pack a claimed call's chunk, evaluate the whole result, and report it. The game's function runs here, outside every
-- transaction. An exception of the 'SomeAsyncException' hierarchy propagates, and the guard runs; any other is the call's typed
-- failure, its text logged.
packCall ∷ Service → Int → RegionKey → Generator → IO ()
packCall svc index key@(_, region) (GenSource source _ chunks) = do
  outcome ← tryNonAsync (evaluate (packChunk source region) >>= either (fmap Left . evaluate) (pure . Right))
  case outcome of
    Left thrown → do
      logThrown (serviceLogger svc) "a function threw while a chunk was packed" [("region", Text.pack (show region))] thrown
      atomically (reportSTM svc index key (pure ()) (Just (ChunkThrew region)))
    Right (Left failure) → atomically (reportSTM svc index key (pure ()) (Just (ChunkRefused region failure)))
    Right (Right chunk) →
      atomically (reportSTM svc index key (modifyTVar' chunks (\c → c {genArrived = Map.insert region chunk (genArrived c)})) Nothing)

-- | Analyse a claimed chunk: its pockets worked out from the chunk the arena holds, evaluated whole, and reported. The sky-level
-- function runs here, outside every transaction. An exception of the 'SomeAsyncException' hierarchy propagates, and the guard
-- runs; any other ends the analysis with the failure a throwing chunk has, its text logged. A chunk that has left memory since
-- the chain asked is no analysis.
analyseCall ∷ Service → Int → AnalysisOf → RegionKey → AnalysisInput → IO ()
analyseCall svc index whose key@(_, region) (AnalysisInput source held analysedVar) =
  case held of
    Nothing → atomically (reportAnalysisSTM svc index whose key (pure ()) AnalysisNoChunk)
    Just chunk → do
      outcome ← tryNonAsync (evaluate (force (D.groundChunk source chunk)))
      case outcome of
        Left thrown → do
          logThrown (serviceLogger svc) "a function threw while a chunk was analysed" [("region", Text.pack (show region))] thrown
          atomically (reportAnalysisSTM svc index whose key (pure ()) (AnalysisFailed (ChunkThrew region)))
        Right analysed →
          atomically (reportAnalysisSTM svc index whose key (modifyTVar' analysedVar (Map.insert region analysed)) AnalysisMade)

-- | A worker lets go of its analysis with its result. While the service is open and the piece it was made for is in hand and names
-- the chunk, the result is kept for the owner (the analysed chunk written to the piece's ground by @keep@); otherwise, the service
-- closed, the arena gone or the piece ended, nothing is kept and the record goes by the one place that removes analyses. Until then it is counted among the
-- service's two, and a read's among the reads' four, by the same rule with the knowledge read in hand in the piece's place.
reportAnalysisSTM ∷ Service → Int → AnalysisOf → RegionKey → STM () → AnalysisResult → STM ()
reportAnalysisSTM svc index whose key keep result = do
  st ← readSt svc
  forM_ (Map.lookup key (analysesOf whose st)) $ \rec → case analysisPhase rec of
    AnalysisClaimed claimer
      | claimer /= index → pure ()
      | otherwise → do
          -- checked first: a report for a piece that is not current keeps nothing of its result
          when (result == AnalysisMade && current) keep
          modifySt svc (modifyAnalyses whose (Map.insert key rec {analysisPhase = AnalysisEnded result}))
          -- the worker has let go of it; one no piece or read in hand owns goes by the one place that removes its kind
          dropOrphansOf whose svc
      where
        current = statePhase st /= Closing && currentOf whose st key rec
    _ → pure ()

-- | A worker lets go of its call with its result. While the service is open the result is kept for the owner (the chunk written
-- to its arena's arrivals by @arrive@); once it is closed nothing is kept, and the jobs that waited are acknowledged here.
reportSTM ∷ Service → Int → RegionKey → STM () → Maybe GeneratorFailure → STM ()
reportSTM svc index key arrive result = do
  st ← readSt svc
  forM_ (Map.lookup key (stateCalls st)) $ \call → case callPhase call of
    CallClaimed claimer
      | claimer /= index → pure ()
      | statePhase st == Closing → letGo svc key call
      | otherwise → do
          maybe arrive (const (pure ())) result
          modifySt svc (\cur → cur {stateCalls = Map.insert key call {callPhase = CallEnded result} (stateCalls cur)})
    _ → pure ()

-- | The guard: close the service, and let go of the call or the analysis this worker had claimed, with no result.
guardSTM ∷ Service → Int → STM ()
guardSTM svc index = do
  closeServiceSTM svc
  st ← readSt svc
  forM_ [(key, call) | (key, call) ← Map.toList (stateCalls st), CallClaimed claimer ← [callPhase call], claimer == index] $ \(key, call) →
    letGo svc key call
  -- the analysis it had claimed ends with no result, and goes by the one place that removes analyses
  forM_ [OfChain, OfRead] $ \whose → do
    modifySt svc (modifyAnalyses whose (Map.map (\rec → if analysisPhase rec == AnalysisClaimed index then rec {analysisPhase = AnalysisEnded AnalysisNoChunk} else rec)))
    dropOrphansOf whose svc

-- | A claimed call ends with the service closed: it is removed, and the jobs that waited for it are acknowledged and their
-- every credit returns, whether the owner still runs or has ended.
letGo ∷ Service → RegionKey → CallRec → STM ()
letGo svc key call = do
  modifySt svc (\cur → cur {stateCalls = Map.delete key (stateCalls cur)})
  mapM_ (acknowledgeEnded svc) (callWaiting call)

-- | Run an action, propagating an asynchronous exception and returning any other.
tryNonAsync ∷ IO a → IO (Either SomeException a)
tryNonAsync action =
  try action >>= \case
    Left failure | Just (_ ∷ SomeAsyncException) ← fromException failure → throwIO failure
    result → pure result

-- | Log the text of an exception the game's code threw, which goes to the log and never into a failure. A logger that fails is
-- ignored here: what the exception decided is already settled, and the thread that logs is the game's caller or a worker, which
-- a diagnostic must not end.
logThrown ∷ Logger → Text → [(Text, Text)] → SomeException → IO ()
logThrown logger message fields thrown =
  void (tryNonAsync (logWarning logger generationComponent message (fields <> [("exception", Text.pack (show thrown))])))
