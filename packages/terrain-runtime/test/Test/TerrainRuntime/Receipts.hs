-- | The arena's edit receipts through the production service: a fixed table per arena, charged up front, in which a
-- committed operation's receipt is written by the transaction that settles it and answers a replay until the caller
-- acknowledges it ('receiptedRemoveAt' stands in for the replacement the later slices publish).
--
-- Every race is decided by a gate or a grant, never by a delay, and every example asserts outcomes (the answer, the
-- slots held, the revision), never the order or number of steps behind them.
module Test.TerrainRuntime.Receipts (spec) where

import Control.Concurrent.STM
import Control.Exception (ErrorCall (..))
import Control.Monad (forM, forM_, void, when)
import Data.Functor ((<&>))
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell (Cell (..), maxMaterialIdBytes, mkMaterialId)
import Hetoimasia.Terrain.Shape (mkShapeId)
import Hetoimasia.Terrain.Coordinate (TileCoord, decomposeTile)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), Revision (..), modelRegions, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import qualified Test.TerrainRuntime.Storage.Harness as H

type At = (Integer, Integer, Integer)

tileOf ∷ At → TileCoord
tileOf (x, y, z) = tile x y z

-- | Soil fills every column up to level 40: a cell at level 5 is solid and one at level 50 is air.
solidAt, airAt ∷ At
solidAt = (0, 0, 5)
airAt = (0, 0, 50)

op ∷ Integer → OperationId
op n = fromMaybe (error "not an operation identity") (mkOperationId n)

-- | A request of the arena's first incarnation, its entries in the order given.
requestOf ∷ Integer → [ReceiptEntry] → ReceiptRequest
requestOf revision entries = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision (fromInteger revision)) entries)

-- | A solid of a material no arena of these tests holds, well formed all the same.
unknownSolid ∷ Cell
unknownSolid = Solid (either (error . show) id (mkMaterialId "granite")) (either (error . show) id (mkShapeId 0))

-- | The entry that removes the cell the caller observed.
removing ∷ At → Cell → ReceiptEntry
removing at observed = ReceiptEntry (tileOf at) observed Air

-- | The entry that asks for the cell the caller observed.
holding ∷ At → Cell → ReceiptEntry
holding at observed = ReceiptEntry (tileOf at) observed observed

cellNow ∷ Service → ArenaLease → At → IO Cell
cellNow svc lease at = cellValue <$> readCell svc lease (tileOf at)

-- | Submit the receipted removal of a position and wait for its settlement.
removed ∷ Service → ArenaLease → Integer → ReceiptRequest → IO (Either Settlement RemoveAnswer)
removed svc lease n request = okOf (receiptedRemoveAt svc lease (op n) request) >>= await svc

slots ∷ Service → ArenaLease → IO (Maybe (Int, Int))
slots svc lease = atomically (inspectReceiptsSTM svc lease)

-- | The arena's content revision.
revisionOf ∷ Service → ArenaLease → IO Revision
revisionOf svc lease = maybe (fail "the arena is gone") (pure . viewRevision) =<< inspectArena svc lease

-- | The committed answer of a first removal of 'solidAt' by an arena at revision 0.
firstRemoval ∷ RemoveAnswer
firstRemoval = RemoveAnswer (ArenaId 0) (Revision 1) True

