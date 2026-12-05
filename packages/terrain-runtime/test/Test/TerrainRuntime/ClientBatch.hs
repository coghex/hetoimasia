{-# OPTIONS_GHC -Wno-deprecations #-}

-- | The external-client examples of one module, compiled side by side: at most 'clientBatchWidth' at a time, each keeping its
-- own example, path, verdict and failure.
--
-- The examples stay sequential items of the tree, so nothing else runs beside them. The first of them to run runs the body of
-- every example the runner selected from its module, keeps each body's outcome, whatever it raised, and returns only when all
-- of them have ended; each example then raises its own. A body the batch ran is never run a second time to answer for it: an
-- example the batch has no outcome for fails. The selection is the runner's own filter, read through a spec transformation,
-- so an exact selection compiles that one client, and a dry run or an empty selection, which run no item's action, start no
-- compiler. Under @--fail-fast@ there is no batch: each example runs its own body when the runner reaches it, so a failure
-- starts nothing further. The runner must apply the spec's configuration (@evalSpec@ then @runSpecForest@, as @Main@ does;
-- @runSpec@ drops it): without it nothing is recorded and each example fails, saying so. An item the runner runs again runs
-- its own body.
--
-- State, per module's group, for the life of the spec: the plan, written by whichever of its items is about to run; whether
-- the batch was started and which items have answered, written by the items, which run one at a time; and the outcomes,
-- written by the workers. Every worker thread is owned by the first item's scope: however it ends, a failure and a
-- cancellation included, no further body is started, and the workers are ended and joined, with each of them its compiler
-- process ("Test.Support.Subprocess").
module Test.TerrainRuntime.ClientBatch
  ( ClientExample (..)
  , clientExamples
  ) where

import Control.Exception (ExceptionWithContext, SomeException, rethrowIO, tryWithContext)
import Control.Monad (forM_, unless)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import Data.Unique (Unique, newUnique)
import Test.Hspec (Spec, expectationFailure, it)
import Test.Hspec.Core.Extension (registerTransformation)
import qualified Test.Hspec.Core.Extension.Item as Annotation (getAnnotation, setAnnotation)
import Test.Hspec.Core.Runner (Config (..))
import Test.Hspec.Core.Spec (Item (..), Tree (..), mapSpecItem_, runIO)
import Test.Support.Owned (withOwnedThreadOpening)

-- | One example: its description and its whole body (compile, run and assert).
data ClientExample = ClientExample String (IO ())

clientBatchWidth ∷ Int
clientBatchWidth = 4

-- | Which group an item belongs to and which of its examples it is.
data Member = Member Unique Int

-- | What the runner's configuration asks of a group.
data Plan
  = -- | No transformation ran.
    Unrecorded
  | -- | Each example runs its own body when it is reached.
    OnDemand
  | -- | These examples are selected; they run side by side.
    SideBySide [Int]

type Outcome = Either (ExceptionWithContext SomeException) ()

clientExamples ∷ [ClientExample] → Spec
clientExamples examples = do
  group ← runIO newUnique
  plan ← runIO (newIORef Unrecorded)
  started ← runIO (newIORef False)
  answered ← runIO (newIORef Set.empty)
  outcomes ← runIO (newIORef Map.empty)
  registerTransformation (notePlan group plan)
  let numbered = zip [0 ∷ Int ..] examples
      bodies = Map.fromList [(i, body) | (i, ClientExample _ body) ← numbered]
      run i body =
        readIORef plan >>= \case
          Unrecorded → expectationFailure "no selection of client examples was recorded: the runner did not apply the spec's configuration"
          OnDemand → body
          SideBySide chosen → do
            again ← atomicModifyIORef' answered (\done → (Set.insert i done, Set.member i done))
            if again then body else replay chosen i
      replay chosen i = do
        before ← atomicModifyIORef' started (True,)
        unless before $ runSideBySide outcomes [(j, other) | j ← chosen, Just other ← [Map.lookup j bodies]]
        readIORef outcomes >>= maybe (expectationFailure "this client's body did not run in its module's batch") (either rethrowIO pure) . Map.lookup i
  forM_ numbered $ \(i, ClientExample name body) →
    mapSpecItem_ (Annotation.setAnnotation (Member group i)) (it name (run i body))

-- | Has each of the group's items record, before it runs, what the runner's configuration asks of the group: which of its
-- examples the filter keeps, or that a failure must stop the run.
notePlan ∷ Unique → IORef Plan → Config → [Tree c (Item a)] → [Tree c (Item a)]
notePlan group plan config forest = map note forest
  where
    asked
      | configFailFast config = OnDemand
      | otherwise = SideBySide (concatMap (selected []) forest)
    selected groups = \case
      Node name children → concatMap (selected (groups <> [name])) children
      NodeWithCleanup _ _ children → concatMap (selected groups) children
      Leaf item →
        let path = (groups, itemRequirement item)
            kept = fromMaybe (const True) (configFilterPredicate config) path
            skipped = fromMaybe (const False) (configSkipPredicate config) path
         in [i | Just i ← [indexOf item], kept, not skipped]
    note = \case
      Node name children → Node name (map note children)
      NodeWithCleanup loc cleanup children → NodeWithCleanup loc cleanup (map note children)
      Leaf item → Leaf $ case indexOf item of
        Nothing → item
        Just _ → item {itemExample = \params hook progress → writeIORef plan asked >> itemExample item params hook progress}
    indexOf item = case Annotation.getAnnotation item of
      Just (Member of' i) | of' == group → Just i
      _ → Nothing

-- | Run every body, at most 'clientBatchWidth' at a time, keep each one's outcome and return once all have ended. A body's
-- exception is its outcome, an asynchronous one it raised itself included. Leaving the scope early marks it closing before
-- the workers are killed, so none of them starts another body.
runSideBySide ∷ IORef (Map.Map Int Outcome) → [(Int, IO ())] → IO ()
runSideBySide outcomes jobs = do
  queue ← newIORef jobs
  closing ← newIORef False
  let worker = do
        stop ← readIORef closing
        next ← if stop then pure [] else atomicModifyIORef' queue (\waiting → (drop 1 waiting, take 1 waiting))
        forM_ next $ \(i, body) → do
          outcome ← tryWithContext body
          atomicModifyIORef' outcomes (\done → (Map.insert i outcome done, ()))
          worker
      workers n waits
        | n <= 0 = sequence_ waits
        | otherwise = withOwnedThreadOpening (writeIORef closing True) worker (\_ wait → workers (n - 1) (wait : waits))
  workers (min clientBatchWidth (length jobs)) []
