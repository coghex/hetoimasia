-- | Accounting and lifetime hardening: the cases a first review of the service
-- reproduced, each as an example that fails without its fix.
module Test.TerrainRuntime.Hardening (spec) where

import Control.Concurrent (killThread, throwTo, yield)
import Control.Concurrent.MVar
import Control.Concurrent.STM
import Control.Exception (ErrorCall (..), ExceptionWithContext (..), Exception (..), SomeException, asyncExceptionFromException, asyncExceptionToException, catch, finally, fromException, throwIO, try)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (find)
import qualified Data.Map.Strict as Map
import Control.Monad (forM, forM_, void, when)
import qualified Data.Text as T
import Hetoimasia.Foundation.Failure (catchSTMRestarting)
import Hetoimasia.Foundation.Log (LogEntry (..), LogLevel (..), callbackSink, defaultLogFilter, mkLogger, unsafeComponent)
import Hetoimasia.Terrain.Cell (zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, decomposeTile, mkLocalCoord)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Resident (residentCell)
import Hetoimasia.Foundation.Resource (cleanupFailureException, cleanupFailures)
import Hetoimasia.Foundation.Worker (withWorkerGroup)
import Hetoimasia.Runtime.Logging (withLoggingLifetime)
import Hetoimasia.Runtime.Supervision (checkRuntime, withSupervision)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Supervised (supervisedOwner)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThread)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Test.TerrainRuntime.Fixtures
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Usage (usageSTM)

