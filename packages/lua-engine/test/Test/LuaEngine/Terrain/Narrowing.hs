{-# LANGUAGE OverloadedStrings #-}

-- | @api.terrain.narrow@: the conditional corner edit through the stock facade. A script observes a solid with a cell read, builds the
-- observation from it (its material and the one discriminator it carries) and asks for a strict subset of its high corners; the edit is
-- the native conditional edit through the ordinary request lifecycle.
--
-- Every example runs real Lua instances over the production service. What an example asserts is an outcome: what a settlement carries,
-- what a script reads back, the refusal a malformed call meets and what it leaves behind, and the same arena read natively through an
-- independent client at the same revisions. Never an order, a time or a count of steps; the windows (cancellation, the ceiling, a
-- paused arena) are held by gates and seams.
module Test.LuaEngine.Terrain.Narrowing (spec) where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (atomically, check, readTVar, retry)
import Control.Exception (ExceptionWithContext (ExceptionWithContext), SomeException, finally, onException)
import Control.Monad (forM_, void, when)
import qualified Data.ByteString.Char8 as BC
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Content.Identity (rootKey)
import Hetoimasia.LuaEngine.Profile (CountLimit (LuaIntegerMaximum), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain
import Hetoimasia.Terrain.Cell (Cell (..), MaterialId, materialIdString, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Shape (CornerMask, cornerMaskValue, mkCornerMask, shapeIdValue)
import Hetoimasia.Terrain.Source (LayerSpec (..), SourceSpec (..))
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support
import Test.Support.Bounded (bounded)

-- The native side ---------------------------------------------------------------------------------------------

-- | What the scripts print of a cell: air, a side solid as @material:SHAPE@ and a corner solid as @material:cMASK@.
cellKey ∷ Cell → Text
cellKey = \case
  Air → "air"
  Solid material shape → Text.pack (materialIdString material) <> ":" <> Text.pack (show (shapeIdValue shape))
  CornerSolid material corners → Text.pack (materialIdString material) <> ":c" <> Text.pack (show (cornerMaskValue corners))

tileAt ∷ Integer → Integer → Integer → TileCoord
tileAt x y z = either (error . show) id (tileCoord x y z)

-- | The native reading of one cell through this lease: its key and the content revision it was read at.
nativeCell ∷ Service → ArenaLease → Integer → IO Text
nativeCell svc lease x = do
  asked ← cellAt svc lease (tileAt x 0 0) >>= either (fail . show) pure
  answer ← await svc asked >>= either (fail . show) pure
  let Revision revision = cellRevision answer
  pure (cellKey (cellValue answer) <> " " <> Text.pack (show revision))

-- | An independent client of the service, attached to the arena a Lua instance opened under this name, for the body.
withNative ∷ Rig → Text → (Service → ArenaLease → IO a) → IO a
withNative rig name body = do
  let svc = rgService rig
  client ← either (fail . show) pure =<< registerClient svc
  ( do
      attaching ← attachArena svc client (arenaName rig "modules-test" name) >>= either (fail . show) pure
      lease ← await svc attaching >>= either (fail . show) pure
      body svc lease
    )
    `finally` endClient svc client

-- The scenes --------------------------------------------------------------------------------------------------

patch ∷ Integer → Text → Text
patch x value = "{ x = " <> Text.pack (show x) <> ", y = 0, z_min = 0, z_max = 1, value = " <> value <> " }"

-- | One row of cells at level 0, each a solid or air of its own: the cells of 'chains', a corner block at 9 and at 10, 12 and 13, and air
-- elsewhere. Material @slab@ is the corner family's, and @stone@ is declared beside it.
sceneDefinition ∷ Text
sceneDefinition =
  "{ materials = { 'slab', 'stone' }, layers = {}, patches = { "
    <> Text.intercalate ", " (map (\(x, value) → patch x value) cells)
    <> " } }"
  where
    cells =
      [(x, "{ material = " <> Text.pack (show material) <> ", " <> shape <> " }") | (_, x, material, shape, _, _) ← chainCells]
        <> [(9, block 15), (10, block 15), (12, block 15), (13, block 15)]
    block mask = "{ material = 'slab', corner_mask = " <> Text.pack (show (mask ∷ Integer)) <> " }"

-- | A chain of narrowings of one cell: its label, column, material, the discriminator it starts with, the key it reads as, and each target
-- it is narrowed to in turn, every one from what the last read found.
type Chain = (Text, Integer, String, Text, Text, [Integer])

chainCells ∷ [Chain]
chainCells =
  [ ("side", 0, "slab", "shape = 0", "slab:0", [14, 12, 8, 0])
  , ("corner", 1, "slab", "corner_mask = 15", "slab:c15", [14, 12, 8, 0])
  , ("two bits", 2, "slab", "corner_mask = 15", "slab:c15", [5])
  , ("three bits", 3, "slab", "corner_mask = 11", "slab:c11", [3])
  , ("corner 1", 4, "slab", "corner_mask = 1", "slab:c1", [0])
  , ("corner 2", 5, "slab", "corner_mask = 2", "slab:c2", [0])
  , ("corner 4", 6, "slab", "corner_mask = 4", "slab:c4", [0])
  , ("corner 8", 7, "slab", "corner_mask = 8", "slab:c8", [0])
  , ("side to air", 8, "stone", "shape = 0", "stone:0", [0])
  ]

-- | The Lua the examples share: a cell of the row, the observation a cell read supplies (its material and the one discriminator it
-- carries, never the read itself, which holds fields a solid does not), and the text of a cell and of a narrowing's result.
narrowPrelude ∷ [Text]
narrowPrelude =
  [ "local function at(x) return {x = x, y = 0, z = 0} end"
  , "local function obs(v) return {material = v.material, shape = v.shape, corner_mask = v.corner_mask} end"
  , "local function key(v) if v.air then return 'air' end if v.corner_mask then return v.material .. ':c' .. v.corner_mask end return v.material .. ':' .. v.shape end"
  , "local function ntext(v) return tostring(v.changed) .. ' ' .. v.revision end"
  , "local SCENE = " <> sceneDefinition
  ]

keyOf ∷ String → Integer → Text
keyOf material target
  | target == 0 = "air"
  | otherwise = Text.pack material <> ":c" <> Text.pack (show target)

-- | The steps of one chain, the lines they print, and the revision the arena has after them: the n-th successful narrowing of a script
-- that edits nothing else commits revision n.
chainSteps ∷ Integer → Chain → ([Step], [Text], Integer)
chainSteps prior (label, x, material, _, start, targets) = (steps, printed, prior + toInteger (length targets))
  where
    cell = "api.terrain.cell(A, at(" <> Text.pack (show x) <> "))"
    readLabel k = label <> " read " <> Text.pack (show (k ∷ Int))
    narrowLabel t = label <> " narrow " <> Text.pack (show t)
    steps =
      [Step (readLabel 0) ("return " <> cell) "return key(v)"]
        <> concat
          [ [ Step (narrowLabel t) ("return api.terrain.narrow(A, at(" <> Text.pack (show x) <> "), obs(V[" <> Text.pack (show (Text.unpack (readLabel k))) <> "]), " <> Text.pack (show t) <> ")") "return ntext(v)"
            , Step (readLabel (k + 1)) ("return " <> cell) "return key(v)"
            ]
          | (k, t) ← zip [0 ..] targets
          ]
    printed =
      [readLabel 0 <> "\tsuccess\t" <> start]
        <> concat
          [ [ narrowLabel t <> "\tsuccess\ttrue " <> Text.pack (show (prior + toInteger k + 1))
            , readLabel (k + 1) <> "\tsuccess\t" <> keyOf material t
            ]
          | (k, t) ← zip [0 ∷ Int ..] targets
          ]

-- | Both full identities walked down to air one corner at a time, several corners cleared at once, each single corner reduced to air,
-- a side block taken straight to air, a repeated request, and then the whole row read again, by cell and as a region.
identitySteps ∷ ([Step], [Text])
identitySteps = (concatMap (\(s, _, _) → s) built <> duplicate <> finals, concatMap (\(_, p, _) → p) built <> duplicatePrinted <> finalPrinted)
  where
    built = go 0 chainCells
    go _ [] = []
    go n (c : cs) = let (s, p, n') = chainSteps n c in (s, p, n') : go n' cs
    ordinal = sum [toInteger (length t) | (_, _, _, _, _, t) ← chainCells] + 1
    duplicate =
      [ Step "dup read" "return api.terrain.cell(A, at(9))" "return key(v)"
      , Step "dup first" "return api.terrain.narrow(A, at(9), obs(V['dup read']), 14)" "return ntext(v)"
      , Step "dup again" "return api.terrain.narrow(A, at(9), obs(V['dup read']), 14)" "return ntext(v)"
      , Step "dup after" "return api.terrain.cell(A, at(9))" "return key(v)"
      ]
    duplicatePrinted =
      [ "dup read\tsuccess\tslab:c15"
      , "dup first\tsuccess\ttrue " <> Text.pack (show ordinal)
      , "dup again\tfailure\tstale_view"
      , "dup after\tsuccess\tslab:c14"
      ]
    finals =
      [Step ("final " <> Text.pack (show x)) ("return api.terrain.cell(A, at(" <> Text.pack (show x) <> "))") "return key(v)" | x ← [0 .. 9 ∷ Integer]]
        <> [Step "region" "return api.terrain.region(A, {x = 0, y = 0, z = 0})" "local o = {} for i = 1, 10 do o[#o + 1] = key(v.terrain.cells[i]) end return v.terrain.state .. ' ' .. table.concat(o, ',')"]
    finalPrinted =
      [ "final " <> Text.pack (show x) <> "\tsuccess\t" <> k
      | (x, k) ← zip [0 ∷ Integer ..] finalKeys
      ]
        <> ["region\tsuccess\tready " <> Text.intercalate "," finalKeys]
    finalKeys = ["air", "air", "slab:c5", "slab:c3", "air", "air", "air", "air", "air", "slab:c14"]

-- Examples ----------------------------------------------------------------------------------------------------

-- | A real Lua instance of this script, run to its @done@, and what it printed.
withRun ∷ Rig → Script → (World → IO a) → IO a
withRun rig steps body =
  withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource steps)]) $ \world _ runtime →
    withFvm world runtime (presentationOver rig) $ \fvm → do
      _ ← spawn world fvm "modules-test" mainPath
      body world

