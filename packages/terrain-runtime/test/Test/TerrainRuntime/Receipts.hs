-- | The arena's edit receipts through the production service: a fixed table per arena, charged up front, in which a
-- committed operation's receipt is written by the transaction that settles it and answers a replay until the caller
-- acknowledges it. The edits are conditional replacements ('replaceAt').
--
-- Every race is decided by a gate or a grant, never by a delay, and every example asserts outcomes (the answer, the
-- slots held, the revision), never the order or number of steps behind them.
module Test.TerrainRuntime.Receipts (spec) where

import Control.Concurrent.STM
import Control.Exception (ErrorCall (..))
import Control.Monad (forM, forM_, join, unless, void, when)
import Data.Functor ((<&>))
import Data.Maybe (fromMaybe)
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, maxMaterialIdBytes, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, decomposeTile)
import Hetoimasia.Terrain.Discovery (Capacity (..), DiscoveryLimits, DiscoverySpec (..), minimumRetainedBytes, mkDiscoveryLimits)
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Palette (emptyPalette, internMaterial, packCell, packedBits)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), Revision (..), modelJobs, modelRegions, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (cellLanes)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Test.Hspec
import Test.TerrainRuntime.ExactCells (Many (..), accepting, fourCorners, manyMaterials, manyName, openAccepting, withMore)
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

materialOf ∷ String → MaterialId
materialOf = either (error . show) id . mkMaterialId

-- | A solid of a material no arena of these tests holds, well formed all the same.
unknownSolid ∷ Cell
unknownSolid = CornerSolid (either (error . show) id (mkMaterialId "granite")) (either (error . show) id (mkCornerMask 15))

-- | Exact corner contents of two materials the arena declares, which it takes only where it was opened to accept them.
exactSolid ∷ Cell
exactSolid = either (error . show) id (mkCornerCell [(NorthWest, materialOf "stone", FullCorner), (SouthEast, materialOf "soil", PartialCorner 3)])

-- | Exact corner contents of one material the arenas of 'withMore' declare and one they do not.
unknownCorner ∷ Cell
unknownCorner = either (error . show) id (mkCornerCell [(NorthWest, materialOf "ash", PartialCorner 1), (SouthEast, materialOf "granite", PartialCorner 3)])

-- | The entry that removes the cell the caller observed.
removing ∷ At → Cell → ReceiptEntry
removing at observed = ReceiptEntry (tileOf at) observed Air

-- | The entry that asks for the cell the caller observed.
holding ∷ At → Cell → ReceiptEntry
holding at observed = ReceiptEntry (tileOf at) observed observed

cellNow ∷ Service → ArenaLease → At → IO Cell
cellNow svc lease at = cellValue <$> readCell svc lease (tileOf at)

-- | Submit a replacement under an operation identity and wait for its settlement.
replaced ∷ Service → ArenaLease → Integer → ReceiptRequest → IO (Either Settlement ReplaceAnswer)
replaced svc lease n request = okOf (replaceAt svc lease (op n) request) >>= await svc

slots ∷ Service → ArenaLease → IO (Maybe (Int, Int))
slots svc lease = atomically (inspectReceiptsSTM svc lease)

-- | The arena's content revision.
revisionOf ∷ Service → ArenaLease → IO Revision
revisionOf svc lease = maybe (fail "the arena is gone") (pure . viewRevision) =<< inspectArena svc lease

-- | The answer of an operation of the arena's first incarnation: its committed revision and whether terrain changed.
answer ∷ Integer → Integer → Bool → ReplaceAnswer
answer n revision = ReplaceAnswer (op n) (ArenaId 0) (Revision (fromInteger revision))

-- | The committed answer of operation 1 removing 'solidAt' from an arena at revision 0.
firstRemoval ∷ ReplaceAnswer
firstRemoval = answer 1 1 True

-- | Wait until the work an arena's reveal chain goes on with after a load or an edit has run out, the chunks it asks for included.
chainIdle ∷ Service → ArenaLease → IO ()
chainIdle svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery
  inspectModelSTM svc >>= check . null . modelJobs

