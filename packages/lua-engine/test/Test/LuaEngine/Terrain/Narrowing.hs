{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | @api.terrain.narrow@: the conditional corner edit through the stock facade. A script observes a solid with a cell read, builds the
-- observation from it (its material and the one discriminator it carries) and asks for a strict subset of its high corners; the edit is
-- the native conditional edit through the ordinary request lifecycle.
--
-- Every example runs real Lua instances over the production service. What an example asserts is an outcome: what a settlement carries,
-- what a script reads back, the refusal a malformed call meets and what it leaves behind, and the same arena read natively through the
-- host's own lease at the same revisions. Never an order, a time or a count of steps; the windows (cancellation, the ceiling, a
-- paused arena) are held by gates and seams.
module Test.LuaEngine.Terrain.Narrowing (spec) where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (atomically, readTVar, retry)
import Control.DeepSeq (NFData)
import Control.Exception (ExceptionWithContext (ExceptionWithContext), SomeException, finally, onException)
import Control.Monad (forM_, void, when)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import GHC.Generics (Generic)
import Hetoimasia.LuaEngine.Profile (CountLimit (LuaIntegerMaximum), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain
import Hetoimasia.Terrain.Cell (Cell (..), MaterialId, contentsCorners, materialIdString, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Generated (GeneratedShape (FullBlock), GeneratorSpec)
import Hetoimasia.Terrain.Residency (ArenaId (..), RequestId, Revision (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Shape (CornerMask, cornerMaskValue, mkCornerMask)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support
import Test.Support.Bounded (bounded)

-- The native side ---------------------------------------------------------------------------------------------

-- | What the scripts print of a cell: air, or a corner solid as @material:cMASK@.
cellKey ∷ Cell → Text
cellKey = \case
  Air → "air"
  CornerSolid material corners → Text.pack (materialIdString material) <> ":c" <> Text.pack (show (cornerMaskValue corners))
  CornerExact contents → Text.pack (show (contentsCorners contents))

tileAt ∷ Integer → Integer → Integer → TileCoord
tileAt x y z = either (error . show) id (tileCoord x y z)

-- | The native reading of one cell through this lease: its key and the content revision it was read at.
nativeCell ∷ Service → ArenaLease → Integer → IO Text
nativeCell svc lease x = do
  asked ← cellAt svc lease (tileAt x 0 0) >>= either (fail . show) pure
  answer ← await svc asked >>= either (fail . show) pure
  let Revision revision = cellRevision answer
  pure (cellKey (cellValue answer) <> " " <> Text.pack (show revision))

-- The scenes --------------------------------------------------------------------------------------------------

-- | The materials of the row.
data Row = Slab | Rock
  deriving stock (Bounded, Enum, Eq, Generic)
  deriving anyclass (NFData)

rowName ∷ Row → String
rowName = \case
  Slab → "slab"
  Rock → "stone"

-- | One row of cells at level 0 of column y = 0, each a solid or air of its own, over stone and under open air: the cells of 'chains', a
-- full block at 1, at 9, at 10, at 12 and at 13, and air elsewhere.
rowGround ∷ GeneratorSpec Row
rowGround = cellGround rowName Rock (0, 1) (\x y → maybe 0 (const 1) (cellOf x y)) (\x y _ → cellOf x y)
  where
    cellOf x y
      | y == 0 = lookup x cells
      | otherwise = Nothing
    cells = [(x, (material, maskShape mask)) | (_, x, material, mask, _) ← chains] <> [(x, (Slab, FullBlock)) | x ← [1, 9, 10, 12, 13]]

-- | A chain of narrowings of one cell: its label, column, material, the corner mask it starts with, and each target it is narrowed to in
-- turn, every one from what the last read found.
type Chain = (Text, Integer, Row, Int, [Integer])

chains ∷ [Chain]
chains =
  [ ("full", 0, Slab, 15, [14, 12, 8, 0])
  , ("two bits", 2, Slab, 15, [5])
  , ("three bits", 3, Slab, 11, [3])
  , ("corner 1", 4, Slab, 1, [0])
  , ("corner 2", 5, Slab, 2, [0])
  , ("corner 4", 6, Slab, 4, [0])
  , ("corner 8", 7, Slab, 8, [0])
  , ("full to air", 8, Rock, 15, [0])
  ]

-- | The row after the chains and the repeated request, from x = 0: the block at 1 is never edited.
finalRow ∷ [Text]
finalRow = ["air", "slab:c15", "slab:c5", "slab:c3", "air", "air", "air", "air", "air", "slab:c14"]

-- | The Lua the examples share: a cell of the row, the observation a cell read supplies (its material and the one discriminator it
-- carries, never the read itself, which holds fields a solid does not), and the text of a cell and of a narrowing's result.
narrowPrelude ∷ [Text]
narrowPrelude =
  [ "local function at(x) return {x = x, y = 0, z = 0} end"
  , "local function obs(v) return {material = v.material, corner_mask = v.corner_mask} end"
  , "local function key(v) if v.air then return 'air' end return v.material .. ':c' .. v.corner_mask end"
  , "local function ntext(v) return tostring(v.changed) .. ' ' .. v.revision end"
  ]

keyOf ∷ Row → Integer → Text
keyOf material target
  | target == 0 = "air"
  | otherwise = Text.pack (rowName material) <> ":c" <> Text.pack (show target)

-- | The steps of one chain, the lines they print, and the revision the arena has after them: the n-th successful narrowing of a script
-- that edits nothing else commits revision n.
chainSteps ∷ Integer → Chain → ([Step], [Text], Integer)
chainSteps prior (label, x, material, start, targets) = (steps, printed, prior + toInteger (length targets))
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
      [readLabel 0 <> "\tsuccess\t" <> keyOf material (toInteger start)]
        <> concat
          [ [ narrowLabel t <> "\tsuccess\ttrue " <> Text.pack (show (prior + toInteger k + 1))
            , readLabel (k + 1) <> "\tsuccess\t" <> keyOf material t
            ]
          | (k, t) ← zip [0 ∷ Int ..] targets
          ]

-- | The full block walked down to air one corner at a time, several corners cleared at once, each single corner reduced to air,
-- a full block taken straight to air, a repeated request, and then the whole row read again, by cell and as a region.
identitySteps ∷ ([Step], [Text])
identitySteps = (concatMap (\(s, _, _) → s) built <> duplicate <> finals, concatMap (\(_, p, _) → p) built <> duplicatePrinted <> finalPrinted)
  where
    built = go 0 chains
    go _ [] = []
    go n (c : cs) = let (s, p, n') = chainSteps n c in (s, p, n') : go n' cs
    ordinal = sum [toInteger (length t) | (_, _, _, _, t) ← chains] + 1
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
      | (x, k) ← zip [0 ∷ Integer ..] finalRow
      ]
        <> ["region\tsuccess\tready " <> Text.intercalate "," finalRow]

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
  , Case "a legacy shape" "api.terrain.narrow(A, P, {material = 'slab', shape = 0}, 0)" (Refused ["shape"])
  , Case "a legacy shape of 15" "api.terrain.narrow(A, P, {material = 'slab', shape = 15}, 0)" (Refused ["shape"])
  , Case "a legacy shape a float" "api.terrain.narrow(A, P, {material = 'slab', shape = 0.0}, 0)" (Refused ["shape"])
  , Case "corner_mask 0" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 0}, 0)" (Refused ["the observed corner_mask must be 1 .. 15"])
  , Case "corner_mask 16" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 16}, 0)" (Refused ["the observed corner_mask must be 1 .. 15"])
  , Case "a legacy shape beside a corner_mask" "api.terrain.narrow(A, P, {material = 'slab', shape = 0, corner_mask = 15}, 0)" (Refused ["shape"])
  , Case "no corner_mask" "api.terrain.narrow(A, P, {material = 'slab'}, 0)" (Refused ["needs a corner_mask"])
  , Case "an empty material" "api.terrain.narrow(A, P, {material = '', corner_mask = 15}, 14)" (Refused ["is empty"])
  , Case "a material over 64 bytes" "api.terrain.narrow(A, P, {material = string.rep('a', 65), corner_mask = 15}, 14)" (Refused ["longer than 64 bytes"])
  , Case "a material with a control character" "api.terrain.narrow(A, P, {material = 'a\\1b', corner_mask = 15}, 14)" (Refused ["not a terrain material identifier"])
  , Case "a target of 16" "api.terrain.narrow(A, P, E15, 16)" (Refused ["corner mask 0 .. 15"])
  , Case "a target of -1" "api.terrain.narrow(A, P, E15, -1)" (Refused ["corner mask 0 .. 15"])
  , Case "a target that is a float" "api.terrain.narrow(A, P, E15, 14.0)" (Refused ["a float where an integer is declared"])
  , Case "a target that is a string" "api.terrain.narrow(A, P, E15, '14')" (Refused ["expected integer"])
  , Case "a target equal to the observed corners" "api.terrain.narrow(A, P, {material = 'slab', corner_mask = 12}, 12)" (Refused ["equals the observed corners"])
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
    , scInit = ["self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if not self.ran then"
        , "  local t = settle(api, self.q)"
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
-- same, a matching pick is the same atomic path, and a narrowing without one commits like a removal does.
staleSteps ∷ [Step]
staleSteps =
  [ Step "undeclared material" (narrow 10 "{material = 'ghost', corner_mask = 15}" "14") "return 'ok'"
  , Step "other material" (narrow 10 "{material = 'stone', corner_mask = 15}" "14") "return 'ok'"
  , Step "other mask" (narrow 10 "{material = 'slab', corner_mask = 14}" "12") "return 'ok'"
  , Step "air cell" (narrow 11 "{material = 'slab', corner_mask = 15}" "14") "return 'ok'"
  , Step "unchanged" "return api.terrain.cell(A, at(10))" "return key(v) .. ' ' .. v.revision"
  , Step "foreign pick" "try('foreign pick', api.terrain.narrow, A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(3)) return nil" "return 'ok'"
  , Step "stale pick" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(2))" "return 'ok'"
  , Step "after the stale pick" "return api.terrain.cell(A, at(10))" "return key(v) .. ' ' .. v.revision"
  , Step "matching pick" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14, TEST_PICK(1))" "return ntext(v)"
  , Step "without a pick" (narrow 12 "{material = 'slab', corner_mask = 15}" "8") "return ntext(v)"
  ]
  where
    narrow x observed target = "return api.terrain.narrow(A, at(" <> Text.pack (show (x ∷ Integer)) <> "), " <> observed <> ", " <> target <> ")"

