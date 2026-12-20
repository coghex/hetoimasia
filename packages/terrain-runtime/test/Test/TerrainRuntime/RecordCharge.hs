-- | A read's record charge: the service's record of a cell, column, surface, knowledge or regional snapshot read is charged 384 bytes
-- (a column 96 more for each run its answer can hold, "Test.TerrainRuntime.ColumnCharge") in the retained bank from its admission
-- until its answer is settled, whatever it waits for meanwhile (its regions, its host's
-- grant); then nothing for a model read, and 160 beside its footprint for a regional snapshot's record, which keeps only its hold. A
-- read whose 384 the bank cannot fund is refused at the record check, which comes after the command slot's and, for a regional
-- snapshot, before its reservation's, and a refused read holds nothing. A cancellation returns the charge whole: at once, or at the
-- owner's safe point when the owner is computing the read's answer.
--
-- Every state an example inspects is set by a gate, a withheld grant or a cancellation the example makes, and each asserts what the
-- retained bank holds there and that the suite's independent account ("Test.TerrainRuntime.Usage") agrees, never an order or a time.
module Test.TerrainRuntime.RecordCharge (spec) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM_)
import Data.IORef (newIORef)
import Data.Text (Text)
import Data.Word (Word64)
import Hetoimasia.Terrain.Residency (Bank (..), BusyReason (BankFull), Ledger (..), Slot (..), bankLedger, modelHolds, modelJobs, slotInUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Preparation (preparedHost)
import Test.TerrainRuntime.Usage (usageSTM)

-- | The retained bank's charge for a read's record until its answer is settled: 128 bytes and two 128-byte units.
readRecord ∷ Word64
readRecord = 128 + 2 * 128

-- | The record of a settled regional snapshot nobody has taken, which keeps only its hold.
settledRegional ∷ Word64
settledRegional = 160

-- | One read of the model: what it is, how it is asked, and what its record is charged until its answer is settled.
data ModelRead = ModelRead String (Service → Endpoint → ArenaLease → IO (Either Refused Request)) Word64

-- | A cell, a column, a surface and what is known of a cell, over 'groundSpec'. A column of eight levels is charged 96 bytes
-- more for each ("Test.TerrainRuntime.ColumnCharge").
modelReads ∷ [ModelRead]
modelReads =
  [ ModelRead "a cell" (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) readRecord
  , ModelRead "a column" (\svc ep lease → columnWith svc ep lease (column 3 3) (range 0 8)) (readRecord + 8 * 96)
  , ModelRead "a surface" (\svc ep lease → surfaceWith svc ep lease (column 3 3)) readRecord
  , ModelRead "what is known of a cell" (\svc ep lease → knowledgeWith svc ep lease (tile 3 3 0)) readRecord
  ]

hostOf ∷ Bool → String
hostOf preparing = if preparing then "its host preparing the settlement" else "its host settling directly"

-- | A host's endpoint, settling directly or preparing its settlement.
endpointFor ∷ Service → Bool → Host → IO Endpoint
endpointFor svc preparing host = do
  evaluations ← newIORef 0
  runs ← newTVarIO 0
  pure (if preparing then preparedHost svc host evaluations runs else hostEndpoint svc Nothing host)

-- | What the retained bank holds, and what the suite's account finds against the service (nothing when they agree), in one
-- transaction.
charged ∷ Service → IO (Word64, [String])
charged svc = atomically ((,) <$> (fst <$> inspectRetainedChargesSTM svc) <*> usageSTM svc)

-- | Every regional snapshot charged: its regions, its reservation, its footprint once it has settled, and whether it was taken.
regionalCharges ∷ Service → IO [(Int, Word64, Maybe Word64, Bool)]
regionalCharges svc = map (\c → (regionalChargeRegions c, regionalChargeReserved c, regionalChargeFootprint c, regionalChargeTaken c)) <$> atomically (inspectRegionalSTM svc)

-- | The retained bank's row of the service's limits: what admission counts, and what the entities holding it add up to.
retainedRow ∷ Service → IO [(Word64, Word64)]
retainedRow svc = do
  rows ← inspectLimits svc
  pure [(limitRowCounted r, limitRowHeld r) | r ← rows, limitRowName r == "retained bank"]

-- | Every credit a read can hold: the model's command slots, staging bank and holds, the retained bank, and the regional charges.
held ∷ Service → IO (Word64, Word64, Int, Word64, Int)
held svc = atomically $ do
  model ← inspectModelSTM svc
  (retained, _) ← inspectRetainedChargesSTM svc
  regional ← inspectRegionalSTM svc
  pure (slotInUse model CommandSlot, ledgerReserved (bankLedger model StagingBank), length (modelHolds model), retained, length regional)

-- | Wait until the read's answer is staged and its host told, and the owner's backed work is at rest.
staged ∷ Service → Host → IO ()
staged svc host = do
  waitFor (readTVar (hostReady host) >>= check . (>= 1))
  waitDrain (backedAtRestSTM svc >>= check)

-- | The host's one settlement, once it has one.
settlementOf ∷ Host → IO Settlement
settlementOf host = waitFor $ readTVar (hostSettled host) >>= \case
  [] → retry
  s : _ → pure s

-- | Wait until no request and no load job is left (a cancelled load keeps its credits until the owner acknowledges it), and the
-- owner's backed work is at rest.
drained ∷ Service → IO ()
drained svc = waitDrain $ do
  inspectCensusSTM svc >>= check . null . censusRequests
  inspectModelSTM svc >>= check . null . modelJobs
  backedAtRestSTM svc >>= check

isJob, isCaptured, isStep ∷ Point → Bool
isJob = \case PointJob {} → True; _ → False
isCaptured = \case PointCaptured {} → True; _ → False
isStep = \case PointRegionStep {} → True; _ → False

-- | What an arena opened so holds of the retained bank once opened, measured on a service of its own.
openedBase ∷ (Service → Text → IO (Client, ArenaLease)) → IO Word64
openedBase open = withService defaultConfig $ \svc → open svc "main" >> (fst <$> charged svc)

spec ∷ Spec
spec = describe "A read's record charge" $ do
  forM_ [False, True] $ \preparing → do
    forM_ modelReads $ \(ModelRead name submit record) →
      it ("charges " <> show record <> " while it waits for its region and for its grant, and nothing once settled: " <> name <> ", " <> hostOf preparing) $ do
        gate ← newDisarmedGate
        withGatedService defaultConfig alwaysAdmitting isJob gate $ \svc → do
          (_, lease) ← openGround svc "main"
          (base, _) ← charged svc
          host ← newHost False
          endpoint ← endpointFor svc preparing host
          armGate gate
          request ← okOf (submit svc endpoint lease)
          -- admitted and held before its answer is staged: its region's load waits at the gate
          awaitReached gate
          charged svc >>= (`shouldBe` (base + record, []))
          disarmGate gate
          openGate gate
          -- staged, the grant withheld
          staged svc host
          charged svc >>= (`shouldBe` (base + record, []))
          -- settled and not taken: the model charges it, the service nothing
          grant host
          settlementOf host >>= \case
            Succeeded _ → pure ()
            other → expectationFailure ("settled as " <> show other)
          charged svc >>= (`shouldBe` (base, []))
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
          charged svc >>= (`shouldBe` (base, []))
          settleChecks svc

    it ("charges a regional snapshot its reservation and 384 until it settles, then its footprint and 160 until it is taken: " <> hostOf preparing) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting isStep gate $ \svc → do
        (_, lease) ← openGround svc "main"
        (base, _) ← charged svc
        let reservation = generatedRegionSnapshotReservation 1
        host ← newHost False
        endpoint ← endpointFor svc preparing host
        armGate gate
        request ← okOf (regionsWith svc endpoint lease [region 0 0 0])
        -- built, not settled
        awaitReached gate
        charged svc >>= (`shouldBe` (base + reservation + readRecord, []))
        regionalCharges svc >>= (`shouldBe` [(1, reservation, Nothing, False)])
        retainedRow svc >>= (`shouldBe` [(base + reservation + readRecord, base + reservation + readRecord)])
        disarmGate gate
        openGate gate
        -- staged, the grant withheld
        staged svc host
        charged svc >>= (`shouldBe` (base + reservation + readRecord, []))
        -- settled and not taken: its footprint and the record that keeps its hold
        grant host
        borrow ← settlementOf host >>= \case
          Succeeded (ARegions borrow) → pure borrow
          other → expectationFailure ("settled as " <> show other) >> fail "unreachable"
        -- released on every exit, or the service could never close
        flip finally (releaseRegionBorrow svc borrow) $ do
          let footprint = regionSnapshotFootprint (regionBorrowSnapshot borrow)
          charged svc >>= (`shouldBe` (base + footprint + settledRegional, []))
          -- taken, the footprint is its holder's until it is released
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
          regionalCharges svc >>= (`shouldBe` [(1, reservation, Just footprint, True)])
          charged svc >>= (`shouldBe` (base + footprint, []))
        charged svc >>= (`shouldBe` (base, []))
        settleChecks svc

  it "refuses a cell read at the record check with 383 bytes free, holding nothing of it, and admits it with 384" $ do
    base ← openedBase openGround
    let free bytes = defaultConfig {configRetainedBytes = base + bytes}
    withService (free (readRecord - 1)) $ \svc → do
      (_, lease) ← openGround svc "main"
      atStart ← held svc
      refused ← cellAt svc lease (tile 3 3 0)
      refusedWith refused `shouldBe` Just (RefusedBusy (BusyModel (BankFull StagingBank (base + readRecord - 1) base readRecord)))
      held svc >>= (`shouldBe` atStart)
      charged svc >>= (`shouldBe` (base, []))
      settleChecks svc
    withService (free readRecord) $ \svc → do
      (_, lease) ← openGround svc "main"
      _ ← readCell svc lease (tile 3 3 0)
      charged svc >>= (`shouldBe` (base, []))
      settleChecks svc

  it "refuses a regional snapshot of one region at the record check with 383 bytes free, for its reservation with its reservation and 383 free, and admits it with its reservation and 384, a refusal holding nothing" $ do
    base ← openedBase openGround
    let reservation = generatedRegionSnapshotReservation 1
        free bytes = defaultConfig {configRetainedBytes = base + bytes}
        refusedAt bytes = withService (free bytes) $ \svc → do
          (_, lease) ← openGround svc "main"
          atStart ← held svc
          refused ← requestRegionSnapshot svc lease [region 0 0 0]
          held svc >>= (`shouldBe` atStart)
          charged svc >>= (`shouldBe` (base, []))
          settleChecks svc
          pure (refusedWith refused)
    -- the record check comes first: the bank cannot fund the record alone
    refusedAt (readRecord - 1) `shouldReturn` Just (RefusedBusy (BusyModel (BankFull StagingBank (base + readRecord - 1) base readRecord)))
    -- the record fits; its reservation beside it does not
    refusedAt (reservation + readRecord - 1) `shouldReturn` Just (RefusedBusy BusyRetained)
    withService (free (reservation + readRecord)) $ \svc → do
      (_, lease) ← openGround svc "main"
      borrow ← okOf (requestRegionSnapshot svc lease [region 0 0 0]) >>= await svc >>= expectSuccess
      releaseRegionBorrow svc borrow
      charged svc >>= (`shouldBe` (base, []))
      settleChecks svc

  -- a column's cancellation, waiting for its regions and staged, is "Test.TerrainRuntime.ColumnCharge"'s, and the staged cancellation of
  -- the others and of a regional snapshot "Test.TerrainRuntime.StagedReads"'s
  forM_ [(name, submit) | ModelRead name submit _ ← modelReads, name /= "a column"] $ \(name, submit) →
    it ("returns every byte when it is cancelled while it waits for its region: " <> name) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting isJob gate $ \svc → do
        (_, lease) ← openGround svc "main"
        atStart ← held svc
        host ← newHost False
        armGate gate
        request ← okOf (submit svc (hostEndpoint svc Nothing host) lease)
        awaitReached gate
        cancel svc request >>= (`shouldBe` CancelWon)
        disarmGate gate
        openGate gate
        drained svc
        settledOf host >>= (`shouldBe` [Cancelled])
        held svc >>= (`shouldBe` atStart)
        atomically (usageSTM svc) >>= (`shouldBe` [])
        settleChecks svc

  it "keeps a cell read cancelled while the owner computes its answer charged 384 until the owner's safe point, then returns it once" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting isCaptured gate $ \svc → do
      (_, lease) ← openGround svc "main"
      atStart ← held svc
      (base, _) ← charged svc
      host ← newHost True
      armGate gate
      request ← okOf (cellWith svc (hostEndpoint svc Nothing host) lease (tile 3 3 0))
      -- the owner is computing its answer, held at the gate
      awaitReached gate
      cancel svc request >>= (`shouldBe` CancelWon)
      -- the cancellation is decided; the owner still holds the read, and the bank its 384
      charged svc >>= (`shouldBe` (base + readRecord, []))
      inspectInvariants svc >>= (`shouldBe` [])
      disarmGate gate
      openGate gate
      drained svc
      settledOf host >>= (`shouldBe` [Cancelled])
      charged svc >>= (`shouldBe` (base, []))
      held svc >>= (`shouldBe` atStart)
      settleChecks svc
