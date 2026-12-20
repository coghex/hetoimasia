{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

-- | The windows between a request's commit and its settlement, the session's gate in the commit, the service's banks seen through Lua,
-- the ownership of a handle after many have been issued, and the order of logical reads after a removal. The terrain owner and the
-- adapter are held at named points by gates, so an example decides which side wins by what it does and never by how long it waits.
module Test.LuaEngine.Terrain.Windows (spec) where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (ExceptionWithContext (ExceptionWithContext), SomeException, finally, try)
import Data.Either (isLeft)
import Control.Monad (unless, void, when)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as Text
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Hetoimasia.LuaEngine.Profile (CountLimit (CopiedValueDepth, CopiedValueElements, LuaIntegerMaximum, SceneDepth, SceneSprites))
import Hetoimasia.LuaEngine.Terrain (TerrainHooks (..), noTerrainHooks)
import Test.LuaEngine.Request.Profiles (counts)
import Hetoimasia.Terrain.Generated (GeneratedShape (FullBlock), GeneratorSpec, maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency (LimitsSpec (..), RequestId, Revision (..), mkLimits)
import Hetoimasia.Terrain.Runtime
import Test.Support.Bounded (bounded)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | A presentation instance that attaches and removes a cell.
remover ∷ Script
remover =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) print('issued') self.s = 1 end"
        , "end"
        ]
    }

-- | An instance that attaches, and says what the answer was.
attacher ∷ Script
attacher =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.q = api.terrain.attach('main')"]
    , scUpdate = ["if self.q then local t = settle(api, self.q) if t then print('attach', t.status, t.error and t.error.code) self.q = nil end end"]
    }

-- | Both instances attach, and the first shares its handle; the second reads until the arena is closed, then releases the first's handle.
endedHandle ∷ Script
endedHandle =
  script
    { scPrelude = terrainPrelude <> ["SHARED = SHARED or {}"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then local t = settle(api, self.q) if t then SHARED.h = t.value self.s = 1 end end"
        , "else"
        , "  if self.s == 0 and SHARED.h then"
        , "    local t = settle(api, self.q)"
        , "    if t then self.arena = t.value print('B ready') self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 2 end"
        , "  elseif self.s == 2 then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      if t.status == 'failure' then"
        , "        try('foreign release after the issuer ended', api.terrain.release, SHARED.h)"
        , "        print('done') self.s = 3"
        , "      else self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) end"
        , "    end"
        , "  end"
        , "end"
        ]
    }

-- | An instance that attaches and then fails: in its init, with the attach in flight, or in its shutdown, holding the attachment.
failing ∷ Bool → Script
failing inInit =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"] <> ["error('init failed')" | inInit]
    , scUpdate = ["if self.s == 0 then local t = settle(api, self.q) if t then self.arena = t.value print('attached') self.s = 1 end end"]
    , scShutdown = ["error('shutdown failed')" | not inInit]
    }

-- | One cell read of an arena just attached to, which says its revision.
firstRead ∷ Script
firstRead =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.c = api.terrain.cell(t.value, {x = 0, y = 0, z = 0}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local c = settle(api, self.c)"
        , "  if c then print('revision', c.status, c.value.revision) print('done') self.s = 2 end"
        , "end"
        ]
    }

-- | An instance that, on its second update, attaches after the service has been closed.
attachAfterClose ∷ Script
attachAfterClose =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0"]
    , scUpdate =
        [ "if self.s == 0 then print('ready') self.s = 1"
        , "elseif self.s == 1 then try('attach after close', api.terrain.attach, 'x') print('done') self.s = 2 end"
        ]
    }

-- | An instance that attaches to an arena one below the revision ceiling and removes an air cell, a solid cell (reaching the ceiling), an air
-- cell again (at the ceiling), and then another solid cell (which would pass it).
atCeiling ∷ Script
atCeiling =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 1}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local r = settle(api, self.r)"
        , "  if r then print('air removal', r.status, r.value.changed, r.value.revision) self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) self.s = 2 end"
        , "elseif self.s == 2 then"
        , "  local r = settle(api, self.r)"
        , "  if r then print('solid removal', r.status, r.value.changed, r.value.revision) self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 1}) self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local r = settle(api, self.r)"
        , "  if r then print('air removal at the ceiling', r.status, r.value.changed, r.value.revision) self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = -1}) print('issued') self.s = 4 end"
        , "end"
        ]
    }

