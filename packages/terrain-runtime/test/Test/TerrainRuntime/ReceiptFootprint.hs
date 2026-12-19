-- | What an arena's full receipt table keeps on the heap, beside what the arena is charged for it: the charge covers the table as it
-- is represented (its map nodes, keys, slots and packed requests), not only the figures it holds. Suite-local and sequential: a heap
-- reading is valid on one capability only.
module Test.TerrainRuntime.ReceiptFootprint (spec) where

import Data.Word (Word64)
import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.Monad (forM_, void, unless)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import Test.TerrainRuntime.Usage (chargedOf, disagreements, heldOf, usageSTM, withRetained)

spec ∷ Spec
spec = describe "An arena's full receipt table, measured" $ do
  it "keeps no more on the heap than the table is charged, with distinct two-entry requests in every slot" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      -- eight distinct operations, each a request of two entries at its own positions: one removal and one held cell
      forM_ [0 .. fromIntegral receiptSlots - 1] $ \n → do
        solid ← cellValue <$> readCell svc lease (tile n 0 5)
        held ← cellValue <$> readCell svc lease (tile n 0 50)
        let entries = [ReceiptEntry (tile n 0 5) solid Air, ReceiptEntry (tile n 0 50) held held]
            asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision (fromInteger n)) entries)
            identity = fromMaybe (error "identity") (mkOperationId (n + 1))
        void (okOf (replaceAt svc lease identity asked) >>= await svc >>= expectSuccess)
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (receiptSlots, 0))
      -- the table as the arena holds it, evaluated: a lazy selector of it would be what is measured otherwise
      table ← atomically (inspectReceiptTableSTM svc lease) >>= maybe (fail "no table") evaluate
      measured ← retainedBy [] [] table
      retThunks measured `shouldBe` 0
      fromIntegral (retBytes measured) `shouldSatisfy` (<= receiptTableBytes)
      settleChecks svc

  forM_ [("a pair that changes two regions", True, True), ("an unchanged pair", False, True), ("one changed cell", True, False)] $ \(label, changes, pair) →
   it ("keeps no more on the heap for a replacement's record than it is charged, pending and untaken after its receipt is acknowledged, for " <> label) $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellValue <$> readCell svc lease (tile 0 0 5)
      held ← cellValue <$> readCell svc lease (tile 0 0 50)
      let entries = ReceiptEntry (tile 0 0 5) solid (if changes then Air else solid) : [ReceiptEntry (tile 0 0 50) held held | pair]
          -- every replacement's record is charged this, of one cell or two
          charged = 192
          asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) entries)
          identity = fromMaybe (error "identity") (mkOperationId 1)
          record request = atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
          measure ∷ [String] → a → IO ()
          measure skip value = do
            measured ← retainedBy skip [] value
            retThunks measured `shouldBe` 0
            retBytes measured `shouldSatisfy` (<= charged)
      host ← newHost False
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease identity asked)
      record request >>= \(command, _) → evaluate command >>= measure []
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
      -- the receipt table no longer holds the entries: the whole record is the service's alone. The host's endpoint is not
      -- counted, nor the constructors every record shares
      record request >>= \(_, whole) → evaluate whole >>= measure shared
      retire svc request
      settleChecks svc

  forM_ [("a pair", True), ("one cell", False)] $ \(label, pair) →
   it ("keeps no more on the heap for an overtaken replacement's record than it is charged while its host withholds the grant, for " <> label) $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellValue <$> readCell svc lease (tile 0 0 5)
      held ← cellValue <$> readCell svc lease (tile 0 0 50)
      let entries = ReceiptEntry (tile 0 0 5) solid Air : [ReceiptEntry (tile 0 0 50) held held | pair]
          asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) entries)
          identity = fromMaybe (error "identity") (mkOperationId 1)
      host ← newHost False
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease identity asked)
      void (removeCell' svc lease (tile 0 0 6))
      waitFor (stagedEditEffect svc request >>= check . (== Just StagedStale))
      -- it holds its command slot and waits for no readmission
      atomically (inspectReadmissionWaitsSTM svc) >>= (`shouldBe` 0)
      measureWhole svc request 192
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
      settleChecks svc

  forM_ [("a replay", False), ("an identity conflict", True)] $ \(label, conflicting) →
    it ("keeps no more on the heap than it is charged for " <> label <> " waiting for its host, its receipt acknowledged, and once delivered") $
      withService defaultConfig $ \svc → do
        (_, lease) ← openGround svc "main"
        solid ← cellValue <$> readCell svc lease (tile 0 0 5)
        held ← cellValue <$> readCell svc lease (tile 0 0 50)
        let packed final = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) [ReceiptEntry (tile 0 0 50) held final])
            identity = fromMaybe (error "identity") (mkOperationId 1)
        okOf (replaceAt svc lease identity (packed held)) >>= await svc >>= void . expectSuccess
        atStart ← bankHeld svc
        host ← newHost False
        request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease identity (packed (if conflicting then solid else held)))
        subtract atStart <$> bankHeld svc >>= (`shouldBe` 192)
        waitFor (stagedEditEffect svc request >>= check . (== Just (if conflicting then StagedStale else StagedReplay)))
        acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
        measureWhole svc request 192
        -- the accounting comparison holds, and would not with the record charged as another kind's is
        atomically (usageSTM svc) >>= (`shouldBe` [])
        (held', charged, (used, holds)) ← atomically ((,,) <$> (heldOf <$> inspectCensusSTM svc) <*> (chargedOf <$> inspectModelSTM svc) <*> inspectRetainedChargesSTM svc)
        disagreements held' (withRetained (used - 32, holds) charged) `shouldSatisfy` (not . null)
        grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        unless conflicting $ do
          measureWhole svc request 192
          subtract atStart <$> bankHeld svc >>= (`shouldBe` 192)
          retire svc request
        bankHeld svc >>= (`shouldBe` atStart)
        settleChecks svc
  where
    bankHeld ∷ Service → IO Word64
    bankHeld svc = sum . map limitRowCounted . filter ((== "retained bank") . limitRowName) <$> inspectLimits svc

-- | The constructors every record shares, which are not counted, nor is the host's endpoint.
shared ∷ [String]
shared = ["Endpoint", "Done", "Announced", "False", "[]", "Nothing", "CSettledReplace", "COvertaken", "CAnswered", "CConflicted"]

-- | The service's whole record of a request is within what it is charged.
measureWhole ∷ Service → Request → Int → IO ()
measureWhole svc request charged = do
  (_, whole) ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
  measured ← evaluate whole >>= retainedBy shared []
  retThunks measured `shouldBe` 0
  retBytes measured `shouldSatisfy` (<= charged)
