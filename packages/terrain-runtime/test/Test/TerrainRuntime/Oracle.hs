-- | The independent accounting oracle, and the controls that prove it can fail.
--
-- The owner thread keeps a read-only record of the work it runs (each load job with its
-- reservation, scratch and slot, the preparation, each handoff duplicate), written where
-- that work starts and ends. The oracle ("Test.TerrainRuntime.Usage") compares that
-- record and the service's own data with the model's charges under the owner's rule:
-- never under-charged. These examples
--
-- * pin what the record says, in literal amounts worked out by hand from the data the
--   work holds (not from the model, and not from the cost functions the model uses);
-- * hold the owner at the point where each kind of work runs, and show the honest model
--   passes the comparison there; and
-- * damage the model's side the way a faulty accounting would (a job charged 1 byte
--   instead of 404, a scratch of 1 instead of 1200, a handoff duplicate zeroed, a job
--   forgotten early, a preparation's record or growth dropped) and require the
--   comparison to fail, naming what is under-charged.
--
-- The record is read by no production decision; reading it changes nothing.
module Test.TerrainRuntime.Oracle (spec) where

import Control.Concurrent.STM (atomically, check, readTVar)
import Control.Exception (finally)
import Control.Monad (forM_, void)
import Data.IORef (atomicModifyIORef', newIORef, writeIORef)
import Data.List (isInfixOf, sort)
import Data.Maybe (isNothing)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (TileCoord, decomposeTile, mkLocalCoord)
import Hetoimasia.Terrain.Generated (maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.ExactCells (accepting, openAccepting)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Usage

-- | The model and the service's census, in one look.
snap ∷ Service → IO (Model, Census)
snap svc = atomically ((,) <$> inspectModelSTM svc <*> inspectCensusSTM svc)

-- | The same, as plain data.
look ∷ Service → IO (Model, Held, Charged)
look svc =
  atomically $ do
    census <- inspectCensusSTM svc
    m <- inspectModelSTM svc
    retained <- inspectRetainedChargesSTM svc
    pure (m, heldOf census, withRetained retained (chargedOf m))

-- | A ledger with some of its reserved or occupied bytes taken away.
lessReserved, lessOccupied ∷ Word64 → Ledger → Ledger
lessReserved n l = l {ledgerReserved = ledgerReserved l - min n (ledgerReserved l)}
lessOccupied n l = l {ledgerOccupied = ledgerOccupied l - min n (ledgerOccupied l)}

-- | A model that charges the jobs the predicate selects no more than the given resident
-- reservation and scratch, however much they should be charged: the ledgers fall by what
-- was taken away, as they would in a faulty accounting.
chargingJobsWhere ∷ (ChargedJob → Bool) → Word64 → Word64 → Charged → Charged
chargingJobsWhere selects resident scratch c =
  c
    { cJobs = [if selects j then j {cjResident = min resident (cjResident j), cjScratch = min scratch (cjScratch j)} else j | j ← cJobs c]
    , cResident = lessReserved (sum [cjResident j - min resident (cjResident j) | j ← cJobs c, selects j]) (cResident c)
    , cStaging = lessReserved (sum [cjScratch j - min scratch (cjScratch j) | j ← cJobs c, selects j]) (cStaging c)
    }

-- | Every job charged no more than the given amounts.
chargingJobs ∷ Word64 → Word64 → Charged → Charged
chargingJobs = chargingJobsWhere (const True)

-- | The default limits with one load-job slot.
oneLoadSpec ∷ LimitsSpec
oneLoadSpec =
  LimitsSpec
    { specResidentBytes = 256 * mib
    , specEditBytes = 64 * mib
    , specStagingBytes = 128 * mib
    , specLoadJobs = 1
    , specQueuedCommands = 256
    , specPinsPerView = 2
    , specAgingQuanta = 8
    , specQueryRegions = 257
    , specExtentX = 16
    , specExtentY = 16
    , specExtentZ = 32
    , specHoldRegions = 256
    , specCameraRegions = 16384
    , specChunkBytes = toInteger maxPackedChunkBytes
    }
  where
    mib = 1024 * 1024

-- | A cell below the fixture ground's lowest stated level. Its load and its removal ask for no chunk: they are charged no chunk
-- figure and wait for no generation worker, so the amounts the examples pin are those of the cell alone.
deep ∷ Integer → TileCoord
deep x = tile x 1 (-63)

-- | Wait until the work the arenas' reveal chains go on with after a load or an edit has run out, the loads it asks for included.
chainEnded ∷ Service → IO ()
chainEnded svc = waitDrain (backedQuiescentSTM svc >>= check >> inspectModelSTM svc >>= check . null . modelJobs)

mentions ∷ String → [String] → Bool
mentions needle = any (needle `isInfixOf`)

spec ∷ Spec
spec = describe "The accounting oracle and its controls" $ do
  -- A load job: a one-cell read in a fresh region. Its coverage is one column and one
  -- segment. The model grants it 404 bytes of resident (48 for the column index, 32 of segment
  -- metadata and the 68 of payload a segment can need, and the 256 the region's metadata
  -- costs) and 1200 of scratch (a 256-byte frame, four bytes for each cell it decodes (the whole 32-cell segment the cell can merge into: 128), and the replacement runs
  -- a load reads of its one column over the region's 32 levels: at most 32 runs of 24 bytes and
  -- a 48-byte entry, 816). The record holds that grant and,
  -- separately, the least the coverage can hold, worked out from the data layer's sizes: 82
  -- (48 + 32 + the two payload bytes of a uniform segment) and 1200.
  describe "a running load job" $ do
    let atJob act = do
          gate <- newDisarmedGate
          withGatedService defaultConfig alwaysAdmitting (\p → case p of PointJob {} → True; _ → False) gate $ \svc → (\a → a `finally` openGate gate) $ do
            client <- okOf (registerClient svc)
            lease <- okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
            armGate gate
            host <- newHost True
            _ <- okOf (cellWith svc (hostEndpoint svc Nothing host) lease (deep 1))
            awaitReached gate
            void (act svc)
            openGate gate
            void (waitFor (settledSTM host))
    it "is recorded from the coverage it loads, and the honest model passes" $
      atJob $ \svc → do
        (model, held, charged) <- look svc
        -- The record: the job as granted (404 and 1200, the figures the reviewer's control reduced)
        -- and the least its coverage can hold from the data layer's sizes (one column index entry,
        -- 48, and one uniform segment, 32 of metadata and 2 of payload, 82; the scratch, 1200).
        [(hjGrantedResident j, hjGrantedScratch j, hjResident j, hjScratch j, hjSlots j) | j ← heldJobs held] `shouldBe` [(404, 1200, 82, 1200, 1)]
        [(cjResident j, cjScratch j) | j ← cJobs charged] `shouldBe` [(404, 1200)]
        disagreements held charged `shouldBe` []
        slotInUse model LoadJobSlot `shouldBe` 1
    it "fails the comparison when the model reserves 1 byte of resident and 1 of scratch instead of 404 and 1200" $
      atJob $ \svc → do
        (_, held, charged) <- look svc
        let found = disagreements held (chargingJobs 1 1 charged)
        mentions "resident reservation" found `shouldBe` True
        mentions "scratch" found `shouldBe` True
        mentions "resident bank reserved" found `shouldBe` True
        mentions "staging bank reserved" found `shouldBe` True
    it "fails the comparison for a reserve one byte short, and for a scratch one byte short" $
      atJob $ \svc → do
        (_, held, charged) <- look svc
        -- as granted: 404 and 1200, so a charge one byte short of either is under-charged
        mentions "resident reservation" (disagreements held (chargingJobs 403 1200 charged)) `shouldBe` True
        mentions "scratch" (disagreements held (chargingJobs 404 1199 charged)) `shouldBe` True
        disagreements held (chargingJobs 404 1200 charged) `shouldBe` []
    it "fails the comparison when the model forgot the job early (acknowledged it while it runs)" $
      atJob $ \svc → do
        (model, census) <- snap svc
        case [jobId j | j ← modelJobs model, jobPhase j == JobRunningPhase] of
          jid : _ → do
            usageDisagreements census model `shouldBe` []
            let forgotten = fst (step model (JobFailed jid))
            mentions "holds no such job" (usageDisagreements census forgotten) `shouldBe` True
          [] → expectationFailure "the owner is at a job but the model holds none running"
    it "ends the record with the job's report" $ do
      gate <- newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\p → case p of PointJob {} → True; _ → False) gate $ \svc → (\a → a `finally` openGate gate) $ do
        client <- okOf (registerClient svc)
        lease <- okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
        armGate gate
        _ <- okOf (cellAt svc lease (deep 1))
        awaitReached gate
        (length . runningJobs . censusRunning <$> atomically (inspectCensusSTM svc)) `shouldReturn` 1
        openGate gate
        waitDrain (inspectCensusSTM svc >>= \census → check (null (runningJobs (censusRunning census))))
        usageOf svc `shouldReturn` []

  -- (the baseline's 'a handoff duplicate': after a removal commits the owner used to copy the
  -- region's retained changes, 64 bytes, to transfer them. A backed commit retains nothing and
  -- confirms its zero-byte handoff in its decision, so the property the oracle now holds is that no
  -- duplicate exists, and its control is a model that charges one.)
  describe "no handoff duplicate" $ do
    let afterCommit act = withService defaultConfig $ \svc → do
          (_, lease) <- openGround svc "main"
          _ <- readCell svc lease (tile 1 1 1)
          _ <- removeCell' svc lease (tile 1 1 1)
          void (act svc)
          usageOf svc `shouldReturn` []
    it "is held after a committed removal, and the honest model charges none" $
      afterCommit $ \svc → do
        (_, held, charged) <- look svc
        [d | r ← cRegions charged, Just d ← [crDuplicate r]] `shouldBe` []
        disagreements held charged `shouldBe` []
    it "fails the comparison when the model charges a 64-byte duplicate the owner never holds" $
      afterCommit $ \svc → do
        (_, held, charged) <- look svc
        let duplicated =
              charged
                { cRegions = [r {crDuplicate = Just 64} | r ← cRegions charged]
                , cStaging = (cStaging charged) {ledgerOccupied = ledgerOccupied (cStaging charged) + 64}
                }
            found = disagreements held duplicated
        mentions "never transfers" found `shouldBe` True
        mentions "staging bank occupied" found `shouldBe` True

  -- A preparation: the owner stages a removal; the request's record and reservations must
  -- be in the model for as long as it runs.
  describe "a running preparation" $ do
    let atStaging = atStagingOver defaultConfig (`openGround` "main")
        atStagingOver config open act = do
          gate <- newDisarmedGate
          withGatedService config alwaysAdmitting (\p → case p of PointStaging _ → True; _ → False) gate $ \svc → (\a → a `finally` openGate gate) $ do
            (_, lease) <- open svc
            _ <- readCell svc lease (deep 1)
            armGate gate
            host <- newHost True
            _ <- okOf (removeWith svc (hostEndpoint svc Nothing host) lease (deep 1) Nothing)
            awaitReached gate
            void (act svc)
            openGate gate
            waitDrain (inspectCensusSTM svc >>= \census → check (isNothing (runningPreparation (censusRunning census))))
            void (waitFor (settledSTM host))
    forM_ [("", atStaging, 66, 576), (", an arena's that accepts exact corner contents at its own figures", atStagingOver (accepting defaultConfig) (\svc → openAccepting svc "main" groundSpec), 94, 3412)] $ \(label, staging, growth, scratch) →
     it ("is recorded from the command it runs, and the honest model holds the request" <> label) $
      staging $ \svc → do
        (_, census) <- snap svc
        case runningPreparation (censusRunning census) of
          Nothing → expectationFailure "the owner is preparing a removal but recorded none"
          Just p → do
            (preparationRemoval p, preparationResident p, preparationStaging p, preparationEdit p) `shouldBe` (True, growth, scratch, 72)
            preparationRecordBytes p `shouldBe` 160
        usageOf svc `shouldReturn` []
    it "fails the comparison when the model forgot the request being prepared, or reserves no growth for it" $
      atStaging $ \svc → do
        (model, held, charged) <- look svc
        case modelRequests model of
          r : _ → do
            mentions "holds no record" (disagreements held (chargedOf (fst (step model (Withdraw (requestId r)))))) `shouldBe` True
            mentions "resident growth" (disagreements held charged {cRequests = [(rid, removal, 0) | (rid, removal, _) ← cRequests charged]}) `shouldBe` True
          [] → expectationFailure "the owner is preparing a removal but the model holds no request"

  -- A job that has been accepted but is not running (it waits for the owner) holds its
  -- reservation and its scratch all the same: the record holds every accepted job, with the
  -- amounts the model granted it, and a model that releases a waiting job's charge early is
  -- under-charging it.
  describe "a job that waits for the owner" $ do
    let withWaiting act = do
          gate <- newDisarmedGate
          withGatedService defaultConfig alwaysAdmitting (\p → case p of PointJob {} → True; _ → False) gate $ \svc → (\a → a `finally` openGate gate) $ do
            client <- okOf (registerClient svc)
            lease <- okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
            armGate gate
            first <- newHost True
            second <- newHost True
            _ <- okOf (cellWith svc (hostEndpoint svc Nothing first) lease (deep 1))
            awaitReached gate
            -- The owner is held at the first job; a second one is admitted and waits.
            _ <- okOf (cellWith svc (hostEndpoint svc Nothing second) lease (deep 17))
            void (act svc)
            openGate gate
            void (waitFor (settledSTM first))
            void (waitFor (settledSTM second))
    it "is recorded as granted, holds no slot, and the honest model charges it" $
      withWaiting $ \svc → do
        (_, held, charged) <- look svc
        sort [(hjGrantedResident j, hjGrantedScratch j, hjResident j, hjScratch j, hjSlots j) | j ← heldJobs held] `shouldBe` [(404, 1200, 0, 0, 0), (404, 1200, 82, 1200, 1)]
        disagreements held charged `shouldBe` []
    it "fails the comparison when the model releases only the waiting job's 404 bytes of resident and 1200 of scratch" $
      withWaiting $ \svc → do
        (_, held, charged) <- look svc
        let waiting = [hjJob j | j ← heldJobs held, hjSlots j == 0]
            damaged = chargingJobsWhere ((`elem` waiting) . cjJob) 0 0 charged
            found = disagreements held damaged
        length waiting `shouldBe` 1
        mentions "resident reservation" found `shouldBe` True
        mentions "scratch" found `shouldBe` True
        -- only the waiting job: the running one is still charged in full
        length [() | s ← found, "job " `isInfixOf` s] `shouldBe` 2
    it "fails the comparison for a waiting job charged one byte short" $
      withWaiting $ \svc → do
        (_, held, charged) <- look svc
        let waiting = [hjJob j | j ← heldJobs held, hjSlots j == 0]
        mentions "resident reservation" (disagreements held (chargingJobsWhere ((`elem` waiting) . cjJob) 403 1200 charged)) `shouldBe` True
        mentions "scratch" (disagreements held (chargingJobsWhere ((`elem` waiting) . cjJob) 404 1199 charged)) `shouldBe` True

  -- A job is held to its grant less the reservations the model has returned to it, both read
  -- from the model. With one load-job slot the owner runs one job at a time, so a second job
  -- of a region is still outstanding when the first one's report reaches the model.
  describe "a reservation the model returns" $ do
    let oneLoad = defaultConfig {configLimits = either (error . show) id (mkLimits oneLoadSpec)}
        -- the owner is held at the next load job of the stage it is at: 1 the first gate, 2 the second
        withStaged act = do
          first <- newGate
          second <- newGate
          stage <- newIORef (0 ∷ Int)
          let staged = Probe $ \point → case point of
                PointJob {} → do
                  s <- atomicModifyIORef' stage (\k → (0, k))
                  case s of
                    1 → probePoint (gatedProbe (const True) first) point
                    2 → probePoint (gatedProbe (const True) second) point
                    _ → pure ()
                _ → pure ()
          withServiceUsing oneLoad alwaysAdmitting staged $ \svc → (\a → a `finally` (openGate first >> openGate second)) $ do
            client <- okOf (registerClient svc)
            lease <- okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
            act svc lease (writeIORef stage) (first, second)
    it "charges the second of two one-cell jobs in a fresh region 148 against its grant of 404 once the first completes, and passes" $
      withStaged $ \svc lease setStage (first, second) → do
        hostA <- newHost True
        hostB <- newHost True
        setStage 1
        _ <- okOf (cellWith svc (hostEndpoint svc Nothing hostA) lease (deep 1))
        awaitReached first
        _ <- okOf (cellWith svc (hostEndpoint svc Nothing hostB) lease (deep 2))
        setStage 2
        openGate first
        -- the owner is held at the second job: the first one's report has reached the model (it
        -- held the one slot until then), its reply is not yet settled
        awaitReached second
        (_, held, charged) <- look svc
        [(hjGrantedResident j, cjResident x, cjReturned x) | j ← heldJobs held, x ← cJobs charged, cjJob x == hjJob j] `shouldBe` [(404, 148, 256)]
        disagreements held charged `shouldBe` []
        -- one byte below the grant less the return fails, whatever was returned
        mentions "resident reservation (as granted" (disagreements held (chargingJobs 147 1200 charged)) `shouldBe` True
        openGate second
        void (waitFor (settledSTM hostA))
        void (waitFor (settledSTM hostB))
    it "fails the comparison for a job granted 148 in a region with detail, returned nothing, and charged 147" $
      withStaged $ \svc lease setStage (first, _) → do
        _ <- readCell svc lease (deep 1)
        host <- newHost True
        setStage 1
        _ <- okOf (cellWith svc (hostEndpoint svc Nothing host) lease (deep 2))
        awaitReached first
        (_, held, charged) <- look svc
        [(hjGrantedResident j, cjResident x, cjReturned x) | j ← heldJobs held, x ← cJobs charged, cjJob x == hjJob j] `shouldBe` [(148, 148, 0)]
        disagreements held charged `shouldBe` []
        mentions "resident reservation (as granted" (disagreements held (chargingJobs 147 1200 charged)) `shouldBe` True
        openGate first
        void (waitFor (settledSTM host))

  -- A borrow's hold names the regions its snapshot covers, and a view's description the
  -- regions its accepted demand describes: both are read from what the service handed out
  -- or accepted, not from the model's records of them.
  describe "a borrow and a view description" $ do
    it "records the regions a borrowed snapshot covers, and a model that names fewer fails the comparison" $
      withService defaultConfig $ \svc → do
        (_, lease) <- openGround svc "main"
        _ <- readCell svc lease (tile 1 1 1)
        _ <- readCell svc lease (tile 1 1 33)
        -- the model's own interests of the reveal chain's loads would cover what the shortened record takes away
        chainEnded svc
        let regions = [fst (decomposeTile (tile 1 1 1)), fst (decomposeTile (tile 1 1 33))]
        outcome <- withSnapshot svc lease regions $ \_ → do
          (_, held, charged) <- look svc
          [n | (_, n, _) ← heldHolds held] `shouldBe` [2]
          disagreements held charged `shouldBe` []
          -- the model's record of the borrow shortened to one region, its staging charge with it
          let shortened =
                charged
                  { cHolds = [(h, 1) | (h, _) ← cHolds charged]
                  , cStaging = lessOccupied 64 (cStaging charged)
                  }
              found = disagreements held shortened
          mentions "hold" found `shouldBe` True
          mentions "staging bank occupied (request records and interests, borrows" found `shouldBe` True
          -- and a model that lost the borrow altogether
          mentions "no such borrow" (disagreements held charged {cHolds = []}) `shouldBe` True
        either (expectationFailure . show) pure outcome
    -- The retained bank charges each outstanding snapshot its backing. The service records what the
  -- snapshot it hands out backs, read from the snapshot value at hand-out (one column index entry,
  -- 48, and one uniform segment, 32 of metadata and 3 of payload, for one solid cell read: 83), and the
  -- comparison with the bank's charge holds while the borrow is held, in a live arena and in a closed
  -- one that is retiring behind the borrow.
  describe "a snapshot's backing in the retained bank" $ do
    let withBorrow act =
          withService defaultConfig $ \svc → do
            (_, lease) <- openGround svc "main"
            _ <- readCell svc lease (tile 1 1 1)
            outcome <- withSnapshot svc lease [fst (decomposeTile (tile 1 1 1))] $ \_ → act svc lease
            either (expectationFailure . show) pure outcome
        zeroed (total, per) = (total - sum (map snd per), [(h, 0) | (h, _) ← per])
        reduced n (total, per) = (total - n, [(h, b - n) | (h, b) ← per])
        withCharges f (m, held, charged) = (m, held, charged {cRetained = f <$> cRetained charged})
    it "is recorded from the snapshot handed out, and the honest bank charges at least that" $
      withBorrow $ \svc _ → do
        (_, held, charged) <- look svc
        [(n, bytes) | (_, n, bytes) ← heldHolds held] `shouldBe` [(1, 83)]
        disagreements held charged `shouldBe` []
        fmap (map snd . snd) (cRetained charged) `shouldBe` Just [83]
    it "fails the comparison when the snapshot's charge is zeroed, or one byte short (83 to 82), while the borrow is held" $
      withBorrow $ \svc _ → do
        (_, held, charged) <- look svc
        let (_, _, zero) = withCharges zeroed (undefined, held, charged)
            (_, _, short) = withCharges (reduced 1) (undefined, held, charged)
            foundZero = disagreements held zero
            foundShort = disagreements held short
        mentions "backing" foundZero `shouldBe` True
        mentions "retained bank" foundZero `shouldBe` True
        mentions "backing" foundShort `shouldBe` True
        mentions "retained bank" foundShort `shouldBe` True
        -- and a bank that forgot the snapshot altogether
        mentions "charges nothing" (disagreements held charged {cRetained = fmap (\(total, _) → (total - 83, [])) (cRetained charged)}) `shouldBe` True
    it "fails the comparison when only the bank's total is one byte short, whatever each snapshot is charged" $
      withBorrow $ \svc _ → do
        (_, held, charged) <- look svc
        let found = disagreements held charged {cRetained = fmap (\(total, per) → (total - 1, per)) (cRetained charged)}
        mentions "the live arenas' receipt tables" found `shouldBe` True
        -- the one disagreement is the aggregate's: no snapshot's own charge was touched
        mentions "backing:" found `shouldBe` False
        length found `shouldBe` 1
    it "includes a live arena's receipt table in the bank it expects, beside the borrow's backing" $
      withBorrow $ \svc _ → do
        (_, held, charged) <- look svc
        fmap fst (cRetained charged) `shouldBe` Just (83 + receiptTableBytes)
        -- a total that omits the table is short by exactly it
        mentions "receipt tables" (disagreements held charged {cRetained = fmap (\(_, per) → (83, per)) (cRetained charged)}) `shouldBe` True
    it "is still recorded and compared after the arena is closed, while the borrower keeps it retiring" $
      withBorrow $ \svc lease → do
        releaseLease svc lease >>= (`shouldBe` Right ())
        (m, held, charged) <- look svc
        map haRetiring (heldArenas held) `shouldSatisfy` or
        [bytes | (_, _, bytes) ← heldHolds held] `shouldBe` [83]
        disagreements held charged `shouldBe` []
        let (_, _, short) = withCharges (reduced 1) (m, held, charged)
        mentions "backing" (disagreements held short) `shouldBe` True

  it "records the regions a view's accepted demand describes, and a model that names fewer fails the comparison" $
      withService defaultConfig $ \svc → do
        (client, lease) <- openGround svc "main"
        view <- okOf (openView svc client)
        let demanded = [fst (decomposeTile (tile 1 1 1)), fst (decomposeTile (tile 17 1 1))]
        _ <- okOf (setViewDemand svc view lease [RegionDemand r (coverageTile (either (error . show) id (mkLocalCoord 0 0 0))) False | r ← demanded])
        (_, held, charged) <- look svc
        map snd (heldViews held) `shouldBe` [2]
        disagreements held charged `shouldBe` []
        let shortened = charged {cViews = [(v, 1) | (v, _) ← cViews charged], cStaging = lessOccupied 64 (cStaging charged)}
            found = disagreements held shortened
        -- The description is checked entity by entity (the camera's own interests, held only in
        -- the model, leave the staging total above what the service can claim here).
        mentions "description" found `shouldBe` True
        mentions "holds no view" (disagreements held charged {cViews = []}) `shouldBe` True
        okOf (clearViewDemand svc view)
        (_, held', _) <- look svc
        heldViews held' `shouldSatisfy` null
        closeView svc view
        settleChecks svc

  it "reads the census and the record without changing the model, its clock, its requests or its limits" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "main"
      _ <- readCell svc lease (tile 1 1 1)
      -- the reveal chain's work after the load moves the model by itself
      chainEnded svc
      let observe = do
            m <- inspectModel svc
            rows <- inspectLimits svc
            pure (modelClock m, modelRegions m, modelJobs m, modelRequests m, modelHolds m, modelInterests m, map (bankLedger m) allBanks, rows)
      earlier <- observe
      forM_ [1 .. 5 ∷ Int] $ \_ → atomically (inspectCensusSTM svc) >>= \census → length (censusArenas census) `shouldBe` 1
      later <- observe
      later `shouldBe` earlier
      settleChecks svc

  -- The accounting rule does not relax release: no charge outlives its holder. (The baseline's
  -- 'with coalesced edits' also required the live arena to be charged more than it held; the backed
  -- service retains no edit, so the live arena is charged nothing and holds nothing for them.)
  it "returns every account of an arena with committed edits when the arena retires" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "main"
      _ <- readCell svc lease (tile 1 1 0)
      forM_ [tile 1 1 0, tile 1 1 2, tile 1 1 1] (void . removeCell' svc lease)
      (model, census) <- snap svc
      ([arenaRetainedBytes a | a ← modelArenas model], map censusRetainedBytes (censusArenas census)) `shouldBe` ([0], [0])
      releaseLease svc lease >>= (`shouldBe` Right ())
      -- ... and all of it returned when the arena has retired.
      waitDrain $ do
        m <- inspectModelSTM svc
        check (null (modelArenas m) && and [ledgerOccupied (bankLedger m b) == 0 && ledgerReserved (bankLedger m b) == 0 | b ← [ResidentBank, EditBank, StagingBank]])
      (m, census') <- snap svc
      [slotInUse m s | s ← allSlots] `shouldBe` map (const 0) allSlots
      (length (censusArenas census'), null (runningJobs (censusRunning census'))) `shouldBe` (0, True)
      usageDisagreements census' m `shouldBe` []
      settleChecks svc
  where
    usageOf svc = atomically (usageSTM svc)
    settledSTM host = readTVar (hostSettled host) >>= \settled → check (not (null settled))
