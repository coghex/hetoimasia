{-# LANGUAGE OverloadedStrings #-}

-- | The storage outcomes of the terrain facade (TRA-23) over the production backed service, with faults injected at its storage
-- seam, as an attached script sees them: an I/O and an integrity failure read and unread, storage_full under a pinned reader, the
-- pause and its recovery, and the windows of a growth. The host that opened the arena grows it and retries it, natively; the script
-- observes each state through @status@. A native call is failed or held by the seam ("Test.LuaEngine.Terrain.Seam"); the script waits at
-- @TEST_WAIT@ while the example arranges the next step, so every outcome is decided by what the example does and never by time.
module Test.LuaEngine.Terrain.StorageFaults (spec) where

import Control.Concurrent.STM (STM, atomically, check, readTVar, readTVarIO)
import Control.Exception (finally, onException)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain (noTerrainHooks)
import Hetoimasia.Terrain.Coordinate (decomposeTile, mkLocalCoord, tileCoord)
import Hetoimasia.Terrain.Residency (RegionDemand (..), Revision (..), coverageTile)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Store (StoreSpec (..), maxClaimPages, pageSize, reservePages)
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support
import Test.Support.Bounded (bounded)

mib ∷ Integer → Integer
mib n = n * 1024 * 1024

storagePrelude ∷ [Text]
storagePrelude =
  [ "local function brief(v) return v.storage.state .. ' ' .. tostring(v.storage.reason) .. ' ' .. v.discovery.state end"
  ]

-- | How an example moves its VM until a condition holds: 'stepUntil' for a presentation VM, 'tickUntil' for a gameplay one. Both
-- decide the condition before each update they wake, so a script held at @TEST_WAIT@ is never driven again.
type Drive = STM Bool → IO ()

-- | When the script reaches @TEST_WAIT(name)@: the service quiescent, this done, and the script let go.
atWait ∷ Rig → Drive → Text → IO () → IO ()
atWait rig drive name action = do
  drive (elem ("entered " <> name) <$> readTVar (rgTrace rig))
  quiescent (rgService rig)
  action
  signalRig rig name

-- | The gates an example armed, opened on every exit so that no held worker keeps the service's drain waiting.
newtype Held = Held (IORef [SeamGate])

newHeld ∷ IO Held
newHeld = Held <$> newIORef []

holdIn ∷ Held → SeamGate → IO ()
holdIn (Held ref) gate = modifyIORef' ref (gate :)

openHeld ∷ Held → IO ()
openHeld (Held ref) = readIORef ref >>= mapM_ openSeamGate

-- | Release what an example holds (its gates and held native calls) when its body ends, however it ends: inside the VM's and the
-- service's scopes, so that their teardown never waits for a worker the example still holds.
releasing ∷ IO () → IO a → IO a
releasing release body = body `finally` release

-- | Say what the scripts printed and where they waited, when an example fails, and let every script go on from the wait it is held at, so
-- that the VM's teardown does not wait for a script the failed example would have released: the example's own failure is the one reported.
explained ∷ Rig → World → IO a → IO a
explained rig world body =
  body `onException` do
    printed ← outLines world
    trace ← readTVarIO (rgTrace rig)
    warned ← errLines world
    putStrLn ("warned: " <> show warned)
    putStrLn ("printed: " <> show printed)
    putStrLn ("trace: " <> show (reverse trace))
    mapM_ (signalRig rig) [name | entry ← trace, Just name ← [Text.stripPrefix "entered " entry]]

-- | The failures of an arena's storage, each read and unread, and the status after each, while the host recovers it: nothing that failed
-- is repeated by the recovery.
faultSteps ∷ Script
faultSteps =
  stepsScript
    (attachNamed "main")
    storagePrelude
    [ Step "history" "return api.terrain.remove(A, {x = 3, y = 4, z = 0})" "return tostring(v.changed)"
    , Step "io" "TEST_WAIT('io') return api.terrain.remove(A, {x = 3, y = 4, z = -1})" "return 'ok'"
    , Step "io unread" "api.terrain.remove(A, {x = 5, y = 5, z = 0}) return nil" "return 'ok'"
    , Step "paused removal" "return api.terrain.remove(A, {x = 6, y = 6, z = 0})" "return 'ok'"
    , Step "status io" "TEST_WAIT('io settled') return api.terrain.status(A)" "return brief(v)"
    , Step "integrity" "TEST_WAIT('integrity') return api.terrain.cell(A, {x = 3, y = 4, z = -2})" "return 'ok'"
    , Step "integrity unread" "TEST_WAIT('integrity again') api.terrain.cell(A, {x = 3, y = 4, z = -3}) return nil" "return 'ok'"
    , Step "status both" "TEST_WAIT('both settled') return api.terrain.status(A)" "return brief(v)"
    , Step "status grown" "TEST_WAIT('grow') return api.terrain.status(A)" "return brief(v) .. ' ' .. v.storage.reserved_bytes"
    , Step "status healed" "TEST_WAIT('heal') return api.terrain.status(A)" "return brief(v)"
    , Step "status recovered" "TEST_WAIT('recover') return api.terrain.status(A)" "return brief(v) .. ' ' .. v.content_revision"
    , Step "not repeated" "return api.terrain.cell(A, {x = 3, y = 4, z = -1})" "return tostring(v.air) .. ' ' .. tostring(v.material)"
    , Step "removal again" "return api.terrain.remove(A, {x = 3, y = 4, z = -1})" "return tostring(v.changed)"
    , Step "status ready" "TEST_WAIT('end') return api.terrain.status(A)" "return brief(v)"
    ]

faultExpected ∷ [Text]
faultExpected =
  [ "attach\tsuccess\tnil"
  , "history\tsuccess\ttrue"
  , "io\tfailure\tstorage_io"
  , "paused removal\tfailure\tstorage_io"
  , "status io\tsuccess\tpaused storage_io idle"
  , "integrity\tfailure\tstorage_integrity"
  , "status both\tsuccess\tpaused storage_integrity idle"
  , "status grown\tsuccess\tpaused storage_integrity idle " <> Text.pack (show (mib 96))
  , "status healed\tsuccess\tpaused storage_io idle"
  , "status recovered\tsuccess\tready nil idle 1"
  , "not repeated\tsuccess\tfalse soil"
  , "removal again\tsuccess\ttrue"
  , "status ready\tsuccess\tready nil idle"
  , "done"
  ]

-- | The host grows its arena to this allowance: whether it changed, and what the allowance is.
grownTo ∷ Service → Host → Integer → IO (Bool, Integer)
grownTo svc host bytes = do
  growing ← growArena svc (hostLease host) bytes >>= either (fail . show) pure
  (\a → (grownChanged a, toInteger (grownAllowance a))) <$> (await svc growing >>= either (fail . show) pure)

-- | The host retries its arena's storage: the conditions it cleared, and those that remain, each in their own order.
retried ∷ Service → Host → IO ([Condition], [Condition])
retried svc host = do
  retrying ← retryArena svc (hostLease host) >>= either (fail . show) pure
  (\a → (sort (retriedCleared a), sort (retriedRemaining a))) <$> (await svc retrying >>= either (fail . show) pure)

-- | The storage_full trace through Lua: buried removals, one an update, while a reader the example holds pins an old version, until
-- one settles storage_full; another, read and unread, while it holds; the status; then, once the host has grown the arena, edits again.
fullScript ∷ Script
fullScript =
  script
    { scPrelude = terrainPrelude <> storagePrelude <> ["local CELLS = {}", "for z = -31, -1 do for y = 0, 15 do for x = 0, 15 do CELLS[#CELLS + 1] = {x = x, y = y, z = z} end end end"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')", "self.i = 0", "self.n = 0"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.a = t.value self.q = api.terrain.remove(self.a, {x = 0, y = 0, z = -32}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  if settle(api, self.q) then TEST_WAIT('pin') self.q = nil self.s = 2 end"
        , "elseif self.s == 2 then"
        , "  if self.q then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      if t.status == 'success' then self.n = self.n + 1 self.q = nil"
        , "      else print('full', t.error.code) self.full = CELLS[self.i] self.q = nil self.s = 3 end"
        , "    end"
        , "  else self.i = self.i + 1 self.q = api.terrain.remove(self.a, CELLS[self.i]) end"
        , "elseif self.s == 3 then"
        , "  api.terrain.remove(self.a, CELLS[self.i + 2])"
        , "  self.q = api.terrain.remove(self.a, CELLS[self.i + 1]) self.s = 4"
        , "elseif self.s == 4 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('again', t.status, t.error and t.error.code) self.q = api.terrain.status(self.a) self.s = 5 end"
        , "elseif self.s == 5 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('status', t.value.storage.state, t.value.storage.reason, t.value.storage.reserved_bytes) print('discovery', t.value.discovery.state, t.value.discovery.pending_items > 0) TEST_WAIT('unpin') self.q = api.terrain.status(self.a) self.s = 6 end"
        , "elseif self.s == 6 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('grown', t.value.storage.reserved_bytes, t.value.storage.state) self.q = api.terrain.cell(self.a, self.full) self.s = 7 end"
        , "elseif self.s == 7 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('refused cell', t.value.air) self.q = api.terrain.remove(self.a, {x = 9, y = 9, z = -2}) self.s = 8 end"
        , "elseif self.s == 8 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('resumed', t.status, t.value.changed) print('committed before the pause', self.n > 0) TEST_WAIT('end') self.q = api.terrain.status(self.a) self.s = 9 end"
        , "elseif self.s == 9 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('final', t.value.storage.state, t.value.discovery.state, t.value.discovery.pending_items) print('done') self.s = 10 end"
        , "end"
        ]
    }

-- | The allowance a script reads while the host's growth is held at its reservation, once it is cancelled, while the extra of another
-- is kept because its give-back failed, once that is released, and once a growth has committed.
growthScript ∷ Script
growthScript =
  stepsScript
    (attachNamed "main")
    storagePrelude
    [ allowance "while held" "held"
    , allowance "after the cancel" "cancelled"
    , allowance "extra kept" "extra kept"
    , allowance "extra released" "extra released"
    , allowance "grown at last" "grown"
    ]
  where
    allowance label name = Step label ("TEST_WAIT('" <> name <> "') return api.terrain.status(A)") "return v.storage.reserved_bytes .. ' ' .. v.storage.pending_reserved_bytes .. ' ' .. v.storage.state"

spec ∷ Spec
spec = outcomesSpec >> statusSpec

outcomesSpec ∷ Spec
outcomesSpec = describe "Terrain storage outcomes" $ do
  it "settles an I/O and an integrity failure, read and unread, as expected failures of a presentation script, the next update running after each, and repeats nothing when the host recovers the arena" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource faultSteps)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → explained rig world $ do
          spawned ← spawn world fvm "modules-test" mainPath
          let go = stepUntil world
              wait = atWait rig go
              svc = rgService rig
          wait "io" (addRule faults 1 isWrite (FailWith 5))
          wait "io settled" (pure ())
          wait "integrity" (addRule faults 1 isRead ZeroBytes)
          wait "integrity again" (addRule faults 1 isRead ZeroBytes)
          wait "both settled" (pure ())
          -- a growth commits while the arena is paused, and clears neither condition; nor does a retry while the pages read still fail
          wait "grow" $ do
            grownTo svc host (mib 96) `shouldReturn` (True, mib 96)
            addRule faults (-1) isRead ZeroBytes
            retried svc host `shouldReturn` ([], sort [CondIntegrity, CondIo])
          -- each retry clears the condition it has tested again
          wait "heal" $ do
            clearRules faults
            retried svc host `shouldReturn` ([CondIntegrity], [CondIo])
          wait "recover" (retried svc host `shouldReturn` ([CondIo], []))
          wait "end" (pure ())
          go (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          printed `shouldBe` faultExpected
          -- nothing failed the instance
          phaseOf spawned >>= (`shouldNotBe` Just Instance.Failed)

  it "settles a gameplay script's removal storage_full, read and unread, while a reader pins old history, reports the pause, and goes on once the host has grown the arena" $ do
    faults ← newFaults
    let usable = toInteger reservePages + toInteger maxClaimPages + 1 + 128
        config = defaultConfig {configStore = (configStore defaultConfig) {specAllowanceBytes = mib 64, specOverheadBytes = Just (mib 64 - usable * toInteger pageSize)}}
    withRigPort config noProbe noTerrainHooks (seamPort faults) $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource fullScript)]) $ \world _ runtime →
        withFvm world runtime (gameplayOver rig) $ \fvm → explained rig world $ do
          _ ← spawn world fvm "modules-test" mainPath
          let svc = rgService rig
              go = tickUntil fvm
          held ← newHeld
          pin ← newIORef Nothing
          (`finally` openHeld held) $ do
            -- the pin: a view's load job whose page read is held, in a region far from the removals (armed once the service is at
            -- rest, so the one read it holds is the load's)
            atWait rig go "pin" $ do
              gate ← addSeamGateOnce faults isRead
              holdIn held gate
              view ← openView svc (hostClient host) >>= either (fail . show) pure
              let (far, _) = decomposeTile (either (error . show) id (tileCoord 100 100 0))
              _ ← setViewDemand svc view (hostLease host) [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False] >>= either (fail . show) pure
              awaitSeamGate gate
              writeIORef pin (Just view)
            -- the script prints what it met and waits to grow: its lines are read once it has finished
            go (elem "entered unpin" <$> readTVar (rgTrace rig))
            -- the pin goes, and growth clears the capacity pause
            openHeld held
            atWait rig go "unpin" $ do
              readIORef pin >>= mapM_ (\view → clearViewDemand svc view >>= either (fail . show) pure >> closeView svc view)
              grownTo svc host (mib 128) `shouldReturn` (True, mib 128)
          atWait rig go "end" (pure ())
          go (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          -- discovery is paused with the storage exactly when it has obligations left, and idle otherwise
          let discovery = if "discovery\tpaused\ttrue" `elem` printed then "discovery\tpaused\ttrue" else "discovery\tidle\tfalse"
          printed
            `shouldBe` [ "full\tstorage_full"
                       , "again\tfailure\tstorage_full"
                       , "status\tpaused\tstorage_full\t" <> Text.pack (show (mib 64))
                       , discovery
                       , "grown\t" <> Text.pack (show (mib 128)) <> "\tready"
                       , "refused cell\tfalse"
                       , "resumed\tsuccess\ttrue"
                       , "committed before the pause\ttrue"
                       , "final\tready\tidle\t0"
                       , "done"
                       ]

  it "shows a script the old allowance while the host's growth is held at its reservation and after it is cancelled, and an extra whose give-back failed as pending until it is released" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource growthScript)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → explained rig world $ do
          _ ← spawn world fvm "modules-test" mainPath
          let go = stepUntil world
              svc = rgService rig
              reached name = go (elem ("entered " <> name) <$> readTVar (rgTrace rig))
              grow bytes = growArena svc (hostLease host) bytes >>= either (fail . show) pure
              cancelled growing = do
                cancelPending svc growing `shouldReturn` CancelWon
                await svc growing >>= \case
                  Left Cancelled → pure ()
                  other → expectationFailure ("a cancelled growth settled " <> show other)
          gates ← newHeld
          (`finally` openHeld gates) $ do
            -- held at its reservation: the status is the old allowance, read while the growth is in its slot
            reached "held"
            quiescent svc
            reserve ← addSeamGate faults isReserve
            holdIn gates reserve
            held ← grow (mib 128)
            awaitSeamGate reserve
            signalRig rig "held"
            reached "cancelled"
            cancelled held
            openSeamGate reserve
            quiescent svc
            signalRig rig "cancelled"
            -- cancelled with its extra reserved, and the give-back, which sets the length from before, fails: the extra stays charged
            reached "extra kept"
            ungrown ← lastLength faults
            allocated ← addSeamGateAfter faults isReserve
            holdIn gates allocated
            kept ← grow (mib 160)
            awaitSeamGate allocated
            addRule faults 1 (isSetLength ungrown) (FailWith 5)
            cancelled kept
            openSeamGate allocated
            quiescent svc
            signalRig rig "extra kept"
            atWait rig go "extra released" ((retried svc host `shouldReturn` ([], [])) >> quiescent svc)
            atWait rig go "grown" (grownTo svc host (mib 160) `shouldReturn` (True, mib 160))
          go (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          let figures reserved extra = Text.pack (show (mib reserved)) <> " " <> Text.pack (show (mib extra)) <> " ready"
          printed
            `shouldBe` [ "attach\tsuccess\tnil"
                       , "while held\tsuccess\t" <> figures 64 0
                       , "after the cancel\tsuccess\t" <> figures 64 0
                       , "extra kept\tsuccess\t" <> figures 64 96
                       , "extra released\tsuccess\t" <> figures 64 0
                       , "grown at last\tsuccess\t" <> figures 160 0
                       , "done"
                       ]

-- | A status in the form the scripts print it ('show' of the copied record): what the service's own status says, rendered by the
-- example, to compare with what the script was handed at the same moment.
rendered ∷ ArenaStatus → Text
rendered s =
  "{content_revision="
    <> revision (statusContentRevision s)
    <> ",discovery={pending_items="
    <> figure (statusPendingItems s)
    <> ",state="
    <> discovery
    <> "},knowledge_revision="
    <> revision (statusKnowledgeRevision s)
    <> ",storage={pending_reclaim_bytes="
    <> figure (statusPendingReclaimBytes s)
    <> ",pending_reserved_bytes="
    <> figure (statusPendingReservedBytes s)
    <> reason
    <> ",reserved_bytes="
    <> figure (statusReservedBytes s)
    <> ",state="
    <> state
    <> ",used_bytes="
    <> figure (statusUsedBytes s)
    <> "}}"
  where
    figure = Text.pack . show
    revision (Revision w) = figure w
    discovery = case statusDiscovery s of
      DiscoveryIdle → "idle"
      DiscoveryPending → "pending"
      DiscoveryPaused → "paused"
    (state, reason) = case statusStorage s of
      StorageReady → ("ready", "")
      StoragePaused conds → ("paused", ",reason=" <> worst conds)
    worst conds
      | CondIntegrity `elem` conds = "storage_integrity"
      | CondIo `elem` conds = "storage_io"
      | otherwise = "storage_full"

-- | Each status the script takes, printed under its label, at a moment the example holds still: fresh, after an edit, while discovery
-- of the edit is held, while a reader pins retired history, once the pin has gone, and after its own copy was changed.
statusSteps ∷ Script
statusSteps =
  stepsScript
    (attachNamed "main")
    storagePrelude
    [ Step "fresh" "TEST_WAIT('fresh') return api.terrain.status(A)" "return show(v)"
    , Step "edit" "TEST_WAIT('edit') return api.terrain.remove(A, {x = 0, y = 0, z = 0})" "return 'ok'"
    , Step "after the edit" "TEST_WAIT('after the edit') return api.terrain.status(A)" "return show(v)"
    , Step "edit held" "TEST_WAIT('arm discovery') return api.terrain.remove(A, {x = 1, y = 0, z = 0})" "return 'ok'"
    , Step "discovery held" "TEST_WAIT('discovery held') return api.terrain.status(A)" "return show(v)"
    , Step "pinned edits" "TEST_WAIT('pin') for i = 2, 9 do api.terrain.remove(A, {x = i, y = 0, z = 0}) end return api.terrain.remove(A, {x = 10, y = 0, z = 0})" "return 'ok'"
    , Step "pinned" "TEST_WAIT('pinned') return api.terrain.status(A)" "return v.storage.pending_reclaim_bytes .. ' ' .. v.storage.used_bytes"
    , Step "unpinned" "TEST_WAIT('unpinned') return api.terrain.status(A)" "return show(v)"
    , Step "copy changed" "return api.terrain.status(A)" "v.storage.reserved_bytes = 1 v.storage.state = 'changed' v.extra = true return 'changed'"
    , Step "copy again" "return api.terrain.status(A)" "return show(v)"
    ]

statusSpec ∷ Spec
statusSpec = describe "Terrain storage status" $ do
  it "hands a script the service's own coherent status: fresh, after an edit, while discovery is pending, while a reader pins retired history and after, and a copy whose change changes nothing" $ do
    faults ← newFaults
    discoveryGate ← newGate
    disarmGate discoveryGate
    let selects = \case PointDiscoveryGranted {} → True; _ → False
    pinned ← newHeld
    withRigPort defaultConfig (gatedProbe selects discoveryGate) noTerrainHooks (seamPort faults) $ \rig → do
        host ← openHost rig "main" yardGround
        withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource statusSteps)]) $ \world _ runtime →
          withFvm world runtime (presentationOver rig) $ \fvm → releasing (openGate discoveryGate >> openHeld pinned) . explained rig world $ do
            _ ← spawn world fvm "modules-test" mainPath
            let svc = rgService rig
                go = stepUntil world
                -- the script reaches its next wait in the very update it printed the status it took: what it printed is published when
                -- that update returns, so each status is compared at the end, with the service's own status read while the script waited
                reached name = go (elem ("entered " <> name) <$> readTVar (rgTrace rig))
                lease = hostLease host
                ownStatus = arenaStatus svc lease >>= either (fail . show) pure
            atWait rig go "fresh" (pure ())
            reached "edit"
            fresh ← ownStatus
            signalRig rig "edit"
            atWait rig go "after the edit" (pure ())
            reached "arm discovery"
            edited ← ownStatus
            (statusContentRevision edited, statusUsedBytes edited > statusUsedBytes fresh) `shouldBe` (Revision 1, True)
            -- discovery of the next edit is held at its grant: its obligations are pending, and the status says so without waiting for it
            armGate discoveryGate
            signalRig rig "arm discovery"
            reached "discovery held"
            awaitReached discoveryGate
            signalRig rig "discovery held"
            reached "pin"
            discovering ← ownStatus
            (statusDiscovery discovering, statusPendingItems discovering > 0) `shouldBe` (DiscoveryPending, True)
            openGate discoveryGate
            quiescent svc
            -- a reader pins an old version (a view's load, its page read held): what later edits retire cannot be reclaimed
            gate ← addSeamGateOnce faults isRead
            holdIn pinned gate
            view ← openView svc (hostClient host) >>= either (fail . show) pure
            let (far, _) = decomposeTile (either (error . show) id (tileCoord 100 100 0))
            _ ← setViewDemand svc view lease [RegionDemand far (either (error . show) coverageTile (mkLocalCoord 0 0 0)) False] >>= either (fail . show) pure
            awaitSeamGate gate
            signalRig rig "pin"
            reached "pinned"
            bounded (atomically (inspectCensusSTM svc >>= check . all censusSettled . censusRequests))
            signalRig rig "pinned"
            reached "unpinned"
            held ← ownStatus
            statusPendingReclaimBytes held `shouldSatisfy` (> 0)
            -- the pin goes: the view closes, its held read returns, and the service reclaims what was retired
            clearViewDemand svc view >>= either (fail . show) pure
            closeView svc view
            openHeld pinned
            quiescent svc
            released ← ownStatus
            statusPendingReclaimBytes released `shouldSatisfy` (< statusPendingReclaimBytes held)
            signalRig rig "unpinned"
            go (elem "done" <$> outLinesSTM world)
            printed ← outLines world
            printed
              `shouldContain` [ "fresh\tsuccess\t" <> rendered fresh
                              , "edit\tsuccess\tok"
                              , "after the edit\tsuccess\t" <> rendered edited
                              , "edit held\tsuccess\tok"
                              , "discovery held\tsuccess\t" <> rendered discovering
                              ]
            -- the reading under the pin: retired history waiting to be reclaimed, a part of what is used
            case [Text.words (Text.drop (Text.length "pinned\tsuccess\t") l) | l ← printed, "pinned\tsuccess\t" `Text.isPrefixOf` l] of
              [[reclaim, used]] → (read (Text.unpack reclaim) > (0 ∷ Integer), read (Text.unpack reclaim) <= (read (Text.unpack used) ∷ Integer)) `shouldBe` (True, True)
              other → expectationFailure ("the pinned status printed " <> show other)
            printed `shouldContain` ["unpinned\tsuccess\t" <> rendered released, "copy changed\tsuccess\tchanged", "copy again\tsuccess\t" <> rendered released, "done"]
