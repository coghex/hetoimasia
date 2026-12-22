{-# LANGUAGE OverloadedStrings #-}

-- | The matrices of the acceptance section: every expected failure read and unread, the banks a smaller validated profile reaches, the
-- permanent refusals that stay permanent under pressure, the places that stay charged until their work is retired, and releasing twice.
-- Each runs real Lua instances over the real service.
module Test.LuaEngine.Terrain.Matrix (spec) where

import Control.Exception (finally)
import Control.Concurrent.STM (atomically, readTVar)
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.Set as Set
import Control.Monad (forM_, replicateM_, void, when)
import Data.Maybe (isJust)
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Hetoimasia.Scripting.Lua.Provider (advanceRequestEpoch)
import Hetoimasia.Scripting.Lua.Scheduled (scheduledEndpoint)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (CountLimit (CopiedValueDepth, RequestsPerInstance, RequestsPerVm, SceneDepth), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain (issuePick, terrainCodes, terrainCodesFor, terrainFailureReply)
import Hetoimasia.Scripting.Lua.Admission (ExpectedFailure (..))
import Hetoimasia.Scripting.Lua.Provider (ProviderReply (..))
import Hetoimasia.Terrain.Cell (Cell (CornerExact, CornerSolid), CornerFill (..), mkColumn, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), tileCoord)
import Hetoimasia.Terrain.Discovery (Capacity (CapacityObligations))
import Hetoimasia.Terrain.Generated (ChunkFailure (SkyOutsideLevels), GeneratedShape (FullBlock), GeneratorSpec, maxPackedChunkBytes)
import Hetoimasia.Terrain.Query (QueryError (TooManyRuns), QueryLimits (..), defaultQueryLimits)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), RequestId, Revision (..), mkLimits)
import Hetoimasia.Terrain.Runtime (Config (..), Failure (..), FullWhy (..), GeneratorFailure (..), StorageFault (..), Point (PointCaptured), Precondition (..), Probe (..), await, censusRequests, closeService, defaultConfig, inspectCensusSTM, inspectReceiptsSTM, replaceAt, replacedChanged)
import Hetoimasia.Terrain.Runtime.Receipt (ReceiptEntry (..), mkOperationId, mkReceiptRequest)
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Hetoimasia.Terrain.Source (SourceError (TooManyMaterials))
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Support

-- | Ground of 1,024 one-level runs, soil and stone by turns, from level 0 under open air: a column answer over two thousand levels has
-- more than the 1,024 runs the service returns.
alternating ∷ GeneratorSpec Ground
alternating = cellGround groundName Stone (0, 1024) (\_ _ → 1024) (\_ _ z → Just (if even z then Soil else Stone, FullBlock))

-- | Every expected failure a script can reach, read and then the same call unread, each followed by the next step: the instance runs on.
failures ∷ Script
failures =
  stepsScript
    (attachNamed "main")
    []
    [ Step "alt" "return api.terrain.attach('alt')" "return 'ok'"
    , Step "not_found read" "return api.terrain.attach('nope')" "return 'ok'"
    , Step "not_found unread" "api.terrain.attach('nope') return nil" "return 'ok'"
    , Step "too_large read" "return api.terrain.column(V['alt'], {x = 0, y = 0, z_min = 0, z_max = 2048})" "return 'ok'"
    , Step "too_large unread" "api.terrain.column(V['alt'], {x = 0, y = 0, z_min = 0, z_max = 2048}) return nil" "return 'ok'"
    , Step "stale_view read" "return api.terrain.remove(A, {x = 0, y = 0, z = 0}, TEST_PICK(1))" "return 'ok'"
    , Step "stale_view unread" "api.terrain.remove(A, {x = 0, y = 0, z = 0}, TEST_PICK(1)) return nil" "return 'ok'"
    , Step "closing" "TEST_WAIT('closed') return nil" "return 'ok'"
    , Step "arena_closed read" "return api.terrain.cell(A, {x = 0, y = 0, z = 0})" "return 'ok'"
    , Step "arena_closed unread" "api.terrain.cell(A, {x = 0, y = 0, z = 0}) return nil" "return 'ok'"
    , Step "alive" "return api.terrain.attach('still')" "return 'ok'"
    ]

-- | An instance with a request bank of two: an arena, a read and a replacement of three cells left untaken, and then each call asked while
-- the bank is full.
fullBank ∷ Script
fullBank =
  script
    { scPrelude =
        terrainPrelude
          <> [ "local function busy(label, ...)"
             , "  local res = table.pack(...)"
             , "  print(label, res.n, res[1] == nil, res[2] and res[2].code)"
             , "end"
             , "local function three(operation)"
             , "  local soil, air, cells = {material = 'soil', corner_mask = 15}, {air = true}, {}"
             , "  for i = 1, 3 do cells[i] = {x = 16 * i, y = 0, z = 0, observed = soil, final = air} end"
             , "  return {operation = operation, incarnation = 0, revision = 0, cells = cells}"
             , "end"
             ]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    local A = t.value"
        , "    self.a = api.terrain.cell(A, {x = 0, y = 0, z = 0})"
        , "    self.b = api.terrain.replace(A, three(1))"
        , "    print('three cells', self.b ~= nil)"
        , "    busy('replace', api.terrain.replace(A, three(2)))"
        , "    busy('cell', api.terrain.cell(A, {x = 2, y = 0, z = 0}))"
        , "    busy('column', api.terrain.column(A, {x = 0, y = 0, z_min = 0, z_max = 3}))"
        , "    busy('surface', api.terrain.surface(A, {x = 0, y = 0}))"
        , "    busy('remove', api.terrain.remove(A, {x = 0, y = 0, z = 0}))"
        , "    busy('attach', api.terrain.attach('main'))"
        , "    print('done') self.s = 1"
        , "  end"
        , "end"
        ]
    }

