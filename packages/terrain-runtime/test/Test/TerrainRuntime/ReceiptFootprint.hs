-- | What an arena's full receipt table keeps on the heap, beside what the arena is charged for it: the charge covers the table as it
-- is represented (its map nodes, keys, slots and packed requests), not only the figures it holds. Suite-local and sequential: a heap
-- reading is valid on one capability only.
module Test.TerrainRuntime.ReceiptFootprint (spec) where

import Data.Word (Word64)
import Control.Concurrent.STM
import Control.Exception (evaluate, finally)
import Control.Monad (forM, forM_, void, unless, when)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import GHC.Exts (Any)
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Residency (ArenaId (..), RequestInfo (..), Revision (..), modelRequestRecord, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (Many (..), accepting, fourCorners, manyMaterials, manyName, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedDataBeside, retainedInTurn)
import Unsafe.Coerce (unsafeCoerce)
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

  forM_ [("two entries", const 2), ("three entries", const 3), ("two entries or three", \n → if odd n then 3 else 2)] $ \(label, width ∷ Integer → Int) →
   it ("keeps no more on the heap than the table and its requests' extensions are charged with the largest requests in every slot, reserved or settled: " <> label <> ", four partial corners in every cell, of a palette of 4,095 materials") $
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" manyMaterials
      let rows = [0 .. fromIntegral receiptSlots - 1] ∷ [Integer]
          tiles n = take (width n) [tile n 0 5, tile n 0 50, tile n 0 51]
          numbers n = [3 * n ..]
          -- 56 bytes for each request of three beside the table, and no more
          charged = receiptTableBytes + 56 * fromIntegral (length [n | n ← rows, width n == 3])
          retained = fst <$> atomically (inspectRetainedChargesSTM svc)
          identity n = fromMaybe (error "identity") (mkOperationId (n + 1))
          asked revision n was now = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision revision) [ReceiptEntry at (was i) (now i) | (at, i) ← zip (tiles n) (numbers n)])
          measure = do
            table ← atomically (inspectReceiptTableSTM svc lease) >>= maybe (fail "no table") evaluate
            measured ← retainedBy [] [] table
            retThunks measured `shouldBe` 0
            fromIntegral (retBytes measured) `shouldSatisfy` (<= charged)
            atomically (usageSTM svc) >>= (`shouldBe` [])
            pure (retBytes measured)
      -- the cells the measured requests observe, their receipts given up
      forM_ rows $ \n → do
        was ← mapM (fmap cellValue . readCell svc lease) (tiles n)
        void (okOf (replaceAt svc lease (identity n) (asked (fromInteger n) n (\i → was !! fromInteger (i - 3 * n)) (largest 1))) >>= await svc >>= expectSuccess)
        acknowledgeReceipt svc lease (identity n) >>= (`shouldBe` Right Acknowledged)
      -- every slot reserved: no host takes its outcome yet
      let revision = fromIntegral receiptSlots
      waiting ← forM rows $ \n → do
        host ← newHost False
        okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (identity n) (asked revision n (largest 1) (largest 2)))
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (receiptSlots, receiptSlots))
      reserved ← measure
      -- their records beside it: 192 each, whatever their entries
      retained >>= (`shouldBe` charged + 192 * fromIntegral receiptSlots)
      forM_ waiting $ \request → do
        (command, _) ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
        kept ← evaluate command >>= retainedBy [] []
        (retThunks kept, retBytes kept <= 192) `shouldBe` (0, True)
      -- and, once each is staged, its whole record: its cells, two or three, lie in two regions
      forM_ waiting $ \request → measureStaged svc lease request (192 + modelCharge 2)
      forM_ waiting $ \request → cancel svc request >>= (`shouldBe` CancelWon)
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
      -- and every slot settled
      forM_ rows $ \n → void (okOf (replaceAt svc lease (identity n) (asked (revision + fromInteger n) n (largest 1) (largest 2))) >>= await svc >>= expectSuccess)
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (receiptSlots, 0))
      settled ← measure
      retained >>= (`shouldBe` charged)
      -- one more settled and untaken with its receipt given up: its record is all that is left of it, and its extension is returned once
      acknowledgeReceipt svc lease (identity 0) >>= (`shouldBe` Right Acknowledged)
      host ← newHost True
      untaken ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (identity 0) (asked (revision + fromIntegral receiptSlots) 0 (largest 2) (largest 1)))
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      retained >>= (`shouldBe` charged + 192)
      acknowledgeReceipt svc lease (identity 0) >>= (`shouldBe` Right Acknowledged)
      measureWhole svc untaken 192
      retained >>= (`shouldBe` charged + 192 - (if width 0 == 3 then 56 else 0))
      retire svc untaken
      putStrLn ("      receipt table: " <> show reserved <> " bytes reserved, " <> show settled <> " settled, of " <> show charged <> " charged")
      settleChecks svc

  it "keeps no more on the heap than its record is charged for the command of a removal or a narrowing of exact corner contents waiting for its host, than the edit is charged for its records for its whole staged record, and than its record is charged untaken, of a cell the arena holds or cannot hold" $
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      soil ← cellValue <$> readCell svc lease (tile 0 0 5)
      placeCells svc lease 1 [((0, 0, 5), soil, fourCorners 1)]
      let narrowing observed endpoint = narrowWith svc endpoint lease (tile 0 0 5) observed (either (error . show) id (mkCornerMask 1))
          removal endpoint = removeWith svc endpoint lease (tile 0 0 6)
      forM_ [(narrowing unheld, StagedStale), (narrowing (fourCorners 1), StagedAdvances), (removal, StagedAdvances)] $ \(ask, effect) → do
        host ← newHost False
        -- each with a precondition, which its command keeps: the larger record
        arena ← inspectArena svc lease >>= maybe (fail "the arena is not live") pure
        request ← okOf (ask (hostEndpoint svc Nothing host) (Just (Precondition (viewIncarnation arena) (viewRevision arena))))
        waitFor (stagedEditEffect svc request >>= check . (== Just effect))
        -- while it waits: its command within its record, and its whole record within what the edit is charged for its records
        (command, _) ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
        kept ← evaluate command >>= retainedBy [] []
        (retThunks kept, retBytes kept <= 160) `shouldBe` (0, True)
        measureStaged svc lease request (160 + modelCharge 1)
        grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        when (effect == StagedAdvances) $ measureWhole svc request 160 >> retire svc request
      settleChecks svc

  forM_ [("a pair that changes two regions", True, True), ("an unchanged pair", False, True), ("one changed cell", True, False)] $ \(label, changes, pair) →
   it ("keeps no more on the heap for a replacement's record than it is charged, its command pending and its whole record untaken after its receipt is acknowledged, and for its whole staged record than the edit is charged for its records, for " <> label) $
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
      measureStaged svc lease request (charged + modelCharge (if pair then 2 else 1))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
      -- the receipt table no longer holds the entries: the whole record is the service's alone. The host's endpoint is not
      -- counted, nor the constructors every record shares
      record request >>= \(_, whole) → evaluate whole >>= measure shared
      retire svc request
      settleChecks svc

  it "measures what both records keep for one waiting edit" $ do
    held ← newTVarIO Nothing
    let holding = Probe $ \point → readTVarIO held >>= \case
          Just gate | Probe hold ← gatedProbe (\case PointStaging _ → True; _ → False) gate → hold point
          _ → pure ()
    withServiceUsing (accepting defaultConfig) alwaysAdmitting holding $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      soil ← cellValue <$> readCell svc lease (tile 0 0 5)
      placeCells svc lease 1 [((0, 0, 5), soil, fourCorners 1)]
      -- every region an edit below names is resident from here on
      forM_ [tile 0 0 50, tile 16 0 5, tile 0 16 5] (readCell svc lease)
      let precondition = Precondition <$> viewIncarnation <*> viewRevision
          removal _ endpoint arena = removeWith svc endpoint lease (tile 0 0 6) (Just (precondition arena))
          narrowing _ endpoint arena = narrowWith svc endpoint lease (tile 0 0 5) (fourCorners 1) (either (error . show) id (mkCornerMask 1)) (Just (precondition arena))
          replacement tiles n endpoint arena =
            let entries = [ReceiptEntry (tile x y z) soil Air | (x, y, z) ← tiles]
                asked = either (error . show) id (mkReceiptRequest (viewIncarnation arena) (viewRevision arena) entries)
             in replaceWith svc endpoint lease (fromMaybe (error "identity") (mkOperationId n)) asked
          one = (1, 0, 5)
      forM_
        ( zip
            [100, 102 ..]
            [ ("removal", 160, 1, removal)
            , ("narrowing", 160, 1, narrowing)
            , ("replacement, 1 cell, 1 region", 192, 1, replacement [one])
            , ("replacement, 2 cells, 1 region", 192, 1, replacement [one, (2, 1, 9)])
            , ("replacement, 2 cells, 2 regions", 192, 2, replacement [one, (16, 0, 5)])
            , ("replacement, 3 cells, 1 region", 192, 1, replacement [one, (2, 1, 9), (3, 2, 13)])
            , ("replacement, 3 cells, 2 regions", 192, 2, replacement [one, (2, 1, 9), (16, 0, 5)])
            , ("replacement, 3 cells, 3 regions", 192, 3, replacement [one, (16, 0, 5), (0, 16, 5)])
            ]
        )
        $ \(n, (label, retainedCharge, regions, ask ∷ Integer → Endpoint → ArenaView → IO (Either Refused Request))) → do
          arena ← inspectArena svc lease >>= maybe (fail "the arena is not live") pure
          let charged = retainedCharge + modelCharge regions ∷ Int
              table = inspectReceiptTableSTM svc lease >>= maybe retry pure
              -- the edit the model holds: no other is waiting
              modelled = (\model → [(r, modelRequestRecord r model) | info ← modelRequests model, requestRemoval info, let r = requestId info]) <$> inspectModelSTM svc
              figures state whole (rid, (requests, interests)) = do
                receipts ← atomically table
                records ← mapM evaluate (Map.elems requests)
                interest ← mapM evaluate (concatMap Map.elems interests)
                length interest `shouldBe` regions
                named' ← evaluate (Map.singleton rid whole)
                measured ← retainedInTurn (["Tip", "True", "I#"] <> shared) ([asAny receipts, asAny whole] <> map asAny records <> map asAny interest <> [asAny named', asAny requests] <> map asAny interests)
                let sumOf = sum . map retBytes
                    (own, nodes) = splitAt (1 + 1 + length interest) (drop 1 measured)
                    service = sumOf (take 1 own)
                    request = sumOf (take 1 (drop 1 own))
                    interestBytes = sumOf (drop 2 own)
                    total = sumOf own
                putStrLn (concat ["      ", label, " | ", state, " | service ", show service, " | model request ", show request, " | interests ", show interestBytes, " | both ", show total, " | charged ", show charged, " | over ", show (total - charged), " | nodes and keys ", show (sumOf nodes), " | unevaluated ", show (map retThunks measured)])
          -- held while its preparation runs: admitted, with nothing staged
          gate ← newGate
          atomically (writeTVar held (Just gate))
          first ← newHost False
          running ← okOf (ask n (hostEndpoint svc Nothing first) arena)
          (`finally` openGate gate) $ do
            awaitReached gate
            (_, whole) ← atomically (inspectRequestSTM svc running) >>= maybe (fail "no request") pure
            record ← evaluate whole
            waiting ← atomically modelled
            length waiting `shouldBe` 1
            mapM_ (figures "admitted" record) waiting
            -- cancelled: the service holds this same record behind the preparation, its receipt slot given back
            cancel svc running >>= (`shouldBe` CancelWon)
            behind ← atomically modelled
            length behind `shouldBe` 1
            mapM_ (figures "cancelled while prepared" record) behind
            atomically (writeTVar held Nothing)
          waitFor (modelled >>= check . null)
          -- staged, its host withholding the grant
          second ← newHost False
          staged ← okOf (ask (n + 1) (hostEndpoint svc Nothing second) arena)
          (whole, waiting) ← waitFor $ do
            stagedEditEffect svc staged >>= check . isJust
            (,) <$> (inspectRequestSTM svc staged >>= maybe retry (pure . snd)) <*> modelled
          record ← evaluate whole
          length waiting `shouldBe` 1
          mapM_ (figures "staged" record) waiting
          -- cancelled with no preparation running: neither record is left
          cancel svc staged >>= (`shouldBe` CancelWon)
          left ← atomically ((,) <$> inspectRequestSTM svc staged <*> modelled)
          (isJust (fst left), length (snd left)) `shouldBe` (False, 0)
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
    unheld = either (error . show) id (mkCornerCell [(NorthWest, named "ash", PartialCorner 1), (NorthEast, named "granite", PartialCorner 5)])
    bankHeld ∷ Service → IO Word64
    bankHeld svc = sum . map limitRowCounted . filter ((== "retained bank") . limitRowName) <$> inspectLimits svc

named ∷ String → MaterialId
named = either (error . show) id . mkMaterialId

-- | A cell of four partial corners, each a material of its own from the end of the palette; cells of different numbers share none.
largest ∷ Int → Integer → Cell
largest fill n = either (error . show) id (mkCornerCell [(corner, named (manyName (Many (4094 - 4 * fromInteger n - k))), PartialCorner (fill + k)) | (corner, k) ← zip [minBound .. maxBound] [0 ..]])

asAny ∷ a → Any
asAny = unsafeCoerce

-- | The constructors every record shares, which are not counted, nor is the host's endpoint.
shared ∷ [String]
shared = ["Endpoint", "Done", "Announced", "False", "[]", "Nothing", "CSettledReplace", "CSettledEdit", "COvertaken", "CAnswered", "CConflicted"]

-- | The service's whole record of a request is within what it is charged.
measureWhole ∷ Service → Request → Int → IO ()
measureWhole svc request charged = do
  (_, whole) ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
  measured ← evaluate whole >>= retainedBy shared []
  retThunks measured `shouldBe` 0
  retBytes measured `shouldSatisfy` (<= charged)

-- | What the accounting model charges an edit of this many regions for its records, beside the service's own record of it: a command
-- record and an interest in each region.
modelCharge ∷ Int → Int
modelCharge regions = 128 + 32 * regions + 64 * regions

-- | The service's whole record of an edit that is staged is within this. Its packed request and operation identity are its receipt
-- slot's, which the table is charged for, and are not counted again. Read with the edit staged, never while it is prepared again.
measureStaged ∷ Service → ArenaLease → Request → Int → IO ()
measureStaged svc lease request charged = do
  (whole, table) ← waitFor $ do
    stagedEditEffect svc request >>= check . isJust
    (,) <$> (inspectRequestSTM svc request >>= maybe retry (pure . snd)) <*> (inspectReceiptTableSTM svc lease >>= maybe retry pure)
  record ← evaluate whole
  (measured, _) ← retainedDataBeside shared [] table record
  putStrLn ("      staged edit: " <> show (retBytes measured) <> " bytes, of " <> show charged <> " charged for its records")
  retThunks measured `shouldBe` 0
  retBytes measured `shouldSatisfy` (<= charged)