-- | An instance that attaches when a bank of the service may be full, and once more when the example says so.
pressed ∷ Script
pressed =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local a, e = api.terrain.attach('main')"
        , "  print('attach', a == nil, e and e.code) self.s = 1"
        , "elseif self.s == 1 then"
        , "  TEST_WAIT('freed')"
        , "  self.q = api.terrain.attach('main')"
        , "  print('attach again', self.q ~= nil) self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('settled', t.status, t.error and t.error.code) self.s = 3 end"
        , "end"
        ]
    }

-- | One instance attaches and lets go over and over; another then releases the first handle the first was issued.
churn ∷ Script
churn =
  script
    { scPrelude = terrainPrelude <> ["SHARED = SHARED or {}"]
    , scInit = ["self.s = 0", "self.i = 1"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then self.q = api.terrain.attach('main') self.s = 1"
        , "  elseif self.s == 1 then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      if self.i == 1 then SHARED.h = t.value end"
        , "      api.terrain.release(t.value)"
        , "      self.i = self.i + 1"
        , "      if self.i > 9 then SHARED.done = true self.s = 2 else self.s = 0 end"
        , "    end"
        , "  end"
        , "elseif SHARED.done and not self.tried then"
        , "  self.tried = true"
        , "  try('foreign release', api.terrain.release, SHARED.h)"
        , "  print('done')"
        , "end"
        ]
    }

-- | A gameplay instance that attaches, removes a cell and reads it, its column and its surface, all due at one tick.
ordered ∷ Script
ordered =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    local a = t.value"
        , "    self.r = api.terrain.remove(a, {x = 0, y = 0, z = 0})"
        , "    self.c = api.terrain.cell(a, {x = 0, y = 0, z = 0})"
        , "    self.k = api.terrain.column(a, {x = 0, y = 0, z_min = -5, z_max = 3})"
        , "    self.u = api.terrain.surface(a, {x = 0, y = 0})"
        , "    print('issued')"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local r, c, k, u = settle(api, self.r), settle(api, self.c), settle(api, self.k), settle(api, self.u)"
        , "  print('removal', r.status, r.value.changed, r.value.revision)"
        , "  print('cell', c.value.air, c.value.revision)"
        , "  local runs = {}"
        , "  for _, run in ipairs(k.value.runs) do runs[#runs + 1] = run.z_min .. ':' .. run.z_max .. ':' .. tostring(run.air) end"
        , "  print('column', k.value.revision, table.concat(runs, ','))"
        , "  print('surface', u.value.revision, u.value.z, u.value.material)"
        , "  self.s = 2"
        , "end"
        ]
    }

-- | An instance that attaches and, one update after it says it is ready, reads a cell twice: the service is closed in between the
-- host's precheck of the first read and the service's admission of it.
closesBetween ∷ Script
closesBetween =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value print('attached') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  print('ready') self.s = 2"
        , "elseif self.s == 2 then"
        , "  local ok, e = pcall(api.terrain.cell, self.arena, {x = 0, y = 0, z = 0})"
        , "  print('call', ok, string.find(tostring(e), 'closed', 1, true) ~= nil)"
        , "  local ok2, e2 = pcall(api.terrain.cell, self.arena, {x = 0, y = 0, z = 0})"
        , "  print('again', ok2, string.find(tostring(e2), 'closed', 1, true) ~= nil)"
        , "  print('done') self.s = 3"
        , "end"
        ]
    }

-- | Ground whose every column alternates solid and air for seven levels from level 0: eight runs in its first eight levels.
alternating ∷ GeneratorSpec Ground
alternating = cellGround groundName Stone (0, 7) (\_ _ → 7) (\_ _ z → if even z then Just (Soil, FullBlock) else Nothing)

-- | The alternating column (0, 0), read in a VM with the smallest valid copied-value limits: the eight-run answer of the wide range is one
-- the host could never deliver, and a one-level range is one it can.
tightReads ∷ Script
tightReads =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value"
        , "    local ok, e = pcall(api.terrain.column, self.arena, {x = 0, y = 0, z_min = 0, z_max = 8})"
        , "    print('wide column', ok, string.find(tostring(e), 'narrow the range', 1, true) ~= nil)"
        , "    local okNarrow, narrow = pcall(api.terrain.column, self.arena, {x = 0, y = 0, z_min = 0, z_max = 1})"
        , "    print('narrow column call', okNarrow)"
        , "    if okNarrow then self.q = narrow self.s = 1 else self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 2 end"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('narrow column', t.status, #t.value.runs) self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 2 end"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('cell', t.status) self.q = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('remove', t.status, t.value.changed) self.q = api.terrain.surface(self.arena, {x = 0, y = 0}) self.s = 4 end"
        , "elseif self.s == 4 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('surface', t.status) print('done') self.s = 5 end"
        , "end"
        ]
    }

