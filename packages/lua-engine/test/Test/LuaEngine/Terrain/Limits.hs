{-# LANGUAGE OverloadedStrings #-}

-- | The bounds on what a script may hold and ask: the request bank's busy answer, the complete-or-too_large column answer, a no-op
-- removal, an expected failure nobody reads, and the unavailable-state guard after a terrain call.
module Test.LuaEngine.Terrain.Limits (spec) where

import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import qualified Data.Map.Strict as Map
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Hetoimasia.Terrain.Query (QueryLimits (..), defaultQueryLimits)
import Hetoimasia.Terrain.Residency (RequestId)
import Hetoimasia.Terrain.Runtime (Answer (..), ColumnAnswer (..), Config (..), Point (..), Probe (..), defaultConfig)
import System.IO.Unsafe (unsafePerformIO)
import Hetoimasia.Scripting.Lua.Scheduled (AccountingWait (AccountingComplete), awaitScheduledAccounting)
import Test.Hspec
import Control.Concurrent.STM (readTVar)
import Test.Support.Bounded (bounded)
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | One instance: fill the request bank with untaken reads and find the next call busy with exactly two values and no handle, take them
-- in one update, and in a later update, once the owner has accounted for that one, find the bank free again. (A take frees a request's
-- places and credits at once only when the owner has already reaped its provider's work; otherwise they come back at the owner's next
-- accounted boundary, and not before: see "When a bank comes back" in the scripting-lua README.)
busy ∷ Script
busy =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.open('main', DEF)"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value self.held = {}"
        , "    for i = 1, 16 do self.held[i] = api.terrain.cell(self.arena, {x = i, y = 0, z = 0}) end"
        , "    local n = select('#', api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}))"
        , "    local r, e = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0})"
        , "    print('busy', n, r == nil, e.code, type(e.message))"
        , "    print('long column with a full bank', (pcall(api.terrain.column, self.arena, {x = 0, y = 0, z_min = 0, z_max = 8193})))"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local all = true"
        , "  for i = 1, 16 do if not api.request.ready(self.held[i]) then all = false end end"
        , "  if all then"
        , "    for i = 1, 16 do api.request.take(self.held[i]) end"
        , "    print('taken')"
        , "    self.s = 2"
        , "  end"
        , "elseif self.s == 2 then"
        , "  local r, e = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0})"
        , "  print('after taking', r ~= nil, e == nil)"
        , "  self.s = 3"
        , "end"
        ]
    }

-- | An arena whose column (0, 0) alternates solid and air from level 0: one solid level at every even level below 2,048.
alternating ∷ Script
alternating =
  script
    { scPrelude =
        terrainPrelude
          <> [ "local PATCHES = {}"
             -- 1,024 one-level runs of alternating materials in one column (the air-and-soil form of 2,048 levels
             -- compiles to 8 bytes over #660's 16 MiB result bound, a source_complexity since #665)
             , "for k = 0, 1023 do PATCHES[#PATCHES + 1] = { x = 0, y = 0, z_min = k, z_max = k + 1, value = { material = (k % 2 == 0) and 'soil' or 'stone', corner_mask = 15 } } end"
             , "local ALT = { materials = { 'soil', 'stone' }, layers = {}, patches = PATCHES }"
             ]
    , scInit = ["self.s = 0", "self.q = api.terrain.open('alt', ALT)"]
    , scUpdate =
        [ "local function runs(t) if t.status ~= 'success' then return t.status .. ':' .. tostring(t.error and t.error.code) end return #t.value.runs end"
        , "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value self.q = nil"
        , "    self.cases = { {'exactly 1024', 0, 1024}, {'1025', 0, 1025}, {'whole', 0, 2048}, {'narrowed', 0, 100} }"
        , "    self.i = 0 self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  if self.q then"
        , "    local t = settle(api, self.q)"
        , "    if t then print(self.label, runs(t)) self.q = nil end"
        , "  end"
        , "  if not self.q then"
        , "    self.i = self.i + 1"
        , "    local c = self.cases[self.i]"
        , "    if c then self.label = c[1] self.q = api.terrain.column(self.arena, {x = 0, y = 0, z_min = c[2], z_max = c[3]})"
        , "    else"
        , "      print('range over 8192 levels', (pcall(api.terrain.column, self.arena, {x = 0, y = 0, z_min = 0, z_max = 8193})))"
        , "      print('done') self.s = 2"
        , "    end"
        , "  end"
        , "end"
        ]
    }

-- | A removal of air changes nothing; a duplicate nobody reads fails nothing; the unavailable-state guard terminates after terrain use.
quiet ∷ Script
quiet =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.open('main', DEF)", "self.dup = api.terrain.open('main', DEF)"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.q = api.terrain.remove(self.arena, {x = 0, y = 0, z = 100}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('remove air', t.status, t.value.changed, t.value.revision) print('alive after an unread failure') self.s = 2 end"
        , "elseif self.s == 2 then"
        , "  print('state', pcall(api.state))"
        , "  self.s = 3"
        , "end"
        ]
    }

