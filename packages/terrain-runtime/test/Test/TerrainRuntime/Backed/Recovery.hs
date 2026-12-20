-- | Recovery is decided like publication, and a pending extra has one owner.
--
-- * A condition's record keeps every failing operation and page (bounded), with a generation a new
--   failure moves: a retry certifies a condition only by re-testing every failure recorded for it,
--   and a failure recorded while its probe is in flight makes the probe's result stale.
-- * A failed write is not re-tested by a read: a condition with a failed write is never certified by
--   the read probe.
-- * The clearing commits in the retry's arbitration, with its host's eligibility and its settlement:
--   a retry that is not eligible, or is cancelled, clears nothing.
-- * Once an arena pauses, ordinary work in flight does not publish.
-- * A probe's own failure keeps its classification: a worker failure reaches supervision.
-- * A growth that ends before it is prepared, its extra's give-back failed, leaves the store
--   releasing exactly what the backend keeps pending, and the status counts that extra once.
module Test.TerrainRuntime.Backed.Recovery (spec) where

import Control.Concurrent.STM
import Control.Exception (finally, mask_)
import Control.Monad (unless, void, when)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Residency (modelJobs)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..), IoFailure (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), pageSizeW)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.Fixtures hiding (limitsWith)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Scenes (GroundScene (..), limitsWith, openingA, twoOpeningsGround)

mib ∷ Word64
mib = 1024 * 1024

isRead, isWrite, isReserve, isSetLength ∷ NativeOp → Bool
isRead = \case OpReadAt {} → True; _ → False
isWrite = \case OpWriteAt {} → True; _ → False
isReserve = \case OpReserveRange {} → True; _ → False
isSetLength = \case OpSetFileLength {} → True; _ → False

-- | A read of this page's offset.
readAt ∷ Word64 → NativeOp → Bool
readAt off = \case OpReadAt o _ → o == off; _ → False

-- | The offsets of the pages a read of this cell reads from the file, in the order it reads them
-- (each once): the pages a failure can be injected at.
pagesRead ∷ Paths → Service → ArenaLease → TileCoord → IO [Word64]
pagesRead (Paths ref) svc lease at = do
  atomically (writeTVar ref [])
  _ ← readCell svc lease at
  seen ← reverse <$> readTVarIO ref
  -- only the cell read's own pages: another job of the service may read pages meanwhile
  case dedupe [rid | PointGatherPage rid _ ← seen] of
    [_] → pure (dedupe [n * pageSizeW | PointGatherPage _ (PageNo n) ← seen])
    rids → expectationFailure ("expected the pages of one request, got the pages of " <> show rids) >> fail "unreachable"
  where
    dedupe ∷ Eq a ⇒ [a] → [a]
    dedupe = foldr (\x acc → x : filter (/= x) acc) []

pausedOn ∷ Service → ArenaLease → IO [Condition]
pausedOn svc lease = do
  status ← arenaStatus svc lease >>= expectRight
  pure $ case statusStorage status of
    StoragePaused conditions → conditions
    StorageReady → []

-- | The first @n@ columns of the square of 16 by 16, taken in x and then y: column (3, 4) is among them from 53 on.
columnsOf ∷ Int → [(Integer, Integer)]
columnsOf n = take n [(x, y) | x ← [0 .. 15], y ← [0 .. 15]]

-- | A service whose backend's native calls pass a harness probe, with one arena whose store holds
-- history in 116 columns: the fewest of 'columnsOf' whose tree has a read of column (3, 4) read more
-- than one page (at 115 it reads one).
withTree ∷ (H.Probe → Paths → Service → ArenaLease → IO ()) → IO ()
withTree = withArenaPaths (columnsOf 116)

-- | The pages each request's pinned read submitted, newest first ('PointGatherPage').
newtype Paths = Paths (TVar [Point])

-- | One removal at (3, 4, 5): a read of column (3, 4) reads the store's one page.
withArena ∷ (H.Probe → Service → ArenaLease → IO ()) → IO ()
withArena = withArenaOf [(3, 4)]

withArenaOf ∷ [(Integer, Integer)] → (H.Probe → Service → ArenaLease → IO ()) → IO ()
withArenaOf columns body = withArenaPaths columns (\probe _ → body probe)