-- | Both instances attach and the first shares its handle; the second fills its request bank of two, and then uses the first's handle.
foreignUnderPressure ∷ Script
foreignUnderPressure =
  script
    { scPrelude = terrainPrelude <> ["SHARED = SHARED or {}"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then local t = settle(api, self.q) if t then SHARED.h = t.value self.s = 1 end end"
        , "else"
        , "  if self.s == 0 and SHARED.h then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      self.b = t.value"
        , "      self.r1 = api.terrain.cell(self.b, {x = 0, y = 0, z = 0})"
        , "      self.r2 = api.terrain.cell(self.b, {x = 1, y = 0, z = 0})"
        , "      local full = select('#', api.terrain.cell(self.b, {x = 2, y = 0, z = 0}))"
        , "      print('bank full', full)"
        , "      local ok, e = pcall(api.terrain.cell, SHARED.h, {x = 0, y = 0, z = 0})"
        , "      print('foreign under pressure', ok, string.find(tostring(e), 'another instance', 1, true) ~= nil, string.find(tostring(e), 'busy', 1, true) ~= nil)"
        , "      print('done') self.s = 1"
        , "    end"
        , "  end"
        , "end"
        ]
    }

-- | An instance with a request bank of two that fills it and then asks for a third read on every update, saying what each answer was.
stoppedUnderPressure ∷ Script
stoppedUnderPressure =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    self.r1 = api.terrain.cell(self.a, {x = 0, y = 0, z = 0})"
        , "    self.r2 = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local ok, r, e = pcall(api.terrain.cell, self.a, {x = 2, y = 0, z = 0})"
        , "  if ok then print('try', ok, r == nil and e and e.code or 'accepted')"
        , "  else print('try', ok, string.find(tostring(r), 'stopping', 1, true) ~= nil, string.find(tostring(r), 'busy', 1, true) ~= nil) end"
        , "end"
        ]
    }

-- | An instance with a request bank of two that fills it and then asks for a third read on every update, saying what each answer was:
-- the service is closed by the example in between.
closedUnderPressure ∷ Script
closedUnderPressure =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    self.r1 = api.terrain.cell(self.a, {x = 0, y = 0, z = 0})"
        , "    self.r2 = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local ok, r, e = pcall(api.terrain.cell, self.a, {x = 2, y = 0, z = 0})"
        , "  if ok then print('closed try', ok, r == nil and e and e.code or 'accepted')"
        , "  else print('closed try', ok, string.find(tostring(r), 'closed', 1, true) ~= nil, string.find(tostring(r), 'busy', 1, true) ~= nil) end"
        , "end"
        ]
    }

-- | An instance with a request bank of one: a read the owner is preparing (it is held where that read captures its answer) is cancelled and
-- taken; the place is still charged, as the owner has not finished with what the read borrowed, and is free once it has.
cancelledStayCharged ∷ Script
cancelledStayCharged =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.a = t.value self.r = api.terrain.cell(self.a, {x = 0, y = 0, z = 0}) print('issued') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  print('cancel', api.request.cancel(self.r))"
        , "  print('take', api.request.take(self.r).status)"
        , "  local r, e = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "  print('while preparing', r == nil and e.code or 'accepted')"
        , "  self.s = 2"
        , "elseif self.s == 2 then"
        , "  local r = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "  if r ~= nil then print('free') self.s = 3 else print('still busy') end"
        , "end"
        ]
    }

-- | A read started, seen complete and taken in one invocation, before the owner's next boundary can account its work; the instance then does
-- nothing more with terrain.
takenInTheSameInvocation ∷ Script
takenInTheSameInvocation =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    local r = api.terrain.cell(self.a, {x = 0, y = 0, z = 0})"
        , "    TEST_AWAIT_SETTLED()"
        , "    print('ready', api.request.ready(r))"
        , "    print('take', api.request.take(r).status)"
        , "    print('taken')"
        , "    self.s = 1"
        , "  end"
        , "end"
        ]
    }

-- | Calls whose refusal is permanent (the answer could never be carried, the cell lies beyond the service's extent), made with the
-- request bank (of one) full and then with it free: each must be the same ordinary error, never busy.
permanentUnderPressure ∷ [Text] → Script
permanentUnderPressure calls =
  script
    { scPrelude =
        terrainPrelude
          <> [ "local function refusal(label, ...)"
             , "  local ok, r, e = pcall(...)"
             , "  if ok then print(label, 'returned', r == nil and e and e.code or 'accepted')"
             , "  else print(label, 'refused', string.find(tostring(r), 'busy', 1, true) == nil) end"
             , "end"
             , "local function each(api, A, phase)"
             ]
          <> ["  refusal(" <> Text.pack (show (Text.unpack label)) <> " .. ' ' .. phase, " <> call <> ")" | call ← calls, let label = last (Text.splitOn "." (Text.takeWhile (/= ',') call))]
          <> ["end"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    self.r = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "    each(api, self.a, 'full')"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.r)"
        , "  if t then each(api, self.a, 'free') print('done') self.s = 2 end"
        , "end"
        ]
    }