finished ∷ World → IO [Text]
finished world = do
  stepUntil world (elem "done" <$> outLinesSTM world)
  outLines world

-- | The refusals a malformed or invalid call meets, every one an ordinary error decided before any request exists.
refusals ∷ [Case]
refusals =
  [ Case "no arguments" "api.terrain.narrow()" (Refused ["expected 5 values, found 0"])
  , Case "three arguments" "api.terrain.narrow(A, P, E15)" (Refused ["expected 5 values, found 3"])
  , Case "six arguments" "api.terrain.narrow(A, P, E15, 14, nil, nil)" (Refused ["expected 5 values, found 6"])
  , Case "an arena that is a string" "api.terrain.narrow('main', P, E15, 14)" (Refused ["expected capability"])
  , Case "an observation that is a string" "api.terrain.narrow(A, P, 'slab', 14)" (Refused ["expected"])
  , Case "a whole cell read as the observation" "api.terrain.narrow(A, P, {revision = 0, air = false, material = 'slab', corner_mask = 15}, 14)" (Refused ["unknown field"])
  , Case "an observation with no material" "api.terrain.narrow(A, P, {corner_mask = 15}, 14)" (Refused ["material"])
  , Case "an observation with a stray field" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 15, tint = 1}, 14)" (Refused ["tint"])
  , Case "shape 1" "api.terrain.narrow(A, P, {material = 'slab', shape = 1}, 0)" (Refused ["the observed shape must be 0"])
  , Case "shape 15" "api.terrain.narrow(A, P, {material = 'slab', shape = 15}, 0)" (Refused ["the observed shape must be 0"])
  , Case "shape a float" "api.terrain.narrow(A, P, {material = 'slab', shape = 0.0}, 0)" (Refused ["a float where an integer is declared"])
  , Case "corner_mask 0" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 0}, 0)" (Refused ["the observed corner_mask must be 1 .. 15"])
  , Case "corner_mask 16" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 16}, 0)" (Refused ["the observed corner_mask must be 1 .. 15"])
  , Case "both discriminators" "api.terrain.narrow(A, P, {material = 'slab', shape = 0, corner_mask = 15}, 0)" (Refused ["both a shape and a corner_mask"])
  , Case "neither discriminator" "api.terrain.narrow(A, P, {material = 'slab'}, 0)" (Refused ["needs a shape or a corner_mask"])
  , Case "an empty material" "api.terrain.narrow(A, P, {material = '', corner_mask = 15}, 14)" (Refused ["is empty"])
  , Case "a material over 64 bytes" "api.terrain.narrow(A, P, {material = string.rep('a', 65), corner_mask = 15}, 14)" (Refused ["longer than 64 bytes"])
  , Case "a material with a control character" "api.terrain.narrow(A, P, {material = 'a\\1b', corner_mask = 15}, 14)" (Refused ["not a terrain material identifier"])
  , Case "a target of 16" "api.terrain.narrow(A, P, E15, 16)" (Refused ["corner mask 0 .. 15"])
  , Case "a target of -1" "api.terrain.narrow(A, P, E15, -1)" (Refused ["corner mask 0 .. 15"])
  , Case "a target that is a float" "api.terrain.narrow(A, P, E15, 14.0)" (Refused ["a float where an integer is declared"])
  , Case "a target that is a string" "api.terrain.narrow(A, P, E15, '14')" (Refused ["expected integer"])
  , Case "a target equal to the observed corners" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 12}, 12)" (Refused ["equals the observed corners"])
  , Case "side 0 to its own four corners" "api.terrain.narrow(A, P, {material = 'slab', shape = 0}, 15)" (Refused ["equals the observed corners"])
  , Case "a target that adds a corner" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 12}, 13)" (Refused ["sets a corner the observed solid does not have"])
  , Case "a target of other corners" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 12}, 3)" (Refused ["sets a corner the observed solid does not have"])
  , Case "an invalid pair at a cell that is air" "api.terrain.narrow(A, {x = 20, y = 0, z = 0}, {material = 'slab', corner_mask = 15}, 15)" (Refused ["equals the observed corners"])
  , Case "an invalid pair of a material the cell lacks" "api.terrain.narrow(A, {x = 8, y = 0, z = 0}, {material = 'ghost', corner_mask = 15}, 15)" (Refused ["equals the observed corners"])
  , Case "a cell outside the coordinate range" "api.terrain.narrow(A, {x = 1 << 62, y = 0, z = 0}, E15, 14)" (Refused ["outside the supported range"])
  , Case "a forged pick" "api.terrain.narrow(A, P, E15, 14, TEST_PICK(99))" (Refused ["a terrain_pick handle that has ended"])
  , Case "a pick that is a number" "api.terrain.narrow(A, P, E15, 14, 1)" (Refused ["expected"])
  ]