-- The host-published arena ------------------------------------------------------------------------------------

-- | One level of slab over stone, every column a corner block, under the host's arena.
slabGround ∷ GeneratorSpec Row
slabGround = cellGround rowName Rock (0, 1) (\_ _ → 1) (\_ _ _ → Just (Slab, FullBlock))

-- | The host opens the slab under a name of its own and publishes it to the instances' content root.
publish ∷ Rig → IO (Host, TerrainInjection)
publish rig = do
  host ← openHostAs rig "host/native" slabGround
  (host,) <$> publishTo rig "modules-test" host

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
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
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
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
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
-- next narrowing settles the same code, and after the host's explicit retry a narrowing commits.
storageSteps ∷ [Step]
storageSteps =
  [ Step "history" "return api.terrain.narrow(A, at(10), {material = 'slab', corner_mask = 15}, 14)" "return ntext(v)"
  , Step "io" "TEST_WAIT('io') return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return 'ok'"
  , Step "paused" "return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return 'ok'"
  , Step "unchanged" "return api.terrain.cell(A, at(12))" "return key(v)"
  , Step "again" "TEST_WAIT('retried') return api.terrain.narrow(A, at(12), {material = 'slab', corner_mask = 15}, 14)" "return ntext(v)"
  , Step "after" "return api.terrain.cell(A, at(12))" "return key(v)"
  ]

