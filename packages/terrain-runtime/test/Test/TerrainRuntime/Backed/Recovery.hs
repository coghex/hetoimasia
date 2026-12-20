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
-- * A growth cancelled when its reservation has already finished gives the prepared extra back.
module Test.TerrainRuntime.Backed.Recovery (spec) where

import Control.Concurrent.STM
import Control.Exception (finally, mask_)
import Control.Monad (unless, void, when)
import Data.Word (Word64)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Coordinate (TileCoord, decomposeTile)
import Hetoimasia.Terrain.Residency (RegionDemand (..), coverageTile, modelJobs)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..), IoFailure (..), IoKind (..), IoOp (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), pageSizeW)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.Fixtures hiding (limitsWith)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Scenes (GroundScene (..), limitsWith, openingA, twoOpeningsGround)

mib ∷ Word64
mib = 1024 * 1024

isRead, isWrite, isReserve ∷ NativeOp → Bool
isRead = \case OpReadAt {} → True; _ → False
isWrite = \case OpWriteAt {} → True; _ → False
isReserve = \case OpReserveRange {} → True; _ → False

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
withArenaPaths columns body = withArenaClient columns (\probe paths svc _ → body probe paths svc)

-- | 'withArenaPaths', with the arena's client.
withArenaClient ∷ [(Integer, Integer)] → (H.Probe → Paths → Service → Client → ArenaLease → IO ()) → IO ()
withArenaClient columns body = do
  probe ← H.newProbe
  ref ← newTVarIO []
  let points = Probe $ \case
        point@PointGatherPage {} → atomically (modifyTVar' ref (point :))
        _ → pure ()
  withServiceSeam quiet defaultConfig alwaysAdmitting points (H.seamFor probe) $ \svc → do
    (client, lease) ← openGround svc "main"
    mapM_ (\(x, y) → removeCell' svc lease (tile x y 5)) columns
    waitDrain (backedQuiescentSTM svc >>= check)
    body probe (Paths ref) svc client lease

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
  it "re-tests a failed write by writing its page again: the condition stays while that page's write keeps failing, though reads succeed, and clears once the page takes a write and reads back, publishing nothing, and edits commit again" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      -- every later write of that page fails too, while the arena's reads are answered
      H.addRule probe (-1) (writeAt offset) (H.FailWith (Errno 5))
      _ ← readCell svc lease (tile 3 4 6)
      failing ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) failing `shouldBe` Right ([], [CondIo])
      pausedOn svc lease `shouldReturn` [CondIo]
      -- the page takes a write again; only the next retry's calls are looked at
      H.clearRules probe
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

  it "re-reads an invalid page before any write probe when a failed write and an invalid page are both recorded: while the page stays invalid a retry leaves both, once it reads back a retry clears integrity and answers the write's condition remaining, and the next probes the write and clears it" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      invalidRead probe svc lease
      pausedOn svc lease >>= (`shouldMatchList` [CondIo, CondIntegrity])
      -- while every read comes back short, both remain, and the failed page was not written
      H.addRule probe (-1) isRead H.ZeroBytes
      H.clearEvents probe
      persisting ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) persisting `shouldBe` Right ([], [CondIo, CondIntegrity])
      whilePersisting ← H.events probe
      [() | OpWriteAt o _ ← whilePersisting, o == offset] `shouldBe` []
      -- the answer names what remains exactly as the status reports it
      remaining ← pausedOn svc lease
      fmap retriedRemaining persisting `shouldBe` Right remaining
      -- the page reads back
      H.clearRules probe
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

  it "ends the owner with a defect when a retry's write probe meets a worker failure" $
    withArena $ \probe svc lease → do
      offset ← failWrite probe svc lease
      H.addRule probe 1 (writeAt offset) H.Throw
      host ← newHost True
      _ ← okOf (retryWith svc (hostEndpoint svc Nothing host) lease)
      bounded (awaitOwnerStopped svc)
      inspectDefects svc >>= (`shouldSatisfy` (not . null))
      settledOf host >>= (`shouldSatisfy` \case [Succeeded (ARetried _)] → False; _ → True)

  it "keeps a view load failure's original storage fault for its tracked demand, as the failed read typed it, once a retry has cleared the arena's pause" $
    withArenaClient [(3, 4)] $ \probe paths svc client lease → do
      -- the store's one page, where any read of it reads; the view's load reads it, and that read fails
      offset ← pagesRead paths svc lease (tile 3 4 6) >>= \case
        [o] → pure o
        other → expectationFailure ("expected the store's one page, got " <> show other) >> fail "unreachable"
      revision ← inspectArena svc lease >>= maybe (fail "the arena is not live") (pure . viewRevision)
      H.addRule probe 1 isRead (H.FailWith (Errno 5))
      view ← okOf (openView svc client)
      let (home, local) = decomposeTile (tile 9 9 5)
      demand ← okOf (setViewDemandTracked svc view lease [RegionDemand home (coverageTile local) False]) >>= maybe (fail "no handle") pure . snd
      (arena, failures) ← waitDrain (viewLoadFailuresSTM svc demand >>= \case Right (a, f) | not (Map.null f) → pure (a, f); Right _ → retry; Left refused → error (show refused))
      pausedOn svc lease `shouldReturn` [CondIo]
      Map.keys failures `shouldBe` [home]
      -- the read, its errno and the page it was reading, at the content revision the load had
      case Map.elems failures of
        [(at, StorageFailed (FaultIo io))] → (at, ioOp io, ioKind io, ioOffset io) `shouldBe` (revision, IoRead, IoErrno (Errno 5), Just offset)
        other → expectationFailure ("expected a read's storage_io, got " <> show other)
      -- the pause is cleared; the failure the demand recorded is the one its read met
      fmap retriedCleared <$> retryAnswer svc lease `shouldReturn` Right [CondIo]
      pausedOn svc lease `shouldReturn` []
      -- a later edit advances the content revision and relabels nothing
      edited ← removeCell' svc lease (tile 3 4 4)
      (removeRevision edited > revision) `shouldBe` True
      atomically (viewLoadFailuresSTM svc demand) `shouldReturn` Right (arena, failures)
      settleChecks svc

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

  it "keeps both of two pages that failed while either still fails, and drops a probe whose condition recorded a new failure while it was in flight, answering on the record as it is then" $
    withTree $ \probe recorded svc lease → do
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
      both ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) both `shouldBe` Right ([], [CondIo])
      pausedOn svc lease `shouldReturn` [CondIo]
      -- both read back: the condition clears, and nothing recorded for it is left
      H.clearRules probe
      recovered ← retryAnswer svc lease
      fmap (\a → (retriedCleared a, retriedRemaining a)) recovered `shouldBe` Right ([CondIo], [])
      pausedOn svc lease `shouldReturn` []
      H.clearEvents probe
      -- again the first page alone fails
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
        H.clearEvents probe
        reserved ← H.addGateAfter probe 0 isReserve
        host ← newHost True
        growth ← flip finally (H.openGate reserved) $ do
          growth ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (toInteger (128 * mib)))
          H.awaitReached reserved 1
          -- the held reservation starts at the file's old length: giving it back sets that length again, and nothing else of
          -- the growth does (reserving and the release's own first step both raise the length)
          held ← H.events probe
          from ← case [start | OpReserveRange start _ ← held] of
            [start] → pure start
            starts → expectationFailure ("expected one reservation, got those starting at " <> show starts) >> fail "unreachable"
          cancel svc growth `shouldReturn` CancelWon
          -- the give-back fails, wherever the cancellation finds the growth
          H.addRule probe 1 (\case OpSetFileLength n → n == from; _ → False) (H.FailWith (Errno 5))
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

    it "gives the extra back when a growth is cancelled after its reservation finished and before the owner took it, and the arena then grows" $ do
      probe ← H.newProbe
      armed ← newTVarIO False
      ownerHeld ← newTVarIO False
      ownerGo ← newTVarIO False
      -- once armed, the owner is held as it takes the next request's read
      let points = Probe $ \case
            PointGathered _ → do
              holds ← atomically $ do
                now ← readTVar armed
                when now (writeTVar armed False >> writeTVar ownerHeld True)
                pure now
              when holds (atomically (readTVar ownerGo >>= check))
            _ → pure ()
      withServiceSeam quiet defaultConfig alwaysAdmitting points (H.seamFor probe) $ \svc → do
        (_, lease) ← openGround svc "main"
        (_, other) ← openGround svc "other"
        _ ← removeCell' svc other (tile 3 4 5)
        waitDrain (backedQuiescentSTM svc >>= check)
        old ← arenaStatus svc lease >>= expectRight
        reserved ← H.addAfterGate probe isReserve
        host ← newHost True
        flip finally (H.openGate reserved >> atomically (writeTVar ownerGo True)) $ do
          growth ← okOf (growWith svc (hostEndpoint svc Nothing host) lease (toInteger (128 * mib)))
          H.awaitReached reserved 1
          atomically (writeTVar armed True)
          reading ← okOf (cellAt svc other (tile 3 4 6))
          waitFor (readTVar ownerHeld >>= check)
          -- the reservation finishes while the owner cannot take it, and only then is the growth cancelled
          H.openGate reserved
          waitFor (inspectPreparedGrowthJobSTM svc >>= check)
          cancel svc growth `shouldReturn` CancelWon
          atomically (writeTVar ownerGo True)
          void (await svc reading >>= expectSuccess)
        waitDrain (backedQuiescentSTM svc >>= check)
        settledOf host `shouldReturn` [Cancelled]
        cancelled ← arenaStatus svc lease >>= expectRight
        (statusReservedBytes cancelled, statusPendingReservedBytes cancelled) `shouldBe` (statusReservedBytes old, 0)
        atomically (inspectPendingExtraSTM svc lease) `shouldReturn` Nothing
        -- nothing is left in the way of the next growth, with no retry between
        grown ← growArena svc lease (toInteger (128 * mib)) >>= expectRight >>= await svc
        fmap grownAllowance grown `shouldBe` Right (128 * mib)
        waitDrain (backedQuiescentSTM svc >>= check)
        settleChecks svc
