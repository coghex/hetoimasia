-- | The backed terrain service (TRA-22) through its production paths: the owner, the store
-- planner, the storage backend on a real reserved file, and the one publication decision.
--
-- Every race is decided by a gate at the native seam or by a host's eligibility, never by time:
-- a write held at the seam is a write in flight, and the example decides what happens while it
-- is. After each example the service's invariants and its backed oracle ('inspectBacked': pins
-- against gathers, the store's transaction against the slot, the compile account against its
-- holders, the backend's files against the arenas, the edit bank at rest) must be clean.
module Test.TerrainRuntime.Backed.Service (spec) where

import Control.Concurrent.STM
import Control.Exception (Exception, bracket, finally, fromException, throwIO, try)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Monad (forM, forM_, replicateM_, void, when)
import Hetoimasia.Terrain.Coordinate (decomposeTile, mkLocalCoord)
import Hetoimasia.Terrain.Query (QueryLimits (..), defaultQueryLimits)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (gatheredColumnFoldBytes, gatheredOverheadBytes, gatheredStepBytes)
import Hetoimasia.Terrain.Generated (GeneratorSpec (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), RegionDemand (..), RegionInfo (..), Revision (..), coverageTile, modelJobs, modelRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (parsedNodesBytes)
import Hetoimasia.Terrain.Runtime.Store.Admission (Ledger (..))
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (RamCharge (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (maxRecordControlBytes, resultPageBytes, transferBufferBytes)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Runtime.Store (StoreSpec (..), Usage (..), defaultStoreSpec, minAllowanceBytes)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.ExactCells (accepting)
import Test.TerrainRuntime.Fixtures
import qualified Test.TerrainRuntime.Storage.Harness as H

-- | A service whose backend's native calls pass through a harness probe.
withProbedService ∷ Config → (H.Probe → Service → IO a) → IO a
withProbedService config body = do
  probe ← H.newProbe
  withServiceSeam quiet config alwaysAdmitting noProbe (H.seamFor probe) (body probe)

isWrite, isRead, isReserve, isSetLength ∷ NativeOp → Bool
isWrite = \case OpWriteAt {} → True; _ → False
isRead = \case OpReadAt {} → True; _ → False
isReserve = \case OpReserveRange {} → True; _ → False
isSetLength = \case OpSetFileLength {} → True; _ → False

-- | The service is at rest: nothing of the owner's backed work is in flight, and the edit bank
-- holds only the storage service's own records.
atRest ∷ Service → IO ()
atRest svc = waitDrain (backedQuiescentSTM svc >>= check)

-- | Wait until the work an arena's reveal chain goes on with after a load or an edit has run out, the chunks it asks for included.
chainIdle ∷ Service → ArenaLease → IO ()
chainIdle svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery
  inspectModelSTM svc >>= check . null . modelJobs

-- | A failure an example injects.
data Injected = Injected
  deriving stock (Show)

instance Exception Injected

-- | A reclamation's plan is given the store while a reader pins retired history; the pin is released while the plan's page
-- read is held; once the plan answers that the reader blocks it, the owner offers reclamation again by itself (#703). With
-- @failInside@, the example fails instead once both reads are held at the seam, and every exit still lets them go.
reclaimAfterRelease ∷ Bool → IO ()
reclaimAfterRelease failInside = do
  probe ← H.newProbe
  -- the owner is held at each internal grant once armed, so the example can tell a reclamation's from discovery's and gate
  -- its first page read before the transaction takes a step
  granted ← newEmptyMVar
  resume ← newEmptyMVar
  armed ← newTVarIO False
  let owner = Probe $ \case
        PointGranted Nothing _ → readTVarIO armed >>= \a → when a (putMVar granted () >> takeMVar resume)
        _ → pure ()
      disarm = atomically (writeTVar armed False) >> void (tryPutMVar resume ())
  withServiceSeam quiet defaultConfig alwaysAdmitting owner (H.seamFor probe) $ \svc → flip finally disarm $ do
    (client, lease) ← openGround svc "main"
    -- the store holds history, so the view's load reads its pages (a fresh store has none to read)
    _ ← removeCell' svc lease (tile 3 4 4)
    waitDrain (backedQuiescentSTM svc >>= check)
    let reclaimPending = statusPendingReclaimBytes <$> (arenaStatus svc lease >>= expectRight)
        readers = maybe 0 (usReaders . viewUsage) <$> inspectArena svc lease
    -- the pin: a view's load whose page read is held, far from the edit
    pinRead ← H.addGateOnce probe isRead
    flip finally (H.openGate pinRead) $ do
      view ← okOf (openView svc client)
      let (far, _) = decomposeTile (tile 100 100 0)
      _ ← okOf (setViewDemand svc view lease [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False])
      H.awaitReached pinRead 1
      readers `shouldReturn` 1
      -- an edit retires pages the pin holds; every internal grant after it is held until the example has looked at it
      atomically (writeTVar armed True)
      edit ← okOf (removeAt svc lease (tile 3 4 5) Nothing)
      -- the grant to take is a reclamation's (discovery has nothing left to do) made while the pin is held: its plan is
      -- given the store with the pin. The owner stays held there until its first page read is gated
      let intercept = do
            bounded (takeMVar granted)
            st ← arenaStatus svc lease >>= expectRight
            n ← readers
            if statusDiscovery st == DiscoveryIdle && n == 1
              then pure ()
              else putMVar resume () >> intercept
      intercept
      -- every exit lets the plan's read go, so a failure below never leaves the scope's drain waiting for it
      bracket (H.addGateOnce probe isRead) H.openGate $ \planRead → do
        atomically (writeTVar armed False)
        putMVar resume ()
        _ ← bounded (await svc edit) >>= expectSuccess
        H.awaitReached planRead 1
        -- an example that fails here, with the plan's read and the pin's read both held at the seam
        when failInside (throwIO Injected)
        held ← reclaimPending
        held `shouldSatisfy` (> 0)
        -- the pin goes while the plan that saw it is in flight: the view closes and its held read returns
        clearViewDemand svc view >>= expectRight
        closeView svc view
        H.openGate pinRead
        waitDrain (inspectArenaSTM svc lease >>= check . maybe False ((== 0) . usReaders . viewUsage))
        reclaimPending `shouldReturn` held
        -- the plan answers that the reader blocks it; with nothing else to do the owner offers reclamation again on its own
        H.openGate planRead
        waitFor (heldStatusSTM svc lease >>= check . (< held) . statusPendingReclaimBytes)
    waitDrain (backedQuiescentSTM svc >>= check)
    reclaimPending `shouldReturn` 0
    atomically (inspectIdleRepeatsSTM svc) `shouldReturn` []
    settleChecks svc

spec ∷ Spec
spec = describe "The backed terrain service" $ do
  it "fits the worst-case transaction beside the full set of reader pins of every arena (the grant never waits for a credit that cannot come)" $ do
    bank ← either (\e → fail (show e)) pure (A.mkEditBankConfig A.defaultEditBankSpec)
    let arenas = [ArenaId n | n ← [0 .. fromInteger (A.ebsArenas A.defaultEditBankSpec) - 1]]
        pins = [cred | aid ← arenas, _ ← [1 .. A.ebsReadersPerArena A.defaultEditBankSpec], cred ← [A.CacheCredit aid A.readerPinnedCacheBytes A.Backed True]]
        pinned = foldr (\c adm → either (error . show) snd (A.reserve A.Foreground [c] adm)) (A.newAdmission bank) pins
    case A.reserve A.Foreground (A.transactionCredits (ArenaId 0) A.worstTransactionCharge) pinned of
      Right _ → pure ()
      Left refusal → expectationFailure ("the worst transaction does not fit beside every reader pin: " <> show refusal)

  describe "The quiescence read" $ do
    it "tells quiescence from momentary rest: at rest with reclamation selectable it is false, and true once that work has drained; reading it changes nothing" $ do
      probe ← H.newProbe
      reached ← newEmptyMVar
      release ← newEmptyMVar
      holding ← newTVarIO True
      -- the owner is held where a removal's commit has just been published: the slot is free and nothing is in flight, and the
      -- retired pages of the commit are still to be reclaimed
      let owner = Probe $ \case
            PointCommitted {} → readTVarIO holding >>= \h → when h (void (tryPutMVar reached ()) >> readMVar release)
            _ → pure ()
      withServiceSeam quiet defaultConfig alwaysAdmitting owner (H.seamFor probe) $ \svc → flip finally (atomically (writeTVar holding False) >> void (tryPutMVar release ())) $ do
        (_, lease) ← openGround svc "main"
        waitDrain (backedQuiescentSTM svc >>= check)
        let observed = do
              backed ← inspectBacked svc
              invariants ← inspectInvariants svc
              repeats ← atomically (inspectIdleRepeatsSTM svc)
              status ← arenaStatus svc lease >>= expectRight
              limits ← inspectLimits svc
              pure (show (backed, invariants, repeats, status, limits))
        _ ← removeCell' svc lease (tile 3 4 5)
        bounded (takeMVar reached)
        -- (a) momentary rest, with work the owner can still choose
        atomically (backedAtRestSTM svc) `shouldReturn` True
        atomically (backedQuiescentSTM svc) `shouldReturn` False
        held ← arenaStatus svc lease >>= expectRight
        (statusPendingReclaimBytes held > 0 || statusDiscovery held /= DiscoveryIdle) `shouldBe` True
        -- (d) a reading, however often made, leaves everything the service shows as it was
        shown ← observed
        replicateM_ 5 (atomically (backedQuiescentSTM svc))
        observed `shouldReturn` shown
        -- (c) the work drains once the owner is let go
        atomically (writeTVar holding False)
        putMVar release ()
        waitDrain (backedQuiescentSTM svc >>= check)
        drained ← arenaStatus svc lease >>= expectRight
        (statusDiscovery drained, statusPendingReclaimBytes drained) `shouldBe` (DiscoveryIdle, 0)
        quietBefore ← observed
        atomically (backedQuiescentSTM svc) `shouldReturn` True
        observed `shouldReturn` quietBefore
        inspectBacked svc `shouldReturn` []

    it "is false while a storage job is outstanding and true again when it has ended" $
      withProbedService defaultConfig $ \probe svc → do
        (_, lease) ← openGround svc "main"
        _ ← removeCell' svc lease (tile 3 4 5)
        waitDrain (backedQuiescentSTM svc >>= check)
        gate ← H.addGateOnce probe isRead
        -- every exit lets the read go: a failing assertion below must not leave the scope's drain waiting for the held job
        flip finally (H.openGate gate) $ do
          readRequest ← okOf (cellAt svc lease (tile 3 4 6))
          H.awaitReached gate 1
          -- (b) a read of the backend is held at the seam: backed work is outstanding
          atomically (backedAtRestSTM svc) `shouldReturn` False
          atomically (backedQuiescentSTM svc) `shouldReturn` False
          H.openGate gate
          _ ← await svc readRequest >>= expectSuccess
          waitDrain (backedQuiescentSTM svc >>= check)
          atomically (backedAtRestSTM svc) `shouldReturn` True
          inspectBacked svc `shouldReturn` []

  describe "Reclamation after a reader's release" $ do
    it "offers reclamation again once the last reader pin is released while a reclamation's plan that saw the pin was in flight, with no further edit or request" $
      reclaimAfterRelease False
    it "lets the service tear down when the example fails while that plan's read and the pin's read are held at the seam" $
      try (reclaimAfterRelease True) >>= \case
        Left failure | Just Injected ← fromException failure → pure ()
        other → expectationFailure ("expected the injected failure, after teardown, got " <> either show (const "success") other)

  it "refuses at construction an edit bank that cannot fund one read beside the worst transaction and every reader pin (a circular wait), and accepts one byte more" $ do
    let atMinimum = toInteger (ramDecodedCopies A.worstTransactionCharge) + 2 * toInteger A.readerPinnedCacheBytes
        spec' cache = A.defaultEditBankSpec {A.ebsCache = cache, A.ebsReadersPerArena = 2}
        config cache = defaultConfig {configMaxArenas = 1, configEditBank = spec' cache}
        need = atMinimum + toInteger resultPageBytes
    -- #662's own minimum (the transaction beside every pin) leaves no room for a read's result
    try (withService (config atMinimum) (\_ → pure ())) >>= \case
      Left (ConfigEditBankReads "cache" needed have) → (needed, have) `shouldBe` (need, atMinimum)
      Left other → expectationFailure ("expected the edit bank refused, got " <> show other)
      Right () → expectationFailure "an edit bank that cannot fund a read was accepted"
    try (withService (config (need - 1)) (\_ → pure ())) >>= \case
      Left (ConfigEditBankReads "cache" _ _) → pure ()
      other → expectationFailure ("expected the edit bank refused one byte short, got " <> either show (const "acceptance") other)
    withService (config need) (\_ → pure ())

  -- A column query keeps at most what its levels can hold (a run for each level: runs of different values alternate), and a surface's window one run
  -- more, the nearest run below it, inside the reader's pin credit (112 pages of 4,288 bytes, 480,256). Each kind must fit what it holds. A SURFACE WHILE IT
  -- READS keeps the most (the 24 bytes of each of its levels + 1 runs, the 48 of a column, 48 for each chunk of at most 64 runs and one more for the column,
  -- and the step in flight, 57,344), which must leave the 43 pages one read step needs (two landings, each the path to a leaf, at most 8 pages, and the
  -- extreme paths of the neighbouring subtrees either side, at most 7 each; the root is shared). A COLUMN THROUGH ITS DELIVERY, which holds the credit, holds
  -- the packed runs of its levels, what their fold holds and the answer of at most the returned-run limit. A surface's delivery holds less than its read.
  -- Neither builds an overlay. The default limits meet both with room.
  it "refuses at construction query limits under which a read keeps more than its pin credit holds, while it reads beside one read step's pages or through its delivery, and accepts the largest that fits both" $ do
    let config n = defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = n}}
        credit = fromIntegral A.readerPinnedCacheBytes ∷ Integer
        keptBy runs = runs * 24 + 48 + gatheredOverheadBytes runs 1 ∷ Integer
        surfaceReads levels = keptBy (levels + 1)
        columnDelivers levels = keptBy levels - gatheredStepBytes + gatheredColumnFoldBytes + 1024 * 96 ∷ Integer
        allowed = credit - 43 * 4288
        fits n = surfaceReads n <= allowed && columnDelivers n <= credit
        largest = last (takeWhile fits [8192 ..]) ∷ Integer
    try (withService (config (fromInteger largest + 1)) (\_ → pure ())) >>= \case
      -- the first limit past the largest is refused for the pages a surface's read step would lose, which bind before a column's delivery does
      Left (ConfigQueryKeep held limit) → (toInteger held, toInteger limit) `shouldBe` (surfaceReads (largest + 1), allowed)
      other → expectationFailure ("expected the query limits refused, got " <> either show (const "acceptance") other)
    withService (config (fromInteger largest)) (\_ → pure ())
    (surfaceReads (largest + 1) > allowed, columnDelivers largest <= credit) `shouldBe` (True, True)
    -- the public default is accepted whole, and its widest read still returns a complete answer
    withService defaultConfig (\_ → pure ())
    -- a range limit whose byte figure wraps a fixed-width product, and the largest representable one, are refused by their true size
    forM_ [768614336404564651, maxBound] $ \n →
      try (withService (config n) (\_ → pure ())) >>= \case
        Left (ConfigQueryKeep held _) → toInteger held `shouldSatisfy` (> allowed)
        other → expectationFailure ("expected the query limits refused for " <> show n <> ", got " <> either show (const "acceptance") other)

  it "refuses at construction a returned-run limit whose answer does not fit the reader credit beside the column's runs, and accepts the largest that does" $ do
    let config n = defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = n}}
        credit = fromIntegral A.readerPinnedCacheBytes ∷ Integer
        -- the runs of the default 8,192 levels and what their fold holds; each returned run takes 96 bytes more
        beside = 8192 * 24 + 48 + gatheredOverheadBytes 8192 1 - gatheredStepBytes + gatheredColumnFoldBytes ∷ Integer
        largest = (credit - beside) `div` 96
    (largest, beside + largest * 96, beside + (largest + 1) * 96) `shouldBe` (2868, 480224, 480320)
    withService (config (fromInteger largest)) (\_ → pure ())
    try (withService (config (fromInteger largest + 1)) (\_ → pure ())) >>= \case
      Left (ConfigQueryKeep held limit) → (toInteger held, toInteger limit) `shouldBe` (beside + (largest + 1) * 96, credit)
      other → expectationFailure ("expected the returned-run limit refused, got " <> either show (const "acceptance") other)
    -- a service that funds exact corner contents holds each returned run at 120 bytes, and the default limit of 1,024 still fits
    let largestExact = (credit - beside) `div` 120
        funded limits = withService (accepting limits) (\_ → pure ())
    (largestExact, beside + largestExact * 120, beside + (largestExact + 1) * 120) `shouldBe` (2294, 480176, 480296)
    funded defaultConfig
    funded (config (fromInteger largestExact))
    try (funded (config (fromInteger largestExact + 1))) >>= \case
      Left (ConfigQueryKeep held limit) → (toInteger held, toInteger limit) `shouldBe` (beside + (largestExact + 1) * 120, credit)
      other → expectationFailure ("expected the returned-run limit refused, got " <> either show (const "acceptance") other)

  it "refuses an edit bank past the largest figure as it was configured, before the service takes its own share of it" $ do
    let past = 2 ^ (40 ∷ Int) + 1
    try (withService defaultConfig {configEditBank = A.defaultEditBankSpec {A.ebsEditBank = past}} (\_ → pure ())) >>= \case
      Left (ConfigEditBank (A.EditBankUnrepresentable "edit bank" figure)) → figure `shouldBe` past
      other → expectationFailure ("expected the edit bank refused, got " <> either show (const "acceptance") other)

  -- The control account must hold, beside the store's own minimum (the worst transaction's control
  -- records, every reader record, the queued descriptors), the storage service's records at their
  -- most (every job record at its largest, one backing record per arena, every kept failure).
  it "accepts the least control account that holds the storage service's records beside the store's minimum, and completes a removal with every arena's backing record held; one byte less is refused at construction" $ do
    let arenas = 2 ∷ Int
        readers = 2 ∷ Integer
        need = A.controlNeedOf A.defaultEditBankSpec {A.ebsArenas = toInteger arenas, A.ebsReadersPerArena = readers} + toInteger (maxRecordControlBytes arenas) + toInteger parsedNodesBytes
        config control = defaultConfig {configMaxArenas = arenas, configEditBank = A.defaultEditBankSpec {A.ebsControl = control, A.ebsReadersPerArena = readers}}
    try (withService (config (need - 1)) (\_ → pure ())) >>= \case
      Left (ConfigEditBankReads "control" needed have) → (needed, have) `shouldBe` (need, need - 1)
      other → expectationFailure ("expected the control account refused one byte short, got " <> either show (const "acceptance") other)
    withService (config need) $ \svc → do
      (client, lease) ← openGround svc "main"
      _ ← okOf (openGeneratedArena svc client "other" groundSpec) >>= await svc >>= expectSuccess
      atRest svc
      done ← removeCell' svc lease (tile 3 4 5)
      removeChangedFlag done `shouldBe` True
      settleChecks svc

  it "makes a grant wait for the cache readers' reads hold, and grants it when the reads return (no circular wait)" $ do
    -- the edit bank at the least the service accepts for one arena and two readers: the worst
    -- transaction's decoded copies, two reader pins and one read's result
    let need = toInteger (ramDecodedCopies A.worstTransactionCharge) + 2 * toInteger A.readerPinnedCacheBytes + toInteger resultPageBytes
        bankSpec = A.defaultEditBankSpec {A.ebsCache = need, A.ebsArenas = 1, A.ebsReadersPerArena = 2}
        config = defaultConfig {configMaxArenas = 1, configEditBank = bankSpec}
    granted ← newTVarIO (0 ∷ Int)
    probe ← H.newProbe
    let owner = Probe $ \case
          PointGranted (Just _) _ → atomically (modifyTVar' granted (+ 1))
          _ → pure ()
    withServiceSeam quiet config alwaysAdmitting owner (H.seamFor probe) $ \svc → do
      (_, lease) ← openFlat svc "main"
      _ ← removeCell' svc lease (tile 3 4 9)
      -- the removal's discovery is done: nothing internal wants the slot
      waitDrain $ heldStatusSTM svc lease >>= \st →
        check (statusDiscovery st == DiscoveryIdle)
      grantsBefore ← readTVarIO granted
      -- a removal staged and waiting for its host
      host ← newHost False
      _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 3 4 5) Nothing)
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- nothing else holds the slot or a pin (internal work, discovery or reclamation, has finished: it
      -- is offered again only when the committed version moves)
      atRest svc
      -- two reads whose page reads are held at the seam: their pins and their results in flight
      gate ← H.addGate probe isRead
      readers ← flip finally (H.openGate gate) $ do
        readers ← mapM (\at → okOf (cellAt svc lease at)) [tile 8 8 8, tile 9 9 9]
        H.awaitReached gate 2
        -- the removal becomes eligible: the transaction does not fit beside both reads, so its grant waits
        grant host
        -- no transaction staging is reserved: only the two reads' transfer buffers
        bank ← atomically (inspectEditBankSTM svc)
        lgStagingForeground bank `shouldBe` 2 * transferBufferBytes 1
        readTVarIO granted `shouldReturn` grantsBefore
        pure readers
      -- the reads return (the gate opened): their results and pins are released and the grant proceeds
      mapM_ (await svc) readers
      _ ← waitFor (readTVar (hostSettled host) >>= \s' → if null s' then retry else pure s')
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ARemoved r)] → removeChangedFlag r; _ → False)
      readTVarIO granted >>= (`shouldSatisfy` (> grantsBefore))
      settleChecks svc

  -- A waiting grant is not starved by reads that keep starting: from the grant's refusal (two reads
  -- in flight hold the staging it needs, on the least staging the service's construction check
  -- accepts) to the grant, no new pinned read starts, however many are admitted meanwhile. The arena
  -- may pin three readers and the cache holds all three, so a third read could start: only the rule
  -- that reads yield to a waiting grant keeps it from starting.
  it "starts no new pinned read between a grant's refusal for want of staging and the grant, however many reads arrive (60)" $ do
    let w = A.worstTransactionCharge
        staging = toInteger (ramIoBuffers w + ramKeys w + ramScratch w) + toInteger (transferBufferBytes 1)
        config = defaultConfig {configMaxArenas = 1, configEditBank = A.defaultEditBankSpec {A.ebsStaging = staging, A.ebsProtectedStaging = min staging (A.ebsProtectedStaging A.defaultEditBankSpec), A.ebsArenas = 1, A.ebsReadersPerArena = 3}}
    probe ← H.newProbe
    gateRef ← newTVarIO Nothing
    readsAtGrant ← newTVarIO Nothing
    let owner = Probe $ \case
          PointGranted (Just _) _ → atomically $ readTVar gateRef >>= mapM_ (\g → readTVar (H.gReached g) >>= \n → writeTVar readsAtGrant (Just n))
          _ → pure ()
    withServiceSeam quiet config alwaysAdmitting owner (H.seamFor probe) $ \svc → do
      (client, lease) ← openFlat svc "main"
      _ ← removeCell' svc lease (tile 3 4 9)
      atRest svc
      edit ← newHost False
      _ ← okOf (removeWith svc (hostEndpoint svc Nothing edit) lease (tile 3 4 5) Nothing)
      waitFor (readTVar (hostReady edit) >>= \n → check (n >= 1))
      atRest svc
      gate ← H.addGate probe isRead
      atomically (writeTVar gateRef (Just gate))
      view ← okOf (openView svc client)
      flip finally (H.openGate gate) $ do
        -- two reads hold their pins and their transfer buffers: the grant will not fit beside them
        _ ← mapM (\at → okOf (cellAt svc lease at)) [tile 8 8 8, tile 9 9 9]
        H.awaitReached gate 2
        grant edit
        -- a stream of reads of the arena, and a load of another of its regions, arrive while it waits
        -- (a third pin and a third transfer buffer are free for them)
        forM_ [1 .. 60 ∷ Int] $ \k → okOf (cellAt svc lease (tile (fromIntegral k) 12 3))
        let (far, _) = decomposeTile (tile 100 100 0)
        _ ← okOf (setViewDemand svc view lease [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False])
        -- an attach admitted after them is answered (it reads nothing, so it does not wait for the
        -- grant): preparation goes in admission order, so a read that could start has started by now
        other ← okOf (registerClient svc)
        _ ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
        -- none of them has started a read: only the two are at the seam
        atomically (readTVar (H.gReached gate)) `shouldReturn` 2
      -- the two reads return, and the grant comes before any new read starts
      _ ← waitFor (readTVar (hostSettled edit) >>= \s' → if null s' then retry else pure s')
      readTVarIO readsAtGrant `shouldReturn` Just 2
      okOf (clearViewDemand svc view)
      closeView svc view
      settleChecks svc

  -- The storage service queues at most eight jobs. With every page read held at the seam, the
  -- removals' reads fill its two workers and its queue; a load demanded meanwhile must not end the
  -- owner: no pinned read starts while the queue is full, and a load whose read is refused for that
  -- pressure keeps its job and reads again. When the reads are let go, everything completes.
  it "keeps a load demanded while the storage queue is full, and completes it once the queue drains" $
    withProbedService defaultConfig $ \probe svc → do
      (client, lease) ← openGround svc "main"
      forM_ [(3, 4, 9), (5, 4, 9)] $ \(x, y, z) → removeCell' svc lease (tile x y z)
      atRest svc
      gate ← H.addGate probe isRead
      view ← okOf (openView svc client)
      hosts ← flip finally (H.openGate gate) $ do
        hosts ← forM [0 .. 13] $ \x → do
          host ← newHost True
          _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile x 4 3) Nothing)
          pure host
        -- two reads at the seam and eight in the queue: it is full
        H.awaitReached gate 2
        waitFor (inspectStorageQueuedSTM svc >>= check . (>= 8))
        let (far, _) = decomposeTile (tile 100 100 0)
        _ ← okOf (setViewDemand svc view lease [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False])
        -- an attach admitted after the demand is answered: the owner has acted on it
        other ← okOf (registerClient svc)
        _ ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
        inspectDefects svc `shouldReturn` []
        pure hosts
      forM_ hosts $ \h → waitFor (readTVar (hostSettled h) >>= \x → check (not (null x)))
      mapM settledOf hosts >>= (`shouldSatisfy` all (\case [Succeeded (ARemoved r)] → removeChangedFlag r; _ → False))
      -- the demanded region was loaded: a read of it answers
      _ ← readCell svc lease (tile 100 100 0)
      okOf (clearViewDemand svc view)
      closeView svc view
      inspectDefects svc `shouldReturn` []
      settleChecks svc

  it "answers reads of another arena while a removal's write is held, and answers a later read of the removal's arena after it, in admission order" $
    withProbedService defaultConfig $ \probe svc → do
      (client, lease) ← openGround svc "main"
      other ← okOf (openGeneratedArena svc client "other" groundSpec) >>= await svc >>= expectSuccess
      _ ← removeCell' svc lease (tile 3 4 9)
      _ ← removeCell' svc other (tile 3 4 9)
      -- nothing else holds the slot: the gate below holds the removal's own write
      atRest svc
      gate ← H.addGate probe isWrite
      remover ← newHost True
      reader ← newHost True
      flip finally (H.openGate gate) $ do
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing remover) lease (tile 3 4 5) Nothing)
        H.awaitReached gate 1
        -- the removal's write is held: reads of the other arena answer, from its committed state
        (cellIs <$> readCell svc other (tile 3 4 9)) `shouldReturn` True
        (cellIs <$> readCell svc other (tile 3 4 5)) `shouldReturn` False
        found ← readCell svc other (tile 8 8 8)
        cellRevision found `shouldBe` Revision 1
        -- a read of the removal's arena admitted after it commits after it (#641's per-arena order)
        _ ← okOf (cellWith svc (hostEndpoint svc Nothing reader) lease (tile 3 4 5))
        readTVarIO (hostSettled remover) `shouldReturn` []
        readTVarIO (hostSettled reader) `shouldReturn` []
      _ ← waitFor (readTVar (hostSettled reader) >>= \s' → if null s' then retry else pure s')
      settledOf remover >>= (`shouldSatisfy` \case [Succeeded (ARemoved r)] → removeChangedFlag r; _ → False)
      -- and sees it
      settledOf reader >>= (`shouldSatisfy` \case [Succeeded (ACell c)] → cellIs c; _ → False)
      settleChecks svc

  -- Of the removal's own arena, what continues while its write is outstanding: a borrowed snapshot stays
  -- readable (the committed state it was taken at), and a load of another of its regions (a view's
  -- demand) reads the store and becomes resident. Its data requests admitted after the removal wait for
  -- it, in admission order (the example above).
  it "keeps a borrowed snapshot readable and completes a load of the same arena while a removal's write is held" $
    withProbedService defaultConfig $ \probe svc → do
      (client, lease) ← openGround svc "main"
      _ ← removeCell' svc lease (tile 3 4 9)
      _ ← readCell svc lease (tile 3 4 5)
      atRest svc
      let (held, _) = decomposeTile (tile 3 4 5)
          (far, _) = decomposeTile (tile 40 40 0)
      view ← okOf (openView svc client)
      gate ← H.addGate probe isWrite
      remover ← newHost True
      outcome ← flip finally (H.openGate gate) $ withSnapshot svc lease [held] $ \snapshot → do
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing remover) lease (tile 3 4 5) Nothing)
        H.awaitReached gate 1
        -- the removal's write is held at the seam
        _ ← okOf (setViewDemand svc view lease [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False])
        waitFor $ inspectModelSTM svc >>= \m → check (far `elem` map regionCoord (modelRegions m))
        -- the snapshot reads the committed state: the earlier removal is air, the held one still solid
        snapshotCell snapshot (tile 3 4 9) `shouldSatisfy` \case Known c → c == Air; _ → False
        snapshotCell snapshot (tile 3 4 5) `shouldSatisfy` \case Known c → c /= Air; _ → False
        readTVarIO (hostSettled remover) `shouldReturn` []
      either (\r → expectationFailure (show r)) pure outcome
      _ ← waitFor (readTVar (hostSettled remover) >>= \s' → if null s' then retry else pure s')
      settledOf remover >>= (`shouldSatisfy` \case [Succeeded (ARemoved r)] → removeChangedFlag r; _ → False)
      okOf (clearViewDemand svc view)
      closeView svc view
      settleChecks svc

  it "keeps a read pending while its authoritative page is delayed, and answers it from the store, never from the source" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      _ ← removeCell' svc lease (tile 3 4 9)
      atRest svc
      gate ← H.addGate probe isRead
      host ← newHost True
      flip finally (H.openGate gate) $ do
        _ ← okOf (cellWith svc (hostEndpoint svc Nothing host) lease (tile 3 4 9))
        H.awaitReached gate 1
        -- the page is delayed: nothing is answered (the source would say solid; the store says air)
        readTVarIO (hostSettled host) `shouldReturn` []
      _ ← waitFor (readTVar (hostSettled host) >>= \s' → if null s' then retry else pure s')
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ACell found)] → cellIs found; _ → False)
      settleChecks svc

  it "refuses a removal that could need the last value of a revision before any work, and stops internal work whose next commit would wrap, with no defect and nothing wrapped" $
    withService defaultConfig {configFirstRevision = maxBound - 2} $ \svc → do
      (_, lease) ← openGround svc "main"
      first ← removeCell' svc lease (tile 3 4 5)
      (removeChangedFlag first, removeRevision first) `shouldBe` (True, Revision (maxBound - 1))
      -- the content revision could reach its last value: refused before admission, nothing created
      removeAt svc lease (tile 3 4 6) Nothing >>= \r → refusedWith r `shouldBe` Just RefusedExhausted
      -- the removal's obligation is worked until the store's version would wrap; then internal work
      -- stops, the arena's committed state stands, and nothing is a defect
      waitFor $ heldStatusSTM svc lease >>= \st →
        check (statusDiscovery st /= DiscoveryIdle)
      status ← arenaStatus svc lease >>= expectRight
      statusContentRevision status `shouldBe` Revision (maxBound - 1)
      found ← readCell svc lease (tile 3 4 5)
      (cellIs found, cellRevision found) `shouldBe` (True, Revision (maxBound - 1))
      settleChecks svc

  it "settles an open on an unqualified filesystem as storage_unsupported, publishes nothing, releases the name and leaves no file" $
    withProbedService defaultConfig $ \probe svc → do
      H.addRule probe (-1) (\case OpStatFilesystem → True; _ → False) (H.FilesystemIs "tmpfs")
      client ← okOf (registerClient svc)
      outcome ← okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc
      outcome `shouldSatisfy` \case Left (Failed (StorageFailed (FaultUnsupported _))) → True; _ → False
      atRest svc
      settleChecks svc

  it "settles an open whose reservation fails as reservation_failed, publishes nothing and lets the name be opened again" $
    withProbedService defaultConfig $ \probe svc → do
      H.addRule probe 1 isReserve (H.FailWith (Errno 28))
      client ← okOf (registerClient svc)
      outcome ← okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc
      outcome `shouldSatisfy` \case Left (Failed (StorageFailed (FaultReservation _))) → True; _ → False
      -- the name is free again, and the next open (the rule is spent) reserves and publishes
      lease ← okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
      _ ← readCell svc lease (tile 0 0 0)
      atRest svc
      settleChecks svc

  it "writes a removal to the arena's file before it publishes it, and reads it back from the store" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      answer ← removeCell' svc lease (tile 3 4 5)
      (removeChangedFlag answer, removeRevision answer) `shouldBe` (True, Revision 1)
      writes ← atomically (H.countEvents probe isWrite)
      writes `shouldSatisfy` (> 0)
      found ← readCell svc lease (tile 3 4 5)
      (cellIs found, cellRevision found) `shouldBe` (True, Revision 1)
      view ← inspectArena svc lease >>= maybe (fail "arena vanished") pure
      -- the content revision is the removal's; the store revision counts every commit (its discovery batches too)
      viewRevision view `shouldBe` Revision 1
      viewStoreRevision view `shouldSatisfy` (>= Revision 1)
      atRest svc
      settleChecks svc

  it "lets a cancellation win while the writes are held, keeps the old root, and retires the claims only after the write returns" $
    withProbedService defaultConfig $ \probe svc → flip finally (H.openAllGates probe) $ do
      (_, lease) ← openGround svc "main"
      gate ← H.addGate probe isWrite
      host ← newHost True
      request ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 3 4 5) Nothing)
      H.awaitReached gate 1
      cancel svc request `shouldReturn` CancelWon
      settledOf host `shouldReturn` [Cancelled]
      found ← readCell svc lease (tile 3 4 5)
      (cellIs found, cellRevision found) `shouldBe` (False, Revision 0)
      H.openGate gate
      atRest svc
      cancel svc request `shouldReturn` AlreadySettled
      settleChecks svc

  it "makes a later cancellation answer that the request was settled once the decision committed it" $
    withProbedService defaultConfig $ \_ svc → do
      (_, lease) ← openGround svc "main"
      host ← newHost True
      request ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 3 4 5) Nothing)
      _ ← waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s)
      cancel svc request `shouldReturn` AlreadySettled
      settledOf host `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
      settleChecks svc

  it "pauses the arena with storage_io when a write fails, settles the removal with it, keeps the old terrain readable and settles a new removal at once" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      H.addRule probe (-1) isWrite (H.FailWith (Errno 5))
      first ← removeAt svc lease (tile 3 4 5) Nothing >>= expectRight >>= await svc
      first `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIo _))) → True; _ → False
      found ← readCell svc lease (tile 3 4 5)
      (cellIs found, cellRevision found) `shouldBe` (False, Revision 0)
      view ← inspectArena svc lease >>= maybe (fail "arena vanished") pure
      viewPaused view `shouldBe` [CondIo]
      second ← removeAt svc lease (tile 6 6 6) Nothing >>= expectRight >>= await svc
      second `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIo _))) → True; _ → False
      status ← arenaStatus svc lease >>= expectRight
      statusStorage status `shouldBe` StoragePaused [CondIo]
      atRest svc
      settleChecks svc

  it "keeps more than four accepted removals waiting with no transaction credit, then commits them all" $
    withProbedService defaultConfig $ \_ svc → do
      (_, lease) ← openGround svc "main"
      atRest svc
      -- what the bank holds at rest: the storage service's record of the arena's backing
      rest ← atomically (inspectEditBankSTM svc)
      hosts ← forM [0 .. 5 ∷ Integer] $ \x → do
        host ← newHost False
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile x 0 3) Nothing)
        pure host
      -- every removal is staged and waits for its host; none holds the transaction's RAM
      forM_ hosts $ \host → waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- the reveal chain has staged the chunk the removals loaded
      chainIdle svc lease
      bank ← atomically (inspectEditBankSTM svc)
      (lgStagingForeground bank, lgControlReserved bank) `shouldBe` (0, lgControlReserved rest)
      forM_ hosts grant
      forM_ hosts $ \host → waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
      results ← mapM settledOf hosts
      [r | [Succeeded (ARemoved r)] ← results] `shouldSatisfy` ((== 6) . length)
      atRest svc
      settleChecks svc

  it "grows the allowance: equal succeeds unchanged, smaller is storage_size_not_increased, larger commits with the cap" $
    withProbedService defaultConfig $ \_ svc → do
      (_, lease) ← openGround svc "main"
      let mib = 1024 * 1024 ∷ Integer
      equal ← growArena svc lease (toInteger minAllowanceBytes) >>= expectRight >>= await svc
      fmap grownChanged equal `shouldBe` Right False
      larger ← growArena svc lease (128 * mib) >>= expectRight >>= await svc
      fmap (\a → (grownAllowance a, grownChanged a)) larger `shouldBe` Right (fromInteger (128 * mib), True)
      smaller ← growArena svc lease (64 * mib) >>= expectRight >>= await svc
      smaller `shouldSatisfy` \case Left (Failed (StorageFailed (FaultSizeNotIncreased _ _))) → True; _ → False
      status ← arenaStatus svc lease >>= expectRight
      (statusReservedBytes status, statusPendingReservedBytes status) `shouldBe` (128 * fromIntegral mib, 0)
      atRest svc
      settleChecks svc

  it "settles a growth whose reservation is refused as reservation_failed, keeps the old cap, and grows on a later request" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      let mib = 1024 * 1024 ∷ Integer
      H.addRule probe 1 isReserve (H.FailWith (Errno 28))
      failed ← growArena svc lease (128 * mib) >>= expectRight >>= await svc
      failed `shouldSatisfy` \case Left (Failed (StorageFailed (FaultReservation _))) → True; _ → False
      kept ← arenaStatus svc lease >>= expectRight
      (statusReservedBytes kept, statusPendingReservedBytes kept) `shouldBe` (minAllowanceBytes, 0)
      atRest svc
      grown ← growArena svc lease (128 * mib) >>= expectRight >>= await svc
      fmap grownAllowance grown `shouldBe` Right (fromInteger (128 * mib))
      settleChecks svc

  it "cancels a growth while its reservation is held: it settles once, and the reservation's extra is given back when it returns" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      gate ← H.addGate probe isReserve
      host ← newHost True
      flip finally (H.openGate gate) $ do
        request ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (128 * 1024 * 1024))
        H.awaitReached gate 1
        cancel svc request `shouldReturn` CancelWon
      _ ← waitFor (readTVar (hostSettled host) >>= \s' → if null s' then retry else pure s')
      settledOf host `shouldReturn` [Cancelled]
      atRest svc
      status ← arenaStatus svc lease >>= expectRight
      (statusReservedBytes status, statusPendingReservedBytes status) `shouldBe` (minAllowanceBytes, 0)
      settleChecks svc

  it "keeps an obtained extra pending, charged and visible when giving it back fails, and releases it before the growth goes on" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      let mib = 1024 * 1024 ∷ Integer
      gate ← H.addGate probe isReserve
      host ← newHost True
      flip finally (H.openGate gate) $ do
        _ ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (128 * mib))
        H.awaitReached gate 1
        -- the host is no longer eligible when the decision comes: the obtained extra is given back,
        -- and giving it back fails (the growth's own length is set first, then the release's)
        atomically (writeTVar (hostEligible host) False)
        H.addRuleAfter probe 1 1 isSetLength (H.FailWith (Errno 5))
      waitFor $ heldStatusSTM svc lease >>= \st →
        check (statusPendingReservedBytes st > 0)
      held ← arenaStatus svc lease >>= expectRight
      statusReservedBytes held `shouldBe` minAllowanceBytes
      -- the host is eligible again: the growth contends again, releases the pending extra first, and grows
      grant host
      _ ← waitFor (readTVar (hostSettled host) >>= \s' → if null s' then retry else pure s')
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (AGrown a)] → grownAllowance a == fromInteger (128 * mib); _ → False)
      grownStatus ← arenaStatus svc lease >>= expectRight
      (statusReservedBytes grownStatus, statusPendingReservedBytes grownStatus) `shouldBe` (fromInteger (128 * mib), 0)
      atRest svc
      settleChecks svc

  it "releases a pending extra on an explicit retry, under the slot, and answers it" $
    withProbedService defaultConfig $ \probe svc → do
      (_, lease) ← openGround svc "main"
      gate ← H.addGate probe isReserve
      host ← newHost True
      growth ← flip finally (H.openGate gate) $ do
        growth ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (128 * 1024 * 1024))
        H.awaitReached gate 1
        atomically (writeTVar (hostEligible host) False)
        H.addRuleAfter probe 1 1 isSetLength (H.FailWith (Errno 5))
        pure growth
      waitFor $ heldStatusSTM svc lease >>= \st →
        check (statusPendingReservedBytes st > 0)
      -- the growth's slot work has ended (its extra was given back and that failed): only then is the extra
      -- pending for a retry to release (while the growth still holds it, it is reported pending too)
      atRest svc
      retried ← retryArena svc lease >>= expectRight >>= await svc
      fmap retriedRemaining retried `shouldBe` Right []
      status ← arenaStatus svc lease >>= expectRight
      (statusReservedBytes status, statusPendingReservedBytes status) `shouldBe` (minAllowanceBytes, 0)
      cancel svc growth `shouldReturn` CancelWon
      atRest svc
      settleChecks svc

  it "answers a retry of a ready arena idempotently, and refuses growth and retry to an attached lease" $
    withProbedService defaultConfig $ \_ svc → do
      (_, lease) ← openGround svc "main"
      retried ← retryArena svc lease >>= expectRight >>= await svc
      fmap (\a → (retriedCleared a, retriedRemaining a)) retried `shouldBe` Right ([], [])
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      growArena svc attached (128 * 1024 * 1024) >>= \r → refusedWith r `shouldBe` Just RefusedAuthority
      retryArena svc attached >>= \r → refusedWith r `shouldBe` Just RefusedAuthority
      settleChecks svc

  it "closes an arena while its write is held: the request ends once, the write drains, then the file closes" $
    withProbedService defaultConfig $ \probe svc → do
      (client, lease) ← openGround svc "main"
      gate ← H.addGate probe isWrite
      host ← newHost True
      -- the gate is opened whatever happens: a held write would otherwise keep the service's drain waiting
      flip finally (H.openGate gate) $ do
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 3 4 5) Nothing)
        H.awaitReached gate 1
        endClient svc client
        -- the close settles the removal once (the owner does it on its next step), with the write still held:
        -- as the arena's closure or as a cancellation of its in-flight transaction (the sweep's outcomes)
        _ ← waitFor (readTVar (hostSettled host) >>= \s' → if null s' then retry else pure s')
        settledOf host >>= (`shouldSatisfy` (`elem` [[Failed ArenaClosed], [Cancelled]]))
      atRest svc
      inspectBacked svc >>= (`shouldBe` [])
      settleChecks svc

  describe "an open's own allowance (openGeneratedArenaOptions)" $ do
    let mib = 1024 * 1024 ∷ Integer
        openWith svc client name bytes = openGeneratedArenaOptions svc client name groundSpec (OpenOptions bytes)
    it "takes the service's own allowance when none is named, and reserves a named minimum or larger one exactly" $
      withProbedService defaultConfig $ \probe svc → do
        -- the production configuration's own allowance is the 1 GiB default; this service's is its configured 64 MiB
        specAllowanceBytes (configStore defaultConfig) `shouldBe` 1024 * mib
        client ← okOf (registerClient svc)
        forM_ [("own", Nothing, 64 * mib), ("minimum", Just (64 * mib), 64 * mib), ("larger", Just (96 * mib), 96 * mib)] $ \(name, asked, expected) → do
          H.clearEvents probe
          lease ← okOf (openWith svc client name asked) >>= await svc >>= expectSuccess
          status ← arenaStatus svc lease >>= expectRight
          toInteger (statusReservedBytes status) `shouldBe` expected
          -- the reservation the backend made is the arena's allowance and nothing else
          reserved ← (\seen → [len | OpReserveRange _ len ← seen]) <$> H.events probe
          toInteger (sum reserved) `shouldSatisfy` (\n → n > 0 && n <= expected)
          releaseLease svc lease >>= (`shouldBe` Right ())
        settleChecks svc

    it "refuses an allowance below the minimum, not a whole number of MiB, or past the offset limit before admission, with nothing opened or claimed" $
      withProbedService defaultConfig {configStore = (configStore defaultConfig) {specAllowanceBytes = 64 * mib, specOffsetLimit = 128 * mib}} $ \probe svc → do
        client ← okOf (registerClient svc)
        H.clearEvents probe
        forM_ [63 * mib, 64 * mib + 1, 64 * mib + 4096, 129 * mib, 2 ^ (63 ∷ Int), 0, -1] $ \bytes → do
          refused ← openWith svc client "main" (Just bytes)
          refusedWith refused `shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False
        -- no request, no name claim, no file: the name is free, and the backend made no native call
        H.events probe >>= (`shouldBe` [])
        (fmap censusRequests . atomically . inspectCensusSTM) svc >>= (`shouldSatisfy` null)
        _ ← okOf (openWith svc client "main" (Just (128 * mib))) >>= await svc >>= expectSuccess
        settleChecks svc

    it "opens an arena that accepts exact corner contents with its own allowance where the service funds them, which every live lease answers beside an ordinary arena's, and refuses it whole where it does not" $ do
      withService (accepting defaultConfig) $ \svc → do
        client ← okOf (registerClient svc)
        lease ← okOf (openGeneratedArenaCorners svc client "exact" groundSpec AcceptExactCorners (OpenOptions (Just (96 * mib)))) >>= await svc >>= expectSuccess
        statusReservedBytes <$> (arenaStatus svc lease >>= expectRight) `shouldReturn` fromInteger (96 * mib)
        plain ← okOf (openWith svc client "plain" Nothing) >>= await svc >>= expectSuccess
        other ← okOf (registerClient svc)
        attached ← okOf (attachArena svc other "exact") >>= await svc >>= expectSuccess
        let accepts = atomically . exactCornersSTM svc
        mapM accepts [lease, attached, plain] `shouldReturn` [Right AcceptExactCorners, Right AcceptExactCorners, Right RefuseExactCorners]
        okOf (releaseLease svc attached)
        accepts attached `shouldReturn` Left RefusedAuthority
        settleChecks svc
      withService defaultConfig $ \svc → do
        client ← okOf (registerClient svc)
        let accounts = atomically ((,) <$> inspectRetainedChargesSTM svc <*> (censusRequests <$> inspectCensusSTM svc))
        void (okOf (openWith svc client "taken" Nothing) >>= await svc >>= expectSuccess)
        atStart ← accounts
        -- a name in use and a generator that is refused or throws change nothing: neither is looked at
        forM_ [("main", groundSpec), ("taken", groundSpec), ("main", groundSpec {genLowest = 200}), ("main", groundSpec {genMaterialName = \_ → error "a name was asked for"})] $ \(name, spec') → do
          refused ← openGeneratedArenaCorners svc client name spec' AcceptExactCorners defaultOpenOptions
          refusedWith refused `shouldBe` Just (RefusedInvalid "the service sets nothing aside for exact corner contents")
        accounts >>= (`shouldBe` atStart)
        -- the name is free
        void (okOf (openWith svc client "main" Nothing) >>= await svc >>= expectSuccess)
        settleChecks svc

  it "opens an arena of a configured larger allowance and reserves it" $
    withProbedService defaultConfig {configStore = defaultStoreSpec {specAllowanceBytes = 2 * toInteger minAllowanceBytes}} $ \_ svc → do
      (_, lease) ← openGround svc "main"
      status ← arenaStatus svc lease >>= expectRight
      statusReservedBytes status `shouldBe` 2 * minAllowanceBytes
      settleChecks svc
