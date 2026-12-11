-- | The generation workers: the only threads that call a function arena's chunk function.
--
-- A worker packs one chunk at a time. It claims a call the owner's dispatch created ('stateCalls'), packs the call's region with
-- 'packChunk', evaluates the whole result, and reports it in one transaction: the chunk is written to its arena's arrivals, or
-- the typed failure is kept, for the owner to give the jobs that wait. A call is created, and a worker claims one, only in a
-- transaction that finds the service open, so every call is taken by the close or by a worker, never both and never neither.
--
-- == The one guard
--
-- Every exit of a worker, whatever ends it, runs one guard: a release registered in the worker's scoped startup before it
-- acknowledges, as the inbox adapter registers its abort ("Hetoimasia.Runtime.Inbox"), so it runs before the worker's completion
-- is published. In one transaction it closes the service as 'closeServiceSTM' does (nothing changes where it is already closed)
-- and lets go of the call the worker had claimed, which then has no result: the jobs that waited for it are acknowledged and
-- their credits return. Nothing is left to a handler in the loop. A stop is read between calls, so one that arrives during a call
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
import Control.Exception (SomeAsyncException, SomeException, evaluate, fromException, throwIO, try, uninterruptibleMask_)
import Control.Monad (forM_, void)
import Control.Monad.IO.Class (liftIO)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Foundation.Log (Component, Logger, logWarning, unsafeComponent)
import Hetoimasia.Foundation.Resource (allocResource)
import Hetoimasia.Foundation.Worker (WorkerDefinition, stopRequested, workerDefinition)
import Hetoimasia.Terrain.Generated (packChunk)
import Hetoimasia.Terrain.Residency (RegionKey)
import Hetoimasia.Terrain.Runtime.Internal.Core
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
            Just (key, generator) → packCall svc index key generator >> loop

-- | Claim the oldest call no worker has claimed (the least 'callSerial'), in a transaction that finds the service open, its parent session included (a
-- call left unclaimed is the closing transaction's to settle); retry while there is none.
claimSTM ∷ Service → Int → STM (RegionKey, Generator)
claimSTM svc index = do
  st ← admitting svc >>= either (const retry) pure
  case sortOn (callSerial . snd) [(key, call) | (key, call) ← Map.toList (stateCalls st), CallUnclaimed ← [callPhase call]] of
    [] → retry
    (key, call) : _ → do
      modifySt svc (\cur → cur {stateCalls = Map.insert key call {callPhase = CallClaimed index} (stateCalls cur)})
      pure (key, callGenerator call)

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

-- | The guard: close the service, and let go of the call this worker had claimed, with no result.
guardSTM ∷ Service → Int → STM ()
guardSTM svc index = do
  closeServiceSTM svc
  st ← readSt svc
  forM_ [(key, call) | (key, call) ← Map.toList (stateCalls st), CallClaimed claimer ← [callPhase call], claimer == index] $ \(key, call) →
    letGo svc key call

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