refusalScript ∷ Script
refusalScript =
  script
    { scPrelude = terrainPrelude <> narrowPrelude <> ["local A", "local P = at(0)", "local E15 = {material = 'slab', corner_mask = 15}"]
    , scInit = ["self.open = api.terrain.open('main', SCENE)"]
    , scUpdate =
        [ "if not self.ran then"
        , "  local t = settle(api, self.open)"
        , "  if t then"
        , "    self.ran = true"
        , "    A = t.value"
        ]
          <> map (("    " <>) . caseLua) refusals
          <> [ "    local taken = 0"
             , "    for i = 1, 16 do if api.terrain.cell(A, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
             , "    print('places after the refusals', taken)"
             , "    print('done')"
             , "  end"
             , "end"
             ]
    }

-- | A well-formed pair that is not what the cell holds settles @stale_view@ and leaves the cell, whatever differs; a stale pick does the
-- same, a matching pick is the same atomic path, and an attachment that is not the creator's narrows like a removal does.
staleSteps ∷ [Step]
staleSteps =
  [ Step "undeclared material" (narrow 10 "{material = 'ghost', corner_mask = 15}" "14") "return 'ok'"
  , Step "other material" (narrow 10 "{material = 'stone', corner_mask = 15}" "14") "return 'ok'"
  , Step "other family" (narrow 10 "{material = 'slab', shape = 0}" "14") "return 'ok'"
  , Step "other mask" (narrow 10 "{material = 'slab', corner_mask = 14}" "12") "return 'ok'"
  , Step "air cell" (narrow 11 "{material = 'slab', corner_mask = 15}" "14") "return 'ok'"
  , Step "unchanged" "return api.terrain.cell(A, at(10))" "return key(v) .. ' ' .. v.revision"
  , Step "foreign pick" "try('foreign pick', api.terrain.narrow, A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(3)) return nil" "return 'ok'"
  , Step "stale pick" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(2))" "return 'ok'"
  , Step "after the stale pick" "return api.terrain.cell(A, at(10))" "return key(v) .. ' ' .. v.revision"
  , Step "matching pick" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(1))" "return ntext(v)"
  , Step "attached" "return api.terrain.attach('main')" "return 'ok'"
  , Step "through the attachment" "return api.terrain.narrow(V['attached'], at(12), {material = 'slab', corner_mask = 15}, 8)" "return ntext(v)"
  , Step "creator reads it" "return api.terrain.cell(A, at(12))" "return key(v) .. ' ' .. v.revision"
  ]
  where
    narrow x observed target = "return api.terrain.narrow(A, at(" <> Text.pack (show (x ∷ Integer)) <> "), " <> observed <> ", " <> target <> ")"