-- | A service whose request bank holds two accepted commands: a third is the same immediate busy
-- (transient admission pressure: it clears when an earlier command settles and is taken).
fewCommands ∷ Config
fewCommands = defaultConfig {configLimits = either (error . show) id (mkLimits approved)}
  where
    mib = 1024 * 1024
    approved =
      LimitsSpec
        { specResidentBytes = 256 * mib
        , specEditBytes = 64 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 128
        , specQueuedCommands = 2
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

-- | Removals of one cell after another, none taken, until the service's request bank is full; then the
-- removals are taken, the first one's cell is read back and a read is served.
exhausting ∷ Script
exhausting =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.i = 0", "self.qs = {}", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.q = nil self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local res = table.pack(api.terrain.remove(self.arena, {x = self.i, y = 0, z = 0}))"
        , "  if res[1] == nil then"
        , "    print('busy', res.n, res[2].code) self.s = 2"
        , "  else self.qs[#self.qs + 1] = res[1] self.i = self.i + 1 end"
        , "elseif self.s == 2 then"
        , "  local all = true"
        , "  for k, q in pairs(self.qs) do"
        , "    if q then local t = settle(api, q) if t then self.qs[k] = false else all = false end end"
        , "  end"
        , "  if all then self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('first edit kept', t.value.air) self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = -5}) self.s = 4 end"
        , "elseif self.s == 4 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('read still served', t.status, t.value.material) print('done') self.s = 5 end"
        , "end"
        ]
    }