withArenaPaths ∷ [(Integer, Integer)] → (H.Probe → Paths → Service → ArenaLease → IO ()) → IO ()
withArenaPaths columns body = do
  probe ← H.newProbe
  ref ← newTVarIO []
  let points = Probe $ \case
        point@PointGatherPage {} → atomically (modifyTVar' ref (point :))
        _ → pure ()
  withServiceSeam quiet defaultConfig alwaysAdmitting points (H.seamFor probe) $ \svc → do
    (_, lease) ← openGround svc "main"
    mapM_ (\(x, y) → removeCell' svc lease (tile x y 5)) columns
    waitDrain (backedQuiescentSTM svc >>= check)
    body probe (Paths ref) svc lease

-- | A write of this page's offset.
writeAt ∷ Word64 → NativeOp → Bool
writeAt off = \case OpWriteAt o _ → o == off; _ → False

-- | A removal whose first page write fails, pausing the arena storage_io: the failing write's offset.
failWrite ∷ H.Probe → Service → ArenaLease → IO Word64
failWrite probe svc lease = do
  H.addRule probe 1 isWrite (H.FailWith (Errno 5))
  failed ← removeAt svc lease (tile 3 4 4) Nothing >>= expectRight >>= bounded . await svc
  pausedOn svc lease `shouldReturn` [CondIo]
  case failed of
    Left (Failed (StorageFailed (FaultIo io))) | Just off ← ioOffset io → pure off
    other → expectationFailure ("expected a write's storage_io, got " <> show other) >> fail "unreachable"

-- | A read of the column that fails, pausing the arena storage_io.
failRead ∷ Service → ArenaLease → IO ()
failRead svc lease = do
  failed ← cellAt svc lease (tile 3 4 6) >>= expectRight >>= bounded . await svc
  failed `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIo _))) → True; _ → False

-- | A read of the column whose page comes back short, recording storage_integrity beside what is
-- recorded already.
invalidRead ∷ H.Probe → Service → ArenaLease → IO ()
invalidRead probe svc lease = do
  H.addRule probe 1 isRead H.ZeroBytes
  failed ← cellAt svc lease (tile 3 4 6) >>= expectRight >>= bounded . await svc
  failed `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIntegrity _))) → True; _ → False

retryAnswer ∷ Service → ArenaLease → IO (Either Settlement RetryAnswer)
retryAnswer svc lease = retryArena svc lease >>= expectRight >>= bounded . await svc

