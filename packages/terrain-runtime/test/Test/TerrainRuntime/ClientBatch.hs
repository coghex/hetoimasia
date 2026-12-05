{-# OPTIONS_GHC -Wno-deprecations #-}

-- | The external-client examples of one module, compiled side by side: at most 'clientBatchWidth' at a time, each keeping its
-- own example, path, verdict and failure.
--
-- The examples stay sequential items of the tree, so nothing else runs beside them. The first of them to run runs the body of
-- every example the runner selected from its module, keeps each body's outcome and returns only when all of them have ended;
-- each example then raises its own. The selection is the runner's own filter, read through a spec transformation, so an exact
-- selection compiles that one client, and a dry run or an empty selection, which run no item's action, start no compiler. The
-- runner must apply the spec's configuration (@evalSpec@ then @runSpecForest@, as @Main@ does; @runSpec@ drops it): without it
-- no selection is recorded and the first example fails, saying so. An item run again runs its own body.
--
-- State, per module's group, for the life of the spec: the selected indices, written by whichever of its items is about to
-- run, and the kept outcomes, written once by the first item and taken one by one by each. Every worker thread is owned by
-- the first item's scope: however it ends, a failure and a cancellation included, the workers are ended and joined, and with
-- each of them its compiler process ("Test.Support.Subprocess").
module Test.TerrainRuntime.ClientBatch
  ( ClientExample (..)
  , clientExamples
  ) where

import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Exception (ExceptionWithContext (..), SomeAsyncException, SomeException, fromException, rethrowIO, tryWithContext)
import Control.Monad (forM_, unless)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Unique (Unique, newUnique)
import Test.Hspec (Spec, expectationFailure, it)
import Test.Hspec.Core.Extension (registerTransformation)
import qualified Test.Hspec.Core.Extension.Item as Annotation (getAnnotation, setAnnotation)
import Test.Hspec.Core.Runner (Config (..))
import Test.Hspec.Core.Spec (Item (..), Tree (..), mapSpecItem_, runIO)
import Test.Support.Owned (withOwnedThread)

-- | One example: its description and its whole body (compile, run and assert).
data ClientExample = ClientExample String (IO ())

clientBatchWidth ∷ Int
clientBatchWidth = 4

-- | Which group an item belongs to and which of its examples it is.
data Member = Member Unique Int

type Outcome = Either (ExceptionWithContext SomeException) ()

clientExamples ∷ [ClientExample] → Spec
clientExamples examples = do
  group ← runIO newUnique
  selection ← runIO (newIORef [])
  kept ← runIO (newMVar Nothing)
  registerTransformation (noteSelection group selection)
  let numbered = zip [0 ∷ Int ..] examples
      bodies = Map.fromList [(i, body) | (i, ClientExample _ body) ← numbered]
      run i body = do
        mine ← modifyMVar kept $ \state → do
          outcomes ← case state of
            Just outcomes → pure outcomes
            Nothing → do
              chosen ← readIORef selection
              unless (i `elem` chosen) $
                expectationFailure "no selection of client examples was recorded: the runner did not apply the spec's configuration"
              runSideBySide [(j, other) | j ← chosen, Just other ← [Map.lookup j bodies]]
          pure (Just (Map.delete i outcomes), Map.lookup i outcomes)
        maybe body (either rethrowIO pure) mine
  forM_ numbered $ \(i, ClientExample name body) →
    mapSpecItem_ (Annotation.setAnnotation (Member group i)) (it name (run i body))

-- | Has each of the group's items record, before it runs, which of the group's examples the runner's filter keeps.
noteSelection ∷ Unique → IORef [Int] → Config → [Tree c (Item a)] → [Tree c (Item a)]
noteSelection group selection config forest = map note forest
  where
    chosen = concatMap (selected []) forest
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
        Just _ → item {itemExample = \params hook progress → writeIORef selection chosen >> itemExample item params hook progress}
    indexOf item = case Annotation.getAnnotation item of
      Just (Member of' i) | of' == group → Just i
      _ → Nothing

-- | Run every body, at most 'clientBatchWidth' at a time, and answer each one's outcome once all have ended.
runSideBySide ∷ [(Int, IO ())] → IO (Map.Map Int Outcome)
runSideBySide jobs = do
  queue ← newIORef jobs
  outcomes ← newIORef Map.empty
  let worker =
        atomicModifyIORef' queue (\waiting → (drop 1 waiting, take 1 waiting)) >>= \case
          [] → pure ()
          (i, body) : _ → do
            outcome ← tryWithContext body
            case outcome of
              -- a cancellation of this worker is the scope ending, never a verdict
              Left failure@(ExceptionWithContext _ e) | Just (_ ∷ SomeAsyncException) ← fromException e → rethrowIO failure
              _ → pure ()
            atomicModifyIORef' outcomes (\done → (Map.insert i outcome done, ()))
            worker
      workers n waits
        | n <= 0 = sequence_ waits
        | otherwise = withOwnedThread worker (\_ wait → workers (n - 1) (wait : waits))
  workers (min clientBatchWidth (length jobs)) []
  readIORef outcomes