-- The host-published arena ------------------------------------------------------------------------------------

-- | One level of slab, every column a corner block, under the host's arena.
slabSpec ∷ SourceSpec
slabSpec =
  SourceSpec
    { specMaterials = ["slab"]
    , specLayers = [CornerLayerSpec {layerMin = Just 0, layerMax = Just 1, layerMaterial = "slab", layerCorner = 15}]
    , specPatches = []
    }

-- | The host opens an arena under a name of its own and publishes it to this content root.
publish ∷ Rig → Text → IO (Client, ArenaLease, TerrainInjection)
publish rig root = do
  let service = rgService rig
  Right client ← registerClient service
  Right opening ← openArena service client "host/native" slabSpec
  Right lease ← await service opening
  key ← either (\refused → fail ("root key refused: " <> show refused)) pure (rootKey (BC.pack (Text.unpack root)))
  injection ← terrainInjectionWithArena (rgFacade rig) key lease >>= either (\refused → fail ("the publication was refused: " <> show refused)) pure
  pure (client, lease, injection)

-- | An instance that attaches to the host's arena and then runs each step, printing what each settles under its label, and @done@.
hostScript ∷ [Step] → Script
hostScript list =
  script
    { scPrelude =
        terrainPrelude
          <> narrowPrelude
          <> ["local V = {}", "local STEPS = {"]
          <> [ "  { " <> Text.pack (show (Text.unpack (stLabel step))) <> ", function(A, api) " <> stStart step <> " end, function(v) " <> stShow step <> " end },"
             | step ← list
             ]
          <> ["}", "local label, show, i = nil, nil, 0"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach_host()"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.q = nil"
        , "    if t.status == 'success' then self.arena = t.value self.s = 1 else print('attach', t.status) print('done') self.s = 2 end"
        , "  end"
        , "elseif self.s == 1 then"
        , "  if self.q then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      if t.status == 'success' then V[label] = t.value print(label, t.status, show(t.value)) else print(label, t.status, t.error and t.error.code) end"
        , "      self.q = nil"
        , "    end"
        , "  end"
        , "  if not self.q then"
        , "    i = i + 1"
        , "    local step = STEPS[i]"
        , "    if step then label = step[1] show = step[3] self.q = step[2](self.arena, api)"
        , "    else print('done') self.s = 2 end"
        , "  end"
        , "end"
        ]
    }

