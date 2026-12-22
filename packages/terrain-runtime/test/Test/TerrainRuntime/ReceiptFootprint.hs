-- | What an arena's full receipt table keeps on the heap, beside what the arena is charged for it: the charge covers the table as it
-- is represented (its map nodes, keys, slots and packed requests), not only the figures it holds. And what a waiting edit keeps in the
-- service's and the accounting model's records together, beside what the README states for it. Suite-local and sequential: a heap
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
import Hetoimasia.Terrain.Residency (ArenaId (..), Model, RequestId, RequestInfo (..), Revision (..), coverageCells, modelRequestRecord, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (Many (..), accepting, fourCorners, manyMaterials, manyName, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedInTurn)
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
      -- and, once each is staged, both its records: its cells, two or three, lie in two regions
      forM_ (zip rows waiting) $ \(n, request) → measureStaged svc lease ("replacement, " <> show (width n) <> " cells, 2 regions") (ofReplacement (width n) 2) request
      forM_ waiting $ \request → cancel svc request >>= (`shouldBe` CancelWon)
      -- cancelled with no preparation running, they leave nothing in either record
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
      atomically (mapM (fmap length . inspectRequestEntrySTM svc) waiting) >>= (`shouldBe` map (const 0) waiting)
      waitingEdits <$> inspectModel svc >>= (`shouldBe` [])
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

  it "keeps no more on the heap than its record is charged for the command of a removal or a narrowing of exact corner contents waiting for its host, than is stated for both records of the staged edit, and than its record is charged untaken, of a cell the arena holds or cannot hold" $
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      soil ← cellValue <$> readCell svc lease (tile 0 0 5)
      placeCells svc lease 1 [((0, 0, 5), soil, fourCorners 1)]
      let narrowing observed endpoint = narrowWith svc endpoint lease (tile 0 0 5) observed (either (error . show) id (mkCornerMask 1))
          removal endpoint = removeWith svc endpoint lease (tile 0 0 6)
      forM_ [("narrowing", ofNarrowing, narrowing unheld, StagedStale), ("narrowing", ofNarrowing, narrowing (fourCorners 1), StagedAdvances), ("removal", ofRemoval, removal, StagedAdvances)] $ \(label, stated, ask, effect) → do
        host ← newHost False
        -- each with a precondition, which its command keeps: the larger record
        arena ← inspectArena svc lease >>= maybe (fail "the arena is not live") pure
        request ← okOf (ask (hostEndpoint svc Nothing host) (Just (Precondition (viewIncarnation arena) (viewRevision arena))))
        waitFor (stagedEditEffect svc request >>= check . (== Just effect))
        -- while it waits: its command within its record, and both its records within what is stated for them
        (command, _) ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no request") pure
        kept ← evaluate command >>= retainedBy [] []
        (retThunks kept, retBytes kept <= 160) `shouldBe` (0, True)
        measureStaged svc lease label stated request
        grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        when (effect == StagedAdvances) $ measureWhole svc request 160 >> retire svc request
      settleChecks svc

  forM_ [("a pair that changes two regions", True, True), ("an unchanged pair", False, True), ("one changed cell", True, False)] $ \(label, changes, pair) →
   it ("keeps no more on the heap for a replacement's record than it is charged, its command pending and its whole record untaken after its receipt is acknowledged, and for both records of the staged edit than is stated for them, for " <> label) $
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
      measureStaged svc lease ("replacement, " <> label) (if pair then ofReplacement 2 2 else ofReplacement 1 1) request
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
      -- the receipt table no longer holds the entries: the whole record is the service's alone. The host's endpoint is not
      -- counted, nor the constructors every record shares
      record request >>= \(_, whole) → evaluate whole >>= measure shared
      retire svc request
      settleChecks svc

  it "keeps no more in both records of an edit than is stated for it, while its preparation runs, once cancelled behind it, and staged" $ do
    held ← newTVarIO Nothing
    let holding = Probe $ \point → readTVarIO held >>= \case
          Just gate | Probe hold ← gatedProbe (\case PointStaging _ → True; _ → False) gate → hold point
          _ → pure ()
    withServiceUsing (accepting defaultConfig) alwaysAdmitting holding $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      soil ← cellValue <$> readCell svc lease (tile 0 0 5)
      placeCells svc lease 1 [((0, 0, 5), soil, fourCorners 1)]
      let precondition arena = Just (Precondition (viewIncarnation arena) (viewRevision arena))
          removal _ endpoint arena = removeWith svc endpoint lease (tile 0 0 6) (precondition arena)
          narrowing _ endpoint arena = narrowWith svc endpoint lease (tile 0 0 5) (fourCorners 1) (either (error . show) id (mkCornerMask 1)) (precondition arena)
          -- each cell in a column of its own, where its coverage takes the most
          replacement tiles n endpoint arena =
            let asked = either (error . show) id (mkReceiptRequest (viewIncarnation arena) (viewRevision arena) [ReceiptEntry (tile x y z) soil Air | (x, y, z) ← tiles])
             in replaceWith svc endpoint lease (fromMaybe (error "identity") (mkOperationId n)) asked
          one = (1, 0, 5)
          -- whether to read it staged too: another example reads the others so, and three cells in two regions only with two in a column
          edits =
            [ ("removal", ofRemoval, False, removal)
            , ("narrowing", ofNarrowing, False, narrowing)
            , ("replacement, 1 cell, 1 region", ofReplacement 1 1, False, replacement [one])
            , ("replacement, 2 cells, 1 region", ofReplacement 2 1, True, replacement [one, (2, 1, 9)])
            , ("replacement, 2 cells, 2 regions", ofReplacement 2 2, False, replacement [one, (16, 0, 5)])
            , ("replacement, 3 cells, 1 region", ofReplacement 3 1, True, replacement [one, (2, 1, 9), (3, 2, 13)])
            , ("replacement, 3 cells, 2 regions", ofReplacement 3 2, True, replacement [one, (2, 1, 9), (16, 0, 5)])
            , ("replacement, 3 cells, 3 regions", ofReplacement 3 3, True, replacement [one, (16, 0, 5), (0, 16, 5)])
            ]
      forM_ (zip [100, 102 ..] edits) $ \(n, (label, stated, andStaged, ask ∷ Integer → Endpoint → ArenaView → IO (Either Refused Request))) → do
        arena ← inspectArena svc lease >>= maybe (fail "the arena is not live") pure
        gate ← newGate
        host ← newHost False
        -- the gate is opened however this ends: the owner held at it would keep the service from ending
        request ← (`finally` (atomically (writeTVar held Nothing) >> openGate gate)) $ do
          atomically (writeTVar held (Just gate))
          request ← okOf (ask n (hostEndpoint svc Nothing host) arena)
          awaitReached gate
          -- its preparation runs, and nothing is staged
          atomically (recordsSTM svc lease request) >>= holdBoth (label <> ", admitted") stated statedAdmitted 0
          -- cancelled: the service keeps the record behind the preparation, its receipt slot given back, and the model its own
          cancel svc request >>= (`shouldBe` CancelWon)
          isJust <$> atomically (inspectRequestSTM svc request) >>= (`shouldBe` False)
          atomically (recordsSTM svc lease request) >>= holdBoth (label <> ", cancelled") stated statedCancelled (statedPacked stated)
          pure request
        -- and at the owner's safe point both are gone
        waitFor (inspectModelSTM svc >>= check . null . waitingEdits)
        length <$> atomically (inspectRequestEntrySTM svc request) >>= (`shouldBe` 0)
        when andStaged $ do
          staged ← okOf (ask (n + 1) (hostEndpoint svc Nothing host) arena)
          measureStaged svc lease label stated staged
          cancel svc staged >>= (`shouldBe` CancelWon)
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

-- | What the README states that the service's and the accounting model's records of one edit keep together, in bytes ("The record a
-- request is charged for"): more than the edit is charged for them, which is a figure for admission. And, beside them, the map nodes
-- and keys that exist only for the edit.
data Stated = Stated
  { statedPacked ∷ !Int
  -- ^ The packed requests its record holds: a replacement's one.
  , statedCells ∷ !Int
  , statedRegions ∷ !Int
  , statedAdmitted ∷ !Int
  , statedStaged ∷ !Int
  , statedCancelled ∷ !Int
  -- ^ Cancelled while its preparation runs, which keeps both records until the owner's safe point.
  , statedNodes ∷ !Int
  }

ofRemoval, ofNarrowing ∷ Stated
ofRemoval = Stated 0 1 1 568 680 568 192
ofNarrowing = Stated 0 1 1 600 712 600 192

-- | A replacement's, of so many cells in so many regions.
ofReplacement ∷ Int → Int → Stated
ofReplacement cells regions = case (cells, regions) of
  (1, 1) → Stated 1 cells regions 520 640 584 192
  (2, 1) → Stated 1 cells regions 640 760 744 192
  (2, 2) → Stated 1 cells regions 760 880 864 240
  (3, 1) → Stated 1 cells regions 760 880 904 192
  (3, 2) → Stated 1 cells regions 880 1000 1024 240
  (3, 3) → Stated 1 cells regions 1000 1120 1144 288
  _ → error "no figure is stated for this replacement"

-- | The edits the accounting model holds, in the order they were admitted.
waitingEdits ∷ Model → [RequestId]
waitingEdits model = [requestId info | info ← modelRequests model, requestRemoval info]

-- | Both records of a staged edit are within what is stated. Read with the edit staged, never while it is
-- prepared again.
measureStaged ∷ Service → ArenaLease → String → Stated → Request → IO ()
measureStaged svc lease label stated request =
  waitFor ((stagedEditEffect svc request >>= check . isJust) >> recordsSTM svc lease request)
    >>= holdBoth (label <> ", staged") stated statedStaged 0

-- | One reading of what a request's records are measured from: the service's own entry of it, live or behind its preparation, the
-- arena's receipt table, and the accounting model.
recordsSTM ∷ Service → ArenaLease → Request → STM (Any, [(RequestId, Any)], Any, Model)
recordsSTM svc lease request = do
  entry ← inspectRequestEntrySTM svc request
  table ← inspectReceiptTableSTM svc lease >>= maybe (throwSTM (userError "no receipt table")) pure
  model ← inspectModelSTM svc
  pure (unsafeCoerce entry, map (fmap unsafeCoerce) (Map.toList entry), unsafeCoerce table, model)

-- | The two records of a waiting edit, walked in turn after one collection with every closure they share counted once, are
-- within these figures, and nothing of them is unevaluated. Counted: the service's record; the model's request with its reservation
-- and demand; the edit's interest in each region; and, as a figure of their own, the map nodes and keys that exist only for the edit.
-- Not counted, since another charge pays for them: what the arena's receipt table still holds (the packed request and operation
-- identity, while the edit has its slot), the regions' own records, jobs, and what the preparation decodes and builds. Nor are the
-- constructors a whole program shares, small integers (a coverage's are at most 32) among them.
--
-- A bound alone would hold for a walk that missed a part, so each part is counted where it was walked: the service's record; the
-- model's request and its reservation; a demand and an interest for each region; and the packed request with its identity only
-- where the edit has given its slot back (@packed@).
holdBoth ∷ String → Stated → (Stated → Int) → Int → (Any, [(RequestId, Any)], Any, Model) → IO ()
holdBoth label stated figure packed (entry, held, table, model) = do
  rid ← case held of
    [(found, _)] → pure found
    _ → fail ("the service holds " <> show (length held) <> " entries of the edit")
  -- the model's record of this same request: one request, one interest in each of its regions, and a demand for all its cells
  let (requests, interests) = modelRequestRecord rid model
  (length requests, map length interests) `shouldBe` (1, replicate (statedRegions stated) 1)
  [(length (requestEditCells info), sum (map (coverageCells . snd) (requestEditCells info))) | info ← modelRequests model, requestId info == rid]
    `shouldBe` [(statedRegions stated, fromIntegral (statedCells stated))]
  record ← mapM (evaluate . snd) held
  request ← mapM evaluate (Map.elems requests)
  interest ← mapM evaluate (concatMap Map.elems interests)
  let own = record <> map root request <> map root interest
      entries = entry : root requests : map root interests
  measured ← retainedInTurn (["Tip", "True", "I#"] <> shared) (map fst parts) (table : own <> entries)
  let (ofOwn, ofEntries) = splitAt (length own) (drop 1 measured)
      bytes = sum . map retBytes
  putStrLn ("      " <> label <> ": " <> show (bytes ofOwn) <> " bytes in both records, " <> show (bytes ofEntries) <> " of map nodes and keys")
  Map.filter (/= 0) (Map.unionsWith (+) (map retConstructors ofOwn)) `shouldBe` Map.filter (/= 0) (Map.fromList parts)
  map retThunks measured `shouldBe` map (const 0) measured
  bytes ofOwn `shouldSatisfy` (<= figure stated)
  bytes ofEntries `shouldSatisfy` (<= statedNodes stated)
  where
    parts =
      [ ("Req", 1)
      , ("Request", 1)
      , ("EditReservation", 1)
      , ("RegionDemand", statedRegions stated)
      , ("RegionCoord", statedRegions stated)
      , ("Interest", statedRegions stated)
      , (case statedCells stated of 1 → "OneEntry"; 2 → "TwoEntries"; _ → "ThreeEntries", packed)
      ]
    root ∷ a → Any
    root = unsafeCoerce