spec ∷ Spec
spec = describe "An arena's edit receipts" $ do
  it "commits a receipt with the exchange and keeps it after the request is retired and the arena is edited again" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the request was taken above; its receipt is still held
      slots svc lease >>= (`shouldBe` Just (1, 0))
      void (removeCell' svc lease (tile 0 0 6))
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      -- the replay answers with the original incarnation, revision and flag, though the arena has moved on and the request is stale
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      settleChecks svc

  it "commits an unchanged success as a receipt and replays it, with the revision it found" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      void (removeCell' svc lease (tile 0 0 6))
      let asked = requestOf 1 [removing airAt Air]
          unchanged = RemoveAnswer (ArenaId 0) (Revision 1) False
      removed svc lease 7 asked >>= (`shouldBe` Right unchanged)
      void (removeCell' svc lease (tile 0 0 7))
      removed svc lease 7 asked >>= (`shouldBe` Right unchanged)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "treats reversed entries as the same request and a different request under the same identity as a conflict" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let forward = [removing solidAt solid, holding airAt Air]
          asked = requestOf 0 forward
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the held identity is checked before anything that reads the request's cells: a changed observed material the arena does not hold is a
      -- well-formed mismatch, a conflict, not invalid input; the original slot survives it
      removed svc lease 1 (requestOf 0 [ReceiptEntry (tileOf solidAt) unknownSolid Air, holding airAt Air]) >>= (`shouldBe` Left (Failed IdentityConflict))
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      removed svc lease 1 (requestOf 0 (reverse forward)) >>= (`shouldBe` Right firstRemoval)
      let differently =
            [ requestOf 1 forward
            , requestOf 0 [removing solidAt solid]
            , requestOf 0 [removing solidAt solid, holding (0, 0, 51) Air]
            , requestOf 0 [removing solidAt Air, holding airAt Air]
            ]
      forM_ differently $ \other →
        removed svc lease 1 other >>= (`shouldBe` Left (Failed IdentityConflict))
      -- a different request under a held identity is a conflict even when it is not one the stand-in removal could carry out
      removed svc lease 1 (requestOf 0 [ReceiptEntry (tileOf solidAt) solid solid, holding airAt Air]) >>= (`shouldBe` Left (Failed IdentityConflict))
      -- a conflict is a refusal of the later request: the original receipt stands and no slot changed
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "refuses a fresh identity when the table is full, and still replays and acknowledges" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      let asked = requestOf 0 [removing airAt Air]
          unchanged = RemoveAnswer (ArenaId 0) (Revision 0) False
      forM_ [1 .. fromIntegral receiptSlots] $ \n → removed svc lease n asked >>= (`shouldBe` Right unchanged)
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      let extra = fromIntegral receiptSlots + 1
      receiptedRemoveAt svc lease (op extra) asked  <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      -- the refusal reserved nothing, and replay at capacity needs no slot
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      removed svc lease 3 asked >>= (`shouldBe` Right unchanged)
      -- acknowledging frees exactly that slot, which a fresh identity then takes
      acknowledgeReceipt svc lease (op 3) >>= (`shouldBe` Right Acknowledged)
      acknowledgeReceipt svc lease (op 3) >>= (`shouldBe` Right NotRetained)
      slots svc lease >>= (`shouldBe` Just (receiptSlots - 1, 0))
      removed svc lease extra asked >>= (`shouldBe` Right unchanged)
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      settleChecks svc

  it "gives two identical contenders one publication and one receipt" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      armGate gate
      first ← okOf (receiptedRemoveAt svc lease (op 1) asked )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      -- the second contender is refused, retryable; a different request under the identity conflicts, even unsettled
      receiptedRemoveAt svc lease (op 1) asked  <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      -- (a conflict is an ordinary request: the owner settles it, so it is awaited once the owner is released)
      conflicts ← forM [requestOf 0 [removing solidAt solid, holding airAt Air], requestOf 0 [ReceiptEntry (tileOf solidAt) solid solid], requestOf 0 [ReceiptEntry (tileOf solidAt) unknownSolid Air]] $ \other →
        okOf (receiptedRemoveAt svc lease (op 1) other)
      -- acknowledging an unsettled reservation frees nothing, and the request still commits with its receipt
      acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotSettled)
      slots svc lease >>= (`shouldBe` Just (1, 1))
      disarmGate gate
      openGate gate
      await svc first >>= (`shouldBe` Right firstRemoval)
      forM_ conflicts $ \conflict → await svc conflict >>= (`shouldBe` Left (Failed IdentityConflict))
      slots svc lease >>= (`shouldBe` Just (1, 0))
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      revisionOf svc lease >>= (`shouldBe` Revision 1)
      settleChecks svc

  it "releases a reservation when its request is cancelled, so the identity is fresh again" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      armGate gate
      first ← okOf (receiptedRemoveAt svc lease (op 1) asked )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      cancelPending svc first >>= (`shouldBe` CancelWon)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      disarmGate gate
      openGate gate
      -- nothing was committed, and the identity takes a slot again
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "keeps no lasting slot for a request that is stale at admission or at its decision" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      removed svc lease 1 (requestOf 9 [removing solidAt solid]) >>= (`shouldBe` Left (Failed StaleView))
      slots svc lease >>= (`shouldBe` Just (0, 0))
      -- admitted at the current revision, then overtaken by another edit before its host is eligible
      host ← newHost False
      void (okOf (receiptedRemoveWith svc (hostEndpoint svc Nothing host) lease (op 2) (requestOf 0 [removing solidAt solid]) ))
      slots svc lease >>= (`shouldBe` Just (1, 1))
      void (removeCell' svc lease (tile 0 0 6))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellNow svc lease solidAt >>= (`shouldBe` solid)
      settleChecks svc

  it "releases the reservation of a request whose lease is released" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      solid ← cellNow svc lease solidAt
      armGate gate
      _ ← okOf (receiptedRemoveAt svc attached (op 1) (requestOf 0 [removing solidAt solid]) )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      okOf (releaseLease svc attached)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      disarmGate gate
      openGate gate
      settleChecks svc

  it "lets any live lease of the arena acknowledge, and nothing else" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      solid ← cellNow svc lease solidAt
      removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
      -- a released lease is no authority and frees nothing
      okOf (releaseLease svc attached)
      acknowledgeReceipt svc attached (op 1) >>= (`shouldBe` Left RefusedAuthority)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      -- a lease the reserving one did not issue acknowledges all the same
      again ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      acknowledgeReceipt svc again (op 1) >>= (`shouldBe` Right Acknowledged)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      settleChecks svc

  it "never admits an invalid identity or request, and reserves nothing for one" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      map mkOperationId [0, -1, maxOperationId + 1] `shouldBe` [Nothing, Nothing, Nothing]
      fmap operationIdValue (mkOperationId maxOperationId) `shouldBe` Just maxOperationId
      mkReceiptRequest (ArenaId 0) (Revision 0) [] `shouldBe` Left RequestEmpty
      mkReceiptRequest (ArenaId 0) (Revision 0) [removing solidAt solid, holding airAt Air, holding (0, 0, 51) Air] `shouldBe` Left RequestOversized
      mkReceiptRequest (ArenaId 0) (Revision 0) [removing solidAt solid, holding solidAt solid] `shouldBe` Left RequestDuplicatePosition
      let refused request = receiptedRemoveAt svc lease (op 1) request
          invalid found = case refusedWith found of Just (RefusedInvalid _) → pure (); other → expectationFailure ("expected RefusedInvalid, got " <> show other)
      -- the removed cell does not ask for air, or two entries ask for a change
      refused (requestOf 0 [ReceiptEntry (tileOf airAt) Air solid]) >>= invalid
      refused (requestOf 0 [ReceiptEntry (tileOf solidAt) solid solid]) >>= invalid
      refused (requestOf 0 [removing solidAt solid, removing (0, 0, 6) solid]) >>= invalid
      slots svc lease >>= (`shouldBe` Just (0, 0))
      settleChecks svc

  it "replays after the arena's resident detail was evicted and reloaded" $
    withService (tightConfig (2, 1, 2) 2 4096) $ \svc → do
      (_, lease) ← openMain svc "main"
      let at = (0, 0, 1)
      solid ← cellNow svc lease at
      let asked = requestOf 0 [removing at solid]
          (held, _) = decomposeTile (tileOf at)
          others = [(x, y, z) | z ← [0, -32, 64], y ← [0, 16, -16], x ← [16, 32, -16, 48, -32], (x, y, z) /= (0, 0, 32)]
          press [] = pure False
          press (here : rest) = do
            _ ← cellNow svc lease here
            resident ← any ((== held) . regionCoord) . modelRegions <$> inspectModel svc
            if resident then press rest else pure True
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      press others >>= (`shouldBe` True)
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "charges the whole table when the arena is created and returns it when the arena closes" $
    withService defaultConfig $ \svc → do
      let retained = fst <$> atomically (inspectRetainedChargesSTM svc)
          retainedRow = fmap (\row → (limitRowCounted row, limitRowHeld row)) . filter ((== "retained bank") . limitRowName) <$> inspectLimits svc
      (client, lease) ← openMain svc "main"
      retained >>= (`shouldBe` receiptTableBytes)
      retainedRow >>= (`shouldBe` [(receiptTableBytes, receiptTableBytes)])
      second ← okOf (openArena svc client "second" soilOverStone) >>= await svc >>= expectSuccess
      retained >>= (`shouldBe` 2 * receiptTableBytes)
      -- filling a table adds nothing: it was charged in full when its arena was made
      solid ← cellNow svc lease solidAt
      removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
      retained >>= (`shouldBe` 2 * receiptTableBytes)
      okOf (releaseLease svc second)
      retained >>= (`shouldBe` receiptTableBytes)
      okOf (releaseLease svc lease)
      waitFor (inspectRetainedChargesSTM svc >>= check . (== 0) . fst)
      settleChecks svc

  it "creates no arena whose table cannot be funded" $
    withService defaultConfig {configRetainedBytes = receiptTableBytes + 160} $ \svc → do
      client ← okOf (registerClient svc)
      _ ← okOf (openArena svc client "first" soilOverStone) >>= await svc >>= expectSuccess
      openArena svc client "second" soilOverStone <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyRetained))
      settleChecks svc

  it "counts the table of every arena in the retained bank across opens that fail" $
    withService defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      leases ← forM ["a", "b", "c"] $ \name → okOf (openArena svc client name soilOverStone) >>= await svc >>= expectSuccess
      -- an open that fails (the name is taken) leaves no table behind
      okOf (openArena svc client "a" soilOverStone) >>= await svc >>= (`shouldBe` Left (Failed NameInUse))
      fst <$> atomically (inspectRetainedChargesSTM svc) >>= (`shouldBe` fromIntegral (length leases) * receiptTableBytes)
      settleChecks svc

  it "decides the removed position from the request alone, so entries in either order remove the same cell" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      -- both entries ask for air as the cell they observed: the first by position is the target, whichever way they are listed
      let both = [holding airAt Air, ReceiptEntry (tileOf solidAt) Air Air]
      removed svc lease 1 (requestOf 0 both) >>= (`shouldBe` Right firstRemoval)
      cellNow svc lease solidAt >>= (`shouldBe` Air)
      removed svc lease 1 (requestOf 0 (reverse both)) >>= (`shouldBe` Right firstRemoval)
      revisionOf svc lease >>= (`shouldBe` Revision 1)
      -- the other position was never the target: the cell there is what it was
      cellNow svc lease (0, 0, 6) >>= (`shouldBe` solid)
      settleChecks svc

  it "holds a request by its cells' palette indices: the longest material names take no more room, and a material the arena lacks is invalid" $
    withService defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      let longA = replicate maxMaterialIdBytes 'a'
          longB = replicate maxMaterialIdBytes 'b'
          source = layered [(Just 0, Just 10, longA, 0), (Just 10, Just 20, longB, 0)] []
          -- the identifiers are built here, independently of the arena's own
          solidOf name = Solid (either (error . show) id (mkMaterialId name)) (either (error . show) id (mkShapeId 0))
      lease ← okOf (openArena svc client "long" source) >>= await svc >>= expectSuccess
      let retained = fst <$> atomically (inspectRetainedChargesSTM svc)
          asked = requestOf 0 [ReceiptEntry (tileOf (0, 0, 5)) (solidOf longA) Air, holding (0, 0, 15) (solidOf longB)]
      retained >>= (`shouldBe` receiptTableBytes)
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the table was charged whole when the arena was made, and a full slot adds nothing to it
      retained >>= (`shouldBe` receiptTableBytes)
      -- a cell of a material the arena does not hold can never be observed or asked for here: invalid, nothing reserved
      let unknown = requestOf 0 [ReceiptEntry (tileOf (0, 0, 15)) (solidOf (replicate maxMaterialIdBytes 'z')) Air]
      receiptedRemoveAt svc lease (op 2) unknown <&> refusedWith >>= (\found → case found of Just (RefusedInvalid _) → pure (); other → expectationFailure ("expected RefusedInvalid, got " <> show other))
      slots svc lease >>= (`shouldBe` Just (1, 0))
      receiptTableBytes `shouldBe` fromIntegral receiptSlots * receiptSlotBytes
      settleChecks svc

  it "keeps no receipt reachable once its arena has closed, though a borrowed snapshot keeps the retiring arena" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      let (held, _) = decomposeTile (tileOf solidAt)
      outcome ← withSnapshot svc lease [held] $ \_ → do
        okOf (releaseLease svc lease)
        -- the arena has closed and its charge is back, while the borrow still keeps the retiring arena's record
        waitFor (inspectRetainedChargesSTM svc >>= \(use, borrowed) → check (use == sum (map snd borrowed)))
        atomically (inspectRetiringReceiptSlotsSTM svc) >>= (`shouldBe` 0)
      outcome `shouldBe` Right ()
      settleChecks svc

  forM_ [("a changed commit", True), ("an unchanged success", False)] $ \(label, changing) →
    it ("settles against the table as the host's callbacks left it: an acknowledgment made while the host grants another operation stays made, for " <> label) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
        armed ← newTVarIO False
        box ← newEmptyTMVarIO
        -- the host acknowledges the first operation inside the very transaction that decides the second
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar armed >>= \on → when on (void (acknowledgeReceiptSTM svc lease (op 1))) >> pure True
                , endpointSettle = void . tryPutTMVar box
                , endpointPrepare = Nothing
                }
            second = if changing then requestOf 1 [removing (0, 0, 6) solid] else requestOf 1 [removing airAt Air]
        armGate gate
        handle ← okOf (receiptedRemoveWith svc endpoint lease (op 2) second)
        awaitReached gate
        atomically (writeTVar armed True)
        disarmGate gate
        openGate gate
        settlement ← waitFor (readTMVar box)
        settlement `shouldBe` Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision (if changing then 2 else 1)) changing))
        retire svc handle
        -- the acknowledgment was not undone by the commit, and the second operation holds its own slot
        acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotRetained)
        slots svc lease >>= (`shouldBe` Just (1, 0))
        settleChecks svc

  it "answers a replay with a settled request its holder takes once, as the original removal's, with the table full" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      let asked = requestOf 0 [removing airAt Air]
      forM_ [1 .. fromIntegral receiptSlots] $ \n → removed svc lease n asked >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 0) False))
      (endpoint, box) ← arrivalEndpoint
      replayed ← okOf (receiptedRemoveWith svc endpoint lease (op 3) asked)
      atomically (readTMVar box) >>= (`shouldBe` Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 0) False)))
      atomically (takeSTM svc replayed) >>= (`shouldBe` Taken)
      atomically (takeSTM svc replayed) >>= (`shouldBe` TakeReleased)
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      settleChecks svc

  -- the host's own eligibility callback runs inside the transaction that decides: what it does there is the state the decision
  -- must then be made on
  forM_ [("a creator's growth", \svc ep lease → growWith svc ep lease (toInteger (192 * 1024 * 1024 ∷ Integer))), ("a creator's retry", \svc ep lease → retryWith svc ep lease)] $ \(label, submit) →
    it ("keeps an acknowledgment the host makes while it grants " <> label) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
        armed ← newTVarIO False
        settled ← newTVarIO []
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar armed >>= \on → when on (void (acknowledgeReceiptSTM svc lease (op 1))) >> pure True
                , endpointSettle = \s → modifyTVar' settled (s :)
                , endpointPrepare = Nothing
                }
        armGate gate
        handle ← okOf (submit svc endpoint lease)
        awaitReached gate
        atomically (writeTVar armed True)
        disarmGate gate
        openGate gate
        waitFor (readTVar settled >>= check . not . null)
        retire svc handle
        -- the commit did not put the acknowledged receipt back
        acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotRetained)
        slots svc lease >>= (`shouldBe` Just (0, 0))
        settleChecks svc

  forM_ [("a changed commit", True), ("an unchanged success", False)] $ \(label, changing) →
    it ("settles an edit once when the host releases the arena's last lease while it grants it, for " <> label) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        armed ← newTVarIO False
        settled ← newTVarIO []
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar armed >>= \on → when on (void (releaseArenaLeaseSTM svc lease)) >> pure True
                , endpointSettle = \s → modifyTVar' settled (s :)
                , endpointPrepare = Nothing
                }
            asked = if changing then requestOf 0 [removing solidAt solid] else requestOf 0 [removing airAt Air]
        armGate gate
        handle ← okOf (receiptedRemoveWith svc endpoint lease (op 1) asked)
        awaitReached gate
        atomically (writeTVar armed True)
        disarmGate gate
        openGate gate
        waitFor (readTVar settled >>= check . not . null)
        -- the lease's release cancelled the request in the grant's own transaction, and nothing was committed after it
        waitFor (backedAtRestSTM svc >>= check)
        readTVarIO settled >>= (`shouldBe` [Cancelled])
        -- nothing was recreated for the holder to take: the cancelled request is gone, not retired away after the fact
        atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
        inspectDefects svc >>= (`shouldBe` [])
        settleChecks svc

  it "holds a replay until its host is eligible and delivers the original receipt once when it is granted" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      host ← newHost False
      replayed ← okOf (receiptedRemoveWith svc (hostEndpoint svc Nothing host) lease (op 1) asked)
      -- staged and ready, but not delivered: the host has not granted it, so it is still pending and cancellation wins
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      settledOf host >>= (`shouldBe` [])
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Succeeded (ARemoved firstRemoval)])
      atomically (takeSTM svc replayed) >>= (`shouldBe` Taken)
      settledOf host >>= (`shouldBe` [Succeeded (ARemoved firstRemoval)])
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "withdraws a replay that was cancelled before its host granted it, and keeps the receipt" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      host ← newHost False
      replayed ← okOf (receiptedRemoveWith svc (hostEndpoint svc Nothing host) lease (op 1) asked)
      cancel svc replayed >>= (`shouldBe` CancelWon)
      settledOf host >>= (`shouldBe` [Cancelled])
      atomically (takeSTM svc replayed) >>= (`shouldBe` TakeReleased)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  -- a host whose settlement callback throws is a provider defect wherever the service settles for it: the owner ends, the request is released
  -- without a second call into the host, and the failed delivery leaves nothing to take
  forM_ [("a replay", False), ("an identity conflict", True)] $ \(label, conflicting) →
    it ("ends the owner and leaves nothing to take when the callback that settles " <> label <> " throws") $
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        let asked = requestOf 0 [removing solidAt solid]
        removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
        settled ← newTVarIO []
        let throwing =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = pure True
                , endpointSettle = \s → case s of
                    Succeeded _ → throwSTM (ErrorCall "the host's settlement failed")
                    Failed IdentityConflict → throwSTM (ErrorCall "the host's settlement failed")
                    other → modifyTVar' settled (other :)
                , endpointPrepare = Nothing
                }
            again = if conflicting then requestOf 0 [removing solidAt solid, holding airAt Air] else asked
        handle ← okOf (receiptedRemoveWith svc throwing lease (op 1) again)
        awaitOwnerStopped svc
        inspectDefects svc >>= \d → d `shouldSatisfy` \found → case found of ProviderDefect _ : _ → True; _ → False
        -- the callback was made once and failed: the request ended without a second call into the host, and the failed delivery left no
        -- result to take
        readTVarIO settled >>= (`shouldBe` [])
        atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
        inspectInvariants svc >>= (`shouldBe` [])

  -- what the arena decides at admission from its own state settles at admission, whatever the host or the command pool says
  it "delivers a stale receipted request's failure when the submission returns, with its host withholding eligibility and the command pool full" $
    withService (configWith (\limits → limits {specQueuedCommands = 2})) $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      -- two reads pending behind hosts that are not eligible fill the pool: another request is refused as busy
      holders ← forM [tile 0 0 0, tile 1 0 0] $ \at → do
        host ← newHost False
        void (okOf (cellWith svc (hostEndpoint svc Nothing host) lease at))
        pure host
      cellAt svc lease (tile 2 0 0) <&> refusedWith >>= (\found → case found of Just (RefusedBusy _) → pure (); other → expectationFailure ("the pool is not full: " <> show other))
      host ← newHost False
      handle ← okOf (receiptedRemoveWith svc (hostEndpoint svc Nothing host) lease (op 1) (requestOf 9 [removing solidAt solid]))
      -- delivered already, though the host would never grant it and no command slot was free
      settledOf host >>= (`shouldBe` [Failed StaleView])
      atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      forM_ holders grant

  it "records a provider defect, and leaves nothing to take, when the callback that settles a stale receipted request throws" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      let throwing = Endpoint {endpointReady = pure (), endpointEligible = pure True, endpointSettle = \_ → throwSTM (ErrorCall "the host's settlement failed"), endpointPrepare = Nothing}
      -- the failure is decided and delivered at admission; the callback throws, which is recorded and never escapes into the submitter
      handle ← okOf (receiptedRemoveWith svc throwing lease (op 1) (requestOf 9 [removing solidAt solid]))
      -- the recorded defect ends the owner, which closes the arena: wait for that, then check only what holds either way (that a live
      -- arena keeps no slot for a stale request is the example above)
      awaitOwnerStopped svc
      inspectDefects svc >>= \d → d `shouldSatisfy` \found → case found of ProviderDefect _ : _ → True; _ → False
      atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)

  -- a host whose eligibility depends on the staged-effect query (it withholds what would advance a revision it cannot publish) must
  -- see a replay and a conflict, which advance none, or it waits for them forever
  forM_ [("a replay", False, StagedReplay), ("an identity conflict", True, StagedStale)] $ \(label, conflicting, effect) →
    it ("tells a host that withholds revision-advancing edits that " <> label <> " advances none, so it can grant it") $
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        let asked = requestOf 0 [removing solidAt solid]
            again = if conflicting then requestOf 0 [removing solidAt solid, holding airAt Air] else asked
        removed svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
        handle ← newTVarIO Nothing
        settled ← newTVarIO []
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar handle >>= maybe (pure False) (\r → (== Just effect) <$> stagedEditEffect svc r)
                , endpointSettle = \s → modifyTVar' settled (s :)
                , endpointPrepare = Nothing
                }
        request ← okOf (receiptedRemoveWith svc endpoint lease (op 1) again)
        atomically (writeTVar handle (Just request))
        waitFor (readTVar settled >>= check . not . null)
        readTVarIO settled >>= (`shouldBe` [if conflicting then Failed IdentityConflict else Succeeded (ARemoved firstRemoval)])
        retire svc request
        settleChecks svc

  it "tells a host that withholds revision-advancing edits that an overtaken receipted request settles stale, and releases its slot" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      handle ← newTVarIO Nothing
      settled ← newTVarIO []
      -- the host grants only what the service says is stale: a request that would advance the revision is withheld
      let endpoint =
            Endpoint
              { endpointReady = pure ()
              , endpointEligible = readTVar handle >>= maybe (pure False) (\r → (== Just StagedStale) <$> stagedEditEffect svc r)
              , endpointSettle = \s → modifyTVar' settled (s :)
              , endpointPrepare = Nothing
              }
      request ← okOf (receiptedRemoveWith svc endpoint lease (op 1) (requestOf 0 [removing solidAt solid]))
      atomically (writeTVar handle (Just request))
      -- staged at the revision it was admitted at it would advance one, so it is withheld
      waitFor (stagedEditEffect svc request >>= check . (== Just StagedAdvances))
      readTVarIO settled >>= (`shouldBe` [])
      slots svc lease >>= (`shouldBe` Just (1, 1))
      -- another edit overtakes it: the same request now reports stale, and is granted
      void (removeCell' svc lease (tile 0 0 6))
      waitFor (readTVar settled >>= check . not . null)
      readTVarIO settled >>= (`shouldBe` [Failed StaleView])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      atomically (takeSTM svc request) >>= (`shouldBe` TakeReleased)
      settleChecks svc

  -- the effect a host sees at its grant is what the delivery then is: the query and the commit decide by one function (an edit overtaken while
  -- pending is the example above; one stale already at admission settles then, and no host is asked)
  forM_
    [ ("a removal that changes a cell", \cell → requestOf 1 [removing (0, 0, 6) cell], StagedAdvances, Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 2) True)))
    , ("a removal of air", \_ → requestOf 1 [removing airAt Air], StagedUnchanged, Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) False)))
    ] $ \(label, build, effect, delivered) →
    it ("delivers what the staged-effect query told the host, for " <> label) $
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        solid ← cellNow svc lease solidAt
        other ← cellNow svc lease (0, 0, 6)
        -- revision 1 after one removal: a request at revision 0 is overtaken, one at revision 1 is current
        removed svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
        handle ← newTVarIO Nothing
        seen ← newTVarIO Nothing
        settled ← newTVarIO []
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar handle >>= maybe (pure False) (\r → stagedEditEffect svc r >>= \e → writeTVar seen e >> pure (e /= Nothing))
                , endpointSettle = \s → modifyTVar' settled (s :)
                , endpointPrepare = Nothing
                }
        request ← okOf (receiptedRemoveWith svc endpoint lease (op 2) (build other))
        atomically (writeTVar handle (Just request))
        waitFor (readTVar settled >>= check . not . null)
        readTVarIO seen >>= (`shouldBe` Just effect)
        readTVarIO settled >>= (`shouldBe` [delivered])
        retire svc request
        settleChecks svc

  it "settles an overtaken edit stale without reaching storage: a writer that fails pauses nothing, and only that edit is stale" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← openMain svc "main"
      solid ← cellNow svc lease solidAt
      host ← newHost False
      -- admitted at the current revision, staged, and withheld by its host
      overtaken ← okOf (receiptedRemoveWith svc (hostEndpoint svc Nothing host) lease (op 1) (requestOf 0 [removing solidAt solid]))
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      -- another edit overtakes it: its target is still solid, so it would change the cell if the revision were right
      void (removeCell' svc lease (tile 0 0 6))
      -- the request, still withheld, is staged stale, and the owner's own work for the overtaking edit (discovery, reclamation) has drained, so
      -- that no write but one this request caused can meet the fault
      waitFor ((&&) <$> ((== Just StagedStale) <$> stagedEditEffect svc overtaken) <*> backedQuiescentSTM svc >>= check)
      -- from here the storage writer fails: an edit that reached it would pause the arena and settle with the failure
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      arenaStatus svc lease >>= expectRight >>= \st → statusStorage st `shouldBe` StorageReady
      cellNow svc lease solidAt >>= (`shouldBe` solid)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      void (okOf (receiptedRemoveAt svc lease (op 9) (requestOf 1 [removing airAt Air])) >>= await svc)
