{-# LANGUAGE OverloadedStrings #-}

-- | The storage calls of the terrain facade (TRA-23) over the production backed service: @status@, @grow_storage@ and
-- @retry_storage@ through an instance's attachment to an arena a host opened. What a script may hand them and what each rejection is;
-- what an attachment may never do, whatever the pressure; the phases they are refused in; and a status that stays bounded, with
-- retained removals that survive eviction.
module Test.LuaEngine.Terrain.Storage (spec) where

import Data.ByteString (ByteString)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (CountLimit (RequestsPerInstance, RequestsPerVm), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain (noTerrainHooks)
import Hetoimasia.Terrain.Generated (GeneratedShape (FullBlock), GeneratorSpec)
import Hetoimasia.Terrain.Residency (modelRegions)
import Hetoimasia.Terrain.Runtime (ArenaStatus (..), arenaStatus, defaultConfig, inspectModel, noProbe)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support

-- | Lua the storage examples share: @MIB@.
storagePrelude ∷ [Text]
storagePrelude = ["local MIB = 1024 * 1024"]

-- | Rejections of the decode layer and the permanent checks of the storage calls: ordinary errors, raised before anything is
-- admitted. @A@ is the caller's attachment to @main@, and @B@ another it has released.
decodeCases ∷ [Case]
decodeCases =
  [ Case "status: no arguments" "api.terrain.status()" (Refused ["expected 1 values, found 0"])
  , Case "status: an extra argument" "api.terrain.status(A, nil)" (Refused ["expected 1 values, found 2"])
  , Case "status: colon call" "api.terrain:status(A)" (Refused ["expected 1 values, found 2"])
  , Case "status: a string" "api.terrain.status('x')" (Refused ["expected capability"])
  , Case "status: a table" "api.terrain.status({})" (Refused ["expected capability"])
  , Case "status: a pick authority" "api.terrain.status(TEST_PICK(1))" (Refused ["expected a terrain_arena handle"])
  , Case "grow: no size" "api.terrain.grow_storage(A)" (Refused ["expected 2 values, found 1"])
  , Case "grow: an extra argument" "api.terrain.grow_storage(A, 128 * MIB, nil)" (Refused ["expected 2 values, found 3"])
  , Case "grow: colon call" "api.terrain:grow_storage(A, 128 * MIB)" (Refused ["expected 2 values, found 3"])
  , Case "grow: an integral float" "api.terrain.grow_storage(A, 134217728.0)" (Refused ["a float where an integer is declared"])
  , Case "grow: a numeric string" "api.terrain.grow_storage(A, '134217728')" (Refused ["expected integer"])
  , Case "grow: a boolean" "api.terrain.grow_storage(A, true)" (Refused ["expected integer"])
  , Case "grow: nil" "api.terrain.grow_storage(A, nil)" (Refused ["expected integer"])
  , Case "grow: negative" "api.terrain.grow_storage(A, -128 * MIB)" (Refused ["below the 64 MiB minimum"])
  , Case "grow: zero" "api.terrain.grow_storage(A, 0)" (Refused ["below the 64 MiB minimum"])
  , Case "grow: 64 MiB less 1 MiB" "api.terrain.grow_storage(A, 63 * MIB)" (Refused ["below the 64 MiB minimum"])
  , Case "grow: not whole MiB" "api.terrain.grow_storage(A, 128 * MIB + 1)" (Refused ["whole number of MiB"])
  , Case "grow: math.maxinteger" "api.terrain.grow_storage(A, math.maxinteger)" (Refused ["whole number of MiB"])
  , Case "grow: a string handle" "api.terrain.grow_storage('x', 128 * MIB)" (Refused ["expected capability"])
  , Case "grow: the caller's own attachment" "api.terrain.grow_storage(A, 128 * MIB)" (Refused ["only the arena's creator lease may grow its storage"])
  , Case "retry: no arguments" "api.terrain.retry_storage()" (Refused ["expected 1 values, found 0"])
  , Case "retry: an extra argument" "api.terrain.retry_storage(A, nil)" (Refused ["expected 1 values, found 2"])
  , Case "retry: a string" "api.terrain.retry_storage('x')" (Refused ["expected capability"])
  , Case "retry: the caller's own attachment" "api.terrain.retry_storage(A)" (Refused ["only the arena's creator lease may retry its storage"])
  , Case "status: a released attachment" "api.terrain.status(B)" (Refused ["argument 1: a terrain_arena handle that has ended"])
  , Case "grow: a released attachment" "api.terrain.grow_storage(B, 128 * MIB)" (Refused ["argument 1: a terrain_arena handle that has ended"])
  , Case "retry: a released attachment" "api.terrain.retry_storage(B)" (Refused ["argument 1: a terrain_arena handle that has ended"])
  ]

-- | Attaches to @main@ twice, releases the second attachment, runs every case, and then shows that no refused call kept a place of the request bank.
decodeScript ∷ Script
decodeScript =
  script
    { scPrelude = terrainPrelude <> storagePrelude <> ["local A, B"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then A = t.value self.q = api.terrain.attach('main') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    B = t.value self.s = 2"
        , "    print('release', api.terrain.release(B))"
        ]
          <> map (("    " <>) . caseLua) decodeCases
          <> [ "    local taken = 0"
             , "    for i = 1, 16 do if api.terrain.status(A) ~= nil then taken = taken + 1 end end"
             , "    print('places after the refusals', taken)"
             , "    print('done')"
             , "  end"
             , "end"
             ]
    }

-- | Two instances attach: the first shares its handle and its @api.terrain@; the second, its request bank full, uses the
-- first's handle with its own facade and with the first's captured one, and its own attachment.
foreignStorage ∷ Script
foreignStorage =
  script
    { scPrelude = terrainPrelude <> storagePrelude <> ["SHARED = SHARED or {}"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then local t = settle(api, self.q) if t then SHARED.h = t.value SHARED.terrain = api.terrain self.s = 1 end end"
        , "else"
        , "  if self.s == 0 and SHARED.h then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      local b = t.value"
        , "      self.r1 = api.terrain.status(b) self.r2 = api.terrain.status(b)"
        , "      print('bank full', select('#', api.terrain.status(b)))"
        , "      try('foreign status', api.terrain.status, SHARED.h)"
        , "      try('foreign grow', api.terrain.grow_storage, SHARED.h, 128 * MIB)"
        , "      try('foreign retry', api.terrain.retry_storage, SHARED.h)"
        , "      try('captured status', function() return SHARED.terrain.status(SHARED.h) end)"
        , "      try('captured grow', function() return SHARED.terrain.grow_storage(SHARED.h, 128 * MIB) end)"
        , "      try('attachment grow under pressure', api.terrain.grow_storage, b, 128 * MIB)"
        , "      try('attachment retry under pressure', api.terrain.retry_storage, b)"
        , "      print('done') self.s = 1"
        , "    end"
        , "  end"
        , "end"
        ]
    }

-- | The phases: a module whose top level a hook started reaches for a kept facade; the hooks' own calls in shutdown. The instance keeps
-- its facade in a shared module.
phases ∷ Script
phases =
  script
    { scPrelude = terrainPrelude <> storagePrelude <> ["local share = import('lua/share.lua')"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value share.api = api share.arena = t.value"
        , "    self.m = api.content.module('lua/late.lua') self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  if settle(api, self.m) then print('ready') self.s = 2 end"
        , "end"
        ]
    , scShutdown =
        [ "try('shutdown status', api.terrain.status, self.arena)"
        , "try('shutdown grow', api.terrain.grow_storage, self.arena, 128 * MIB)"
        , "try('shutdown retry', api.terrain.retry_storage, self.arena)"
        , "print('shutdown release', api.terrain.release(self.arena))"
        ]
    }

lateModule ∷ (FilePath, ByteString)
lateModule =
  ( "lua/late.lua"
  , luaMain $
      tryPrelude
        <> [ "local share = import('lua/share.lua')"
           , "try('top-level status', function() return share.api.terrain.status(share.arena) end)"
           , "try('top-level grow', function() return share.api.terrain.grow_storage(share.arena, 128 * 1024 * 1024) end)"
           , "try('top-level retry', function() return share.api.terrain.retry_storage(share.arena) end)"
           , "return {}"
           ]
  )

-- | An instance with a request bank of two: it fills the bank and asks each storage call, then waits while the example stops the
-- session and asks for the status again.
storageUnderPressure ∷ Script
storageUnderPressure =
  script
    { scPrelude =
        terrainPrelude
          <> storagePrelude
          <> [ "local function busy(label, ...)"
             , "  local res = table.pack(...)"
             , "  print(label, res.n, res[1] == nil, res[2] and res[2].code)"
             , "end"
             ]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    local A = t.value self.a = A"
        , "    self.r1 = api.terrain.status(A) self.r2 = api.terrain.status(A)"
        , "    busy('status', api.terrain.status(A))"
        , "    try('grow', api.terrain.grow_storage, A, 128 * MIB)"
        , "    try('retry', api.terrain.retry_storage, A)"
        , "    print('busy done') self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local ok, r = pcall(api.terrain.status, self.a)"
        , "  if not ok then print('stopping', string.find(tostring(r), 'stopping', 1, true) ~= nil, string.find(tostring(r), 'busy', 1, true) ~= nil) self.s = 2 end"
        , "end"
        ]
    }

-- | Removals in eighteen regions of a service whose resident bank holds only a few (the history exceeds what is resident), a status
-- after each six: always the same fields of the same types, whatever the history. Then each removed cell is read back, from a region
-- evicted since and loaded again, and a neighbour nobody removed in each of the two vertical bands.
boundedStatus ∷ Script
boundedStatus =
  stepsScript
    (attachNamed "main")
    ( storagePrelude
        <> [ "local function cell(v) return v.revision .. ' ' .. tostring(v.air) .. ' ' .. tostring(v.material) .. ' ' .. tostring(v.corner_mask) end"
           , "local function shape(v, prefix)"
           , "  local out = {}"
           , "  local keys = {}"
           , "  for k in pairs(v) do keys[#keys + 1] = k end"
           , "  table.sort(keys)"
           , "  for _, k in ipairs(keys) do"
           , "    local x = v[k]"
           , "    if type(x) == 'table' then out[#out + 1] = shape(x, prefix .. k .. '.')"
           , "    else out[#out + 1] = prefix .. k .. ':' .. (math.type(x) or type(x)) end"
           , "  end"
           , "  return table.concat(out, ',')"
           , "end"
           ]
    )
    ( concat
        [ [Step ("removal " <> n) ("return api.terrain.remove(A, " <> at place <> ")") "return tostring(v.changed)"]
            <> [Step ("status " <> n) "return api.terrain.status(A)" "return shape(v, '') .. ' ' .. v.content_revision" | i `mod` 6 == 0]
        | (i, place) ← zip [1 ∷ Int ..] places
        , let n = Text.pack (show i)
        ]
        <> [Step ("after " <> Text.pack (show i)) ("return api.terrain.cell(A, " <> at place <> ")") "return cell(v)" | (i, place) ← zip [1 ∷ Int ..] places]
        <> [Step ("untouched at " <> Text.pack (show z)) ("return api.terrain.cell(A, " <> at (1, 0, z) <> ")") "return cell(v)" | z ← [0, -32]]
    )
  where
    at (x, y, z) = "{x = " <> c x <> ", y = " <> c y <> ", z = " <> c z <> "}"
    c = Text.pack . show

-- | The removals: one at the corner of each of eighteen regions, in both vertical bands.
places ∷ [(Int, Int, Int)]
places = [(16 * x, 16 * y, z) | x ← [-1 .. 1], y ← [-1 .. 1], z ← [0, -32]]

-- | Solid ground in both vertical bands the removals are in, soil and stone by turns in every direction, so that no two neighbouring
-- cells are one run and every region's chunk is dense.
denseGround ∷ GeneratorSpec Ground
denseGround = cellGround groundName Stone (-32, 32) (\_ _ → 32) (\x y z → Just (if even (x + y + z) then Soil else Stone, FullBlock))

spec ∷ Spec
spec = describe "Terrain storage calls" $ do
  it "hands the same bounded status record, field for field, as retained history exceeds what is resident, and keeps every removal, and what nobody removed, through the eviction and reload of their regions" $
    withRigConfig tightRigConfig $ \rig → do
      _ ← openHost rig "main" denseGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource boundedStatus)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          let fields = "content_revision:integer,discovery.pending_items:integer,discovery.state:string,knowledge_revision:integer,storage.pending_reclaim_bytes:integer,storage.pending_reserved_bytes:integer,storage.reserved_bytes:integer,storage.state:string,storage.used_bytes:integer"
          mapM_ (\n → printed `shouldContain` ["status " <> Text.pack (show n) <> "\tsuccess\t" <> fields <> " " <> Text.pack (show n)]) [6, 12, 18 ∷ Int]
          -- every removed cell is air at the arena's revision, and the neighbours in both bands are as the ground states them
          mapM_ (\n → printed `shouldContain` ["after " <> Text.pack (show n) <> "\tsuccess\t18 true nil nil"]) [1 .. length places]
          printed `shouldContain` ["untouched at 0\tsuccess\t18 false stone 15", "untouched at -32\tsuccess\t18 false stone 15"]
          -- the history really exceeded what is resident: fewer regions are resident than the removals touched
          model ← inspectModel (rgService rig)
          length (modelRegions model) `shouldSatisfy` (< length places)

  it "refuses every malformed storage argument, arity and authority, a released handle included, as an ordinary error before admission, with no request, credit or native work" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource decodeScript)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          printed ← outLines world
          checkCases decodeCases printed
          printed `shouldContain` ["release\tdone"]
          -- every refusal was before admission: all sixteen places are free for the statuses that follow
          printed `shouldContain` ["places after the refusals\t16"]
          -- nothing reached the service or its backend: the one arena, the host's lease and the attachment's, and the one file of main
          waitUntil ((== 2) <$> limitHeld (rgService rig) "leases")
          limitHeld (rgService rig) "arenas" `shouldReturn` 1
          (length . filter isCreate <$> nativeOps faults) `shouldReturn` 1

  it "refuses another instance's handle and a captured facade as ordinary errors, and an attachment's growth and retry, never busy, with the caller's bank full" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 4)]) (Layout [("lua/main.lua", scriptSource foreignStorage)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          printed ← outLines world
          printed
            `shouldContain` [ "bank full\t2"
                            , "foreign status => false ; hetoimasia_engine.terrain_status: the arena belongs to another instance"
                            , "foreign grow => false ; hetoimasia_engine.terrain_grow_storage: the arena belongs to another instance"
                            , "foreign retry => false ; hetoimasia_engine.terrain_retry_storage: the arena belongs to another instance"
                            ]
          printed `shouldSatisfy` any (\l → "captured status => false" `Text.isPrefixOf` l && not ("busy" `Text.isInfixOf` l))
          printed `shouldSatisfy` any (\l → "captured grow => false" `Text.isPrefixOf` l && not ("busy" `Text.isInfixOf` l))
          printed
            `shouldContain` [ "attachment grow under pressure => false ; hetoimasia_engine.terrain_grow_storage: only the arena's creator lease may grow its storage"
                            , "attachment retry under pressure => false ; hetoimasia_engine.terrain_retry_storage: only the arena's creator lease may retry its storage"
                            ]

  it "refuses the storage calls at a module's top level and in shutdown, where release still answers" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource phases), ("lua/share.lua", luaMain ["return {}"]), lateModule]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "ready"
          stopSpawned spawned
          untilPrinted world "shutdown release\tdone"
          printed ← outLines world
          let refused label = printed `shouldSatisfy` any (\l → (label <> " => false ; ") `Text.isPrefixOf` l && not ("busy" `Text.isInfixOf` l))
          mapM_ refused ["top-level status", "top-level grow", "top-level retry"]
          printed
            `shouldContain` [ "shutdown status => false ; hetoimasia_engine.terrain_status: a terrain status is not available in shutdown"
                            , "shutdown grow => false ; hetoimasia_engine.terrain_grow_storage: a terrain storage growth is not available in shutdown"
                            , "shutdown retry => false ; hetoimasia_engine.terrain_retry_storage: a terrain storage retry is not available in shutdown"
                            ]

  it "answers a full request bank with exactly nil and busy for a status, and an attachment's growth and retry with their refusal still, with nothing reaching the service, and a stopping session with an ordinary error" $
    withRig $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource storageUnderPressure)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "busy done"
          printed ← outLines world
          printed
            `shouldContain` [ "status\t2\ttrue\tbusy"
                            , "grow => false ; hetoimasia_engine.terrain_grow_storage: only the arena's creator lease may grow its storage"
                            , "retry => false ; hetoimasia_engine.terrain_retry_storage: only the arena's creator lease may retry its storage"
                            ]
          -- nothing reached the service: the arena's allowance is the one it was opened with, and nothing more is reserved for it
          own ← arenaStatus (rgService rig) (hostLease host) >>= either (fail . show) pure
          (statusReservedBytes own, statusPendingReservedBytes own) `shouldBe` (64 * 1024 * 1024, 0)
          setAdmission world AdmissionStopping
          untilPrinted world "stopping\ttrue\tfalse"
          setAdmission world AdmissionOpen