spec ∷ Spec
spec = describe "Accounting and lifetime hardening" $ do
  it "keeps the residency that loads and evictions made while a commit waits for its grant" $
    withService (tightGroundConfig (2, 1, 2) 1 4096) $ \svc → do
      (_, lease) <- openGround svc "main"
      host <- newHost False
      _ <- okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 1 0 1) Nothing)
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- Loads and the evictions they force happen while the removal is staged.
      let others = [(x, 0, z) | x ← [16, 32 .. 384], z ← [0, 32]]
      forM_ others $ \(x, y, z) → readCell svc lease (tile x y z)
      grant host
      _ <- waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s)
      -- The reveal chain's work after the loads and the commit runs out, so nothing moves between the two readings.
      waitDrain (backedQuiescentSTM svc >>= check >> inspectModelSTM svc >>= check . null . modelJobs)
      view <- inspectArena svc lease >>= maybe (fail "arena vanished") pure
      model <- inspectModel svc
      let resident = map regionCoord (modelRegions model)
      -- What is resident agrees with the model for every cell touched: nothing
      -- loaded meanwhile was lost, and nothing evicted meanwhile came back.
      forM_ ((1, 0, 1) : others) $ \(x, y, z) → do
        let at = tile x y z
            (inRegion, _) = decomposeTile at
            known = either (const False) (maybe False (const True)) (residentCell (viewPalette view) (viewResident view) at)
        (at, known) `shouldBe` (at, inRegion `elem` resident)
      settleChecks svc

  it "demands several intervals of one column and measures the load once per column" $
    withService defaultConfig $ \svc → do
      (client, lease) <- openGround svc "main"
      view <- okOf (openView svc client)
      let cellAtLevel z = either (error . show) coverageTile (mkLocalCoord 0 0 z)
          sparse = foldr1 coverageUnion (map cellAtLevel [0, 2, 4])
      _ <- okOf (setViewDemand svc view lease [RegionDemand (RegionCoord 0 0 0) sparse False])
      waitDrain (inspectModelSTM svc >>= \m → check (null (modelJobs m) && all (null . viewPending) (modelViews m)))
      inspectDefects svc >>= (`shouldBe` [])
      -- The owner survived and still serves explicit work.
      answer <- readCell svc lease (tile 0 0 2)
      cellIs answer `shouldBe` False
      settleChecks svc

  it "refuses a column range past the level limit before enumerating it, and accepts the limit exactly" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "main"
      forM_ [range 0 8193, range (-(2 ^ (62 ∷ Int))) (2 ^ (62 ∷ Int)), range 1 8194] $ \wide →
        columnAt svc lease (column 0 0) wide >>= \r → refusedWith r `shouldSatisfy` \found → case found of Just (RefusedInvalid _) → True; _ → False
      exact <- okOf (columnAt svc lease (column 0 0) (range 1 8193)) >>= await svc >>= expectSuccess
      length (columnAnswerRuns exact) `shouldSatisfy` (> 0)
      zRangeLo (range 1 8193) `shouldBe` 1
      settleChecks svc

  it "fails a request and ends the owner when a readiness callback fails, committing nothing" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "main"
      loaded <- readCell svc lease (tile 1 1 1)
      cellRevision loaded `shouldBe` Revision 0
      let (held, _) = decomposeTile (tile 1 1 1)
      host <- newHost True
      let failing = (hostEndpoint svc Nothing host) {endpointReady = throwSTM (ErrorCall "ready failed")}
      outcome <- withSnapshot svc lease [held] $ \_ → do
        _ <- okOf (removeWith svc failing lease (tile 1 1 1) Nothing)
        awaitOwnerStopped svc
        settledOf host `shouldReturn` [Failed ArenaClosed]
        model <- inspectModel svc
        [(arenaRevision a, arenaRetainedBytes a) | a ← modelArenas model] `shouldBe` [(Revision 0, 0)]
        inspectDefects svc
      case outcome of
        Right (ProviderDefect _ : _) → pure ()
        other → expectationFailure ("expected a provider defect first, got " <> show other)

  it "retries pending camera demand when a borrow is released, without another admission" $
    -- Holds and a whole region's extent, so that the two regions the borrow holds are charged most of what the camera may use and leave
    -- it less than one region's load. The demanded regions need no chunk, so nothing else of theirs is waited for.
    withService (tightGroundConfig (16, 16, 32) 0 4096) $ \svc → do
      (client, lease) <- openFlat svc "main"
      view <- okOf (openView svc client)
      let oneCellOf (x, z) = let (area, local) = decomposeTile (tile x 0 z) in RegionDemand area (coverageTile local) False
          held = [(0, 0), (16, 0)]
          wanted = [oneCellOf (x, z) | x ← [32, 48, 64, -16, -32, -48, 80, 96], z ← [0, 32]]
      forM_ held $ \(x, z) → readCell svc lease (tile x 0 z)
      let heldRegions = [fst (decomposeTile (tile x 0 z)) | (x, z) ← held]
      outcome <- withSnapshot svc lease heldRegions $ \_ → do
        receipt <- okOf (setViewDemand svc view lease wanted)
        waitDrain (inspectModelSTM svc >>= \m → check (null [() | j ← modelJobs m, jobPhase j /= JobQueued && jobPhase j /= JobWaiting]))
        pendingWhileHeld <- concatMap viewPending . modelViews <$> inspectModel svc
        pure (receipt, pendingWhileHeld)
      demanded <- case outcome of
        Right (receipt, stillPending) → do
          -- What the description's length cuts is not held back by the borrow: it is no part of the demand. What was retained is, and with
          -- nothing left to run it is still pending: only the borrow keeps it so.
          let retainedDemand = receiptAdmitted receipt <> receiptPending receipt
          length retainedDemand `shouldBe` 4
          length (receiptTruncated receipt) `shouldBe` length wanted - 4
          stillPending `shouldSatisfy` (not . null)
          stillPending `shouldSatisfy` all (`elem` retainedDemand)
          pure retainedDemand
        Left refused → fail (show refused)
      -- The borrow is released; nothing else is admitted. The owner retries on its own.
      waitDrain (inspectModelSTM svc >>= \m → check (all (null . viewPending) (modelViews m) && null (modelJobs m)))
      resident <- map regionCoord . modelRegions <$> inspectModel svc
      filter (`notElem` resident) demanded `shouldBe` []
      inspectDefects svc >>= (`shouldBe` [])
      settleChecks svc

  it "refuses an unbounded name and a borrow that names more regions than a hold may, before enumerating them" $
    withService defaultConfig $ \svc → do
      (client, lease) <- openGround svc "main"
      openGeneratedArena svc client "" groundSpec >>= \r → refusedWith r `shouldSatisfy` isInvalid
      openGeneratedArena svc client (T.replicate 257 "x") groundSpec >>= \r → refusedWith r `shouldSatisfy` isInvalid
      attachArena svc client (T.replicate 100000 "y") >>= \r → refusedWith r `shouldSatisfy` isInvalid
      okOf (openGeneratedArena svc client (T.replicate 256 "z") groundSpec) >>= void . await svc
      let regions = [RegionCoord (fromIntegral x) 0 0 | x ← [0 .. 100000 ∷ Int]]
      withSnapshot svc lease regions (\_ → pure ()) >>= \r → r `shouldSatisfy` either (const True) (const False)
      settleChecks svc

  it "ends the owner and settles everything once when an eligibility callback fails" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "main"
      host <- newHost True
      let failing = (hostEndpoint svc Nothing host) {endpointEligible = throwSTM (ErrorCall "eligibility failed")}
      _ <- okOf (cellWith svc failing lease (tile 1 1 1))
      awaitOwnerStopped svc
      settledOf host `shouldReturn` [Failed ArenaClosed]
      inspectDefects svc >>= \d → d `shouldSatisfy` \found → case found of ProviderDefect _ : _ → True; _ → False
      inspectInvariants svc >>= (`shouldBe` [])

  it "charges every outstanding snapshot's backing, across revisions, until it is released" $ do
    -- A one-cell region's backing is 83 accounted bytes when its cell is solid and 82 when it is air; an edit's untaken result 160; the arena's receipt table is charged
    -- beside them, and the bank is sized to hold it.
    -- The bank holds three snapshots and the edits between them, not a fourth.
    let config = (tightGroundConfig (2, 1, 2) 2 4096) {configRetainedBytes = 325 + receiptTableBytes}
    withService config $ \svc → do
      (client, lease) <- openGround svc "main"
      let (held, _) = decomposeTile (tile 0 0 0)
          borrow k = withSnapshot svc lease [held] k
      residentThroughView svc client lease (tile 0 0 0)
      outcome <- borrow $ \first' → do
        inspectRetained svc >>= (`shouldBe` (receiptTableBytes + 83, receiptTableBytes + 325))
        removeCell' svc lease (tile 0 0 0) >>= (`shouldSatisfy` removeChangedFlag)
        _ <- borrow $ \second → do
          inspectRetained svc >>= (`shouldBe` (receiptTableBytes + 165, receiptTableBytes + 325))
          removeCell' svc lease (tile 1 0 0) >>= (`shouldSatisfy` removeChangedFlag)
          _ <- borrow $ \third → do
            inspectRetained svc >>= (`shouldBe` (receiptTableBytes + 247, receiptTableBytes + 325))
            -- A fourth borrow would retain a further version beside three: refused.
            fourth <- borrow (\_ → pure ())
            fourth `shouldBe` Left (RefusedBusy BusyRetained)
            map snapshotRevision [first', second, third] `shouldBe` [Revision 0, Revision 1, Revision 2]
          pure ()
        pure ()
      outcome `shouldBe` Right ()
      -- Everything released: nothing is charged.
      inspectRetained svc >>= (`shouldBe` (receiptTableBytes + 0, receiptTableBytes + 325))
      settleChecks svc

  it "does not return while a borrower holds a snapshot after the owner failed" $ do
    events <- newMVar ([] ∷ [String])
    let note e = modifyMVar_ events (pure . (e :))
    boxed <- newEmptyMVar
    holding <- newEmptyMVar
    bodyDone <- newEmptyMVar
    release <- newEmptyMVar
    exited <- newEmptyMVar
    let served = do
          withService defaultConfig $ \svc → do
            (_, lease) <- openGround svc "main"
            _ <- readCell svc lease (tile 3 4 5)
            putMVar boxed (svc, lease)
            bounded (readMVar holding)
            host <- newHost True
            let failing = (hostEndpoint svc Nothing host) {endpointSettle = \_ → throwSTM (ErrorCall "host defect")}
            _ <- okOf (removeWith svc failing lease (tile 1 1 1) Nothing)
            awaitOwnerStopped svc
            note "body done"
            putMVar bodyDone ()
          note "service returned"
          putMVar exited ()
        borrower = do
          (svc, lease) <- bounded (readMVar boxed)
          let (borrowed, _) = decomposeTile (tile 3 4 5)
          void $ withSnapshot svc lease [borrowed] $ \_ → do
            putMVar holding ()
            readMVar release
            note "borrow finished"
    withOwnedThread served $ \_ waitServed →
      withOwnedThread borrower $ \_ waitBorrower → do
        bounded (readMVar bodyDone)
        tryReadMVar exited `shouldReturn` Nothing
        putMVar release ()
        bounded waitBorrower
        bounded waitServed
    chronological <- reverse <$> readMVar events
    chronological `shouldBe` ["body done", "borrow finished", "service returned"]

  forM_ [("a cancellation (ThreadKilled)", killIt), ("any other asynchronously delivered exception (ErrorCall)", errorIt)] $ \(label, interrupt) →
   it ("keeps draining under " <> label <> " while a borrower is outstanding, and delivers it afterwards") $ do
    events <- newMVar ([] ∷ [String])
    let note e = modifyMVar_ events (pure . (e :))
    boxed <- newEmptyMVar
    holding <- newEmptyMVar
    bodyDone <- newEmptyMVar
    release <- newEmptyMVar
    let served =
          ( withService defaultConfig $ \svc → do
              (_, lease) <- openGround svc "main"
              _ <- readCell svc lease (tile 3 4 5)
              putMVar boxed (svc, lease)
              bounded (readMVar holding)
              putMVar bodyDone svc
          )
            `catch` (\e → note "service exited" >> throwIO (e ∷ SomeException))
        borrower = do
          (svc, lease) <- bounded (readMVar boxed)
          let (borrowed, _) = decomposeTile (tile 3 4 5)
          void $ withSnapshot svc lease [borrowed] $ \_ → do
            putMVar holding ()
            readMVar release
            note "borrow finished"
    withOwnedThread served $ \thread waitServed →
      withOwnedThread borrower $ \_ waitBorrower → do
        svc <- bounded (readMVar bodyDone)
        waitFor (serviceAdmitting svc >>= check . not)
        refusedWith <$> registerClient svc >>= (`shouldBe` Just RefusedClosed)
        -- The service is draining behind the borrower; the interruption arrives.
        interrupt thread
        readMVar events `shouldReturn` []
        putMVar release ()
        bounded waitBorrower
        bounded waitServed
    chronological <- reverse <$> readMVar events
    chronological `shouldBe` ["borrow finished", "service exited"]

  it "returns only after the owner's last record when it is cancelled just as the owner has started" $ do
    events <- newMVar ([] ∷ [String])
    let note e = modifyMVar_ events (pure . (e :))
    started <- newEmptyMVar
    let logger = mkLogger defaultLogFilter (callbackSink (\entry → if entryMessage entry == "terrain owner stopped" then note "owner log: stopped" else pure ()))
        served =
          withWorkerGroup $ \group →
            ( withStoragePort $ \port → withTerrainService (smallestStore defaultConfig) (Ports alwaysAdmitting (signalling group started) logger noProbe port) (\_ → atomically retry)
                `catch` (\e → note "service returned" >> throwIO (e ∷ SomeException))
            )
    withOwnedThread served $ \thread waitServed → do
      bounded (readMVar started)
      killThread thread
      bounded waitServed
    chronological <- reverse <$> readMVar events
    chronological `shouldBe` ["owner log: stopped", "service returned"]

  forM_ pointsOfWork $ \(label, (config, open), selects, scenario) →
   it ("retires every in-flight account when the owner is interrupted " <> label) $ do
    armed <- newTVarIO False
    verdict <- newEmptyMVar
    let probe = Probe $ \point → do
          fire <- atomically (readTVar armed >>= \a → if a && selects point then writeTVar armed False >> pure True else pure False)
          when fire (throwIO OwnerInterrupted)
    -- The interruption ends the owner and the worker group reports it when the
    -- service's scope ends, so the checks run inside it and their verdict is
    -- carried out through a box.
    _ <- try @SomeException $
      withServiceUsing config alwaysAdmitting probe $ \svc → do
        checks <- try @SomeException $ do
          (_, lease) <- open svc "main"
          scenario svc lease (atomically (writeTVar armed True))
          bounded (awaitOwnerStopped svc)
          model <- inspectModel svc
          -- Nothing is left reserved, running, transferring or retiring.
          ( modelJobs model, modelRequests model, [regionCoord r | r ← modelRegions model], [arenaId a | a ← modelArenas model]
            , [ledgerReserved (bankLedger model b) | b ← [ResidentBank, EditBank, StagingBank]], slotInUse model LoadJobSlot )
            `shouldBe` ([], [], [], [], [0, 0, 0], 0)
          inspectInvariants svc >>= (`shouldBe` [])
        putMVar verdict checks
    readMVar verdict >>= either throwIO pure

  it "attaches the cleanup's defects to the failure the owner already has" $ do
    armed <- newTVarIO False
    let probe = Probe $ \point → case point of
          PointJob _ _ → do
            fire <- atomically (readTVar armed >>= \a → writeTVar armed False >> pure a)
            when fire (throwIO (ErrorCall "the owner failed first"))
          _ → pure ()
    outcome <- try $
      withLoggingLifetime quiet $ \lifetime →
        withSupervision lifetime $ \control →
          withStoragePort $ \port → withTerrainService (smallestStore defaultConfig) (Ports alwaysAdmitting (supervisedOwner control) quiet probe port) $ \svc → do
            (_, lease) <- openGround svc "main"
            bad <- newHost False
            let failing = (hostEndpoint svc Nothing bad) {endpointSettle = \_ → throwSTM (ErrorCall "closure callback failed")}
            _ <- okOf (cellWith svc failing lease (tile 1 1 1))
            waitFor (readTVar (hostReady bad) >>= \n → check (n >= 1))
            atomically (writeTVar armed True)
            -- A new load fails the owner; closing then fails the pending request's callback too.
            _ <- okOf (cellAt svc lease (tile 40 40 40))
            awaitOwnerStopped svc
            checkRuntime control
    case outcome of
      Left failure → do
        fromException failure `shouldBe` Just (ErrorCall "the owner failed first")
        let evidence = [fromException inner | f ← cleanupFailures failure, let ExceptionWithContext _ inner = cleanupFailureException f]
        evidence `shouldSatisfy` any (\e → case e of Just (ProviderDefect _) → True; _ → False)
      Right () → expectationFailure "the supervised run ended cleanly although the owner failed"

  it "keeps an untaken removal result's bytes charged in the retained bank until it is taken" $
    withService (defaultConfig {configRetainedBytes = 330 + receiptTableBytes}) $ \svc → do
      (_, lease) <- openGround svc "main"
      hostA <- newHost True
      hostB <- newHost True
      a <- okOf (removeWith svc (hostEndpoint svc Nothing hostA) lease (tile 1 1 1) Nothing)
      b <- okOf (removeWith svc (hostEndpoint svc Nothing hostB) lease (tile 1 1 1) Nothing)
      waitFor (readTVar (hostSettled hostA) >>= \x → check (not (null x)))
      waitFor (readTVar (hostSettled hostB) >>= \x → check (not (null x)))
      -- One result changed the cell, one was a no-op: both are held, 160 bytes each.
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 320, receiptTableBytes + 330))
      removeAt svc lease (tile 2 2 2) Nothing >>= \r → fmap isBusy (refusedWith r) `shouldBe` Just True
      model <- inspectModel svc
      -- The model holds nothing for them; the retained bank does.
      slotInUse model CommandSlot `shouldBe` 0
      retire svc a
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 160, receiptTableBytes + 330))
      next' <- okOf (removeAt svc lease (tile 2 2 2) Nothing)
      _ <- await svc next'
      retire svc b
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 0, receiptTableBytes + 330))
      settleChecks svc

  it "gives a result back, and a lease up, inside the caller's own transaction, as retire and releaseLease do" $
    withService (defaultConfig {configRetainedBytes = 330 + receiptTableBytes}) $ \svc → do
      (_, lease) <- openGround svc "main"
      host <- newHost True
      request <- okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 1 1 1) Nothing)
      waitFor (readTVar (hostSettled host) >>= \x → check (not (null x)))
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 160, receiptTableBytes + 330))
      -- one transaction of the caller's: the result is retired and nothing else of the caller's is written
      flag <- newTVarIO False
      atomically (retireSTM svc request >> writeTVar flag True)
      readTVarIO flag `shouldReturn` True
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 0, receiptTableBytes + 330))
      -- the lease: released in a transaction of the caller's, idempotently, and a lease of another service is refused
      leasesBefore <- heldLeases svc
      released <- atomically (releaseArenaLeaseSTM svc lease)
      released `shouldBe` Right ()
      again <- atomically (releaseArenaLeaseSTM svc lease)
      again `shouldBe` Right ()
      heldLeases svc >>= \remaining → (leasesBefore, remaining) `shouldBe` (1, 0)
      settleChecks svc

  it "gives a result back once when the host's release retires it again, and not at all when the host's transaction is rolled back" $
    withService (defaultConfig {configRetainedBytes = 330 + receiptTableBytes}) $ \svc → do
      (_, lease) <- openGround svc "main"
      host <- newHost True
      request <- okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 1 1 1) Nothing)
      waitFor (readTVar (hostSettled host) >>= \x → check (not (null x)))
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 160, receiptTableBytes + 330))
      -- the host's transaction is abandoned after the retirement: nothing is given back
      abandoned <- try (atomically (retireSTM svc request >> throwSTM (ErrorCall "the host's transaction failed")) ∷ IO ())
      abandoned `shouldBe` Left (ErrorCall "the host's transaction failed")
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 160, receiptTableBytes + 330))
      -- a release guarded as the Lua host guards one, which raises after retiring: only its own writes are undone
      caught <- atomically $
        (retireSTM svc request >> throwSTM (ErrorCall "the release failed"))
          `catchSTMRestarting` \(ErrorCall why) → pure why
      caught `shouldBe` "the release failed"
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 160, receiptTableBytes + 330))
      -- retired by two guarded releases in one transaction, as two credits of one request would: given back once
      atomically $ do
        retireSTM svc request `catchSTMRestarting` \(_ ∷ SomeException) → pure ()
        retireSTM svc request `catchSTMRestarting` \(_ ∷ SomeException) → pure ()
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 0, receiptTableBytes + 330))
      inspectInvariants svc >>= (`shouldBe` [])
      settleChecks svc

  it "reserves a removal's result bytes at admission, so pending removals and snapshots cannot overfill the retained bank" $
    withService (defaultConfig {configRetainedBytes = 330 + receiptTableBytes}) $ \svc → do
      (client, lease) <- openGround svc "main"
      -- The region is loaded first, through a view: every request reserves a record, and a read's does not fit this bank.
      residentThroughView svc client lease (tile 1 1 100)
      h1 <- newHost False
      h2 <- newHost False
      h3 <- newHost False
      let air (x, y, z) host = removeWith svc (hostEndpoint svc Nothing host) lease (tile x y z) Nothing
      -- Two delayed removals reserve 320 bytes; a third does not fit.
      r1 <- okOf (air (1, 1, 100) h1)
      r2 <- okOf (air (1, 1, 101) h2)
      air (1, 1, 102) h3 >>= \r → fmap isBusy (refusedWith r) `shouldBe` Just True
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 320, receiptTableBytes + 330))
      -- A snapshot cannot take space promised to them.
      let (held, _) = decomposeTile (tile 1 1 100)
      withSnapshot svc lease [held] (\_ → pure ()) >>= (`shouldBe` Left (RefusedBusy BusyRetained))
      -- Granting both settles them; the bank was never over its limit.
      forM_ [h1, h2] grant
      forM_ [h1, h2] $ \host → waitFor (readTVar (hostSettled host) >>= \x → check (not (null x)))
      inspectInvariants svc >>= (`shouldBe` [])
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 320, receiptTableBytes + 330))
      retire svc r1
      retire svc r2
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 0, receiptTableBytes + 330))
      settleChecks svc

  it "charges pending opens and attaches against the command slots and the retained bank" $ do
    -- Command slots: two, held by reads, leave none for an attachment.
    withService (groundConfigWith (\limits → limits {specQueuedCommands = 2})) $ \svc → do
      (_, lease) <- openGround svc "main"
      other <- okOf (registerClient svc)
      held1 <- newHost False
      held2 <- newHost False
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing held1) lease (tile 0 0 0))
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing held2) lease (tile 1 0 0))
      attachArena svc (other) "main" >>= \r → fmap isBusy (refusedWith r) `shouldBe` Just True
      settleChecks svc
    -- Delayed attachments hold a slot and a record each: only two fit two slots.
    withService (groundConfigWith (\limits → limits {specQueuedCommands = 2})) $ \svc → do
      (_, _) <- openGround svc "main"
      other <- okOf (registerClient svc)
      hosts <- mapM (const (newHost False)) [1 .. 8 ∷ Int]
      results <- mapM (\host → attachArenaWith svc (hostEndpoint svc Nothing host) other "main") hosts
      length [() | Right _ ← results] `shouldBe` 2
      inspectInvariants svc >>= (`shouldBe` [])
      forM_ hosts grant
      settleChecks svc
    -- And bytes: a 330-byte bank holds two records.
    withService (defaultConfig {configRetainedBytes = 330 + receiptTableBytes}) $ \svc → do
      (_, _) <- openGround svc "main"
      other <- okOf (registerClient svc)
      hosts <- mapM (const (newHost False)) [1 .. 5 ∷ Int]
      results <- mapM (\host → attachArenaWith svc (hostEndpoint svc Nothing host) other "main") hosts
      length [() | Right _ ← results] `shouldBe` 2
      inspectSnapshotBytes svc >>= (`shouldBe` (receiptTableBytes + 320, receiptTableBytes + 330))
      forM_ hosts grant
      settleChecks svc

  it "bounds the registered clients" $
    withService (defaultConfig {configMaxClients = 3}) $ \svc → do
      clients <- mapM (const (registerClient svc)) [1 .. 5 ∷ Int]
      length [() | Right _ ← clients] `shouldBe` 3
      mapM_ (\r → refusedWith r `shouldSatisfy` \found → found == Nothing || found == Just (RefusedBusy BusyClients)) clients
      forM_ [c | Right c ← clients] (endClient svc)
      okOf (registerClient svc) >>= \_ → pure ()
      settleChecks svc

  it "reports an earlier unreported defect beside a later fatal one" $ do
    gate <- newDisarmedGate
    outcome <- try $
      withLoggingLifetime quiet $ \lifetime →
        withSupervision lifetime $ \control →
          withStoragePort $ \port → withTerrainService (smallestStore defaultConfig) (Ports alwaysAdmitting (supervisedOwner control) quiet (gatedProbe (\p → case p of PointStaging _ → True; _ → False) gate) port) (\svc → (do
            (creatorA, leaseA) <- openGround svc "a"
            (_, leaseB) <- openGround svc "b"
            other <- okOf (registerClient svc)
            attachedA <- okOf (attachArena svc other "a") >>= await svc >>= expectSuccess
            badClosure <- newHost False
            let failingClosure = (hostEndpoint svc Nothing badClosure) {endpointSettle = \_ → throwSTM (ErrorCall "closure callback failed")}
            _ <- okOf (cellWith svc failingClosure attachedA (tile 1 1 1))
            waitFor (readTVar (hostReady badClosure) >>= \n → check (n >= 1))
            _ <- pure leaseA
            armGate gate
            badReady <- newHost True
            let failingReady = (hostEndpoint svc Nothing badReady) {endpointReady = throwSTM (ErrorCall "readiness callback failed")}
            _ <- okOf (removeWith svc failingReady leaseB (tile 1 1 1) Nothing)
            awaitReached gate
            -- With the owner held mid-preparation, arena A closes and its callback fails.
            endClient svc creatorA
            openGate gate
            awaitOwnerStopped svc
            checkRuntime control) `finally'` openGate gate)
    case outcome of
      Left failure → do
        let texts = [show inner | f ← cleanupFailures failure, let ExceptionWithContext _ inner = cleanupFailureException f]
        show failure `shouldContain` "readiness callback failed"
        concat texts `shouldContain` "closure callback failed"
      Right () → expectationFailure "the supervised run ended cleanly"

  it "keeps a request that waits to be admitted again charged until it is readmitted or ends" $ do
    -- The bank holds two regions with the dense chunks of this ground and not a third. The surface stands on the region of its top alone;
    -- a pending read of another column (its host not yet eligible, so it holds no removal back) keeps that column's region resident. A
    -- commit that takes the surface's top sends it back for both of its column's regions, which do not fit beside the keeper's, so it
    -- cannot be admitted again. (Three command slots: the waiting request, the keeper and one more read.)
    withServiceUsing (microGroundConfigOver 32 3) alwaysAdmitting noProbe $ \svc → do
      client <- okOf (registerClient svc)
      -- soil and stone by turns, level by level, from level 1 to a sky of 64
      let dense =
            groundSpec
              { genLowest = 1
              , genHighest = 64
              , genSkyLevel = const 64
              , genChunk = \(RegionCoord _ _ z) _ _ → if z `elem` [0, 1] then concat (replicate 16 [SolidStretch 1 Stone FullBlock, SolidStretch 1 Soil FullBlock]) else []
              }
      lease <- okOf (openGeneratedArena svc client "waits" dense) >>= await svc >>= expectSuccess
      (base, _) <- atomically (inspectRetainedChargesSTM svc)
      surfaceHost <- newHost False
      _ <- okOf (surfaceWith svc (hostEndpoint svc Nothing surfaceHost) lease (column 0 0))
      waitFor (readTVar (hostReady surfaceHost) >>= \n → check (n >= 1))
      keeper <- newHost False
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing keeper) lease (tile 16 0 32))
      waitFor (readTVar (hostReady keeper) >>= \n → check (n >= 1))
      do
        _ <- removeCell' svc lease (tile 0 0 63)
        waitFor (inspectReadmissionWaitsSTM svc >>= \n → check (n == 1))
        -- While it waits the model has no record of it, and the retained bank holds a read's
        -- record for it, 384, beside the keeper's, and the suite's account agrees.
        (census, (retained, _), disagreed) <- atomically ((,,) <$> inspectCensusSTM svc <*> inspectRetainedChargesSTM svc <*> usageSTM svc)
        [(censusModelRecord c, censusSettled c) | c ← censusRequests census, not (censusModelRecord c)] `shouldBe` [(False, False)]
        retained `shouldBe` base + 384 + 384
        disagreed `shouldBe` []
        -- It is charged: it holds a command slot, so beside the keeper only one more fits
        -- three, and the state is coherent.
        inspectInvariants svc >>= (`shouldBe` [])
        first' <- okOf (cellAt svc lease (tile 16 0 32))
        cellAt svc lease (tile 16 0 32) >>= \r → fmap isBusy (refusedWith r) `shouldBe` Just True
        void (cancelPending svc first')
        -- Ending the arena ends the request once and returns its charge.
        closeService svc
      settledOf surfaceHost `shouldReturn` [Failed ArenaClosed]
      inspectReadmissionWaits svc `shouldReturn` 0
      inspectInvariants svc >>= (`shouldBe` [])

  it "reserves a read's record at admission, so a read that starts waiting to be admitted again cannot overfill the retained bank" $ do
    -- The bank holds two records, a read's and a removal's. The pending surface query holds
    -- one from admission and a removal whose host is not eligible the other, so a second removal is refused rather
    -- than admitted into room the waiting query will need.
    let bank = 384 + 160 + receiptTableBytes
    withServiceUsing defaultConfig {configRetainedBytes = bank} alwaysAdmitting noProbe $ \svc → do
      (_, lease) <- openGround svc "full"
      surfaceHost <- newHost False
      _ <- okOf (surfaceWith svc (hostEndpoint svc Nothing surfaceHost) lease (column 0 0))
      waitFor (readTVar (hostReady surfaceHost) >>= \n → check (n >= 1))
      removalHost <- newHost False
      first' <- okOf (removeWith svc (hostEndpoint svc Nothing removalHost) lease (tile 0 0 39) Nothing)
      -- the refusal names the figures of the retained bank: all of it, all in use, and the record that does not fit
      removeAt svc lease (tile 0 0 38) Nothing >>= \r → refusedWith r `shouldBe` Just (RefusedBusy (BusyModel (BankFull StagingBank bank bank 160)))
      inspectSnapshotBytes svc `shouldReturn` (bank, bank)
      inspectInvariants svc >>= (`shouldBe` [])
      void (cancel svc first')
      closeService svc

  it "never lets a failing logger replace the defect it was reporting" $ do
    let sink entry = if entryMessage entry == "defect" then throwIO (ErrorCall "the sink failed") else pure ()
        failingLogger = mkLogger defaultLogFilter (callbackSink sink)
    outcome <- try $
      withLoggingLifetime quiet $ \lifetime →
        withSupervision lifetime $ \control →
          withStoragePort $ \port → withTerrainService (smallestStore defaultConfig) (Ports alwaysAdmitting (supervisedOwner control) failingLogger noProbe port) $ \svc → do
            (_, lease) <- openGround svc "main"
            host <- newHost True
            let failing = (hostEndpoint svc Nothing host) {endpointReady = throwSTM (ErrorCall "readiness callback failed")}
            _ <- okOf (removeWith svc failing lease (tile 1 1 1) Nothing)
            awaitOwnerStopped svc
            checkRuntime control
    case outcome of
      Left failure → do
        show failure `shouldContain` "readiness callback failed"
        let evidence = concat [show inner | f ← cleanupFailures failure, let ExceptionWithContext _ inner = cleanupFailureException f]
        evidence `shouldContain` "the sink failed"
      Right () → expectationFailure "the supervised run ended cleanly"

  -- A granted removal is not overtaken by the requests that keep arriving behind it: while the slot
  -- runs it, no later request of its arena is prepared (what it would stage goes stale at that commit,
  -- and it could not commit first), so the removal waits only for the storage jobs already queued
  -- ahead of its own (at most the eight descriptors). The bound is exact: zero preparations of later
  -- requests before its decision, however many arrive (the baseline's '<= 3' was a property of
  -- RAM-only reads; every read now reads the store).
  it "serves a granted removal before any request that arrives behind it is prepared, however many arrive (60)" $ do
    counting <- newIORef False
    captured <- newIORef (0 ∷ Int)
    committedAfter <- newIORef (Nothing ∷ Maybe Int)
    granted <- newTVarIO False
    let probe = Probe $ \point → do
          active <- readIORef counting
          when active $ case point of
            PointCaptured {} → modifyIORef' captured (+ 1)
            PointStaging _ → modifyIORef' captured (+ 1)
            PointGranted (Just _) _ → atomically (writeTVar granted True)
            PointBeforeCommit _ → readIORef captured >>= \seen → modifyIORef' committedAfter (Just . maybe seen id)
            _ → pure ()
    withServiceUsing defaultConfig alwaysAdmitting probe $ \svc → do
      (_, lease) <- openGround svc "main"
      _ <- readCell svc lease (tile 1 1 1)
      removal <- newHost False
      _ <- okOf (removeWith svc (hostEndpoint svc Nothing removal) lease (tile 0 1 1) Nothing)
      waitFor (readTVar (hostReady removal) >>= \n → check (n >= 1))
      writeIORef counting True
      grant removal
      waitFor (readTVar granted >>= check)
      -- behind the granted removal, a run of reads of its arena
      readers <- forM [1 .. 60 ∷ Int] $ \_ → do
        host <- newHost True
        _ <- okOf (cellWith svc (hostEndpoint svc Nothing host) lease (tile 1 1 1))
        pure host
      waitFor (readTVar (hostSettled removal) >>= \x → check (not (null x)))
      readIORef committedAfter `shouldReturn` Just 0
      -- and every read is answered after it, seeing it
      forM_ readers $ \h → waitFor (readTVar (hostSettled h) >>= \x → check (not (null x)))
      settleChecks svc

  -- The window between a removal's eligibility and its grant, of a removal that is ready: it needs no
  -- chunk (the ground states no level) and the slot is free. The owner is held in the middle of a read's
  -- preparation, the removal becomes eligible, and a stream of reads of its arena arrives. From
  -- eligibility to the decision no further preparation runs, however many arrive: while an eligible
  -- transaction can take the slot no new pinned read starts, and once it has the slot nothing behind it
  -- is prepared.
  it "prepares nothing between the eligibility of a removal that needs no chunk and its decision, however many requests keep arriving (60)" $ do
    gate <- newDisarmedGate
    counting <- newIORef False
    captured <- newIORef (0 ∷ Int)
    committedAfter <- newIORef (Nothing ∷ Maybe Int)
    let holding = gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate
        probe = Probe $ \point → do
          active <- readIORef counting
          when active $ case point of
            PointCaptured {} → modifyIORef' captured (+ 1)
            PointStaging _ → modifyIORef' captured (+ 1)
            PointBeforeCommit _ → readIORef captured >>= \seen → modifyIORef' committedAfter (Just . maybe seen id)
            _ → pure ()
          probePoint holding point
    withGatedServiceUsing probe gate $ \svc → do
      (_, lease) <- openFlat svc "main"
      _ <- readCell svc lease (tile 1 1 1)
      removal <- newHost False
      _ <- okOf (removeWith svc (hostEndpoint svc Nothing removal) lease (tile 0 1 1) Nothing)
      waitFor (readTVar (hostReady removal) >>= \n → check (n >= 1))
      -- a read holds the owner in the middle of its preparation
      armGate gate
      first' <- newHost True
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing first') lease (tile 1 1 1))
      awaitReached gate
      -- from here: the removal is eligible, and the stream arrives
      writeIORef counting True
      grant removal
      forM_ [1 .. 60 ∷ Int] $ \_ → do
        host <- newHost True
        okOf (cellWith svc (hostEndpoint svc Nothing host) lease (tile 1 1 1))
      -- nothing of it is decided while the owner is held
      settledOf removal `shouldReturn` []
      openGate gate
      waitFor (readTVar (hostSettled removal) >>= \x → check (not (null x)))
      readIORef committedAfter `shouldReturn` Just 0
      settleChecks svc

  -- The other direction: a stream of grants must not starve a read. A read
  -- admitted amid accepted removals commits before every removal admitted after it (per-arena admission
  -- order holds for the slot too), so its wait is the removals before it, whatever follows.
  it "answers a read admitted amid a stream of removals before any removal admitted after it (8 after, over four regions)" $ do
    probe <- H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor probe) $ \svc → do
      (_, lease) <- openGround svc "main"
      later <- newTVarIO ([] ∷ [Host])
      unsettledAtRead <- newTVarIO ([] ∷ [Bool])
      let removal x = do
            host <- newHost True
            _ <- okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile x 4 3) Nothing)
            pure host
          settle h = waitFor (readTVar (hostSettled h) >>= \x → check (not (null x)))
          removedAt h = settledOf h >>= \case
            [Succeeded (ARemoved answer)] | removeChangedFlag answer → pure (removeRevision answer)
            other → expectationFailure ("a removal settled " <> show other) >> fail "unreachable"
      before' <- forM [0, 1] removal
      forM_ before' settle
      -- the reveal chain loads the chunk across the face the first removal opens: that load too has run out
      waitDrain (backedQuiescentSTM svc >>= check >> inspectModelSTM svc >>= check . null . modelJobs)
      -- the read's page read is held, so it is still to commit while the later removals stage and
      -- become eligible: none of them may take the slot before it
      gate <- H.addGateOnce probe (\case OpReadAt {} → True; _ → False)
      reader <- newHost True
      let endpoint = hostEndpoint svc Nothing reader
          -- in the transaction that settles the read: which of the later removals are still to settle
          readEp = endpoint {endpointSettle = \s → do
            readTVar later >>= mapM (fmap null . readTVar . hostSettled) >>= writeTVar unsettledAtRead
            endpointSettle endpoint s}
      after' <- flip finally (H.openGate gate) $ do
        _ <- okOf (cellWith svc readEp lease (tile 0 9 3))
        H.awaitReached gate 1
        -- both sides of each boundary between the row's first three regions, and the fourth
        after' <- forM [2, 3, 15, 16, 31, 32, 47, 61] removal
        forM_ after' $ \h → waitFor (readTVar (hostReady h) >>= \n → check (n >= 1))
        -- staged and eligible, yet none has committed: the earlier read holds them in admission order
        forM_ after' $ \h → readTVarIO (hostSettled h) `shouldReturn` []
        atomically (writeTVar later after')
        pure after'
      forM_ (reader : after') settle
      -- every later removal was still outstanding when the read settled
      readTVarIO unsettledAtRead `shouldReturn` map (const True) after'
      -- and each request has its own one result: the read answers the content the earlier removals left, which every later one moved
      earlier <- mapM removedAt before'
      moved <- mapM removedAt after'
      settledOf reader >>= \case
        [Succeeded (ACell answer)] → do
          cellRevision answer `shouldBe` maximum earlier
          moved `shouldSatisfy` all (> cellRevision answer)
        other → expectationFailure ("the read settled " <> show other)
      settleChecks svc

  it "dispatches a queued load while every preparation is followed by a cancellation and a replacement, with a view registered" $ do
    -- The stream is driven by the owner's own progress: at each preparation a read is
    -- replaced by another and one more is cancelled while still pending, so the retry
    -- flag is set again before every next choice. The owner is held at the first
    -- preparation while the cold query is submitted, so the load is queued before
    -- the stream begins.
    gate <- newDisarmedGate
    stream <- newIORef (Nothing ∷ Maybe (Service, ArenaLease))
    previous <- newIORef (Nothing ∷ Maybe Request)
    steps <- newIORef (0 ∷ Int)
    jobAt <- newIORef (Nothing ∷ Maybe Int)
    let holding = gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate
        probe = Probe $ \point → do
          probePoint holding point
          case point of
            PointCaptured {} → readIORef stream >>= \case
              Nothing → pure ()
              Just (svc, hot) → do
                n <- readIORef steps
                when (n < 60) $ do
                  writeIORef steps (n + 1)
                  host <- newHost True
                  fresh <- cellWith svc (hostEndpoint svc Nothing host) hot (tile 1 1 1)
                  old <- readIORef previous
                  forM_ old (void . cancel svc)
                  writeIORef previous (either (const Nothing) Just fresh)
                  -- A read cancelled while still pending returns its credits, which is
                  -- what sets the retry flag again.
                  ephemeral <- newHost True
                  doomed <- cellWith svc (hostEndpoint svc Nothing ephemeral) hot (tile 1 1 1)
                  forM_ (either (const Nothing) Just doomed) (void . cancel svc)
            PointJob {} → readIORef steps >>= \n → when (n >= 1) (modifyIORef' jobAt (Just . maybe n id))
            _ → pure ()
    withGatedServiceUsing probe gate $ \svc → do
      (client, hot) <- openGround svc "hot"
      cold <- okOf (openGeneratedArena svc client "cold" groundSpec) >>= await svc >>= expectSuccess
      _ <- okOf (openView svc client)
      _ <- readCell svc hot (tile 1 1 1)
      armGate gate
      starter <- newHost True
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing starter) hot (tile 1 1 1))
      awaitReached gate
      coldHost <- newHost True
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing coldHost) cold (tile 0 0 0))
      writeIORef stream (Just (svc, hot))
      openGate gate
      waitFor (readTVar (hostSettled coldHost) >>= \x → check (not (null x)))
      -- The load ran within a few preparations of the stream starting, however long it is.
      readIORef jobAt >>= \n → n `shouldSatisfy` maybe False (<= 8)
      settleChecks svc

  it "serves an eligible staged commit while a producer keeps cancelling and replacing cache-hit reads" $ do
    -- The removal needs its region's chunk analysed, and reads that arrive while the analysis runs may be prepared meanwhile: none of
    -- them, however long they keep coming, may keep the removal from committing.
    gate <- newDisarmedGate
    stop <- newTVarIO False
    admitted <- newTVarIO (0 ∷ Int)
    cancelled <- newTVarIO (0 ∷ Int)
    withGatedServiceUsing (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) gate $ \svc → do
      (_, lease) <- openGround svc "main"
      _ <- readCell svc lease (tile 1 1 1)
      removal <- newHost False
      _ <- okOf (removeWith svc (hostEndpoint svc Nothing removal) lease (tile 0 1 1) Nothing)
      waitFor (readTVar (hostReady removal) >>= \n → check (n >= 1))
      armGate gate
      first' <- newHost True
      _ <- okOf (cellWith svc (hostEndpoint svc Nothing first') lease (tile 1 1 1))
      awaitReached gate
      grant removal
      -- A producer replaces a cache-hit read with another, over and over, until told to stop. It retires each one it replaces, so that
      -- a read that settled before its cancellation gives its slot back too.
      let produce previous = do
            stopped <- readTVarIO stop
            if stopped
              then pure ()
              else do
                host <- newHost True
                fresh <- cellWith svc (hostEndpoint svc Nothing host) lease (tile 1 1 1)
                either (const (pure ())) (const (atomically (modifyTVar' admitted (+ 1)))) fresh
                forM_ previous $ \old → do
                  found <- cancel svc old
                  retire svc old
                  when (found == CancelWon) (atomically (modifyTVar' cancelled (+ 1)))
                yield
                produce (either (const Nothing) Just fresh)
          -- one more has been counted since
          another count = do
            seen <- readTVarIO count
            waitFor (readTVar count >>= check . (> seen))
      withOwnedThread (produce Nothing) $ \_ stopProducer -> do
        -- reads are admitted and cancelled before the owner goes on, and still admitted once the removal has committed
        another admitted
        another cancelled
        openGate gate
        waitFor (readTVar (hostSettled removal) >>= \x → check (not (null x)))
        another admitted
        atomically (writeTVar stop True)
        stopProducer
      settledOf removal >>= \case
        [Succeeded (ARemoved answer)] → removeChangedFlag answer `shouldBe` True
        other → expectationFailure ("the removal: " <> show other)
      settleChecks svc

  it "gives a queued load its turn while ready requests keep arriving elsewhere" $ do
    -- The owner itself submits one more ready read at every capture until the cold read has settled, so ready work never runs out
    -- before the load has had its turn. It first retires those that have settled, so that every one it submits finds a slot.
    gate <- newDisarmedGate
    stream <- newTVarIO (Nothing ∷ Maybe (IO ()))
    loads <- newTVarIO ([] ∷ [(ArenaId, RegionCoord)])
    let holding = gatedProbe (\p -> case p of PointCaptured {} -> True; _ -> False) gate
        probe = Probe $ \point → do
          probePoint holding point
          case point of
            PointCaptured {} → readTVarIO stream >>= sequence_
            PointJob aid at → atomically (modifyTVar' loads ((aid, at) :))
            _ → pure ()
    withGatedServiceUsing probe gate $ \svc -> do
      (client, hot) <- openFlat svc "hot"
      cold <- okOf (openGeneratedArena svc client "cold" flatSpec) >>= await svc >>= expectSuccess
      warmed <- readCell svc hot (tile 1 1 1)
      -- the hot cell's region is resident and the cold arena holds none
      map regionArena . modelRegions <$> inspectModel svc `shouldReturn` [cellIncarnation warmed]
      outstanding <- newTVarIO (0 ∷ Int)
      refusals <- newTVarIO (0 ∷ Int)
      unretired <- newTVarIO ([] ∷ [(Host, Request)])
      coldSettled <- newTVarIO (Nothing ∷ Maybe (Settlement, Int))
      let hit = do
            (done, waiting) <- readTVarIO unretired >>= partitionM (\(host, _) → not . null <$> readTVarIO (hostSettled host))
            forM_ done (retire svc . snd)
            host <- newHost True
            let ep = hostEndpoint svc Nothing host
            atomically (modifyTVar' outstanding (+ 1))
            submitted <- cellWith svc ep {endpointSettle = \s → endpointSettle ep s >> modifyTVar' outstanding (subtract 1)} hot (tile 1 1 1)
            case submitted of
              Right request → atomically (writeTVar unretired ((host, request) : waiting))
              Left _ → atomically (modifyTVar' outstanding (subtract 1) >> modifyTVar' refusals (+ 1) >> writeTVar unretired waiting)
          partitionM holds = fmap (\marked → ([x | (True, x) ← marked], [x | (False, x) ← marked])) . mapM (\x → (,x) <$> holds x)
      armGate gate
      hit
      awaitReached gate
      -- The owner is held while it prepares a ready read. Now the cold query is admitted, and a run of further ready reads behind it.
      atomically (writeTVar loads [])
      coldHost <- newHost True
      let coldEp = hostEndpoint svc Nothing coldHost
      _ <- okOf (cellWith svc coldEp {endpointSettle = \s → endpointSettle coldEp s >> readTVar outstanding >>= \n → writeTVar coldSettled (Just (s, n))} cold (tile 0 0 0))
      forM_ [1 .. 40 :: Int] $ \_ -> hit
      atomically (writeTVar stream (Just (readTVarIO coldSettled >>= maybe hit (const (pure ())))))
      openGate gate
      (settlement, ready) <- waitFor (readTVar coldSettled >>= maybe retry pure)
      -- The cold read was answered by a load of its region, with ready reads still waiting behind it.
      case settlement of
        Succeeded (ACell answer) → do
          cellMaterial (cellValue answer) `shouldBe` Just ("soil", 15)
          readTVarIO loads >>= (`shouldBe` [(cellIncarnation answer, region 0 0 0)])
        other → expectationFailure ("the cold read: " <> show other)
      ready `shouldSatisfy` (> 0)
      -- and the stream never failed to add one
      readTVarIO refusals `shouldReturn` 0
      waitDrain (readTVar outstanding >>= check . (== 0))
      settleChecks svc

  it "reports a defect recorded during closure to supervision, after every request was settled" $ do
    outcome <- try $
      withLoggingLifetime quiet $ \lifetime →
        withSupervision lifetime $ \control →
          withStoragePort $ \port → withTerrainService (smallestStore defaultConfig) (Ports alwaysAdmitting (supervisedOwner control) quiet noProbe port) $ \svc → do
            (creator, _) <- openGround svc "main"
            other <- okOf (registerClient svc)
            attached <- okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
            good <- newHost False
            bad <- newHost False
            let failing = (hostEndpoint svc Nothing bad) {endpointSettle = \_ → throwSTM (ErrorCall "cleanup failure")}
            _ <- okOf (cellWith svc failing attached (tile 1 1 1))
            _ <- okOf (cellWith svc (hostEndpoint svc Nothing good) attached (tile 2 2 2))
            waitFor (readTVar (hostReady good) >>= \n → check (n >= 1))
            endClient svc creator
            settledOf good `shouldReturn` [Failed ArenaClosed]
            awaitOwnerStopped svc
            checkRuntime control
    case outcome of
      Left failure → fromException failure `shouldSatisfy` \found → case found of Just (ProviderDefect _) → True; _ → False
      Right () → expectationFailure "the supervised run ended cleanly although a closure callback failed"

  it "keeps a settled removal result charged until it is taken, including a no-op" $
    withService (groundConfigWith (\limits → limits {specQueuedCommands = 2})) $ \svc → do
      (_, lease) <- openGround svc "main"
      hostA <- newHost True
      hostB <- newHost True
      a <- okOf (removeWith svc (hostEndpoint svc Nothing hostA) lease (tile 1 1 1) Nothing)
      b <- okOf (removeWith svc (hostEndpoint svc Nothing hostB) lease (tile 1 1 1) Nothing)
      waitFor (readTVar (hostSettled hostA) >>= \x → check (not (null x)))
      waitFor (readTVar (hostSettled hostB) >>= \x → check (not (null x)))
      -- Settled and untaken: the request table still holds both, the model none.
      model <- inspectModel svc
      slotInUse model CommandSlot `shouldBe` 0
      removeAt svc lease (tile 2 2 2) Nothing >>= \r → fmap isBusy (refusedWith r) `shouldBe` Just True
      -- Taking one returns its slot.
      retire svc a
      next' <- okOf (removeAt svc lease (tile 2 2 2) Nothing)
      removed <- await svc next'
      removed `shouldSatisfy` either (const False) (const True)
      retire svc b
      settleChecks svc
  it "logs an arena opening once, and nothing for reads or other operations on the open arena" $ do
    logged <- newIORef []
    let capturing = mkLogger defaultLogFilter (callbackSink (\entry → atomicModifyIORef' logged (\es → (entry : es, ()))))
    arena <- withServiceLogged capturing defaultConfig alwaysAdmitting noProbe $ \svc → do
      (_, lease) <- openGround svc "main"
      top <- okOf (surfaceAt svc lease (column 0 0)) >>= await svc >>= expectSuccess
      forM_ [1, 0] $ \x → okOf (surfaceAt svc lease (column x 0)) >>= await svc >>= expectSuccess
      forM_ [1 :: Int, 2] $ \_ → do
        borrow <- okOf (requestRegionSnapshot svc lease [region 0 0 0]) >>= await svc >>= expectSuccess
        releaseRegionBorrow svc borrow
      _ <- okOf (cellAt svc lease (tile 0 0 0)) >>= await svc >>= expectSuccess
      _ <- okOf (columnAt svc lease (column 0 0) (range 0 4)) >>= await svc >>= expectSuccess
      _ <- okOf (knowledgeAt svc lease (tile 0 0 0)) >>= await svc >>= expectSuccess
      -- removing air changes nothing; a retry has nothing to clear
      removed <- okOf (removeAt svc lease (tile 0 0 100) Nothing) >>= await svc >>= expectSuccess
      removeChangedFlag removed `shouldBe` False
      _ <- okOf (retryArena svc lease) >>= await svc >>= expectSuccess
      settleChecks svc
      pure (surfaceIncarnation top)
    -- read after the service has returned: a settlement is delivered before its diagnostic
    entries <- readIORef logged
    let runtime = unsafeComponent "terrain.runtime"
        line message fields = (Info, runtime, message, Map.fromList fields)
    [(entryLevel e, entryComponent e, entryMessage e, entryFields e) | e ← entries, entryComponent e == runtime]
      `shouldMatchList` [ line "terrain owner started" []
                        , line "arena opened" [("arena", T.pack (show arena))]
                        , line "terrain owner stopped" []
                        ]
    -- the storage backend reports through the same logger; its sizes are the filesystem's
    [(entryLevel e, entryComponent e, entryMessage e) | e ← entries, entryComponent e /= runtime]
      `shouldMatchList` [(Info, unsafeComponent "terrain.storage", message) | message ← ["Backing opened", "Backing closed"]]
  it "never hangs when the owner's startup log fails, and returns only after its last log" $ do
    -- A logger that fails on the owner's first record: the cleanup still runs.
    let failing = mkLogger defaultLogFilter (callbackSink (\entry → if entryMessage entry == "terrain owner started" then throwIO (ErrorCall "sink failed") else pure ()))
    withServiceLogged failing defaultConfig alwaysAdmitting noProbe $ \svc → do
      bounded (awaitClosed svc)
      registerClient svc >>= \r → refusedWith r `shouldBe` Just RefusedClosed
    -- A logger held at the owner's last record: the service cannot return before it.
    arrived <- newEmptyMVar
    releaseLog <- newEmptyMVar
    events <- newMVar ([] ∷ [String])
    let note e = modifyMVar_ events (pure . (e :))
        gated = mkLogger defaultLogFilter (callbackSink (\entry → if entryMessage entry == "terrain owner stopped" then putMVar arrived () >> readMVar releaseLog >> note "owner log done" else pure ()))
        served = do
          withServiceLogged gated defaultConfig alwaysAdmitting noProbe (\_ → pure ())
          note "service returned"
    withOwnedThread served $ \_ waitServed → do
      bounded (readMVar arrived)
      putMVar releaseLog ()
      bounded waitServed
    chronological <- reverse <$> readMVar events
    chronological `shouldBe` ["owner log done", "service returned"]
  where
    finally' action cleanup = (action `catch` (\e → cleanup >> throwIO (e ∷ SomeException))) <* cleanup
    inspectRetained svc = inspectSnapshotBytes svc
    killIt thread = killThread thread
    errorIt thread = throwTo thread (ErrorCall "delivered asynchronously")
    isBusy = \case RefusedBusy _ → True; _ → False
    -- A supervisor that tells the test the owner has started, before returning its control.
    signalling group started = Supervisor $ \definition →
      superviseOwner (standaloneSupervisor group) definition <* tryPutMVar started ()
    pointsOfWork =
      [ ("while a load runs", onFlat, \p → case p of PointJob _ _ → True; _ → False, \svc lease arm → arm >> void (cellAt svc lease (tile 1 0 1)) >> pure ())
      , ("while it captures a read", onGround, \p → case p of PointCaptured {} → True; _ → False, \svc lease arm → arm >> void (cellAt svc lease (tile 1 0 1)) >> pure ())
      , ("while it stages an edit", onGround, \p → case p of PointStaging _ → True; _ → False, \svc lease arm → arm >> void (removeAt svc lease (tile 1 0 1) Nothing) >> pure ())
      , ("at the commit boundary", onGround, \p → case p of PointBeforeCommit _ → True; _ → False, \svc lease arm → arm >> void (removeAt svc lease (tile 1 0 1) Nothing) >> pure ())
      -- (the baseline's 'while a transfer runs': a backed commit transfers nothing; the work in flight
      -- that holds the most is the slot's transaction, just granted with its credits reserved)
      , ("while it holds the mutation slot, its transaction's credits reserved", onGround, \p → case p of PointGranted (Just _) _ → True; _ → False, \svc lease arm → arm >> void (removeAt svc lease (tile 1 0 1) Nothing) >> pure ())
      , ( "while a victim is being released"
        , onGround
        , \p → case p of PointVictim _ _ → True; _ → False
        , \svc lease arm → do
            _ <- arm
            forM_ [(x, z) | x ← [16, 32 .. 384], z ← [0, 32]] $ \(x, z) →
              cellAt svc lease (tile x 0 z) >>= either (const (pure ())) (void . bounded . await svc)
        )
      ]
    -- a load that asks for no chunk: one that does keeps its credits until the worker that makes it lets go, also after the owner has ended
    onFlat = (tightGroundConfig (2, 1, 2) 0 4096, openFlat)
    onGround = (tightGroundConfig (2, 1, 2) 0 4096, openGround)
    isInvalid = \case Just (RefusedInvalid _) → True; _ → False

-- | An asynchronous exception of the test's own, standing for any cancellation of
-- the owner.
data OwnerInterrupted = OwnerInterrupted
  deriving stock (Show)

instance Exception OwnerInterrupted where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | The leases the service holds: its own enumeration of them.
heldLeases ∷ Service → IO Word
heldLeases svc = maybe 0 (fromIntegral . limitRowHeld) . find ((== "leases") . limitRowName) <$> inspectLimits svc

-- | Make a cell's region resident without a request of the arena's own: a view's demand of that cell, withdrawn once the region is
-- resident and no load remains. A view charges the retained bank nothing, so a bank sized for an example's own records need not
-- hold a read's.
residentThroughView ∷ Service → Client → ArenaLease → TileCoord → IO ()
residentThroughView svc client lease at = do
  let (held, local) = decomposeTile at
  view <- okOf (openView svc client)
  _ <- okOf (setViewDemand svc view lease [RegionDemand held (coverageTile local) False])
  waitDrain (inspectModelSTM svc >>= \m → check (held `elem` map regionCoord (modelRegions m) && null (modelJobs m)))
  okOf (clearViewDemand svc view)
  closeView svc view