spec ∷ Spec
spec = describe "Recovery decided like publication" $ do
  it "keeps both of two pages that failed, and does not certify the condition while either still fails" $
    withTree $ \probe recorded svc lease → do
      -- the header page fails first, then (while paused, reads go on) another page of the tree
      pages ← pagesRead recorded svc lease (tile 3 4 6)
      (first, lastPage) ← case pages of
        a : rest@(_ : _) → pure (a, last rest)
        _ → expectationFailure ("a read of the column reads fewer than two pages: " <> show pages) >> fail "unreachable"
      -- the first page fails; then (while paused, reads go on) the first reads back and the last fails
      H.addRule probe 1 (readAt first) (H.FailWith (Errno 5))
      failRead svc lease
      H.addRule probe 1 (readAt lastPage) (H.FailWith (Errno 5))
      failRead svc lease
      pausedOn svc lease `shouldReturn` [CondIo]
      -- the first page reads back now, the last does not
      H.addRule probe (-1) (readAt lastPage) (H.FailWith (Errno 5))
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([], [CondIo])
      pausedOn svc lease `shouldReturn` [CondIo]

  it "re-tests a failed write by writing its page again: the condition stays while that page's write keeps failing, though reads succeed" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      -- every later write of that page fails too
      H.addRule probe (-1) (writeAt offset) (H.FailWith (Errno 5))
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([], [CondIo])
      pausedOn svc lease `shouldReturn` [CondIo]

  it "certifies a failed write once its page takes a write again, writing and reading it back without publishing anything, and edits commit again" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      H.clearEvents probe
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([CondIo], [])
      -- the probe wrote the page and read it back
      ops ← H.events probe
      ([() | OpWriteAt o _ ← ops, o == offset], [() | OpReadAt o _ ← ops, o == offset]) `shouldSatisfy` (\(w, r) → not (null w) && not (null r))
      pausedOn svc lease `shouldReturn` []
      _ ← removeCell' svc lease (tile 3 4 3)
      pure ()

  -- 233 columns with a second run each: the fewest of 'columnsOf' whose reads below reach nine distinct pages (232 give eight)
  it "keeps no more than eight failures of a condition, and then answers it remaining until the arena is closed, never probing it" $
    withArenaPaths (columnsOf 233) $ \probe recorded svc lease → do
      -- a second run in every column: the tree has more leaves
      mapM_ (\(x, y) → removeCell' svc lease (tile x y 2)) (columnsOf 233)
      waitDrain (backedQuiescentSTM svc >>= check)
      -- nine distinct pages, each one a column's read reads
      paths ← mapM (\(x, y) → fmap (\ps → [(o, (x, y)) | o ← ps]) (pagesRead recorded svc lease (tile x y 6))) [(x, y) | x ← [0, 3 .. 15], y ← [0, 3 .. 15]]
      let distinct = take 9 (foldl (\acc (o, x) → if any ((== o) . fst) acc then acc else acc <> [(o, x)]) [] (concat paths))
      length distinct `shouldBe` 9
      mapM_ (\(o, x) → do
                -- nothing of the owner's choosing (a settled request's trailing reads, reclamation, discovery) may meet the rule
                waitDrain (backedQuiescentSTM svc >>= check)
                H.addRule probe 1 (readAt o) (H.FailWith (Errno 5))
                failed ← cellAt svc lease (tile (fst x) (snd x) 6) >>= expectRight >>= bounded . await svc
                failed `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIo _))) → True; _ → False)
        distinct
      H.clearEvents probe
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a, retriedUntilClosed a)) answer `shouldBe` Right ([], [CondIo], [CondIo])
      -- nothing was probed
      ops ← H.events probe
      [o | OpReadAt o _ ← ops, o `elem` map fst distinct] `shouldBe` []
      -- the arena stays readable
      _ ← readCell svc lease (tile 9 9 9)
      pausedOn svc lease `shouldReturn` [CondIo]

  it "re-reads an invalid page before any write probe when a failed write and an invalid page are both recorded: the first retry clears integrity and answers the write's condition remaining, the next probes the write and clears it" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      invalidRead probe svc lease
      pausedOn svc lease >>= (`shouldMatchList` [CondIo, CondIntegrity])
      H.clearEvents probe
      first ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) first `shouldBe` Right ([CondIntegrity], [CondIo])
      -- no write probe while integrity was recorded: the failed page was not written
      ops ← H.events probe
      [() | OpWriteAt o _ ← ops, o == offset] `shouldBe` []
      status ← pausedOn svc lease
      fmap retriedRemaining first `shouldBe` Right status
      second ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) second `shouldBe` Right ([CondIo], [])
      pausedOn svc lease `shouldReturn` []
      _ ← removeCell' svc lease (tile 3 4 3)
      pure ()

  it "settles a retry while an invalid page persists beside a failed write: both remain, and no write probe is submitted" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      invalidRead probe svc lease
      -- every read from now on comes back short
      H.addRule probe (-1) isRead H.ZeroBytes
      H.clearEvents probe
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([], [CondIo, CondIntegrity])
      ops ← H.events probe
      [() | OpWriteAt o _ ← ops, o == offset] `shouldBe` []
      -- the answer names what remains exactly as the status reports it
      status ← pausedOn svc lease
      fmap retriedRemaining answer `shouldBe` Right status

  it "ends the owner with a defect when a retry's write probe meets a worker failure" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      H.addRule probe 1 (writeAt offset) H.Throw
      host ← newHost True
      _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      bounded (awaitOwnerStopped svc)
      inspectDefects svc >>= (`shouldSatisfy` (not . null))
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ARetried _)] → False; _ → True)

  it "clears nothing for a retry whose host is not eligible, nor for one that is cancelled, and clears once one is answered" $
    withArena $ \probe svc lease → do
      H.addRule probe 1 isRead (H.FailWith (Errno 5))
      failRead svc lease
      host ← newHost False
      request ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      -- the probe has passed and the answer is staged: the host was told it is ready
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      pausedOn svc lease `shouldReturn` [CondIo]
      cancel svc request `shouldReturn` CancelWon
      pausedOn svc lease `shouldReturn` [CondIo]
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([CondIo], [])
      pausedOn svc lease `shouldReturn` []

  it "keeps no write-probe result for a retry whose arena was closed, by its lease's release, after its write probe ran" $ do
    probe ← H.newProbe
    hold ← preparationHold snd
    withServiceSeam quiet defaultConfig alwaysAdmitting (holdProbe hold) (H.seamFor probe) $ \svc → do
      holdService hold svc
      (_, lease) ← openGround svc "main"
      _ ← removeCell' svc lease (tile 3 4 5)
      waitDrain (backedQuiescentSTM svc >>= check)
      _ ← failWrite probe svc lease
      host ← newHost True
      _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      flip finally (holdRelease hold) $ do
        -- held as the retry is prepared again after its write probe: the probe's result is kept for it
        holdReached hold
        length . snd <$> atomically (inspectRequestScratchSTM svc) `shouldReturn` 1
        releaseLease svc lease >>= (`shouldBe` Right ())
        holdRelease hold
        waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
        -- releasing the creator's lease cancels its requests, then closes the arena
        settledOf host `shouldReturn` [Cancelled]
        waitDrain (backedQuiescentSTM svc >>= check)
        atomically (inspectRequestScratchSTM svc) `shouldReturn` ([], [])

  -- the store's one page: every read of column (3, 4) reads it
  it "does not clear a condition on a certification that a newer failure of the same page made stale, and clears it once a retry certifies it again" $
    withArenaPaths [(3, 4)] $ \probe recorded svc lease → do
      pages ← pagesRead recorded svc lease (tile 3 4 6)
      let onThePage op = any (\o → readAt o op) pages
          failsOnce = H.addRule probe 1 onThePage (H.FailWith (Errno 5))
      failsOnce >> failRead svc lease
      -- a retry whose host is not eligible: its probe passes and its answer is staged
      host ← newHost False
      _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- the page fails again, for its next two reads: an ordinary read's (no new evidence: the page is
      -- recorded already), which must make the staged certification stale, and the probe of the retry
      -- prepared again
      H.addRule probe 2 onThePage (H.FailWith (Errno 5))
      failRead svc lease
      pausedOn svc lease `shouldReturn` [CondIo]
      grant host
      waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ARetried a)] → (retriedCleared a, retriedRemaining a) == ([], [CondIo]); _ → False)
      pausedOn svc lease `shouldReturn` [CondIo]
      -- the page reads back now: a later retry certifies it again and clears the condition
      answer ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) answer `shouldBe` Right ([CondIo], [])
      pausedOn svc lease `shouldReturn` []

  it "commits a staged growth while repeat failures arrive on a page its arena's io pause recorded" $
    withArenaPaths [(3, 4)] $ \probe recorded svc lease → do
      pages ← pagesRead recorded svc lease (tile 3 4 6)
      let failsOnce = H.addRule probe 1 (\op → any (\o → readAt o op) pages) (H.FailWith (Errno 5))
      failsOnce >> failRead svc lease
      host ← newHost False
      _ ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (toInteger (128 * mib)))
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- clients keep reading, and the recorded page keeps failing
      mapM_ (const (failsOnce >> failRead svc lease)) [1 .. 3 ∷ Int]
      grant host
      waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (AGrown _)] → True; _ → False)

  it "does not publish discovery that was in flight when its arena paused" $ do
    probe ← H.newProbe
    -- from the opening's last commit on, every grant of discovery (one unit of it per transaction) puts a gate on the writes made under
    -- it. The slot is one, so the next grant of any kind says that the one before has ended: a gate no write of it reached is let go
    -- there, and a gate reached holds a write of the discovery granted last. Once the example has shut the gates, for good, none is put
    -- in place: one the owner was making at that moment is let go as it is made
    commits ← newTVarIO (0 ∷ Int)
    armed ← newTVarIO False
    current ← newTVarIO Nothing
    published ← newTVarIO (0 ∷ Int)
    shut ← newTVarIO False
    let letGo = mask_ (atomically (swapTVar current Nothing) >>= mapM_ H.openGate)
        shutGates = atomically (writeTVar shut True)
        install = mask_ $ do
          gate ← H.addGate probe isWrite
          late ← atomically (readTVar shut >>= \closed → closed <$ unless closed (writeTVar current (Just gate)))
          when late (H.openGate gate)
        owner = Probe $ \case
          PointCommitted {} → atomically $ do
            modifyTVar' commits (+ 1)
            n ← readTVar commits
            when (n == length openingA) (writeTVar armed True)
          PointDiscoveryCommitted _ → atomically (modifyTVar' published (+ 1))
          PointGranted {} → letGo
          PointDiscoveryGranted _ → do
            now ← atomically ((&&) <$> readTVar armed <*> (not <$> readTVar shut))
            when now install
          _ → pure ()
    withServiceSeam quiet defaultConfig {configDiscovery = limitsWith 1} alwaysAdmitting owner (H.seamFor probe) $ \svc → flip finally (shutGates >> letGo) $ do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "cave" (groundGenerator twoOpeningsGround)) >>= await svc >>= expectSuccess
      mapM_ (\(x, y, z) → removeCell' svc lease (tile x y z)) openingA
      held ← waitFor $ do
        gate ← readTVar current >>= maybe retry pure
        gate <$ (readTVar (H.gReached gate) >>= check . (>= 1))
      shutGates
      flip finally (H.openGate held) $ do
        -- the opening left discovery obligations behind, more than one transaction's worth, and the held one has published none
        status ← arenaStatus svc lease >>= expectRight
        (statusDiscovery status, statusPendingItems status >= 2) `shouldBe` (DiscoveryPending, True)
        -- no load is left to read a page: the next read of the file is the failed cell read's
        waitDrain (inspectModelSTM svc >>= check . null . modelJobs)
        statusBefore ← arenaStatus svc lease >>= expectRight
        publishedBefore ← readTVarIO published
        -- a read of the arena fails: it pauses while discovery's write is in flight
        H.addRule probe 1 isRead (H.FailWith (Errno 5))
        let (ox, oy, oz) = case openingA of c : _ → c; [] → (0, 0, 0)
        failed ← cellAt svc lease (tile ox oy (oz + 1)) >>= expectRight >>= bounded . await svc
        failed `shouldSatisfy` \case Left (Failed (StorageFailed _)) → True; _ → False
        pausedOn svc lease `shouldReturn` [CondIo]
        H.openGate held
        waitDrain (backedQuiescentSTM svc >>= check)
        statusAfter ← arenaStatus svc lease >>= expectRight
        -- no discovery transaction published after the pause: not the held one, nor any other
        readTVarIO published `shouldReturn` publishedBefore
        (statusKnowledgeRevision statusAfter, statusDiscovery statusAfter) `shouldBe` (statusKnowledgeRevision statusBefore, DiscoveryPaused)

  it "ends the owner with a defect when a retry's probe meets a worker failure, never answering it as remaining" $
    withArena $ \probe svc lease → do
      H.addRule probe 1 isRead (H.FailWith (Errno 5))
      failRead svc lease
      H.addRule probe 1 isRead H.Throw
      host ← newHost True
      _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      bounded (awaitOwnerStopped svc)
      defects ← inspectDefects svc
      defects `shouldSatisfy` (not . null)
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ARetried _)] → False; _ → True)

  it "drops a probe whose condition recorded a new failure while it was in flight, and answers on the record as it is then" $
    withTree $ \probe recorded svc lease → do
      pages ← pagesRead recorded svc lease (tile 3 4 6)
      (first, lastPage) ← case pages of
        a : rest@(_ : _) → pure (a, last rest)
        _ → expectationFailure ("a read of the column reads fewer than two pages: " <> show pages) >> fail "unreachable"
      H.addRule probe 1 (readAt first) (H.FailWith (Errno 5))
      failRead svc lease
      -- the retry's probe read is held; meanwhile another page fails
      gate ← H.addGateOnce probe isRead
      host ← newHost True
      flip finally (H.openGate gate) $ do
        _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
        H.awaitReached gate 1
        H.addRule probe (-1) (readAt lastPage) (H.FailWith (Errno 5))
        failRead svc lease
      settled ← waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s)
      case settled of
        [Succeeded (ARetried a)] → (retriedCleared a, retriedRemaining a) `shouldBe` ([], [CondIo])
        other → expectationFailure ("the retry settled " <> show other)
      pausedOn svc lease `shouldReturn` [CondIo]

  describe "a pending extra's one owner" $ do
    it "leaves the store releasing exactly what the backend keeps when a growth cancelled after its allocation fails to give it back, and a retry releases it" $
      withArena $ \probe svc lease → do
        reserved ← H.addGateAfter probe 0 isReserve
        host ← newHost True
        growth ← flip finally (H.openGate reserved) $ do
          growth ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (toInteger (128 * mib)))
          H.awaitReached reserved 1
          cancel svc growth `shouldReturn` CancelWon
          -- the give-back is the next length set: it fails
          H.addRule probe 1 isSetLength (H.FailWith (Errno 5))
          pure growth
        waitDrain (backedQuiescentSTM svc >>= check)
        pendingExtra ← atomically (inspectPendingExtraSTM svc lease)
        pendingExtra `shouldSatisfy` maybe False (> 0)
        status ← arenaStatus svc lease >>= expectRight
        -- the status counts the pending extra once
        Just (statusPendingReservedBytes status) `shouldBe` pendingExtra
        -- the store knows it is releasing: a retry releases it first
        answer ← retryAnswer svc lease
        answer `shouldSatisfy` either (const False) (const True)
        atomically (inspectPendingExtraSTM svc lease) `shouldReturn` Nothing
        statusPendingReservedBytes <$> (arenaStatus svc lease >>= expectRight) `shouldReturn` 0
        -- and a larger growth goes through
        grown ← growArena svc lease (toInteger (128 * mib)) >>= expectRight >>= bounded . await svc
        fmap grownAllowance grown `shouldBe` Right (128 * mib)
        void (pure growth)
