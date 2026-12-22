-- | A column read's charge: the service's record of a column read is charged 384 bytes and 96 for each level its range asks for,
-- at most the returned-run limit (a limit below zero counting as zero), in the retained bank from its admission until its answer is
-- settled. The charge is the same while the read waits for its regions, while its answer is staged and its host withholds the grant,
-- and while a stale answer is read again, so nothing is asked of the bank after admission. A column whose charge the bank cannot fund
-- is refused at the record check with the whole charge named, and holds nothing; a range past the range limit is refused before
-- anything is charged. A cancellation and a failure after admission return the charge whole: at once, or at the owner's safe point
-- when the owner is computing the read's answer.
--
-- Every state an example inspects is set by a gate, a withheld grant or a cancellation the example makes, and each asserts what the
-- retained bank holds there and that the suite's independent account ("Test.TerrainRuntime.Usage") agrees, never an order or a time.
module Test.TerrainRuntime.ColumnCharge (spec) where

import Control.Concurrent.STM
import Control.Monad (forM_)
import Data.IORef (newIORef)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column, ZRange, zRangeLevels)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Query (QueryError (..), QueryLimits (..), defaultQueryLimits)
import Hetoimasia.Terrain.Residency (Bank (..), BusyReason (BankFull), Ledger (..), Slot (..), bankLedger, modelHolds, modelJobs, slotInUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.ExactCells (fundedOnly, permitting)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Preparation (preparedHost)
import Test.TerrainRuntime.Usage (usageSTM)

-- | A column read's charge under these query limits: 384 bytes, and 96 for each level its range asks for, at most the returned-run
-- limit, a limit below zero counting as zero.
chargeOf ∷ QueryLimits → ZRange → Word64
chargeOf limits asked = 384 + 96 * fromInteger (min (zRangeLevels asked) (max 0 (toInteger (limitReturnedRuns limits))))

-- | The charge under the default limits, a returned-run limit of 1,024.
charge ∷ ZRange → Word64
charge = chargeOf defaultQueryLimits

-- | The column every example reads over 'groundSpec': stone below level -3, soil up to level 40 and air above.
ground ∷ Column
ground = column 5 5

-- | Levels of 'ground' from -8: three runs (stone, soil, air) for any count of levels past 48.
from ∷ Integer → ZRange
from levels = range (-8) (levels - 8)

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

-- | Every credit a read can hold: the model's command slots, staging bank and holds, the retained bank, and the regional charges.
held ∷ Service → IO (Word64, Word64, Int, Word64, Int)
held svc = atomically $ do
  model ← inspectModelSTM svc
  (retained, _) ← inspectRetainedChargesSTM svc
  regional ← inspectRegionalSTM svc
  pure (slotInUse model CommandSlot, ledgerReserved (bankLedger model StagingBank), length (modelHolds model), retained, length regional)

-- | Wait until the read's answer has been staged and its host told this many times, and the owner's backed work is at rest.
stagedTimes ∷ Int → Service → Host → IO ()
stagedTimes n svc host = do
  waitFor (readTVar (hostReady host) >>= check . (>= n))
  waitDrain (backedAtRestSTM svc >>= check)

staged ∷ Service → Host → IO ()
staged = stagedTimes 1

-- | The host's one settlement, once it has one.
settlementOf ∷ Host → IO Settlement
settlementOf host = waitFor $ readTVar (hostSettled host) >>= \case
  [] → retry
  s : _ → pure s

-- | A column answer's revision and runs, from a host's settlement.
columnOf ∷ Settlement → IO ColumnAnswer
columnOf = \case
  Succeeded (AColumn answer) → pure answer
  other → expectationFailure ("settled as " <> show other) >> fail "unreachable"

-- | Wait until no request and no load job is left (a cancelled load keeps its credits until the owner acknowledges it), and the
-- owner's backed work is at rest.
drained ∷ Service → IO ()
drained svc = waitDrain $ do
  inspectCensusSTM svc >>= check . null . censusRequests
  inspectModelSTM svc >>= check . null . modelJobs
  backedAtRestSTM svc >>= check

isJob, isCaptured ∷ Point → Bool
isJob = \case PointJob {} → True; _ → False
isCaptured = \case PointCaptured {} → True; _ → False

-- | What an arena over 'groundSpec' holds of the retained bank once opened, measured on a service of its own.
openedBase ∷ IO Word64
openedBase = withService defaultConfig $ \svc → openGround svc "main" >> (fst <$> charged svc)

-- | Stone from level 0 to 64 with air at every even level of column (0, 0): a range of 17 levels from 0 answers 17 runs.
striped ∷ GeneratorSpec Ground
striped =
  groundSpec
    { genLowest = 0
    , genHighest = 64
    , genSkyLevel = const 64
    , genChunk = \(RegionCoord rx ry rz) lx ly →
        if rz < 0 || rz > 1
          then [SolidStretch 32 Stone FullBlock | rz < 0]
          else if (rx, ry, lx, ly) == (0, 0, 0, 0) then concat (replicate 16 [AirStretch 1, SolidStretch 1 Stone FullBlock]) else [SolidStretch 32 Stone FullBlock]
    }

-- | A gated column read of a fresh arena over this ground under these limits: admitted, its first load held at the gate, and the
-- bank's charge for it there; then the gate opened and its settlement awaited, and taken. The bank holds what it held before once it
-- settles.
gatedColumn ∷ Config → Bool → GeneratorSpec Ground → Column → ZRange → (Word64 → Expectation) → (Settlement → Expectation) → IO ()
gatedColumn config preparing source at asked whileHeld settled = do
  gate ← newDisarmedGate
  withGatedService config alwaysAdmitting isJob gate $ \svc → do
    client ← okOf (registerClient svc)
    lease ← okOf (openGeneratedArena svc client "main" source) >>= await svc >>= expectSuccess
    (base, _) ← charged svc
    host ← newHost True
    endpoint ← endpointFor svc preparing host
    armGate gate
    request ← okOf (columnWith svc endpoint lease at asked)
    awaitReached gate
    (now, disagreed) ← charged svc
    disagreed `shouldBe` []
    whileHeld (now - base)
    disarmGate gate
    openGate gate
    settlement ← settlementOf host
    settled settlement
    -- settled: the service charges nothing for it, before anything is taken
    charged svc >>= (`shouldBe` (base, []))
    -- a success waits to be taken; a failure has already left the table
    atomically (takeSTM svc request) >>= (`shouldBe` case settlement of Succeeded _ → Taken; _ → TakeReleased)
    drained svc
    charged svc >>= (`shouldBe` (base, []))
    settleChecks svc

spec ∷ Spec
spec = describe "A column read's charge" $ do
  forM_ [False, True] $ \preparing → do
    forM_ [("one level", range 0 1, 480), ("64 levels", from 64, 6528), ("8,192 levels over ground that answers three runs", from 8192, 98688)] $ \(name, asked, expected) →
      it ("charges " <> show expected <> " from admission, the same staged with its grant withheld, and nothing once settled: a column of " <> name <> ", " <> hostOf preparing) $ do
        charge asked `shouldBe` expected
        gate ← newDisarmedGate
        withGatedService defaultConfig alwaysAdmitting isJob gate $ \svc → do
          (_, lease) ← openGround svc "main"
          (base, _) ← charged svc
          host ← newHost False
          endpoint ← endpointFor svc preparing host
          armGate gate
          request ← okOf (columnWith svc endpoint lease ground asked)
          -- admitted and held before its answer is staged: a load of its regions waits at the gate
          awaitReached gate
          charged svc >>= (`shouldBe` (base + expected, []))
          disarmGate gate
          openGate gate
          -- staged, the grant withheld
          staged svc host
          charged svc >>= (`shouldBe` (base + expected, []))
          -- settled and not taken: the model charges it, the service nothing
          grant host
          answer ← settlementOf host >>= columnOf
          length (columnAnswerRuns answer) `shouldBe` (if zRangeLevels asked == 1 then 1 else 3)
          charged svc >>= (`shouldBe` (base, []))
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
          charged svc >>= (`shouldBe` (base, []))
          settleChecks svc

    it ("charges a column of 64 levels 1,920 from admission with a returned-run limit of 16, and fails one whose answer would hold 17 runs TooManyRuns 16, giving its charge back: " <> hostOf preparing) $ do
      let limits = defaultQueryLimits {limitReturnedRuns = 16}
          config = defaultConfig {configQueryLimits = limits}
      chargeOf limits (from 64) `shouldBe` 1920
      gatedColumn config preparing groundSpec ground (from 64) (`shouldBe` 1920) (\s → () <$ columnOf s)
      gatedColumn config preparing striped (column 0 0) (range 0 17) (`shouldBe` 1920) (`shouldBe` Failed (TooLarge (TooManyRuns 16)))

    it ("charges a column 384 from admission with a returned-run limit below zero, and fails it TooManyRuns 0, giving its charge back: " <> hostOf preparing) $ do
      let config = defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = -1}}
      -- from a stated level: one that started below the lowest would settle at admission and load nothing
      gatedColumn config preparing groundSpec ground (range 0 64) (`shouldBe` 384) (`shouldBe` Failed (TooLarge (TooManyRuns 0)))

    it ("keeps a stale column's charge while it is read again, and delivers it at the new revision: " <> hostOf preparing) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting isCaptured gate $ \svc → do
        (_, lease) ← openGround svc "main"
        (base, _) ← charged svc
        let asked = from 64
        host ← newHost False
        endpoint ← endpointFor svc preparing host
        request ← okOf (columnWith svc endpoint lease ground asked)
        staged svc host
        charged svc >>= (`shouldBe` (base + charge asked, []))
        -- the next computation of its answer is held at the gate, whenever the owner makes it
        armGate gate
        -- a removal inside its soil run commits before the grant: the staged answer is stale
        removed ← removeCell' svc lease (tile 5 5 10)
        charged svc >>= (`shouldBe` (base + charge asked, []))
        grant host
        -- read again, held while the owner computes its answer at the new revision
        awaitReached gate
        charged svc >>= (`shouldBe` (base + charge asked, []))
        disarmGate gate
        openGate gate
        answer ← settlementOf host >>= columnOf
        (columnRevision answer, length (columnAnswerRuns answer)) `shouldBe` (removeRevision removed, 5)
        atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        drained svc
        charged svc >>= (`shouldBe` (base, []))
        settleChecks svc

    it ("delivers two stale columns staged in a bank left room for one removal's record, with no cancellation and nothing else freed: " <> hostOf preparing) $ do
      base ← openedBase
      let asked = from 64
          removalRecord = 160
          config = defaultConfig {configRetainedBytes = base + 2 * charge asked + removalRecord}
      withService config $ \svc → do
        (_, lease) ← openGround svc "main"
        older ← newHost False
        olderEndpoint ← endpointFor svc preparing older
        olderRequest ← okOf (columnWith svc olderEndpoint lease ground asked)
        staged svc older
        younger ← newHost False
        youngerEndpoint ← endpointFor svc preparing younger
        youngerRequest ← okOf (columnWith svc youngerEndpoint lease ground asked)
        staged svc younger
        -- the bank has room for one removal's record and no more
        inspectSnapshotBytes svc >>= (`shouldBe` (base + 2 * charge asked, base + 2 * charge asked + removalRecord))
        -- the removal commits and settles, and its result is not taken: its record keeps the last of the bank
        remover ← newHost True
        removal ← okOf (removeWith svc (hostEndpoint svc Nothing remover) lease (tile 5 5 10) Nothing)
        removed ← settlementOf remover >>= \case
          Succeeded (ARemoved a) → pure a
          other → expectationFailure ("the removal settled as " <> show other) >> fail "unreachable"
        -- both answers are stale: both columns are read again and staged at the new revision in the full bank, their grants still
        -- withheld, and the bank stays full
        forM_ [older, younger] (stagedTimes 2 svc)
        charged svc >>= (`shouldBe` (base + 2 * charge asked + removalRecord, []))
        inspectSnapshotBytes svc >>= (`shouldBe` (base + 2 * charge asked + removalRecord, base + 2 * charge asked + removalRecord))
        -- both hosts grant
        grant older
        grant younger
        forM_ [(older, olderRequest), (younger, youngerRequest)] $ \(host, request) → do
          answer ← settlementOf host >>= columnOf
          (columnRevision answer, length (columnAnswerRuns answer)) `shouldBe` (removeRevision removed, 5)
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        atomically (takeSTM svc removal) >>= (`shouldBe` Taken)
        drained svc
        charged svc >>= (`shouldBe` (base, []))
        settleChecks svc

    it ("keeps two staged columns' reservations, refusing a third until one is settled: " <> hostOf preparing) $ do
      base ← openedBase
      let asked = from 1024
          whole = charge asked
      whole `shouldBe` 98688
      withService (defaultConfig {configRetainedBytes = base + 2 * whole}) $ \svc → do
        (_, lease) ← openGround svc "main"
        readers ← mapM (const (newHost False)) [1 ∷ Int, 2]
        staged' ← mapM (\host → do
          endpoint ← endpointFor svc preparing host
          request ← okOf (columnWith svc endpoint lease ground asked)
          staged svc host
          pure (host, request)) readers
        charged svc >>= (`shouldBe` (base + 2 * whole, []))
        third ← newHost False
        thirdEndpoint ← endpointFor svc preparing third
        refused ← columnWith svc thirdEndpoint lease ground asked
        refusedWith refused `shouldBe` Just (RefusedBusy (BusyModel (BankFull StagingBank (base + 2 * whole) (base + 2 * whole) whole)))
        charged svc >>= (`shouldBe` (base + 2 * whole, []))
        -- one settled: its charge is the model's now, and the service's room is a column's again
        let settle (host, request) = do
              grant host
              _ ← settlementOf host >>= columnOf
              atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        forM_ (take 1 staged') $ \(host, _) → grant host >> settlementOf host >>= columnOf
        thirdRequest ← okOf (columnWith svc thirdEndpoint lease ground asked)
        staged svc third
        forM_ (drop 1 staged' <> [(third, thirdRequest)]) settle
        forM_ (take 1 staged') $ \(_, request) → atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        drained svc
        charged svc >>= (`shouldBe` (base, []))
        settleChecks svc

    it ("returns every byte when a column is cancelled while it waits for its regions: " <> hostOf preparing) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting isJob gate $ \svc → do
        (_, lease) ← openGround svc "main"
        atStart ← held svc
        host ← newHost False
        endpoint ← endpointFor svc preparing host
        armGate gate
        request ← okOf (columnWith svc endpoint lease ground (from 64))
        awaitReached gate
        cancel svc request >>= (`shouldBe` CancelWon)
        inspectInvariants svc >>= (`shouldBe` [])
        disarmGate gate
        openGate gate
        drained svc
        settledOf host >>= (`shouldBe` [Cancelled])
        held svc >>= (`shouldBe` atStart)
        atomically (usageSTM svc) >>= (`shouldBe` [])
        settleChecks svc

    it ("returns every byte when a column is cancelled while its answer is staged, the grant withheld: " <> hostOf preparing) $
      withService defaultConfig $ \svc → do
        (_, lease) ← openGround svc "main"
        atStart ← held svc
        host ← newHost False
        endpoint ← endpointFor svc preparing host
        request ← okOf (columnWith svc endpoint lease ground (from 64))
        staged svc host
        cancel svc request >>= (`shouldBe` CancelWon)
        drained svc
        settledOf host >>= (`shouldBe` [Cancelled])
        held svc >>= (`shouldBe` atStart)
        atomically (usageSTM svc) >>= (`shouldBe` [])
        settleChecks svc

    it ("keeps a column cancelled while the owner computes its answer charged until the owner's safe point, then returns it once: " <> hostOf preparing) $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting isCaptured gate $ \svc → do
        (_, lease) ← openGround svc "main"
        atStart ← held svc
        (base, _) ← charged svc
        let asked = from 64
        host ← newHost True
        endpoint ← endpointFor svc preparing host
        armGate gate
        request ← okOf (columnWith svc endpoint lease ground asked)
        -- the owner is computing its answer, held at the gate
        awaitReached gate
        cancel svc request >>= (`shouldBe` CancelWon)
        -- the cancellation is decided; the owner still holds the read, and the bank its whole charge
        charged svc >>= (`shouldBe` (base + charge asked, []))
        inspectInvariants svc >>= (`shouldBe` [])
        disarmGate gate
        openGate gate
        drained svc
        settledOf host >>= (`shouldBe` [Cancelled])
        charged svc >>= (`shouldBe` (base, []))
        held svc >>= (`shouldBe` atStart)
        settleChecks svc

  forM_ [False, True] $ \preparing →
    it ("charges 120 bytes a run in an arena whose cells may hold exact corner contents, through a retry and to its settlement or cancellation, and 96 in an ordinary arena of the same service: " <> hostOf preparing) $
      withServicePort quiet defaultConfig alwaysAdmitting noProbe (permitting (== "main")) $ \svc → do
        (_, holding) ← openGround svc "main"
        (_, plain) ← openGround svc "plain"
        (base, _) ← charged svc
        let asked = from 64
        forM_ [(holding, 384 + 120 * 64), (plain, charge asked)] $ \(lease, whole) → do
          host ← newHost False
          endpoint ← endpointFor svc preparing host
          request ← okOf (columnWith svc endpoint lease ground asked)
          staged svc host
          charged svc >>= (`shouldBe` (base + whole, []))
          -- the content moves on: the answer is stale, and the read is staged again within the charge it has
          removed ← okOf (removeAt svc lease (tile 5 5 10) Nothing) >>= await svc >>= expectSuccess
          stagedTimes 2 svc host
          charged svc >>= (`shouldBe` (base + whole, []))
          grant host
          answer ← settlementOf host >>= columnOf
          columnRevision answer `shouldBe` removeRevision removed
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
          drained svc
          charged svc >>= (`shouldBe` (base, []))
          cancelledHost ← newHost False
          cancelledEndpoint ← endpointFor svc preparing cancelledHost
          again ← okOf (columnWith svc cancelledEndpoint lease ground asked)
          staged svc cancelledHost
          charged svc >>= (`shouldBe` (base + whole, []))
          cancel svc again >>= (`shouldBe` CancelWon)
          drained svc
          charged svc >>= (`shouldBe` (base, []))
        settleChecks svc

  it "refuses to open an arena whose cells may hold exact corner contents where the service sets nothing aside for them, holding nothing of it" $
    withServicePort quiet defaultConfig alwaysAdmitting noProbe (fundedOnly False) $ \svc → do
      client ← okOf (registerClient svc)
      atStart ← held svc
      refused ← openGeneratedArena svc client "main" groundSpec
      refusedWith refused `shouldBe` Just (RefusedInvalid "the service sets nothing aside for exact corner contents")
      held svc >>= (`shouldBe` atStart)
      settleChecks svc

  it "refuses a range past the range limit before admission, charging nothing" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      atStart ← held svc
      refused ← columnAt svc lease ground (range 0 8193)
      refusedWith refused `shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False
      held svc >>= (`shouldBe` atStart)
      atomically (usageSTM svc) >>= (`shouldBe` [])
      settleChecks svc

  it "refuses a column at the record check one byte short of its whole charge, holding nothing of it, and admits it with that byte" $ do
    base ← openedBase
    let asked = from 64
        free bytes = defaultConfig {configRetainedBytes = base + bytes}
    withService (free (charge asked - 1)) $ \svc → do
      (_, lease) ← openGround svc "main"
      atStart ← held svc
      refused ← columnAt svc lease ground asked
      refusedWith refused `shouldBe` Just (RefusedBusy (BusyModel (BankFull StagingBank (base + charge asked - 1) base (charge asked))))
      held svc >>= (`shouldBe` atStart)
      charged svc >>= (`shouldBe` (base, []))
      settleChecks svc
    withService (free (charge asked)) $ \svc → do
      (_, lease) ← openGround svc "main"
      answer ← okOf (columnAt svc lease ground asked) >>= await svc >>= expectSuccess
      length (columnAnswerRuns answer) `shouldBe` 3
      charged svc >>= (`shouldBe` (base, []))
      settleChecks svc