sharedSteps ∷ [Step]
sharedSteps =
  [ Step "lua before" "return api.terrain.cell(A, at(0))" "return key(v) .. ' ' .. v.revision"
  , Step "lua narrow" "return api.terrain.narrow(A, at(0), obs(V['lua before']), 8)" "return ntext(v)"
  , Step "lua after" "return api.terrain.cell(A, at(0))" "return key(v) .. ' ' .. v.revision"
  , Step "wait" "TEST_WAIT('native edited')" "return ''"
  , Step "lua sees native" "return api.terrain.cell(A, at(1))" "return key(v) .. ' ' .. v.revision"
  , Step "lua region" "return api.terrain.region(A, {x = 0, y = 0, z = 0})" "return v.terrain.state .. ' ' .. key(v.terrain.cells[1]) .. ',' .. key(v.terrain.cells[2]) .. ',' .. key(v.terrain.cells[3])"
  ]

-- | A script that narrows from an observation the cell no longer matches, after the example moved the arena on.
pastCeilingSteps ∷ [Step]
pastCeilingSteps =
  [ Step "wait" "TEST_WAIT('advanced')" "return ''"
  , Step "stale" "return api.terrain.narrow(A, at(0), {material = 'slab', corner_mask = 14}, 12)" "return 'ok'"
  ]