spec ∷ Spec
spec = describe "Terrain windows and banks" $ do
  it "commits nothing, and fails the host, when the removal's revision is one no Lua integer holds (a provider defect, never a wrapped number)" $ do
    staged ← newEmptyMVar
    commits ← newIORef (0 ∷ Int)
    reached ← newIORef False
    let -- the owner stages the removal (where the host records its defect), and commits nothing
        probe = Probe $ \point → case point of
          PointStaging _ → void (tryPutMVar staged ())
          PointCommitted _ _ → atomicModifyIORef' commits (\seen → (seen + 1, ()))
          _ → pure ()
    (_, ExceptionWithContext _ raised) ←
      fatalWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource remover)]) $ \world _ runtime →
        withRigProbe defaultConfig {configFirstRevision = 9223372036854775807} probe $ \rig → do
          _ ← openHost rig "main" yardGround
          withFvm world runtime (presentationOver rig) $ \fvm → do
            _ ← spawn world fvm "modules-test" mainPath
            untilPrinted world "issued"
            bounded (takeMVar staged)
            writeIORef reached True
    -- the owner failed with the host's defect, the body ran to its end, and the service committed nothing
    show raised `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack
    readIORef reached `shouldReturn` True
    readIORef commits `shouldReturn` 0

  it "answers a full request bank as the same immediate busy, creates nothing, keeps every earlier edit and still serves a read" $
    withRigConfig fewCommands $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource exhausting)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed `shouldContain` ["busy\t2\tbusy"]
          printed `shouldContain` ["first edit kept\ttrue"]
          printed `shouldContain` ["read still served\tsuccess\tstone"]

  it "refuses a commit once the session takes no new work, between the removal's preparation and its commit" $ do
    gate ← newGate
    probe ← removalProbe gate
    takes ← newTVarIO True
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource remover)]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTakesWork = readTVar takes}) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          -- the prepared removal is held at the commit; the session's stop wins before the owner attempts it
          awaitReached gate
          atomically (writeTVar takes False)
          openGate gate
          -- an observer of the service finds the cell as it was: nothing was committed after the session closed admission
          observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "soil")

  it "settles arena_closed, and publishes no lease, for an attach whose arena closed between its commit and its adoption" $ do
    gate ← newGate
    withRigHooks defaultConfigForRaces noProbeForRaces noTerrainHooks {hookAdopted = holdAt gate} $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource attacher)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          -- the attach is committed and its adoption held: the host closes the arena now
          awaitReached gate
          closeHost rig host
          openGate gate
          untilPrinted world "attach\tfailure\tarena_closed"
          -- no lease of the closed arena is left: the host's was released, the attachment's never published
          limitHeld (rgService rig) "leases" `shouldReturn` 0

  it "answers busy, with nothing reserved, when the service's client bank is full for an attach" $
    withRigConfig defaultConfig {configMaxClients = 1} $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource pressed)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` signalRig rig "freed") $ do
          -- the instance's own client is the one the bank holds
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "attach\ttrue\tbusy"
          limitHeld (rgService rig) "clients" `shouldReturn` 1
          limitHeld (rgService rig) "leases" `shouldReturn` 0

  it "refuses another instance's released handle after many handles have been issued since" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource churn)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          outLines world >>= \printed →
            printed `shouldSatisfy` any (\line → "foreign release => false ; " `Text.isPrefixOf` line && "another instance" `Text.isInfixOf` line)

  it "gives back the attach client of an attach that was refused busy for want of a lease, so the bank is not charged for it" $
    withRigConfig defaultConfig {configMaxClients = 3, configMaxLeases = 1} $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource pressed)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` signalRig rig "freed") $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "attach\ttrue\tbusy"
          -- the host's lease fills that bank, and the client bank had a place: the refused attach's client was given back to it
          limitHeld (rgService rig) "leases" `shouldReturn` 1
          limitHeld (rgService rig) "clients" `shouldReturn` 2
          -- the lease was the want: once the host gives it up the same attach is admitted, and finds no arena
          closeHost rig host
          signalRig rig "freed"
          untilPrinted world "settled\tfailure\tnot_found"

  it "refuses another instance's handle after its issuer has ended and the arena is closed" $
    withRig $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource endedHandle)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          issuer ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "B ready"
          -- the issuer is over, not only asked to stop, before the closure lets the peer try its handle
          stopSpawned issuer
          stepUntil world ((== Just Instance.Stopped) <$> phaseOfSTM issuer)
          closeHost rig host
          untilPrinted world "done"
          outLines world >>= \printed →
            printed `shouldSatisfy` any (\line → "foreign release after the issuer ended => false ; " `Text.isPrefixOf` line && "another instance" `Text.isInfixOf` line)

  it "leaves no lease or client behind, and the host's arena open, when an instance fails in its init, or in its shutdown, holding an attach in flight or an attachment" $
    mapM_
      ( \inInit →
          withRig $ \rig → do
            host ← openHost rig "main" yardGround
            withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (failing inInit))]) $ \world _ runtime →
              withFvm world runtime (presentationOver rig) $ \fvm → do
                spawned ← admitOnly world fvm "modules-test" mainPath
                unless inInit $ untilPrinted world "attached" >> stopSpawned spawned
                failure ← settledFailure spawned
                failure `shouldSatisfy` isJust
                -- what the instance held of the service is given back: the host's lease is the one left, and its arena is open
                waitUntil ((== 1) <$> limitHeld (rgService rig) "leases")
                limitHeld (rgService rig) "arenas" `shouldReturn` 1
                -- the application forgets an instance it has observed end, as the session does: its clients, its own and the one it attached as,
                -- end with it
                limitHeld (rgService rig) "clients" `shouldReturn` 3
                forgetInstance (fvFacade fvm) (spId spawned)
                limitHeld (rgService rig) "clients" `shouldReturn` 1
                closeHost rig host
                waitUntil ((== 0) <$> limitHeld (rgService rig) "arenas")
      )
      [True, False]

  it "publishes a revision the profile's integer ceiling holds, and settles a host defect for the first one above it" $ do
    mapM_
      ( \(first, expectDefect) →
          if expectDefect
            then do
              (_, ExceptionWithContext _ raised) ←
                fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource firstRead)]) $ \world _ runtime →
                  withRigConfig defaultConfig {configFirstRevision = first} $ \rig → do
                    _ ← openHost rig "main" yardGround
                    withFvm world runtime (presentationOver rig) $ \fvm → do
                      _ ← spawn world fvm "modules-test" mainPath
                      stepUntil world (pure False)
              show raised `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack
            else
              withWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource firstRead)]) $ \world _ runtime →
                withRigConfig defaultConfig {configFirstRevision = first} $ \rig → do
                  _ ← openHost rig "main" yardGround
                  withFvm world runtime (presentationOver rig) $ \fvm → do
                    _ ← spawn world fvm "modules-test" mainPath
                    untilPrinted world "done"
                    outLines world >>= \printed → printed `shouldContain` ["revision\tsuccess\t40"]
      )
      [(40, False), (41, True)]

  it "answers an attach's refusal as ordinary when the service is closed before the instance's first attach client" $
    withRig $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource attachAfterClose)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "ready"
          closeService (rgService rig)
          untilPrinted world "done"
          outLines world >>= \printed →
            printed `shouldSatisfy` any (\line → "attach after close => false ; " `Text.isPrefixOf` line && "closed" `Text.isInfixOf` line)

  it "lets removals through up to the revision ceiling, a removal of air at the ceiling included, and refuses the one that would pass it with nothing committed" $ do
    staged ← newEmptyMVar
    stagings ← newIORef (Set.empty ∷ Set.Set RequestId)
    commits ← newIORef (Set.empty ∷ Set.Set RequestId)
    reached ← newIORef False
    let -- the fourth removal, the one the ceiling refuses, is staged and never committed
        probe = Probe $ \point → case point of
          PointStaging rid → do
            modifyIORef' stagings (Set.insert rid)
            removals ← Set.size <$> readIORef stagings
            when (removals == 4) (void (tryPutMVar staged ()))
          PointCommitted rid _ → modifyIORef' commits (Set.insert rid)
          _ → pure ()
    (_, ExceptionWithContext _ raised) ←
      fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource atCeiling)]) $ \world _ runtime →
        withRigProbe defaultConfig {configFirstRevision = 39} probe $ \rig → do
          _ ← openHost rig "main" yardGround
          withFvm world runtime (presentationOver rig) $ \fvm → do
            _ ← spawn world fvm "modules-test" mainPath
            untilPrinted world "issued"
            printed ← outLines world
            -- below the ceiling air changes nothing, and a solid cell takes the revision to the ceiling itself
            printed `shouldContain` ["air removal\tsuccess\tfalse\t39", "solid removal\tsuccess\ttrue\t40"]
            -- at the ceiling a removal of air still succeeds, unchanged, at the revision it finds: it needs no revision beyond the ceiling
            printed `shouldContain` ["air removal at the ceiling\tsuccess\tfalse\t40"]
            -- the arena stands at the ceiling: a removal that would change it needs the next revision and is refused, a defect of the host's
            bounded (takeMVar staged)
            writeIORef reached True
    show raised `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack
    readIORef reached `shouldReturn` True
    -- and nothing of it was committed: the three removals that ended at or below the ceiling committed (two of them unchanged), the fourth did not
    (Set.size <$> readIORef commits) `shouldReturn` 3

  it "leaves no lease behind, and the host's arena open, when the host's adoption of an offered lease fails" $ do
    reached ← newIORef False
    (_, ExceptionWithContext _ _) ←
      fatalWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource attacher)]) $ \world _ runtime →
        withRigHooks defaultConfigForRaces noProbeForRaces noTerrainHooks {hookAdopting = ioError (userError "adoption failed")} $ \rig → do
          _ ← openHost rig "main" yardGround
          withFvm world runtime (presentationOver rig) $ \fvm → do
            _ ← admitOnly world fvm "modules-test" mainPath
            failed ← try @SomeException (stepUntil world (pure False))
            failed `shouldSatisfy` isLeft
            limitHeld (rgService rig) "arenas" `shouldReturn` 1
            limitHeld (rgService rig) "leases" `shouldReturn` 1
            writeIORef reached True
    readIORef reached `shouldReturn` True

  it "recomputes a logical cell, column and surface read ordered after a removal of the same cell, after the removal committed, and reports the post-removal values and revision" $ do
    captured ← newTVarIO (Map.empty ∷ Map.Map RequestId (Set.Set Revision))
    staged ← newTVarIO (Set.empty ∷ Set.Set RequestId)
    committed ← newTVarIO (Map.empty ∷ Map.Map RequestId Revision)
    let -- what the owner does for each request: the revisions a read's answer was captured at, and whether an edit was staged and committed
        probe = Probe $ \point → atomically $ case point of
          PointCaptured rid _ revision → modifyTVar' captured (Map.insertWith Set.union rid (Set.singleton revision))
          PointStaging rid → modifyTVar' staged (Set.insert rid)
          PointCommitted rid revision → modifyTVar' committed (Map.insert rid revision)
          _ → pure ()
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource ordered)]) $ \world _ runtime →
        withFvm world runtime (gameplayOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          -- the tick that settles the attachment issues the removal, the cell, the column and the surface, all due at the next
          tickUntil fvm (elem "issued" <$> outLinesSTM world)
          -- the stale captures exist before the commit: the removal is staged and each of the three reads captured at revision 0, and the tick
          -- that grants them has not begun
          reads' ← bounded . atomically $ do
            prepared ← Map.keysSet . Map.filter (Set.member (Revision 0)) <$> readTVar captured
            removals ← readTVar staged
            check (Set.size prepared == 3 && Set.size removals == 1)
            pure prepared
          readTVarIO committed `shouldReturn` Map.empty
          tickUntil fvm (elem "surface\t1\t-1\tsoil" <$> outLinesSTM world)
          printed ← outLines world
          printed `shouldContain` ["removal\tsuccess\ttrue\t1"]
          printed `shouldContain` ["cell\ttrue\t1"]
          printed `shouldContain` ["column\t1\t-5:-3:false,-3:0:false,0:3:true"]
          -- the one removal committed, and each of those same three reads was captured again at the revision it made
          removal ← readTVarIO staged
          readTVarIO committed `shouldReturn` Map.fromSet (const (Revision 1)) removal
          again ← Map.keysSet . Map.filter (Set.member (Revision 1)) <$> readTVarIO captured
          reads' `shouldSatisfy` (`Set.isSubsetOf` again)

  it "refuses a read whose largest answer the VM's copied-value limits could never carry as an ordinary error, and never fails the host" $
    mapM_
      ( \(depth, narrowCarried) →
          withRig $ \rig → do
            _ ← openHost rig "main" alternating
            withWorld (counts [(CopiedValueDepth, depth), (SceneDepth, 3), (CopiedValueElements, 30), (SceneSprites, 1)]) (Layout [("lua/main.lua", scriptSource tightReads)]) $ \world _ runtime →
              withFvm world runtime (presentationOver rig) $ \fvm → do
                spawned ← spawn world fvm "modules-test" mainPath
                untilPrintedBy world spawned "done"
                printed ← outLines world
                -- the wide range is refused by the host's own judgement of its largest answer, before the service is handed it
                printed `shouldContain` ["wide column\tfalse\ttrue"]
                -- depth 4 carries a one-run column answer; depth 3 carries no column answer at all, and refuses each range the same way
                printed `shouldContain` ["narrow column call\t" <> (if narrowCarried then "true" else "false")]
                when narrowCarried (printed `shouldContain` ["narrow column\tsuccess\t1"])
                -- what fits is unaffected, and the instance was never failed
                printed `shouldContain` ["cell\tsuccess", "remove\tsuccess\ttrue", "surface\tsuccess"]
      )
      [(4, True), (3, False)]

  it "answers a service that closed after the host's precheck as the same permanent refusal, with nothing reserved, and a closed service before it the same way" $ do
    gate ← newGate
    armed ← newIORef False
    let holdFirst = do
          go ← atomicModifyIORef' armed (\a → (False, a))
          when go (holdAt gate)
    withRigHooks defaultConfigForRaces noProbeForRaces noTerrainHooks {hookSubmitting = holdFirst} $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource closesBetween)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "ready"
          -- the next update's read passes the precheck (the service admits), is admitted by the host, and is held before the service's own
          -- admission: the service closes there
          writeIORef armed True
          pumpUntilReached world gate
          closeService (rgService rig)
          openGate gate
          untilPrinted world "done"
          printed ← outLines world
          -- the service refused the hand-off: a permanent, ordinary refusal that names the closure; and the next call is refused by the precheck
          printed `shouldContain` ["call\tfalse\ttrue", "again\tfalse\ttrue"]
          -- the refused hand-off left no request in the service (a closed service holds nothing it was asked since), and the service is coherent
          census ← atomically (inspectCensusSTM (rgService rig))
          length (censusRequests census) `shouldBe` 0
          inspectInvariants (rgService rig) `shouldReturn` []

  it "releases at once the lease an attach built, when its instance stops between the build and the settlement, leaving only the host's lease" $ do
    gate ← newGate
    withRigHooks defaultConfigForRaces noProbeForRaces noTerrainHooks {hookAdopted = holdAt gate} $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource attacher)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          spawned ← admitOnly world fvm "modules-test" mainPath
          pumpUntilReached world gate
          stopSpawned spawned
          openGate gate
          failure ← settledFailure spawned
          isJust failure `shouldBe` False
          -- the attach's lease, built and never published, was released: the host's is the only lease left, and its arena is live
          limitHeld (rgService rig) "arenas" `shouldReturn` 1
          limitHeld (rgService rig) "leases" `shouldReturn` 1