-- | One tick of a counter, when the value it returns is evaluated. NOINLINE so that each application is its own thunk.
{-# NOINLINE ticked #-}
ticked ∷ IORef Int → a → a
ticked counter value = unsafePerformIO (atomicModifyIORef' counter (\n → (n + 1, ())) >> pure value)

-- | A column answer whose every run ticks the counter when it is evaluated; any other answer unchanged. Nothing of the runs is
-- evaluated here: the list is mapped lazily.
countingRuns ∷ IORef Int → Answer → Answer
countingRuns counter = \case
  AColumn answer → AColumn answer {columnAnswerRuns = map (ticked counter) (columnAnswerRuns answer)}
  other → other

spec ∷ Spec
spec = describe "Terrain limits" $ do
  it "answers a full request bank with exactly nil and the busy record, and a taken bank with room again" $
    withRig $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource busy)]) $ \world control runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "taken"
          -- the owner's accounting acknowledgement follows a boundary that begins after the update that took them: the work of every
          -- read that update took has been reaped there, and its places and credits given back; the next update finds room
          bounded (awaitScheduledAccounting control (fvOwner fvm)) `shouldReturn` AccountingComplete
          untilPrinted world "after taking\ttrue\ttrue"
          printed ← outLines world
          printed `shouldContain` ["busy\t2\ttrue\tbusy\tstring"]
          -- a permanent refusal is not hidden by the full bank: the overlong range is the ordinary error it is with room
          printed `shouldContain` ["long column with a full bank\tfalse"]

  it "answers a column of exactly 1,024 runs, refuses 1,025 as too_large with no partial answer, and answers a narrowed range in full" $
    withRig $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource alternating)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed
            `shouldBe` [ "exactly 1024\t1024"
                       , "1025\tfailure:too_large"
                       , "whole\tfailure:too_large"
                       , "narrowed\t100"
                       , "range over 8192 levels\tfalse"
                       , "done"
                       ]

  -- THE COLUMN'S LUA WORK IS DONE BEFORE IT IS STAGED: lua-engine's preparation of a read (its conversion of the answer into the Lua
  -- reply, 'answerReply', and the host's judgement of that reply, 'checkReplyPure' over the whole list) is evaluated by the service's
  -- owner outside every transaction. Observed, not timed: every run of a staged column ticks a counter when it is evaluated, and the
  -- counter is read at the owner's points. By 'PointPrepared' of a column every one of its runs has been evaluated; at each of its
  -- arbitrations ('PointBeforeCommit') the count is the same, so none was left for the arbitration's transaction.
  it "converts and judges a 1,024-run column's reply before it is staged, so its arbitration evaluates none of the runs" $ do
    counter ← newIORef 0
    seen ← newIORef (Map.empty ∷ Map.Map RequestId ([Int], [Int]))
    let note rid f = readIORef counter >>= \n → atomicModifyIORef' seen (\m → (Map.alter (Just . f n . maybe ([], []) id) rid m, ()))
        point = \case
          PointPrepared rid → note rid (\n (p, b) → (p <> [n], b))
          PointBeforeCommit rid → note rid (\n (p, b) → (p, b <> [n]))
          _ → pure ()
    withRigProbe defaultConfig (ProbeWith point id (countingRuns counter)) $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource alternating)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          take 1 printed `shouldBe` ["exactly 1024\t1024"]
          points ← Map.elems <$> readIORef seen
          -- the open (no runs), the 1,024-run column, the 100-run column: each request's count when it was prepared ...
          map fst points `shouldBe` [[0], [1024], [1124]]
          -- ... and the same count at every arbitration of it
          [b | (_, bs) ← points, b ← bs] `shouldBe` concat [replicate (length bs) p | ([p], bs) ← points]
          readIORef counter `shouldReturn` 1124

  it "refuses at composition a service configured above 1,024 returned runs, so that no column of more runs can be answered" $
    refusesComposition defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = 2048}} "limitReturnedRuns"

  it "enforces a service's smaller returned-run limit through Lua: the failure is too_large from there, and a range within it is answered in full" $
    withRigConfig defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = 600}} $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource alternating)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          printed
            `shouldBe` [ "exactly 1024\tfailure:too_large"
                       , "1025\tfailure:too_large"
                       , "whole\tfailure:too_large"
                       , "narrowed\t100"
                       , "range over 8192 levels\tfalse"
                       , "done"
                       ]

  it "reports a removal of air as unchanged, leaves an unread expected failure unfailing, and ends the session at the unavailable-state guard" $
    withRig $ \rig →
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource quiet)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "alive after an unread failure"
          printed ← outLines world
          printed `shouldContain` ["remove air\tsuccess\tfalse\t0"]
          -- the guard latches the whole session's terminal failure, even after a successful terrain call
          stepUntil world (not . null <$> readTVar (wTerminals world))