-- | A call the service serves, made with the request bank (of one) full and then, once the read that filled it was taken, at every update
-- until it is accepted: the place of a read taken before the owner's boundary has reaped its work comes back at the next one. The column it
-- answers is taken, and its runs are printed.
servedUnderPressure ∷ Text → Script
servedUnderPressure call =
  script
    { scPrelude =
        terrainPrelude
          <> exactPrelude
          <> [ "local function ask(f, ...) return f(...) end"
             , "local function runs(v) local o = {} for i, r in ipairs(v.runs) do o[i] = r.z_min .. '-' .. r.z_max .. '|' .. (r.air and 'air' or exact(r) or r.material .. ':' .. r.corner_mask) end return table.concat(o, ' ') end"
             ]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    self.r = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "    local A = self.a"
        , "    local r, e = ask(" <> call <> ")"
        , "    print('full', r == nil and e.code or 'accepted')"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  if settle(api, self.r) then self.s = 2 end"
        , "end"
        , "local A = self.a"
        , "if self.s == 2 then"
        , "  self.r = ask(" <> call <> ")"
        , "  if self.r then self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local t = settle(api, self.r)"
        , "  if t then print('served', t.status, t.value and runs(t.value)) print('done') self.s = 4 end"
        , "end"
        ]
    }

-- | The attached instance (a request bank of one) attaches, reads a cell (the owner is held where the read has captured its answer),
-- takes whatever the read settles as once the arena has been closed under it, and asks again until a place is free.
closedAttached ∷ Script
closedAttached =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t and t.status == 'success' then self.b = t.value self.r = api.terrain.cell(self.b, {x = 0, y = 0, z = 0}) print('read issued') self.s = 1"
        , "  elseif t then print('attach failed', t.status, t.error and t.error.code) self.s = 5 end"
        , "elseif self.s == 1 then"
        , "  if api.request.ready(self.r) then"
        , "    local t = api.request.take(self.r)"
        , "    print('settled', t.status, t.error and t.error.code)"
        , "    local r, e = api.terrain.cell(self.b, {x = 1, y = 0, z = 0})"
        , "    print('after taking', r == nil and e.code or 'accepted')"
        , "    self.s = 2"
        , "  end"
        , "elseif self.s == 2 then"
        , "  local r = api.terrain.cell(self.b, {x = 1, y = 0, z = 0})"
        , "  if r ~= nil then print('free') self.s = 3 else print('still busy') end"
        , "end"
        ]
    }

-- | An instance that attaches and reads a cell: the owner is held where the read has captured its answer.
heldRead ∷ Script
heldRead =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.a = t.value self.r = api.terrain.cell(self.a, {x = 0, y = 0, z = 0}) print('read issued') self.s = 1 end"
        , "end"
        ]
    }

-- | The service limited to two regions for one request.
fewRegions ∷ Config
fewRegions = defaultConfig {configLimits = either (error . show) id (mkLimits approved)}
  where
    mib = 1024 * 1024
    approved =
      LimitsSpec
        { specResidentBytes = 256 * mib
        , specEditBytes = 16 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 128
        , specQueuedCommands = 256
        , specPinsPerView = 2
        , specAgingQuanta = 8
        , specQueryRegions = 2
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 2
        , specCameraRegions = 16
        , specChunkBytes = toInteger maxPackedChunkBytes
        }

-- | Calls at the edges of the supported coordinate range: the highest and lowest cells, columns and surfaces the facade accepts.
edges ∷ Script
edges =
  stepsScript
    (attachNamed "main")
    []
    [ Step "column at the top" "return api.terrain.column(A, {x = 0, y = 0, z_min = (1 << 62) - 4, z_max = 1 << 62})" "return 'ok'"
    , Step "cell at the top" "return api.terrain.cell(A, {x = 0, y = 0, z = (1 << 62) - 1})" "return 'ok'"
    , Step "surface at the high corner" "return api.terrain.surface(A, {x = (1 << 62) - 1, y = (1 << 62) - 1})" "return 'ok'"
    , Step "surface at the low corner" "return api.terrain.surface(A, {x = -(1 << 62), y = -(1 << 62)})" "return 'ok'"
    , Step "cell at the low corner" "return api.terrain.cell(A, {x = -(1 << 62), y = -(1 << 62), z = -(1 << 62)})" "return 'ok'"
    , Step "remove at the top" "return api.terrain.remove(A, {x = (1 << 62) - 1, y = 0, z = (1 << 62) - 1})" "return 'ok'"
    ]

