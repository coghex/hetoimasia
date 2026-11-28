-- | What an arena's full receipt table keeps on the heap, beside what the arena is charged for it: the charge covers the table as it
-- is represented (its map nodes, keys, slots and packed requests), not only the figures it holds. Suite-local and sequential: a heap
-- reading is valid on one capability only.
module Test.TerrainRuntime.ReceiptFootprint (spec) where

import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.Monad (forM_, void)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)

spec ∷ Spec
spec = describe "An arena's full receipt table, measured" $
  it "keeps no more on the heap than the table is charged, with distinct two-entry requests in every slot" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      -- eight distinct operations, each a request of two entries at its own positions: one removal and one held cell
      forM_ [0 .. fromIntegral receiptSlots - 1] $ \n → do
        solid ← cellValue <$> readCell svc lease (tile n 0 5)
        held ← cellValue <$> readCell svc lease (tile n 0 50)
        let entries = [ReceiptEntry (tile n 0 5) solid Air, ReceiptEntry (tile n 0 50) held held]
            asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision (fromInteger n)) entries)
            identity = fromMaybe (error "identity") (mkOperationId (n + 1))
        void (okOf (receiptedRemoveAt svc lease identity asked) >>= await svc >>= expectSuccess)
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (receiptSlots, 0))
      -- the table as the arena holds it, evaluated: a lazy selector of it would be what is measured otherwise
      table ← atomically (inspectReceiptTableSTM svc lease) >>= maybe (fail "no table") evaluate
      measured ← retainedBy [] [] table
      retThunks measured `shouldBe` 0
      fromIntegral (retBytes measured) `shouldSatisfy` (<= receiptTableBytes)
      settleChecks svc