-- | The cancel-wins window: the request is staged and held, cancelled, then let go.
cancelScript ∷ Script
cancelScript =
  script
    { scPrelude = terrainPrelude <> narrowPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.open('main', SCENE)"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.narrow(self.arena, at(10), {material = 'slab', corner_mask = 15}, 14) print('issued') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  print('cancel', api.request.cancel(self.r))"
        , "  print('take', api.request.take(self.r).status)"
        , "  self.q = api.terrain.cell(self.arena, at(10))"
        , "  self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('cell', key(t.value), t.value.revision) print('done') self.s = 3 end"
        , "end"
        ]
    }

-- | Two narrowings in an arena whose revision stands one below the VM's integer ceiling's: the first reaches it, the second would pass it.
ceilingScript ∷ Script
ceilingScript =
  script
    { scPrelude = terrainPrelude <> narrowPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.open('c', SCENE)"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.narrow(self.arena, at(10), {material = 'slab', corner_mask = 15}, 14) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local r = settle(api, self.r)"
        , "  if r then print('narrowing to the ceiling', r.status, r.value.changed, r.value.revision) self.r = api.terrain.narrow(self.arena, at(12), {material = 'slab', corner_mask = 15}, 14) print('issued') self.s = 2 end"
        , "end"
        ]
    }

-- | The storage outcomes of a narrowing: a write that fails settles @storage_io@ with nothing committed, the arena stays paused and the
-- next narrowing settles the same code, and after the explicit retry a narrowing commits.
storageSteps ∷ [Step]
storageSteps =
  [ Step "history" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14)" "return ntext(v)"
  , Step "io" "TEST_WAIT('io') return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return 'ok'"
  , Step "paused" "return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return 'ok'"
  , Step "unchanged" "return api.terrain.cell(A, at(12))" "return key(v)"
  , Step "retry" "return api.terrain.retry_storage(A)" "return tostring(v.changed) .. ' ' .. v.storage.state"
  , Step "again" "return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return ntext(v)"
  , Step "after" "return api.terrain.cell(A, at(12))" "return key(v)"
  ]