-- | A gameplay instance (a request bank of one) that attaches and, at tick 1, reads a cell, due at tick 2; at tick 2 it takes what
-- the read settled as, and asks again at every tick until a place is free.
closedAttachedLogical ∷ Script
closedAttachedLogical =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "local tick = api.time.tick()"
        , "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t and t.status == 'success' then self.b = t.value self.r = api.terrain.cell(self.b, {x = 0, y = 0, z = 0}) print('read issued at', tick) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.r)"
        , "  if t then"
        , "    print('settled at', tick, t.status, t.error and t.error.code)"
        , "    local r, e = api.terrain.cell(self.b, {x = 1, y = 0, z = 0})"
        , "    print('after taking at', tick, r == nil and e.code or 'accepted')"
        , "    self.s = 2"
        , "  end"
        , "elseif self.s == 2 then"
        , "  local r = api.terrain.cell(self.b, {x = 1, y = 0, z = 0})"
        , "  if r ~= nil then print('free') self.s = 3 else print('still busy') end"
        , "end"
        ]
    }

-- | A gameplay instance that attaches (due tick 1) and, at tick 1, reads a cell, due at tick 2.
heldReadLogical ∷ Script
heldReadLogical =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.a = t.value self.r = api.terrain.cell(self.a, {x = 0, y = 0, z = 0}) print('read issued') self.s = 1 end"
        , "end"
        ]
    }

-- | An instance that releases its attachment twice at once, and then again until the release has retired.
releasesTwice ∷ Script
releasesTwice =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value"
        , "    print('first release', api.terrain.release(self.a))"
        , "    print('second release', api.terrain.release(self.a))"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local late = api.terrain.release(self.a)"
        , "  if late == 'already_released' then print('late release', late) print('done') self.s = 2 end"
        , "end"
        ]
    }

-- | Both instances attach; the first shares its @api.terrain@; the second calls that captured table with the first's handle.
capturedFacade ∷ Script
capturedFacade =
  script
    { scPrelude = terrainPrelude <> ["SHARED = SHARED or {}"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then local t = settle(api, self.q) if t then SHARED.terrain = api.terrain SHARED.h = t.value self.s = 1 end end"
        , "elseif SHARED.h and self.s == 0 then"
        , "  self.s = 1"
        , "  local ok, e = pcall(function() return SHARED.terrain.cell(SHARED.h, {x = 0, y = 0, z = 0}) end)"
        , "  print('captured facade', ok, string.sub(tostring(e), 1, 160))"
        , "  print('done')"
        , "end"
        ]
    }

-- | An instance with a request bank of two, full of results nobody has taken, that cancels, releases its attachment and goes on.
fullQueue ∷ Script
fullQueue =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.a = t.value self.held = {}"
        , "    self.held[1] = api.terrain.cell(self.a, {x = 0, y = 0, z = 0})"
        , "    self.held[2] = api.terrain.cell(self.a, {x = 1, y = 0, z = 0})"
        , "    print('full', select('#', api.terrain.cell(self.a, {x = 2, y = 0, z = 0})))"
        , "    print('cancel', api.request.cancel(self.held[1]))"
        , "    print('release', api.terrain.release(self.a))"
        , "    print('done') self.s = 1"
        , "  end"
        , "end"
        ]
    }

-- | An instance with an unread expected terrain failure, and then a required request of another service that fails.
unrelatedRequired ∷ Script
unrelatedRequired =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.unread = api.terrain.attach('nope')"]
    , scUpdate =
        [ "self.s = self.s + 1"
        , "if self.s < 6 then print('alive', self.s)"
        , "elseif self.s == 6 then self.r = api.content.data('missing.bin') print('required issued') end"
        ]
    }