spec ∷ Spec
spec = describe "An arena's edit receipts" $ do
  it "commits a receipt with the exchange and keeps it after the request is retired and the arena is edited again" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the request was taken above; its receipt is still held
      slots svc lease >>= (`shouldBe` Just (1, 0))
      void (removeCell' svc lease (tile 0 0 6))
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      -- the replay answers with the original incarnation, revision and flag, though the arena has moved on and the request is stale
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      settleChecks svc

  it "commits an unchanged success as a receipt and replays it, with the revision it found" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      void (removeCell' svc lease (tile 0 0 6))
      let asked = requestOf 1 [removing airAt Air]
          unchanged = answer 7 1 False
      replaced svc lease 7 asked >>= (`shouldBe` Right unchanged)
      void (removeCell' svc lease (tile 0 0 7))
      replaced svc lease 7 asked >>= (`shouldBe` Right unchanged)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "treats reversed entries as the same request and a different request under the same identity as a conflict" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let forward = [removing solidAt solid, holding airAt Air]
          asked = requestOf 0 forward
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the held identity is checked before anything that reads the request's cells: a changed observed material the arena does not hold is a
      -- well-formed mismatch, a conflict, not invalid input; the original slot survives it
      replaced svc lease 1 (requestOf 0 [ReceiptEntry (tileOf solidAt) unknownSolid Air, holding airAt Air]) >>= (`shouldBe` Left (Failed IdentityConflict))
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      replaced svc lease 1 (requestOf 0 (reverse forward)) >>= (`shouldBe` Right firstRemoval)
      let differently =
            [ requestOf 1 forward
            , requestOf 0 [removing solidAt solid]
            , requestOf 0 [removing solidAt solid, holding (0, 0, 51) Air]
            , requestOf 0 [removing solidAt Air, holding airAt Air]
            , requestOf 0 [removing solidAt exactSolid, holding airAt Air]
            , requestOf 0 [ReceiptEntry (tileOf solidAt) solid exactSolid, holding airAt Air]
            ]
      forM_ differently $ \other →
        replaced svc lease 1 other >>= (`shouldBe` Left (Failed IdentityConflict))
      -- and so is one that asks for nothing to change
      replaced svc lease 1 (requestOf 0 [ReceiptEntry (tileOf solidAt) solid solid, holding airAt Air]) >>= (`shouldBe` Left (Failed IdentityConflict))
      -- exact corner contents, observed or final, conflict above; under a fresh identity they are invalid, one entry of a pair included
      forM_ [[removing solidAt exactSolid], [ReceiptEntry (tileOf airAt) Air exactSolid], [holding airAt Air, ReceiptEntry (tileOf (0, 0, 6)) solid exactSolid]] $ \entries →
        replaceAt svc lease (op 2) (requestOf 1 entries) <&> refusedWith >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      revisionOf svc lease >>= (`shouldBe` Revision 1)
      -- a conflict is a refusal of the later request: the original receipt stands and no slot changed
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "tells one operation's exact corner contents from another's by a fill alone, pending or settled, and replays them through another lease, reversed, after a later edit and with the table full" $ do
    gate ← newDisarmedGate
    withGatedService (accepting defaultConfig) alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      soil ← cellNow svc lease solidAt
      let entry at = ReceiptEntry (tileOf at)
          first = [entry solidAt soil (fourCorners 1), entry airAt Air (fourCorners 2)]
          second = [entry solidAt (fourCorners 1) (fourCorners 3), entry airAt (fourCorners 2) Air]
          -- one fill of a final cell, one of an observed cell, and a material the arena does not hold in one corner
          conflicting =
            [ (1, requestOf 0 [entry solidAt soil (fourCorners 1), entry airAt Air (fourCorners 3)])
            , (2, requestOf 1 [entry solidAt (fourCorners 4) (fourCorners 3), entry airAt (fourCorners 2) Air])
            , (2, requestOf 1 [entry solidAt (fourCorners 1) unknownCorner, entry airAt (fourCorners 2) Air])
            ]
      armGate gate
      held ← okOf (replaceAt svc lease (op 1) (requestOf 0 first))
      awaitReached gate
      replaceAt svc attached (op 1) (requestOf 0 (reverse first)) <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      conflict ← okOf (replaceAt svc attached (op 1) (requestOf 0 [entry solidAt soil (fourCorners 1), entry airAt Air (fourCorners 3)]))
      acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotSettled)
      disarmGate gate
      openGate gate
      await svc held >>= (`shouldBe` Right (answer 1 1 True))
      await svc conflict >>= (`shouldBe` Left (Failed IdentityConflict))
      replaced svc lease 2 (requestOf 1 second) >>= (`shouldBe` Right (answer 2 2 True))
      let same = [entry solidAt (fourCorners 3) (fourCorners 3)]
      forM_ [3 .. fromIntegral receiptSlots] $ \n → replaced svc lease n (requestOf 2 same) >>= (`shouldBe` Right (answer n 2 False))
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      let extra = fromIntegral receiptSlots + 1
          replays = do
            replaced svc attached 1 (requestOf 0 (reverse first)) >>= (`shouldBe` Right (answer 1 1 True))
            replaced svc attached 2 (requestOf 1 (reverse second)) >>= (`shouldBe` Right (answer 2 2 True))
      replays
      forM_ conflicting $ \(n, asked) → replaced svc attached n asked >>= (`shouldBe` Left (Failed IdentityConflict))
      replays
      replaceAt svc lease (op extra) (requestOf 2 same) <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      -- no replay made its edit again
      mapM (cellNow svc lease) [solidAt, airAt] >>= (`shouldBe` [fourCorners 3, Air])
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      acknowledgeReceipt svc attached (op 2) >>= (`shouldBe` Right Acknowledged)
      replaced svc lease 2 (requestOf 2 [entry solidAt (fourCorners 3) (fourCorners 4)]) >>= (`shouldBe` Right (answer 2 3 True))
      settleChecks svc

  it "tells an ordinary cell from the exact contents whose lanes are its packed value" $ do
    let first = materialOf (manyName (Many 0))
        ordinary = CornerSolid first (either (error . show) id (mkCornerMask 1))
        exact = either (error . show) id (mkCornerCell [(NorthWest, materialOf (manyName (Many 16)), FullCorner), (NorthEast, first, FullCorner)])
        -- the arena's materials have the indices 1, 2, ... in the order its generator declares them
        palette = foldl (\p n → either (error . show) snd (internMaterial (materialOf (manyName (Many n))) p)) emptyPalette [0 .. 16]
    (fromIntegral . packedBits <$> either (const Nothing) Just (packCell palette ordinary)) `shouldBe` cellLanes palette exact
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" manyMaterials
      let one observed final = [ReceiptEntry (tileOf airAt) observed final]
      forM_ [(1, 0, Air, ordinary, exact), (2, 1, ordinary, exact, ordinary)] $ \(n, revision, observed, final, other) → do
        let settled = answer n (fromInteger n) True
        replaced svc lease n (requestOf revision (one observed final)) >>= (`shouldBe` Right settled)
        replaced svc lease n (requestOf revision (one observed other)) >>= (`shouldBe` Left (Failed IdentityConflict))
        replaced svc lease n (requestOf revision (one observed final)) >>= (`shouldBe` Right settled)
        cellNow svc lease airAt >>= (`shouldBe` final)
      settleChecks svc

  it "refuses a fresh identity when the table is full, and still replays and acknowledges" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      let asked = requestOf 0 [removing airAt Air]
          unchanged n = answer n 0 False
      forM_ [1 .. fromIntegral receiptSlots] $ \n → replaced svc lease n asked >>= (`shouldBe` Right (unchanged n))
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      let extra = fromIntegral receiptSlots + 1
      replaceAt svc lease (op extra) asked  <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      -- and before the room check: a cell the arena cannot pack is invalid with the table full
      replaceAt svc lease (op extra) (requestOf 0 [removing airAt unknownSolid]) <&> refusedWith >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      -- the refusal reserved nothing, and replay at capacity needs no slot
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      replaced svc lease 3 asked >>= (`shouldBe` Right (unchanged 3))
      -- acknowledging frees exactly that slot, which a fresh identity then takes
      acknowledgeReceipt svc lease (op 3) >>= (`shouldBe` Right Acknowledged)
      acknowledgeReceipt svc lease (op 3) >>= (`shouldBe` Right NotRetained)
      slots svc lease >>= (`shouldBe` Just (receiptSlots - 1, 0))
      replaced svc lease extra asked >>= (`shouldBe` Right (unchanged extra))
      slots svc lease >>= (`shouldBe` Just (receiptSlots, 0))
      settleChecks svc

  it "gives two identical contenders one publication and one receipt" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      armGate gate
      first ← okOf (replaceAt svc lease (op 1) asked )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      -- the second contender is refused, retryable; a different request under the identity conflicts, even unsettled
      replaceAt svc lease (op 1) asked  <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      -- (a conflict is an ordinary request: the owner settles it, so it is awaited once the owner is released)
      conflicts ← forM [requestOf 0 [removing solidAt solid, holding airAt Air], requestOf 0 [ReceiptEntry (tileOf solidAt) solid solid], requestOf 0 [ReceiptEntry (tileOf solidAt) unknownSolid Air]] $ \other →
        okOf (replaceAt svc lease (op 1) other)
      -- acknowledging an unsettled reservation frees nothing, and the request still commits with its receipt
      acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotSettled)
      slots svc lease >>= (`shouldBe` Just (1, 1))
      disarmGate gate
      openGate gate
      await svc first >>= (`shouldBe` Right firstRemoval)
      forM_ conflicts $ \conflict → await svc conflict >>= (`shouldBe` Left (Failed IdentityConflict))
      slots svc lease >>= (`shouldBe` Just (1, 0))
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      revisionOf svc lease >>= (`shouldBe` Revision 1)
      settleChecks svc

  it "releases a reservation when its request is cancelled, so the identity is fresh again" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      armGate gate
      first ← okOf (replaceAt svc lease (op 1) asked )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      cancelPending svc first >>= (`shouldBe` CancelWon)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      disarmGate gate
      openGate gate
      -- nothing was committed, and the identity takes a slot again
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "keeps no lasting slot for a request that is stale at admission or at its decision" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      replaced svc lease 1 (requestOf 9 [removing solidAt solid]) >>= (`shouldBe` Left (Failed StaleView))
      slots svc lease >>= (`shouldBe` Just (0, 0))
      -- admitted at the current revision, then overtaken by another edit before its host is eligible
      host ← newHost False
      overtaken ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 2) (requestOf 0 [removing solidAt solid]) )
      slots svc lease >>= (`shouldBe` Just (1, 1))
      void (removeCell' svc lease (tile 0 0 6))
      -- it is staged as stale and waits for its host: nothing is delivered before the grant
      waitFor (stagedEditEffect svc overtaken >>= check . (== Just StagedStale))
      settledOf host >>= (`shouldBe` [])
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      cellNow svc lease solidAt >>= (`shouldBe` solid)
      settleChecks svc

  it "releases the reservation of a request whose lease is released" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointStaging _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openGround svc "main"
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      solid ← cellNow svc lease solidAt
      armGate gate
      _ ← okOf (replaceAt svc attached (op 1) (requestOf 0 [removing solidAt solid]) )
      awaitReached gate
      slots svc lease >>= (`shouldBe` Just (1, 1))
      okOf (releaseLease svc attached)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      disarmGate gate
      openGate gate
      settleChecks svc

  it "lets any live lease of the arena acknowledge, and nothing else" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      solid ← cellNow svc lease solidAt
      replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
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
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      map mkOperationId [0, -1, maxOperationId + 1] `shouldBe` [Nothing, Nothing, Nothing]
      fmap operationIdValue (mkOperationId maxOperationId) `shouldBe` Just maxOperationId
      mkReceiptRequest (ArenaId 0) (Revision 0) [] `shouldBe` Left RequestEmpty
      mkReceiptRequest (ArenaId 0) (Revision 0) [removing solidAt solid, holding airAt Air, holding (0, 0, 51) Air, holding (0, 0, 52) Air] `shouldBe` Left RequestOversized
      -- any two of three
      forM_ [[solidAt, solidAt, airAt], [solidAt, airAt, solidAt], [airAt, solidAt, solidAt]] $ \at →
        mkReceiptRequest (ArenaId 0) (Revision 0) [holding p solid | p ← at] `shouldBe` Left RequestDuplicatePosition
      -- no more of an endless request is looked at than says it is too large
      mkReceiptRequest (ArenaId 0) (Revision 0) [holding (x, 0, 5) solid | x ← [0 ..]] `shouldBe` Left RequestOversized
      mkReceiptRequest (ArenaId 0) (Revision 0) [removing solidAt solid, holding solidAt solid] `shouldBe` Left RequestDuplicatePosition
      let refused request = replaceAt svc lease (op 1) request
          invalid found = case refusedWith found of Just (RefusedInvalid _) → pure (); other → expectationFailure ("expected RefusedInvalid, got " <> show other)
      -- a corner solid with no solid corner, observed or final, and a material the arena does not declare, observed or final
      let hollow = CornerSolid (materialOf "soil") (either (error . show) id (mkCornerMask 0))
      refused (requestOf 0 [ReceiptEntry (tileOf airAt) Air hollow]) >>= invalid
      refused (requestOf 0 [removing solidAt hollow]) >>= invalid
      refused (requestOf 0 [removing solidAt solid, ReceiptEntry (tileOf airAt) Air unknownSolid]) >>= invalid
      -- invalid input comes before the comparisons: so it is for a request of a revision the arena is not at
      refused (requestOf 9 [removing solidAt unknownSolid]) >>= invalid
      slots svc lease >>= (`shouldBe` Just (0, 0))
      settleChecks svc

  it "replays after the arena's resident detail was evicted and reloaded" $
    withService (tightGroundConfig (2, 1, 2) 2 4096) $ \svc → do
      (_, lease) ← openGround svc "main"
      let at = (0, 0, 1)
      solid ← cellNow svc lease at
      let asked = requestOf 0 [removing at solid]
          (held, _) = decomposeTile (tileOf at)
          -- each in a region of its own between the stated levels, so each holds its chunk: with the edited one they overfill the bank
          others = [(x, y, z) | z ← [0, -32, 32], y ← [0, 16, -16], x ← [16, 32, -16, 48, -32, 64]]
          press [] = pure False
          press (here : rest) = do
            _ ← cellNow svc lease here
            resident ← any ((== held) . regionCoord) . modelRegions <$> inspectModel svc
            if resident then press rest else pure True
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the chunks the reveal chain loads across the faces the removal opened are in before the pressure begins
      chainIdle svc lease
      press others >>= (`shouldBe` True)
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "charges the whole table when the arena is created and returns it when the arena closes" $
    withService defaultConfig $ \svc → do
      let retained = fst <$> atomically (inspectRetainedChargesSTM svc)
          retainedRow = fmap (\row → (limitRowCounted row, limitRowHeld row)) . filter ((== "retained bank") . limitRowName) <$> inspectLimits svc
      (client, lease) ← openGround svc "main"
      retained >>= (`shouldBe` receiptTableBytes)
      retainedRow >>= (`shouldBe` [(receiptTableBytes, receiptTableBytes)])
      second ← okOf (openGeneratedArena svc client "second" groundSpec) >>= await svc >>= expectSuccess
      retained >>= (`shouldBe` 2 * receiptTableBytes)
      -- filling a table adds nothing: it was charged in full when its arena was made
      solid ← cellNow svc lease solidAt
      replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
      retained >>= (`shouldBe` 2 * receiptTableBytes)
      okOf (releaseLease svc second)
      retained >>= (`shouldBe` receiptTableBytes)
      okOf (releaseLease svc lease)
      waitDrain (inspectRetainedChargesSTM svc >>= check . (== 0) . fst)
      settleChecks svc

  it "creates no arena whose table cannot be funded, and at the least bank that opens one an ordinary edit works" $
    withService defaultConfig {configRetainedBytes = receiptTableBytes + 160} $ \svc → do
      (client, lease) ← openGround svc "main"
      openGeneratedArena svc client "second" groundSpec <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyRetained))
      void (removeCell' svc lease (tile 0 0 5))
      settleChecks svc

  forM_ [(160, False), (192, True)] $ \(spare, fits) →
    it ("admits a replacement only where its replay would be admitted too, with " <> show spare <> " bytes free beside the arena's table") $
      withService defaultConfig {configRetainedBytes = receiptTableBytes + spare} $ \svc → do
        (_, lease) ← openGround svc "main"
        let asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) [ReceiptEntry (tile 0 0 50) Air Air])
            identity = fromMaybe (error "identity") (mkOperationId 1)
            replace = replaceAt svc lease identity asked
        if fits
          then do
            committed ← okOf replace >>= await svc >>= expectSuccess
            replayed ← okOf replace >>= await svc >>= expectSuccess
            replayed `shouldBe` committed
          else do
            (refusedWith <$> replace) >>= (`shouldSatisfy` \case Just (RefusedBusy _) → True; _ → False)
            atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
        settleChecks svc

  forM_ [(160, False), (192, True)] $ \(spare, second) →
    it ("opens a second arena beside a held receipt only with its replay's room spare, with " <> show spare <> " bytes beside two tables") $
      withService defaultConfig {configRetainedBytes = 2 * receiptTableBytes + spare} $ \svc → do
        (client, lease) ← openGround svc "main"
        let asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) [ReceiptEntry (tile 0 0 50) Air Air])
            identity = fromMaybe (error "identity") (mkOperationId 1)
            replace = replaceAt svc lease identity asked
            another = openGeneratedArena svc client "second" groundSpec
        committed ← okOf replace >>= await svc >>= expectSuccess
        if second
          then void (okOf another >>= await svc >>= expectSuccess)
          else another <&> refusedWith >>= (`shouldBe` Just (RefusedBusy BusyRetained))
        replayed ← okOf replace >>= await svc >>= expectSuccess
        replayed `shouldBe` committed
        -- with the receipt acknowledged there is nothing to keep replayable, and 160 spare opens the arena as before
        acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
        unless second (void (okOf another >>= await svc >>= expectSuccess))
        settleChecks svc

  it "settles a pair that needs more obligations than the limit holds, and commits the pairs that need none or one" $
    withService defaultConfig {configDiscovery = discoveryOf 1 50331648} $ \svc → do
      (_, lease) ← openGround svc "main"
      upper ← cellValue <$> readCell svc lease (tile 0 0 5)
      lower ← cellValue <$> readCell svc lease (tile 3 0 5)
      let asked revision entries = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision revision) entries)
          identity n = fromMaybe (error "identity") (mkOperationId n)
          cells = mapM (fmap cellValue . readCell svc lease) [tile 0 0 5, tile 3 0 5]
          revisionNow = cellRevision <$> readCell svc lease (tile 0 0 5)
      -- two removals need two, which the limit never holds: refused at admission
      (refusedWith <$> replaceAt svc lease (identity 1) (asked 0 [ReceiptEntry (tile 0 0 5) upper Air, ReceiptEntry (tile 3 0 5) lower Air]))
        >>= (`shouldSatisfy` \case Just (RefusedInvalid why) → "EditTooLarge 2 1" `Text.isInfixOf` why; _ → False)
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
      cells >>= (`shouldBe` [upper, lower])
      revisionNow >>= (`shouldBe` Revision 0)
      -- a pair that changes nothing needs none: it settles unchanged, and replays
      let held = asked 0 [ReceiptEntry (tile 0 0 5) upper upper, ReceiptEntry (tile 3 0 5) lower lower]
      unchanged ← okOf (replaceAt svc lease (identity 2) held) >>= await svc >>= expectSuccess
      unchanged `shouldBe` ReplaceAnswer (identity 2) (ArenaId 0) (Revision 0) False
      (okOf (replaceAt svc lease (identity 2) held) >>= await svc >>= expectSuccess) >>= (`shouldBe` unchanged)
      -- a pair that removes one cell and holds the other needs one; the refused identity is fresh
      one ← okOf (replaceAt svc lease (identity 1) (asked 0 [ReceiptEntry (tile 0 0 5) upper Air, ReceiptEntry (tile 3 0 5) lower lower])) >>= await svc >>= expectSuccess
      one `shouldBe` ReplaceAnswer (identity 1) (ArenaId 0) (Revision 1) True
      -- a pair that changes two materials and no shape needs none either
      stone ← cellValue <$> readCell svc lease (tile 0 0 (-5))
      soil ← mapM (fmap cellValue . readCell svc lease) [tile 6 0 5, tile 9 0 5]
      let swap = asked 1 (zipWith (\at cell → ReceiptEntry at cell stone) [tile 6 0 5, tile 9 0 5] soil)
      swapped ← okOf (replaceAt svc lease (identity 3) swap) >>= await svc >>= expectSuccess
      swapped `shouldBe` ReplaceAnswer (identity 3) (ArenaId 0) (Revision 2) True
      settleChecks svc

  forM_ ["removal", "narrowing", "pair of removals"] $ \kind →
    it ("settles a " <> kind <> " that does not fit beside a pending obligation, keeps serving, and commits it once discovery drains") $ do
      let pairing = kind == "pair of removals"
      -- run once, on the owner's thread, as the first removal commits: what it admits is explicit work waiting, which is granted
      -- before the discovery that would clear that removal's obligation
      onCommit ← newTVarIO (pure () ∷ IO ())
      let probe = Probe $ \case
            PointCommitted {} → join (atomically (swapTVar onCommit (pure ())))
            _ → pure ()
      withServiceUsing defaultConfig {configDiscovery = discoveryOf (if pairing then 2 else 1) 50331648} alwaysAdmitting probe $ \svc → do
        (_, lease) ← openGround svc "main"
        let targets = [tile 3 0 5, tile 6 0 5]
            cells = mapM (fmap cellValue . readCell svc lease) targets
            slightly = either (error . show) id (mkCornerMask 14)
            drain = waitDrain (heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery)
        was ← cells
        low ← case was of
          cell : _ → pure cell
          [] → fail "no target cell"
        second ← newHost True
        let identity = fromMaybe (error "identity") (mkOperationId 1)
            pair revision = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision revision) (zipWith (\at cell → ReceiptEntry at cell Air) targets was))
            endpoint = hostEndpoint svc Nothing second
        atomically $ writeTVar onCommit $ void $ okOf $
          case kind of
            "removal" → removeWith svc endpoint lease (tile 3 0 5) Nothing
            "narrowing" → narrowWith svc endpoint lease (tile 3 0 5) low slightly Nothing
            _ → replaceWith svc endpoint lease identity (pair 1)
        void (removeCell' svc lease (tile 0 0 5))
        waitFor (readTVar (hostSettled second) >>= check . not . null)
        settledOf second >>= (`shouldSatisfy` \case [Failed (AtCapacity CapacityObligations)] → True; _ → False)
        cells >>= (`shouldBe` was)
        (cellRevision <$> readCell svc lease (tile 3 0 5)) >>= (`shouldBe` Revision 1)
        atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
        drain
        case kind of
          "removal" → removeCell' svc lease (tile 3 0 5) >>= (`shouldSatisfy` removeChangedFlag)
          "narrowing" → (okOf (narrowAt svc lease (tile 3 0 5) low slightly Nothing) >>= await svc >>= expectSuccess) >>= (`shouldSatisfy` removeChangedFlag)
          _ → (okOf (replaceAt svc lease identity (pair 1)) >>= await svc >>= expectSuccess) >>= (`shouldSatisfy` replacedChanged)
        settleChecks svc

  it "gives discovery its turn while removals refused for capacity are still queued, so later ones commit" $
    -- a batch large enough that one discovery turn clears a removal's obligation, over a ground whose discovery waits for no chunk, so
    -- that the writer's every internal turn can clear it
    withService defaultConfig {configDiscovery = either (error . show) id (mkDiscoveryLimits (DiscoverySpec 64 100000 100000 1048576 4194304 1 50331648 1024))} $ \svc → do
      (_, lease) ← openFlat svc "main"
      hosts ← forM [0, 3 .. 33] $ \x → do
        host ← newHost False
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile x 0 5) Nothing)
        pure host
      forM_ hosts $ \host → waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- all eligible at once: explicit work waits from here until the last has settled
      atomically (forM_ hosts $ \host → writeTVar (hostEligible host) True)
      forM_ hosts $ \host → waitFor (readTVar (hostSettled host) >>= check . not . null)
      settled ← mapM settledOf hosts
      let committed = [() | [Succeeded (ARemoved _)] ← settled]
          refused = [() | [Failed (AtCapacity CapacityObligations)] ← settled]
      length committed + length refused `shouldBe` length hosts
      -- the first fits an empty queue; another can commit only after discovery has had the writer
      length committed `shouldSatisfy` (> 1)
      settleChecks svc

  it "starts and commits a pair with more command slots than the derived edit bank could hold unclamped" $
    -- 2^33 slots of two cells at 72 bytes each is past the 1 TiB a limit may have
    withService (groundConfigWith (\limits → limits {specQueuedCommands = 2 ^ (33 ∷ Int)})) $ \svc → do
      (_, lease) ← openGround svc "main"
      was ← mapM (fmap cellValue . readCell svc lease) [tile 0 0 5, tile 3 0 5]
      let request = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) (zipWith (\at cell → ReceiptEntry at cell Air) [tile 0 0 5, tile 3 0 5] was))
      done ← okOf (replaceAt svc lease (fromMaybe (error "identity") (mkOperationId 1)) request) >>= await svc >>= expectSuccess
      done `shouldSatisfy` replacedChanged
      settleChecks svc

  it "settles an edit that does not fit the retained-byte limit, changes nothing, and keeps serving" $
    withService defaultConfig {configDiscovery = discoveryOf 65536 (toInteger minimumRetainedBytes)} $ \svc → do
      (_, lease) ← openGround svc "main"
      soil ← cellValue <$> readCell svc lease (tile 0 0 5)
      stone ← cellValue <$> readCell svc lease (tile 0 0 (-5))
      let turn x revision = do
            let identity = fromMaybe (error "identity") (mkOperationId (fromIntegral x + 1))
                at = tile x 0 5
                request = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision revision) [ReceiptEntry at soil stone])
            okOf (replaceAt svc lease identity request) >>= await svc >>= \case
              Right _ → do
                acknowledgeReceipt svc lease identity >>= (`shouldBe` Right Acknowledged)
                if x >= 512 then fail "the retained limit was never reached" else turn (x + 1) (revision + 1)
              Left refused → pure (refused, at, revision)
      (refused, at, revision) ← turn (0 ∷ Integer) 0
      refused `shouldSatisfy` \case Failed (AtCapacity CapacityRetainedBytes) → True; _ → False
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (0, 0))
      kept ← readCell svc lease at
      (cellValue kept, cellRevision kept) `shouldBe` (soil, Revision revision)
      settleChecks svc

  it "counts the table of every arena in the retained bank across opens that fail" $
    withService defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      leases ← forM ["a", "b", "c"] $ \name → okOf (openGeneratedArena svc client name groundSpec) >>= await svc >>= expectSuccess
      -- an open that fails (the name is taken) leaves no table behind
      okOf (openGeneratedArena svc client "a" groundSpec) >>= await svc >>= (`shouldBe` Left (Failed NameInUse))
      fst <$> atomically (inspectRetainedChargesSTM svc) >>= (`shouldBe` fromIntegral (length leases) * receiptTableBytes)
      settleChecks svc

  it "holds a request by its cells' palette indices: the longest material names take no more room, and a material the arena lacks is invalid" $
    withService defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      let longA = replicate maxMaterialIdBytes 'a'
          longB = replicate maxMaterialIdBytes 'b'
          -- the first from level 0 to 9 and the second from 10 to 19, the sky from level 20, and the first below level 0
          ground =
            groundSpec
              { genMaterialName = \case
                  Soil → longB
                  Stone → longA
              , genBelow = BelowBlock Stone
              , genLowest = 0
              , genHighest = 20
              , genSkyLevel = const 20
              , genChunk = \(RegionCoord _ _ z) _ _ → if z == 0 then [SolidStretch 10 Stone FullBlock, SolidStretch 10 Soil FullBlock] else []
              }
          -- the identifiers are built here, independently of the arena's own
          solidOf name = CornerSolid (either (error . show) id (mkMaterialId name)) (either (error . show) id (mkCornerMask 15))
      lease ← okOf (openGeneratedArena svc client "long" ground) >>= await svc >>= expectSuccess
      let retained = fst <$> atomically (inspectRetainedChargesSTM svc)
          asked = requestOf 0 [ReceiptEntry (tileOf (0, 0, 5)) (solidOf longA) Air, holding (0, 0, 15) (solidOf longB)]
      retained >>= (`shouldBe` receiptTableBytes)
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      -- the table was charged whole when the arena was made, and a full slot adds nothing to it
      retained >>= (`shouldBe` receiptTableBytes)
      -- a material the arena does not hold is invalid, asked for or observed, and reserves nothing
      let unheld = solidOf (replicate maxMaterialIdBytes 'z')
      replaceAt svc lease (op 2) (requestOf 1 [ReceiptEntry (tileOf (0, 0, 15)) (solidOf longB) unheld]) <&> refusedWith >>= (\found → case found of Just (RefusedInvalid _) → pure (); other → expectationFailure ("expected RefusedInvalid, got " <> show other))
      replaceAt svc lease (op 2) (requestOf 1 [ReceiptEntry (tileOf (0, 0, 15)) unheld Air]) <&> refusedWith >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      receiptTableBytes `shouldBe` fromIntegral receiptSlots * receiptSlotBytes
      settleChecks svc

  it "keeps no receipt reachable once its arena has closed, though a borrowed snapshot keeps the retiring arena" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      let (held, _) = decomposeTile (tileOf solidAt)
      outcome ← withSnapshot svc lease [held] $ \_ → do
        okOf (releaseLease svc lease)
        -- the arena has closed and its charge is back, while the borrow still keeps the retiring arena's record
        waitDrain (inspectRetainedChargesSTM svc >>= \(use, borrowed) → check (use == sum (map snd borrowed)))
        atomically (inspectRetiringReceiptSlotsSTM svc) >>= (`shouldBe` 0)
      outcome `shouldBe` Right ()
      settleChecks svc

  forM_ [("a changed commit", True), ("an unchanged success", False)] $ \(label, changing) →
    it ("settles against the table as the host's callbacks left it: an acknowledgment made while the host grants another operation stays made, for " <> label) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openGround svc "main"
        solid ← cellNow svc lease solidAt
        replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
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
        handle ← okOf (replaceWith svc endpoint lease (op 2) second)
        awaitReached gate
        atomically (writeTVar armed True)
        disarmGate gate
        openGate gate
        settlement ← waitFor (readTMVar box)
        settlement `shouldBe` Succeeded (AReplaced (answer 2 (if changing then 2 else 1) changing))
        retire svc handle
        -- the acknowledgment was not undone by the commit, and the second operation holds its own slot
        acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right NotRetained)
        slots svc lease >>= (`shouldBe` Just (1, 0))
        settleChecks svc

  it "answers a replay with a settled request its holder takes once, as the original removal's, with the table full" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      let asked = requestOf 0 [removing airAt Air]
      forM_ [1 .. fromIntegral receiptSlots] $ \n → replaced svc lease n asked >>= (`shouldBe` Right (answer n 0 False))
      (endpoint, box) ← arrivalEndpoint
      replayed ← okOf (replaceWith svc endpoint lease (op 3) asked)
      atomically (readTMVar box) >>= (`shouldBe` Succeeded (AReplaced (answer 3 0 False)))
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
        (_, lease) ← openGround svc "main"
        solid ← cellNow svc lease solidAt
        replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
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
        (_, lease) ← openGround svc "main"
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
        handle ← okOf (replaceWith svc endpoint lease (op 1) asked)
        awaitReached gate
        atomically (writeTVar armed True)
        disarmGate gate
        openGate gate
        waitFor (readTVar settled >>= check . not . null)
        -- the lease's release cancelled the request in the grant's own transaction, and nothing was committed after it
        waitDrain (backedAtRestSTM svc >>= check)
        readTVarIO settled >>= (`shouldBe` [Cancelled])
        -- nothing was recreated for the holder to take: the cancelled request is gone, not retired away after the fact
        atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
        inspectDefects svc >>= (`shouldBe` [])
        settleChecks svc

  it "holds a replay until its host is eligible and delivers the original receipt once when it is granted" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      host ← newHost False
      replayed ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) asked)
      -- staged and ready, but not delivered: the host has not granted it, so it is still pending and cancellation wins
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      settledOf host >>= (`shouldBe` [])
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Succeeded (AReplaced firstRemoval)])
      atomically (takeSTM svc replayed) >>= (`shouldBe` Taken)
      settledOf host >>= (`shouldBe` [Succeeded (AReplaced firstRemoval)])
      slots svc lease >>= (`shouldBe` Just (1, 0))
      settleChecks svc

  it "withdraws a replay that was cancelled before its host granted it, and keeps the receipt" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let asked = requestOf 0 [removing solidAt solid]
      replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
      host ← newHost False
      replayed ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) asked)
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
        (_, lease) ← openGround svc "main"
        solid ← cellNow svc lease solidAt
        let asked = requestOf 0 [removing solidAt solid]
        replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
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
        handle ← okOf (replaceWith svc throwing lease (op 1) again)
        awaitOwnerStopped svc
        inspectDefects svc >>= \d → d `shouldSatisfy` \found → case found of ProviderDefect _ : _ → True; _ → False
        -- the callback was made once and failed: the request ended without a second call into the host, and the failed delivery left no
        -- result to take
        readTVarIO settled >>= (`shouldBe` [])
        atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
        inspectInvariants svc >>= (`shouldBe` [])

  -- what the arena decides at admission from its own state settles at admission, whatever the host or the command pool says
  it "delivers a stale receipted request's failure when the submission returns, with its host withholding eligibility and the command pool full" $
    withService (groundConfigWith (\limits → limits {specQueuedCommands = 2})) $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      -- two reads pending behind hosts that are not eligible fill the pool: another request is refused as busy
      holders ← forM [tile 0 0 0, tile 1 0 0] $ \at → do
        host ← newHost False
        void (okOf (cellWith svc (hostEndpoint svc Nothing host) lease at))
        pure host
      cellAt svc lease (tile 2 0 0) <&> refusedWith >>= (\found → case found of Just (RefusedBusy _) → pure (); other → expectationFailure ("the pool is not full: " <> show other))
      host ← newHost False
      handle ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (requestOf 9 [removing solidAt solid]))
      -- delivered already, though the host would never grant it and no command slot was free
      settledOf host >>= (`shouldBe` [Failed StaleView])
      atomically (takeSTM svc handle) >>= (`shouldBe` TakeReleased)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      forM_ holders grant

  it "records a provider defect, and leaves nothing to take, when the callback that settles a stale receipted request throws" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      let throwing = Endpoint {endpointReady = pure (), endpointEligible = pure True, endpointSettle = \_ → throwSTM (ErrorCall "the host's settlement failed"), endpointPrepare = Nothing}
      -- the failure is decided and delivered at admission; the callback throws, which is recorded and never escapes into the submitter
      handle ← okOf (replaceWith svc throwing lease (op 1) (requestOf 9 [removing solidAt solid]))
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
        (_, lease) ← openGround svc "main"
        solid ← cellNow svc lease solidAt
        let asked = requestOf 0 [removing solidAt solid]
            again = if conflicting then requestOf 0 [removing solidAt solid, holding airAt Air] else asked
        replaced svc lease 1 asked >>= (`shouldBe` Right firstRemoval)
        handle ← newTVarIO Nothing
        settled ← newTVarIO []
        let endpoint =
              Endpoint
                { endpointReady = pure ()
                , endpointEligible = readTVar handle >>= maybe (pure False) (\r → (== Just effect) <$> stagedEditEffect svc r)
                , endpointSettle = \s → modifyTVar' settled (s :)
                , endpointPrepare = Nothing
                }
        request ← okOf (replaceWith svc endpoint lease (op 1) again)
        atomically (writeTVar handle (Just request))
        waitFor (readTVar settled >>= check . not . null)
        readTVarIO settled >>= (`shouldBe` [if conflicting then Failed IdentityConflict else Succeeded (AReplaced firstRemoval)])
        retire svc request
        settleChecks svc

  it "tells a host that withholds revision-advancing edits that an overtaken receipted request settles stale, and releases its slot" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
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
      request ← okOf (replaceWith svc endpoint lease (op 1) (requestOf 0 [removing solidAt solid]))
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
    [ ("a removal that changes a cell", \cell → requestOf 1 [removing (0, 0, 6) cell], StagedAdvances, Succeeded (AReplaced (answer 2 2 True)))
    , ("a removal of air", \_ → requestOf 1 [removing airAt Air], StagedUnchanged, Succeeded (AReplaced (answer 2 1 False)))
    ] $ \(label, build, effect, delivered) →
    it ("delivers what the staged-effect query told the host, for " <> label) $
      withService defaultConfig $ \svc → do
        (_, lease) ← openGround svc "main"
        solid ← cellNow svc lease solidAt
        other ← cellNow svc lease (0, 0, 6)
        -- revision 1 after one removal: a request at revision 0 is overtaken, one at revision 1 is current
        replaced svc lease 1 (requestOf 0 [removing solidAt solid]) >>= (`shouldBe` Right firstRemoval)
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
        request ← okOf (replaceWith svc endpoint lease (op 2) (build other))
        atomically (writeTVar handle (Just request))
        waitFor (readTVar settled >>= check . not . null)
        readTVarIO seen >>= (`shouldBe` Just effect)
        readTVarIO settled >>= (`shouldBe` [delivered])
        retire svc request
        settleChecks svc

  it "settles a stale replacement without reaching storage, whether the arena moved past it or its observed cell is not the cell now: a writer that fails pauses nothing" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← openGround svc "main"
      solid ← cellNow svc lease solidAt
      host ← newHost False
      -- admitted at the current revision, staged, and withheld by its host
      overtaken ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (requestOf 0 [removing solidAt solid]))
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      -- another edit overtakes it: its target is still solid, so it would change the cell if the revision were right. It is staged
      -- again as stale and still waits for its host
      void (removeCell' svc lease (tile 0 0 6))
      waitFor (stagedEditEffect svc overtaken >>= check . (== Just StagedStale))
      settledOf host >>= (`shouldBe` [])
      -- the owner's own work for the overtaking edit (the reveal chain with the chunks it loads, reclamation) has drained, so that no
      -- write but one a request below caused can meet the fault
      chainIdle svc lease
      waitDrain (backedQuiescentSTM svc >>= check)
      -- from here the storage writer fails: an edit that reached it would pause the arena and settle with the failure
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      atomically (takeSTM svc overtaken) >>= (`shouldBe` TakeReleased)
      -- current precondition, wrong observed cell: staged stale, and stale when its host grants it
      other ← newHost False
      mismatched ← okOf (replaceWith svc (hostEndpoint svc Nothing other) lease (op 2) (requestOf 1 [removing airAt solid]))
      waitFor (stagedEditEffect svc mismatched >>= check . (== Just StagedStale))
      settledOf other >>= (`shouldBe` [])
      grant other
      waitFor (readTVar (hostSettled other) >>= check . not . null)
      settledOf other >>= (`shouldBe` [Failed StaleView])
      arenaStatus svc lease >>= expectRight >>= \st → statusStorage st `shouldBe` StorageReady
      cellNow svc lease solidAt >>= (`shouldBe` solid)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      void (okOf (replaceAt svc lease (op 9) (requestOf 1 [removing airAt Air])) >>= await svc)
      settleChecks svc

-- | Discovery limits with a pending-obligation and a retained-byte limit of the given figures.
discoveryOf ∷ Integer → Integer → DiscoveryLimits
discoveryOf obligations retained = either (error . show) id (mkDiscoveryLimits (DiscoverySpec 1 100000 100000 1048576 4194304 obligations retained 1024))