spec ∷ Spec
spec = describe "Terrain narrowing" $ do
  it "walks a full block to air, clears several corners at once, reduces each single corner to air, rejects a repeat, and agrees with the native and regional reads" $
    withRig $ \rig → do
      host ← openHost rig "main" rowGround
      let (steps, expected) = identitySteps
      withRun rig (stepsScript (attachNamed "main") narrowPrelude steps) $ \world → do
        printed ← finished world
        printed `shouldBe` (["attach\tsuccess\tnil"] <> expected <> ["done"])
        natives ← mapM (nativeCell (rgService rig) (hostLease host)) [0 .. 9]
        -- no edit lies between the script's last reads and these: the same cells at the same revision, the twelfth edit's
        natives `shouldBe` map (<> " 12") finalRow

  it "refuses every malformed or invalid call as an ordinary error before any request, whatever the cell holds" $
    withRig $ \rig → do
      _ ← openHost rig "main" rowGround
      withRun rig refusalScript $ \world → do
        printed ← finished world
        checkCases refusals printed
        -- every refusal was raised before admission: none kept a place of the request bank
        printed `shouldContain` ["places after the refusals\t16"]
        limitHeld (rgService rig) "arenas" `shouldReturn` 1
        limitHeld (rgService rig) "leases" `shouldReturn` 2
        observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "slab")

  it "settles stale_view for a pair the cell no longer matches and for a stale pick, commits through a matching pick and without one, and the host's own lease reads it" $
    withRig $ \rig → do
      host ← openHost rig "main" rowGround
      -- the first arena of a fresh service, the host's, is incarnation 0 at content revision 0; the first instance of the VM is inst-1
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 0))
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 5))
      _ ← issuePick (rgPicks rig) "inst-2" (Precondition (ArenaId 0) (Revision 0))
      withRun rig (stepsScript (attachNamed "main") narrowPrelude staleSteps) $ \world → do
        printed ← finished world
        printed `shouldContain` ["undeclared material\tfailure\tstale_view", "other material\tfailure\tstale_view", "other mask\tfailure\tstale_view", "air cell\tfailure\tstale_view"]
        -- nothing was committed by any of them
        printed `shouldContain` ["unchanged\tsuccess\tslab:c15 0"]
        printed `shouldContain` ["stale pick\tfailure\tstale_view", "after the stale pick\tsuccess\tslab:c15 0"]
        printed `shouldSatisfy` any ("foreign pick => false ; " `Text.isPrefixOf`)
        printed `shouldContain` ["matching pick\tsuccess\ttrue 1"]
        printed `shouldContain` ["without a pick\tsuccess\ttrue 2"]
        -- the host's creator lease reads what the attachment narrowed
        nativeCell (rgService rig) (hostLease host) 10 `shouldReturn` "slab:c14 2"
        nativeCell (rgService rig) (hostLease host) 12 `shouldReturn` "slab:c8 2"

  it "narrows an arena the host published, and the native client and the script read one material, key and revision across each other's edits" $
    withRig $ \rig → do
      let service = rgService rig
      (host, injection) ← publish rig
      let lease = hostLease host
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (stepsScript attachHost narrowPrelude sharedSteps))]) $ \world _ runtime →
        withFvm world runtime (published rig injection (presentationOver rig)) $ \fvm → (`finally` signalRig rig "native edited") $ do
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
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointStaging _ → True; _ → False) gate) $ \rig → do
      host ← openHost rig "main" rowGround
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
          nativeCell (rgService rig) (hostLease host) 10 `shouldReturn` "slab:c15 0"

  it "commits a narrowing that reaches the revision ceiling, and settles the one that would pass it as the host's defect with nothing committed" $ do
    staged ← newEmptyMVar
    stagings ← newIORef (Set.empty ∷ Set.Set RequestId)
    commits ← newIORef (Set.empty ∷ Set.Set RequestId)
    reached ← newIORef False
    let probe = Probe $ \point → case point of
          PointStaging rid → do
            modifyIORef' stagings (Set.insert rid)
            edits ← Set.size <$> readIORef stagings
            when (edits == 2) (void (tryPutMVar staged ()))
          PointCommitted rid _ → modifyIORef' commits (Set.insert rid)
          _ → pure ()
    (_, ExceptionWithContext _ raised) ←
      fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource ceilingScript)]) $ \world control runtime →
        withRigProbe defaultConfig {configFirstRevision = 39} probe $ \rig → do
          _ ← openHost rig "main" rowGround
          withFvm world runtime (presentationOver rig) $ \fvm → do
            _ ← spawn world fvm "modules-test" mainPath
            untilPrinted world "issued"
            printed ← outLines world
            printed `shouldContain` ["narrowing to the ceiling\tsuccess\ttrue\t40"]
            bounded (takeMVar staged)
            writeIORef reached True
            -- the owner is kept alive until supervision raises its failure: the staged request is prepared and its defect recorded there
            void (awaitEnded control fvm)
    show (raised ∷ SomeException) `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack
    readIORef reached `shouldReturn` True
    (Set.size <$> readIORef commits) `shouldReturn` 1

  it "settles stale_view for an outdated observation once native edits have taken the shared arena past the revision ceiling, and fails nothing" $
    withRigConfig defaultConfig {configFirstRevision = 39} $ \rig → do
      let service = rgService rig
      (host, injection) ← publish rig
      let lease = hostLease host
      withWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource (stepsScript attachHost narrowPrelude pastCeilingSteps))]) $ \world _ runtime →
        withFvm world runtime (published rig injection (presentationOver rig)) $ \fvm → (`finally` signalRig rig "advanced") $ do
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

  it "settles storage_io for a narrowing whose write fails and for the next while the arena is paused, commits nothing, and narrows again after the host's retry" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig → do
      host ← openHost rig "main" rowGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (stepsScript (attachNamed "main") narrowPrelude storageSteps))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → explained rig world $ do
          _ ← spawn world fvm "modules-test" mainPath
          let go = stepUntil world
          go (elem "entered io" <$> readTVar (rgTrace rig))
          quiescent (rgService rig)
          addRule faults 1 isWrite (FailWith 5)
          signalRig rig "io"
          go (elem "entered retried" <$> readTVar (rgTrace rig))
          retryHost rig host
          signalRig rig "retried"
          go (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          printed
            `shouldBe` [ "attach\tsuccess\tnil"
                       , "history\tsuccess\ttrue 1"
                       , "io\tfailure\tstorage_io"
                       , "paused\tfailure\tstorage_io"
                       , "unchanged\tsuccess\tslab:c15"
                       , "again\tsuccess\ttrue 2"
                       , "after\tsuccess\tslab:c14"
                       , "done"
                       ]

materialOf ∷ String → MaterialId
materialOf name = either (error . show) id (mkMaterialId name)

maskOf ∷ Int → CornerMask
maskOf = either (error . show) id . mkCornerMask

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