spec ∷ Spec
spec = describe "Terrain matrices" $ do
  it "reads, and leaves unread, each expected failure a script can reach, and the instance runs its next update after each" $
    withRig $ \rig → do
      host ← openHost rig "main" yardGround
      _ ← openWith rig (hostClient host) (arenaName rig "modules-test" "alt") alternating
      -- the one authority this example issues is for the first arena of a fresh service at a revision it never has: a stale view
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 5))
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource failures)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` signalRig rig "closed") $ do
          spawned ← spawn world fvm "modules-test" mainPath
          stepUntil world (elem "entered closed" <$> readTVar (rgTrace rig))
          closeHost rig host
          signalRig rig "closed"
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ [("not_found", "not_found read"), ("too_large", "too_large read"), ("stale_view", "stale_view read"), ("arena_closed", "arena_closed read")] $ \(code, label) →
            printed `shouldContain` [label <> "\tfailure\t" <> code]
          -- an unread failure prints nothing and fails nothing: the instance went on to its next step, and the last one
          forM_ ["not_found unread", "too_large unread", "stale_view unread", "arena_closed unread"] $ \label →
            printed `shouldNotSatisfy` any ((label <> "\t") `Text.isPrefixOf`)
          printed `shouldContain` ["alive\tfailure\tnot_found"]

  it "maps every failure the service can settle to a code the host declared, source_failure included, or to the host's own defect" $ do
    forM_ [NotFound, ArenaClosed, StaleView, Definition (TooManyMaterials 4095), TooLarge (TooManyRuns 1024), SourceFailure "a region could not be read", NameInUse, AtCapacity CapacityObligations, MaySeal, IdentityConflict] $ \failure →
      case terrainFailureReply failure of
        ProviderExpected found → expectedCode found `shouldSatisfy` (`elem` terrainCodes)
        other → expectationFailure (show failure <> " was not an expected failure: " <> take 80 (show other))
    -- the storage outcomes (TRA-23) map to their own codes, never to a defect, busy or another code
    forM_
      [ (FaultComplexity "compiled arena" 2 1, "source_complexity")
      , (FaultFull (AllowanceExhausted 3 2 1), "storage_full")
      , (FaultSizeNotIncreased 128 64, "storage_size_not_increased")
      ]
      $ \(fault, code) → case terrainFailureReply (StorageFailed fault) of
        ProviderExpected found → expectedCode found `shouldBe` code
        other → expectationFailure (show fault <> " was not an expected failure: " <> take 80 (show other))
    -- a generator's failure, whichever it is, is one code and one fixed message, with no other field: its detail stays in the engine
    let region = RegionCoord 0 0 0
        column = either (error . show) id (mkColumn 16 0)
    forM_ [ChunkThrew region, ChunkRefused region (SkyOutsideLevels column), ColumnSkyFailed column] $ \failure →
      case terrainFailureReply (Generator failure) of
        ProviderExpected found →
          found `shouldBe` ExpectedFailure "generator_failure" "the arena's generator failed for ground this request needs: nothing changed" Nothing Nothing
        other → expectationFailure (show failure <> " was not an expected failure: " <> take 80 (show other))
    -- each endpoint declares the storage codes and the generator's the service can settle it with, and only those
    let storage = filter (`notElem` take 7 terrainCodes) . terrainCodesFor
    map (\e → (e, storage e)) ["terrain_open", "terrain_attach", "terrain_cell", "terrain_column", "terrain_surface", "terrain_remove", "terrain_narrow", "terrain_replace", "terrain_incarnation", "terrain_status", "terrain_grow_storage", "terrain_retry_storage"]
      `shouldBe` [ ("terrain_open", ["source_complexity", "storage_unsupported", "reservation_failed", "storage_io"])
                 , ("terrain_attach", [])
                 , ("terrain_cell", ["storage_io", "storage_integrity", "generator_failure"])
                 , ("terrain_column", ["storage_io", "storage_integrity", "generator_failure"])
                 , ("terrain_surface", ["storage_io", "storage_integrity", "generator_failure"])
                 , ("terrain_remove", ["storage_full", "storage_io", "storage_integrity", "edit_capacity", "generator_failure"])
                 , ("terrain_narrow", ["storage_full", "storage_io", "storage_integrity", "edit_capacity", "generator_failure"])
                 , ("terrain_replace", ["storage_full", "storage_io", "storage_integrity", "edit_capacity", "may_seal", "identity_conflict", "receipt_capacity", "generator_failure"])
                 , ("terrain_incarnation", [])
                 , ("terrain_status", [])
                 , ("terrain_grow_storage", ["storage_unsupported", "reservation_failed", "storage_io", "storage_size_not_increased"])
                 , ("terrain_retry_storage", ["storage_io"])
                 ]
    -- the nineteen codes are exactly the ten the failures above map to, the seven storage codes, a full receipt table's and the generator's
    terrainCodes
      `shouldMatchList` [ "not_found", "arena_closed", "stale_view", "definition", "source_failure", "too_large", "name_in_use", "edit_capacity", "may_seal", "identity_conflict", "receipt_capacity"
                        , "source_complexity", "storage_unsupported", "reservation_failed", "storage_full", "storage_io", "storage_integrity", "storage_size_not_increased", "generator_failure"
                        ]
    -- what the service never declared to a script is the host's defect, never a code
    forM_ [Superseded "overtaken", HostFailure "an accounting defect"] $ \failure →
      case terrainFailureReply failure of
        ProviderFailure _ → pure ()
        other → expectationFailure (show failure <> " must be a defect, found " <> take 80 (show other))

  it "reaches each request bank of a smaller validated profile with exactly two values, one of them for three cells as for a read, and no call that was refused busy reached the service" $
    withRigConfig (accepting defaultConfigForRaces) $ \rig → do
      host ← openAccepting rig (arenaName rig "modules-test" "main") yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource fullBank)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed `shouldContain` ["three cells\ttrue"]
          forM_ ["replace", "cell", "column", "surface", "remove", "attach"] $ \label →
            printed `shouldContain` [label <> "\t2\ttrue\tbusy"]
          -- the replacement that had a place keeps its receipt, and the refused one nothing
          quiescent (rgService rig)
          atomically (inspectReceiptsSTM (rgService rig) (hostLease host)) `shouldReturn` Just (1, 0)
          -- the refused attach made no lease and no client: the host's client and lease, the instance's two clients and its one lease
          limitHeld (rgService rig) "leases" `shouldReturn` 2
          limitHeld (rgService rig) "clients" `shouldReturn` 3

  it "refuses another instance's handle as an ordinary error, never busy, while the caller's request bank is full" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 4)]) (Layout [("lua/main.lua", scriptSource foreignUnderPressure)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          printed ← outLines world
          printed `shouldContain` ["bank full\t2"]
          printed `shouldContain` ["foreign under pressure\tfalse\ttrue\tfalse"]

  it "refuses a call of a stopping session as an ordinary error, never busy, while the request bank is full" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource stoppedUnderPressure)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          -- the bank is full and the session takes work: busy
          untilPrinted world "try\ttrue\tbusy"
          -- the session stops, the bank is as full, and the answer is the refusal of a stopping session
          setAdmission world AdmissionStopping
          untilPrinted world "try\tfalse\ttrue\tfalse"
          setAdmission world AdmissionOpen

  it "refuses a call of a closed service as an ordinary error, never busy, while the request bank is full" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource closedUnderPressure)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "closed try\ttrue\tbusy"
          closeService (rgService rig)
          untilPrinted world "closed try\tfalse\ttrue\tfalse"

  it "keeps the place of a cancelled and taken request charged until the owner has finished preparing it" $ do
    gate ← newGate
    -- the owner is held where the read has captured its answer: it is running the read's preparation when the script cancels it
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource cancelledStayCharged)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "issued"
          awaitReached gate
          -- cancelled and taken, and still charged: its borrowed data and credits are the owner's until its preparation exits
          untilPrintedBy world spawned "while preparing\tbusy"
          outLines world >>= \printed → printed `shouldContain` ["cancel\tcancelled", "take\tcancelled"]
          -- and it stays so over further updates while the owner is held
          stepUntil world ((>= 3) . length . filter (== "still busy") <$> outLinesSTM world)
          outLines world >>= \printed → printed `shouldNotContain` ["free"]
          openGate gate
          untilPrintedBy world spawned "free"

  it "gives the service back the result of a read a script started, saw complete and took within one invocation, with no further terrain call from that VM" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource takenInTheSameInvocation)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "taken"
          outLines world >>= \printed → printed `shouldContain` ["ready\ttrue", "take\tsuccess"]
          -- the instance is idle: nothing of it calls terrain again, and the service holds nothing for the request it took
          stepUntil world ((== 0) . length . censusRequests <$> inspectCensusSTM (rgService rig))
          limitHeld (rgService rig) "command slots" `shouldReturn` 0

  it "refuses a call whose largest answer the VM's limits could never carry as an ordinary error before any bank, with the bank full or free, and no work reaches the service" $ do
    captured ← newIORef (Set.empty ∷ Set.Set RequestId)
    let probe = Probe $ \point → case point of
          PointCaptured rid _ _ → modifyIORef' captured (Set.insert rid)
          _ → pure ()
        calls = ["api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 9}", "api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 2}"]
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(CopiedValueDepth, 3), (SceneDepth, 3), (RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource (permanentUnderPressure calls))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ ["full", "free"] $ \phase →
            printed `shouldContain` ["column " <> phase <> "\trefused\ttrue"]
          -- only the one read the example itself made reached the owner
          (Set.size <$> readIORef captured) `shouldReturn` 1

  it "judges a call by the widest cell its own arena may hold: at a depth that carries exact runs a column of either arena is served, and one below it only the ordinary arena's" $
    forM_ [(6, True, True), (5, True, False), (5, False, True)] $ \(depth, exact, carried) → do
      captured ← newIORef (Set.empty ∷ Set.Set RequestId)
      let probe = Probe $ \point → case point of
            PointCaptured rid _ _ → modifyIORef' captured (Set.insert rid)
            _ → pure ()
          call = "api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 2}"
          contents = exactCell [(NorthWest, "soil", FullCorner), (SouthEast, "stone", PartialCorner 5)]
      withRigProbe (accepting defaultConfigForRaces) probe $ \rig → do
        host ← if exact then openAccepting rig (arenaName rig "modules-test" "main") yardGround else openHost rig "main" yardGround
        -- the column that is served from the arena that accepts them holds exact contents, so its reply is as deep as the limit
        when (exact && carried) $ do
          let entry = ReceiptEntry (either (error . show) id (tileCoord 0 0 0)) (CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 15))) contents
              asked = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) [entry])
          edit ← replaceAt (rgService rig) (hostLease host) (maybe (error "not an operation identity") id (mkOperationId 1)) asked >>= either (fail . show) pure
          await (rgService rig) edit >>= either (fail . show) ((`shouldBe` True) . replacedChanged)
        withWorld (counts [(CopiedValueDepth, depth), (SceneDepth, 4), (RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource (if carried then servedUnderPressure call else permanentUnderPressure [call]))]) $ \world _ runtime →
          withFvm world runtime (presentationOver rig) $ \fvm → do
            spawned ← spawn world fvm "modules-test" mainPath
            untilPrintedBy world spawned "done"
            printed ← outLines world
            if carried
              then do
                printed `shouldContain` ["full\tbusy"]
                printed `shouldContain` ["served\tsuccess\t0-1|" <> (case contents of CornerExact held | exact → exactText held; _ → "soil:15") <> " 1-2|air"]
              else do
                printed `shouldContain` ["column full\trefused\ttrue", "column free\trefused\ttrue"]
                -- only the one read the example itself made reached the owner
                (Set.size <$> readIORef captured) `shouldReturn` 1

  it "refuses a cell beyond the service's extent as an ordinary error before any bank, with the bank full or free, and a cell inside it as busy or served" $ do
    captured ← newIORef (Set.empty ∷ Set.Set RequestId)
    let probe = Probe $ \point → case point of
          PointCaptured rid _ _ → modifyIORef' captured (Set.insert rid)
          _ → pure ()
        calls = ["api.terrain.cell, A, {x = 2, y = 0, z = 0}", "api.terrain.remove, A, {x = 0, y = 1, z = 0}", "api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 3}"]
    withRigProbe tightRigConfig probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource (permanentUnderPressure calls))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ ["cell", "remove", "column"] $ \label →
            forM_ ["full", "free"] $ \phase →
              printed `shouldContain` [label <> " " <> phase <> "\trefused\ttrue"]
          (Set.size <$> readIORef captured) `shouldReturn` 1

  it "keeps the place of a read that an arena's closure failed charged until the owner has finished preparing it" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource closedAttached)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          spawned ← spawn world fvm "modules-test" mainPath
          -- it reads, and its read is being prepared (the owner is held where it captured its answer) when the host closes the arena
          untilPrintedBy world spawned "read issued"
          awaitReached gate
          closeHost rig host
          -- the read settles arena_closed; taken, its place is still charged: the owner has not finished with what the read borrowed
          untilPrinted world "after taking\tbusy"
          outLines world >>= \printed → printed `shouldContain` ["settled\tfailure\tarena_closed"]
          stepUntil world ((>= 3) . length . filter (== "still busy") <$> outLinesSTM world)
          outLines world >>= \printed → printed `shouldNotContain` ["free"]
          openGate gate
          untilPrinted world "free"

  forM_
    [ ("the service's closure failed", \_ rig → closeService (rgService rig))
    , ("an epoch cancelled", \fvm _ → void (advanceRequestEpoch (scheduledEndpoint (fvOwner fvm))))
    , ("its instance's end left", \_ _ → pure ())
    ]
    $ \(how, event) →
      it ("does not let an instance end while the owner is still preparing a read that " <> how) $ do
        gate ← newGate
        withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
          _ ← openHost rig "main" yardGround
          withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource heldRead)]) $ \world _ runtime →
            withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
              spawned ← spawn world fvm "modules-test" mainPath
              untilPrintedBy world spawned "read issued"
              awaitReached gate
              -- the read is ended some way while the owner is preparing it, and its instance is asked to end
              event fvm rig
              stopSpawned spawned
              stepUntil world ((== Just Instance.Stopping) <$> phaseOfSTM spawned)
              -- the instance is not over while the owner holds what the read borrowed: its end waits for the work's retirement
              replicateM_ 5 (advanceClock world 2000000000)
              phaseOf spawned >>= (`shouldBe` Just Instance.Stopping)
              openGate gate
              stepUntil world ((/= Just Instance.Stopping) <$> phaseOfSTM spawned)

  it "refuses a column range over the service's configured level limit as an ordinary error before any bank, with the bank full or free" $ do
    captured ← newIORef (Set.empty ∷ Set.Set RequestId)
    let probe = Probe $ \point → case point of
          PointCaptured rid _ _ → modifyIORef' captured (Set.insert rid)
          _ → pure ()
        calls = ["api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 2}"]
    withRigProbe defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = 1}} probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource (permanentUnderPressure calls))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ ["full", "free"] $ \phase → printed `shouldContain` ["column " <> phase <> "\trefused\ttrue"]
          (Set.size <$> readIORef captured) `shouldReturn` 1

  it "refuses a column range over the service's per-request region limit as an ordinary error before any bank, with the bank full or free" $ do
    captured ← newIORef (Set.empty ∷ Set.Set RequestId)
    let probe = Probe $ \point → case point of
          PointCaptured rid _ _ → modifyIORef' captured (Set.insert rid)
          _ → pure ()
        calls = ["api.terrain.column, A, {x = 0, y = 0, z_min = 0, z_max = 96}"]
    withRigProbe fewRegions probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 1)]) (Layout [("lua/main.lua", scriptSource (permanentUnderPressure calls))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ ["full", "free"] $ \phase → printed `shouldContain` ["column " <> phase <> "\trefused\ttrue"]
          (Set.size <$> readIORef captured) `shouldReturn` 1

  it "accepts the cells, columns and surfaces at the edges of the supported coordinate range, so that no region the service would call unsupported is ever demanded" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource edges)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          forM_ ["column at the top", "cell at the top", "surface at the high corner", "surface at the low corner", "cell at the low corner", "remove at the top"] $ \label →
            printed `shouldContain` [label <> "\tsuccess\tok"]

  it "keeps the place of a read that an arena's closure failed before its logical position charged, through the tick that serves it, until the owner has finished preparing it" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource closedAttachedLogical)]) $ \world _ runtime →
          withFvm world runtime (gameplayOver rig) $ \gameplayVm → (`finally` openGate gate) $ do
            _ ← spawn world gameplayVm "modules-test" mainPath
            -- tick 1 settles the attach and issues the read, due at tick 2: the owner is held where the read captured its answer
            tickUntil gameplayVm (elem "read issued at\t1" <$> outLinesSTM world)
            awaitReached gate
            -- the arena is closed under the read before its tick: it fails arena_closed, and its failure waits for its position
            closeHost rig host
            -- tick 2 serves it: the instance takes it, and the place is still charged, however many ticks pass, while the owner is held
            tickUntil gameplayVm (elem "after taking at\t2\tbusy" <$> outLinesSTM world)
            outLines world >>= \printed → printed `shouldContain` ["settled at\t2\tfailure\tarena_closed"]
            tickUntil gameplayVm ((>= 3) . length . filter (== "still busy") <$> outLinesSTM world)
            outLines world >>= \printed → printed `shouldNotContain` ["free"]
            openGate gate
            tickUntil gameplayVm (elem "free" <$> outLinesSTM world)

  forM_
    [ ("the service's closure failed", \_ rig → closeService (rgService rig))
    , ("an epoch cancelled", \fvm _ → void (advanceRequestEpoch (scheduledEndpoint (fvOwner fvm))))
    , ("its instance's end left", \_ _ → pure ())
    ]
    $ \(how, event) →
      it ("does not let a gameplay instance end while the owner is still preparing a read, made at a logical position, that " <> how) $ do
        gate ← newGate
        withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
          _ ← openHost rig "main" yardGround
          withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource heldReadLogical)]) $ \world control runtime →
            withFvm world runtime (gameplayOver rig) $ \fvm → (`finally` openGate gate) $ do
              spawned ← spawn world fvm "modules-test" mainPath
              tickUntil fvm (elem "read issued" <$> outLinesSTM world)
              awaitReached gate
              event fvm rig
              stopSpawned spawned
              tickUntil fvm ((== Just Instance.Stopping) <$> phaseOfSTM spawned)
              replicateM_ 3 (tickBy control fvm 1)
              phaseOf spawned >>= (`shouldBe` Just Instance.Stopping)
              openGate gate
              tickUntil fvm ((/= Just Instance.Stopping) <$> phaseOfSTM spawned)

  forM_
    [ ("an epoch cancelled it", \fvm → void (advanceRequestEpoch (scheduledEndpoint (fvOwner fvm))))
    , ("its instance's end left it", \_ → pure ())
    ]
    $ \(how, event) →
      it ("does not let a gameplay instance end while the owner is still preparing a read, made at a logical position, that an arena's closure failed before its position and " <> how) $ do
        gate ← newGate
        withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
          host ← openHost rig "main" yardGround
          withWorld (counts [(RequestsPerInstance, 1), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource closedAttachedLogical)]) $ \world control runtime →
              withFvm world runtime (gameplayOver rig) $ \fvm → (`finally` openGate gate) $ do
                spawned ← spawn world fvm "modules-test" mainPath
                tickUntil fvm (elem "read issued at\t1" <$> outLinesSTM world)
                awaitReached gate
                -- the closure fails the read before its position: its failure is held for the tick, and it leaves the provider's work owed
                closeHost rig host
                event fvm
                stopSpawned spawned
                tickUntil fvm ((== Just Instance.Stopping) <$> phaseOfSTM spawned)
                replicateM_ 3 (tickBy control fvm 1)
                phaseOf spawned >>= (`shouldBe` Just Instance.Stopping)
                openGate gate
                tickUntil fvm ((/= Just Instance.Stopping) <$> phaseOfSTM spawned)

  it "answers a second release of one's own attachment without error, before and after the first has retired" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource releasesTwice)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed `shouldContain` ["first release\tdone"]
          printed `shouldSatisfy` any (\line → "second release\t" `Text.isPrefixOf` line && any (`Text.isSuffixOf` line) ["retiring", "already_released"])
          printed `shouldContain` ["late release\talready_released"]

  it "refuses at composition a service configured above 8,192 levels of range, so that no larger range can be accepted" $ do
    -- (past 9,631 levels the service itself refuses the configuration: a read of that range would hold
    -- more than its pin credit)
    refusesComposition defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = 9000}} "limitRangeLevels"

  it "refuses another instance's captured api.terrain table as an ordinary error" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource capturedFacade)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          outLines world >>= \printed → printed `shouldSatisfy` any (\line → "captured facade\tfalse\t" `Text.isPrefixOf` line)

  it "still permits cancel, release and an orderly end with the request queue full" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource fullQueue)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed `shouldContain` ["full\t2"]
          printed `shouldSatisfy` any (\line → "cancel\t" `Text.isPrefixOf` line)
          printed `shouldContain` ["release\tdone"]
          stopSpawned spawned
          settledFailure spawned >>= \failure → isJust failure `shouldBe` False
          -- the instance's lease went with its end; the host's arena stays
          limitHeld (rgService rig) "leases" `shouldReturn` 1
          limitHeld (rgService rig) "arenas" `shouldReturn` 1

  it "does not weaken the failure of an unrelated required request: an unread terrain failure fails nothing, and the required one still fails the instance" $
    withRig $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource unrelatedRequired)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          stepUntil world ((== Just Instance.Failed) <$> phaseOfSTM spawned)
          printed ← outLines world
          -- five updates ran with the unread failure settled; only the required request's failure ended the instance
          printed `shouldContain` ["alive\t5"]
          failure ← settledFailure spawned
          fmap fst (requestFailureOf failure) `shouldBe` Just "data"