spec ∷ Spec
spec = describe "Terrain narrowing" $ do
  it "walks both full identities to air, clears several corners at once, reduces each single corner to air, rejects a repeat, and agrees with the native and regional reads" $
    withRig $ \rig → do
      let (steps, expected) = identitySteps
      withRun rig (stepsScript "SCENE" narrowPrelude steps) $ \world → do
        printed ← finished world
        printed `shouldBe` (expected <> ["done"])
        withNative rig "main" $ \svc lease → do
          natives ← mapM (nativeCell svc lease) [0 .. 9]
          -- no edit lies between the script's last reads and these: the same cells at the same revision
          let finalRevision = Text.pack (show (sum [toInteger (length t) | (_, _, _, _, _, t) ← chainCells] + 1))
          natives `shouldBe` [k <> " " <> finalRevision | k ← ["air", "air", "slab:c5", "slab:c3", "air", "air", "air", "air", "air", "slab:c14"]]

  it "refuses every malformed or invalid call as an ordinary error before any request, whatever the cell holds" $
    withRig $ \rig →
      withRun rig refusalScript $ \world → do
        printed ← finished world
        checkCases refusals printed
        -- every refusal was raised before admission: none kept a place of the request bank
        printed `shouldContain` ["places after the refusals\t16"]
        limitHeld (rgService rig) "arenas" `shouldReturn` 1
        limitHeld (rgService rig) "leases" `shouldReturn` 1
        observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "slab")

  it "settles stale_view for a pair the cell no longer matches and for a stale pick, commits through a matching pick, and narrows through an attachment" $
    withRig $ \rig → do
      -- the first arena of a fresh service is incarnation 0 at content revision 0; the first instance of the VM is inst-1
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 0))
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 5))
      _ ← issuePick (rgPicks rig) "inst-2" (Precondition (ArenaId 0) (Revision 0))
      withRun rig (stepsScript "SCENE" narrowPrelude staleSteps) $ \world → do
        printed ← finished world
        printed `shouldContain` ["undeclared material\tfailure\tstale_view", "other material\tfailure\tstale_view", "other family\tfailure\tstale_view", "other mask\tfailure\tstale_view", "air cell\tfailure\tstale_view"]
        -- nothing was committed by any of them
        printed `shouldContain` ["unchanged\tsuccess\tslab:c15 0"]
        printed `shouldContain` ["stale pick\tfailure\tstale_view", "after the stale pick\tsuccess\tslab:c15 0"]
        printed `shouldSatisfy` any ("foreign pick => false ; " `Text.isPrefixOf`)
        printed `shouldContain` ["matching pick\tsuccess\ttrue 1"]
        -- a lease that is not the creator's narrows like a removal does: the creator reads what the attachment did
        printed `shouldContain` ["through the attachment\tsuccess\ttrue 2", "creator reads it\tsuccess\tslab:c8 2"]
        withNative rig "main" $ \svc lease → do
          nativeCell svc lease 10 `shouldReturn` "slab:c14 2"
          nativeCell svc lease 12 `shouldReturn` "slab:c8 2"

  it "narrows an arena the host published, and the native client and the script read one material, key and revision across each other's edits" $
    withRig $ \rig → do
      let service = rgService rig
      (_, lease, injection) ← publish rig "modules-test"
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (hostScript sharedSteps))]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → (`finally` signalRig rig "native edited") $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "lua after\tsuccess\tslab:c8 1"
          printed ← outLines world
          printed `shouldContain` ["lua before\tsuccess\tslab:c15 0", "lua narrow\tsuccess\ttrue 1"]
          -- the native client reads the script's edit as it was committed
          bounded . atomically $ arenaStatusSTM service lease >>= \case Right status | statusDiscovery status == DiscoveryIdle → pure (); _ → retry
          nativeCell service lease 0 `shouldReturn` "slab:c8 1"
          -- and edits through its own creator lease, narrowing a block the script has not touched
          Right narrowing ← narrowAt service lease (tileAt 1 0 0) (CornerSolid (materialOf "slab") (maskOf 15)) (maskOf 12) Nothing
          settled ← await service narrowing
          settled `shouldSatisfy` either (const False) (\answer → removeChangedFlag answer && removeRevision answer == Revision 2)
          bounded . atomically $ arenaStatusSTM service lease >>= \case Right status | statusDiscovery status == DiscoveryIdle → pure (); _ → retry
          signalRig rig "native edited"
          untilPrinted world "done"
          later ← outLines world
          later `shouldContain` ["lua sees native\tsuccess\tslab:c12 2", "lua region\tsuccess\tready slab:c8,slab:c12,slab:c15"]
          nativeCell service lease 1 `shouldReturn` "slab:c12 2"

  it "leaves the cell and the revision as they were for a narrowing cancelled before it was published" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointStaging _ → True; _ → False) gate) $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource cancelScript)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          awaitReached gate
          untilPrinted world "cancel\tcancelled"
          openGate gate
          untilPrinted world "done"
          printed ← outLines world
          printed `shouldContain` ["take\tcancelled", "cell\tslab:c15\t0"]
          withNative rig "main" $ \svc lease → nativeCell svc lease 10 `shouldReturn` "slab:c15 0"

  it "commits a narrowing that reaches the revision ceiling, and settles the one that would pass it as the host's defect with nothing committed" $ do
    staged ← newEmptyMVar
    stagings ← newIORef (0 ∷ Int)
    commits ← newIORef (0 ∷ Int)
    reached ← newIORef False
    let probe = Probe $ \point → case point of
          PointStaging _ → do
            n ← atomicModifyIORef' stagings (\seen → (seen + 1, seen + 1))
            when (n == 2) (void (tryPutMVar staged ()))
          PointCommitted _ _ → atomicModifyIORef' commits (\seen → (seen + 1, ()))
          _ → pure ()
    (_, ExceptionWithContext _ raised) ←
      fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource ceilingScript)]) $ \world _ runtime →
        withRigProbe defaultConfig {configFirstRevision = 39} probe $ \rig →
          withFvm world runtime (presentationOver rig) $ \fvm → do
            _ ← spawn world fvm "modules-test" mainPath
            untilPrinted world "issued"
            printed ← outLines world
            printed `shouldContain` ["narrowing to the ceiling\tsuccess\ttrue\t40"]
            bounded (takeMVar staged)
            writeIORef reached True
            -- the owner is kept running until the defect is raised at its boundary: the staged request is prepared and its defect recorded there
            stepUntil world (pure False)
    show (raised ∷ SomeException) `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack
    readIORef reached `shouldReturn` True
    readIORef commits `shouldReturn` 1

  it "settles stale_view for an outdated observation once native edits have taken the shared arena past the revision ceiling, and fails nothing" $
    withRigConfig defaultConfig {configFirstRevision = 39} $ \rig → do
      let service = rgService rig
      (_, lease, injection) ← publish rig "modules-test"
      withWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource (hostScript pastCeilingSteps))]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → (`finally` signalRig rig "advanced") $ do
          _ ← spawn world fvm "modules-test" mainPath
          stepUntil world (elem "entered advanced" <$> readTVar (rgTrace rig))
          -- two native narrowings take the arena to revision 41, one past what a Lua integer holds here
          forM_ [1, 2] $ \x → do
            Right narrowing ← narrowAt service lease (tileAt x 0 0) (CornerSolid (materialOf "slab") (maskOf 15)) (maskOf 12) Nothing
            await service narrowing >>= \settled → settled `shouldSatisfy` either (const False) removeChangedFlag
          signalRig rig "advanced"
          untilPrinted world "done"
          outLines world >>= (`shouldContain` ["stale\tfailure\tstale_view"])
          nativeCell service lease 0 `shouldReturn` "slab:c15 41"

  it "settles storage_io for a narrowing whose write fails and for the next while the arena is paused, commits nothing, and narrows again after the retry" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (stepsScript "SCENE" narrowPrelude storageSteps))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → explained rig world $ do
          _ ← spawn world fvm "modules-test" mainPath
          let go = stepUntil world
          go (elem "entered io" <$> readTVar (rgTrace rig))
          quiescent (rgService rig)
          addRule faults 1 isWrite (FailWith 5)
          signalRig rig "io"
          go (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          printed
            `shouldBe` [ "history\tsuccess\ttrue 1"
                       , "io\tfailure\tstorage_io"
                       , "paused\tfailure\tstorage_io"
                       , "unchanged\tsuccess\tslab:c15"
                       , "retry\tsuccess\ttrue ready"
                       , "again\tsuccess\ttrue 2"
                       , "after\tsuccess\tslab:c14"
                       , "done"
                       ]

materialOf ∷ String → MaterialId
materialOf name = either (error . show) id (mkMaterialId name)

maskOf ∷ Int → CornerMask
maskOf = either (error . show) id . mkCornerMask

-- | Wait until every request the service holds has settled and the owner offers no work of its own.
quiescent ∷ Service → IO ()
quiescent svc =
  bounded (atomically ((&&) <$> (all censusSettled . censusRequests <$> inspectCensusSTM svc) <*> backedQuiescentSTM svc >>= check))

-- | Say what the scripts printed and where they waited when an example fails, and let every script go on from the wait it is held at, so
-- that the VM's teardown does not wait for a script the failed example would have released.
explained ∷ Rig → World → IO a → IO a
explained rig world body =
  body `onException` do
    printed ← outLines world
    trace ← atomically (readTVar (rgTrace rig))
    putStrLn ("printed: " <> show printed)
    putStrLn ("trace: " <> show (reverse trace))
    forM_ [name | entry ← trace, Just name ← [Text.stripPrefix "entered " entry]] (signalRig rig)
