-- | The examples of the client batch itself ("Test.TerrainRuntime.ClientBatch"), over synthetic clients and a nested runner
-- that prints nothing. No compiler is started.
module Test.TerrainRuntime.ClientBatchSpec (spec) where

import Control.Exception (AsyncException (StackOverflow), throwIO)
import Control.Monad (when)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import System.Environment (withArgs)
import Test.Hspec
import Test.Hspec.Core.Runner (Config (..), ResultItem, defaultConfig, evalSpec, resultItemIsFailure, resultItemPath, runSpecForest, specResultItems)
import Test.TerrainRuntime.ClientBatch (ClientExample (..), clientExamples)

-- | Run a spec as @Main@ does, with a silent formatter, and answer its items.
quietly ∷ (Config → Config) → Spec → IO [ResultItem]
quietly change nested = withArgs [] $ do
  (config, forest) ← evalSpec (change defaultConfig {configFormat = Just (\_ → pure (\_ → pure ()))}) nested
  specResultItems <$> runSpecForest forest config

failed ∷ [ResultItem] → [String]
failed items = [snd (resultItemPath item) | item ← items, resultItemIsFailure item]

spec ∷ Spec
spec = describe "The external-client batch" $ do
  it "keeps an asynchronous exception a client raised as that client's verdict, never running it again to answer" $ do
    runs ← newIORef (0 ∷ Int)
    let once = atomicModifyIORef' runs (\n → (n + 1, n)) >>= \n → when (n == 0) (throwIO StackOverflow)
    items ← quietly id (clientExamples [ClientExample "passes" (pure ()), ClientExample "fails once" once])
    failed items `shouldBe` ["fails once"]
    readIORef runs `shouldReturn` 1
  it "starts no further client after a failure under --fail-fast" $ do
    ran ← newIORef False
    items ← quietly (\config → config {configFailFast = True}) (clientExamples [ClientExample "fails" (expectationFailure "refused"), ClientExample "later" (writeIORef ran True)])
    failed items `shouldBe` ["fails"]
    readIORef ran `shouldReturn` False
