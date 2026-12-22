{-# LANGUAGE OverloadedStrings #-}

-- | The bounds on what a script may hold and ask: the request bank's busy answer, the complete-or-too_large column answer, a no-op
-- removal, an expected failure nobody reads, and the unavailable-state guard after a terrain call.
module Test.LuaEngine.Terrain.Limits (spec) where

import Control.Monad (forM_, when)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (ByteLimit (CopiedValueBytes, DataBytes, MessageBytes, PrintWarnBytes, RoleFailureRecordBytes, SceneInputBytes, TracebackBytes), CountLimit (CopiedValueDepth, CopiedValueElements, SceneDepth, SceneSprites), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain (issuePick)
import Hetoimasia.Terrain.Cell (Cell (CornerSolid), CornerFill (..), mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Coordinate (tileCoord)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec)
import Hetoimasia.Terrain.Query (QueryLimits (..), Run (..), defaultQueryLimits)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime (Answer (..), ColumnAnswer (..), Config (..), Point (..), Precondition (..), Probe (..), ReplaceAnswer (..), await, defaultConfig, inspectReceiptsSTM, replaceAt)
import Hetoimasia.Terrain.Runtime.Receipt (ReceiptEntry (..), mkOperationId, mkReceiptRequest)
import Hetoimasia.Terrain.Shape (mkCornerMask)
import System.IO.Unsafe (unsafePerformIO)
import Hetoimasia.Scripting.Lua.Scheduled (AccountingWait (AccountingComplete), awaitScheduledAccounting)
import Test.Hspec
import Control.Concurrent.STM (atomically, readTVar)
import Test.Support.Bounded (bounded)
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (bytesOf, counts)
import Test.LuaEngine.Terrain.Support

-- | One instance: fill the request bank with untaken reads and find the next call busy with exactly two values and no handle, take them
-- in one update, and in a later update, once the owner has accounted for that one, find the bank free again. (A take frees a request's
-- places and credits at once only when the owner has already reaped its provider's work; otherwise they come back at the owner's next
-- accounted boundary, and not before: see "When a bank comes back" in the scripting-lua README.)
busy ∷ Script
busy =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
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

-- | Ground of 1,024 one-level runs, soil and stone by turns, from level 0, and open air above them.
alternatingGround ∷ GeneratorSpec Ground
alternatingGround = cellGround groundName Stone (0, 1024) (\_ _ → 1024) (\_ _ z → Just (if even z then Soil else Stone, FullBlock))

-- | An instance that reads columns of the alternating ground: as many runs as one answer may hold, one more, a range of far more
-- levels, and a narrow one; and asks for a range over the level limit.
alternating ∷ Script
alternating =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('alt')"]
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

-- | A removal of air changes nothing; an attachment nobody reads, to a name that is not there, fails nothing; the unavailable-state guard terminates after terrain use.
quiet ∷ Script
quiet =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')", "self.miss = api.terrain.attach('nope')"]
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

-- | A column answer of 1,024 runs, one a level from 0, each exact contents of the longest materials and one fill from its neighbours.
widestRuns ∷ Answer → Answer
widestRuns = \case
  AColumn answer → AColumn answer {columnAnswerRuns = [Run (either (error . show) id (mkZRange z (z + 1))) (widestCell (PartialCorner (1 + fromInteger (z `mod` 2)))) | z ← [0 .. 1023]]}
  other → other

spec ∷ Spec
spec = describe "Terrain limits" $ do
  it "answers a full request bank with exactly nil and the busy record, and a taken bank with room again" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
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

  -- The read's Lua work is done before it is staged: the conversion of its answer into the Lua reply ('answerReply') and the host's
  -- judgement of that reply ('checkReplyPure', over the whole list) are evaluated by the service's owner outside every transaction.
  -- Observed, not timed: every run of a staged column ticks a counter when it is evaluated. The script's reads follow one another, so
  -- what is evaluated after a read is prepared ('PointPrepared') and before the next is captured was left for its arbitration.
  it "answers a column of exactly 1,024 runs, converted whole before its arbitration, refuses 1,025 as too_large with no partial answer, and answers a narrowed range in full" $ do
    evaluated ← newIORef (0 ∷ Int)
    whenPrepared ← newIORef Nothing
    left ← newIORef ([] ∷ [Int])
    let nothingLeft = do
          now ← readIORef evaluated
          readIORef whenPrepared >>= mapM_ (\prepared → when (now /= prepared) (modifyIORef' left (now - prepared :)))
        point = \case
          PointPrepared _ → readIORef evaluated >>= writeIORef whenPrepared . Just
          PointBeforeCommit _ → nothingLeft
          PointCaptured {} → nothingLeft
          _ → pure ()
    withRigProbe defaultConfig (ProbeWith point id (countingRuns evaluated)) $ \rig → do
      _ ← openHost rig "alt" alternatingGround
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
          -- the runs of both answers were evaluated, and none of them after its answer was prepared
          nothingLeft
          readIORef left `shouldReturn` []
          readIORef evaluated >>= (`shouldSatisfy` (>= 1024 + 100))

  it "answers a column of 1,024 exact runs of the longest materials, and takes such contents on both sides of three cells" $
    -- the production settlement of a column whose every level is such a run: the probe alone states the levels, which no edit wrote
    withRigProbe (accepting defaultConfig) (ProbeWith (\_ → pure ()) id widestRuns) $ \rig → do
      _ ← openAccepting rig (arenaName rig "modules-test" "main") (widestGround 1024)
      let steps =
            stepsScript
              (attachNamed "main")
              (exactPrelude <> ["local function bare(c, fill) local held = {} for k, v in pairs(c.corners) do held[k] = {material = v.material, fill = v.fill} end if fill then held.sw.fill = fill end return {corner_mask = c.corner_mask, corners = held} end", "local GROUND = {material = string.rep('m', 63) .. '0', corner_mask = 15}"])
              [ Step "column" "return api.terrain.column(A, {x = 0, y = 0, z_min = 0, z_max = 1024})" "local least = 1000 for _, r in ipairs(v.runs) do least = math.min(least, #exact(r)) end return #v.runs .. ' ' .. least"
              , Step "inc" "return api.terrain.incarnation(A)" "return ''"
              , Step "three" "local r = V.column.runs return api.terrain.replace(A, {operation = 1000, incarnation = V.inc.incarnation, revision = V.column.revision, cells = {{x = 0, y = 0, z = 0, observed = GROUND, final = bare(r[1])}, {x = 0, y = 0, z = 1, observed = GROUND, final = bare(r[2])}, {x = 0, y = 0, z = 2, observed = GROUND, final = bare(r[3])}}})" "return tostring(v.changed)"
              , Step "back" "local r = V.column.runs return api.terrain.replace(A, {operation = 1001, incarnation = V.inc.incarnation, revision = V.three.revision, cells = {{x = 0, y = 0, z = 0, observed = bare(r[1]), final = bare(r[1], 7)}, {x = 0, y = 0, z = 1, observed = bare(r[2]), final = bare(r[2], 7)}, {x = 0, y = 0, z = 2, observed = bare(r[3]), final = bare(r[3], 7)}}})" "return tostring(v.changed)"
              ]
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource steps)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          -- four names of 64 bytes, each with its corner and fill
          printed `shouldContain` ["column\tsuccess\t1024 " <> Text.pack (show (4 * (3 + 64) + 3 * 5 + 2 + 3 ∷ Int))]
          printed `shouldContain` ["three\tsuccess\ttrue", "back\tsuccess\ttrue"]

  it "takes the widest three cells through a profile that carries exactly their bytes, elements and depth, with an observation or a pick, and refuses them one below any as an ordinary error that keeps nothing" $ do
    let explicit = ("incarnation = 0, revision = 1, ", "nil") ∷ (Text.Text, Text.Text)
        picked = ("", "TEST_PICK(1)")
        -- the limits validation ties to the bytes of a copied value, each well within them
        ofBytes n = bytesOf [(CopiedValueBytes, n), (DataBytes, 1024), (SceneInputBytes, 1024), (PrintWarnBytes, 1024), (MessageBytes, 256), (TracebackBytes, 256), (RoleFailureRecordBytes, 512)]
    forM_
      [ (explicit, ofBytes 3328, True)
      , (explicit, ofBytes 3327, False)
      , (picked, ofBytes 3301, True)
      , (picked, ofBytes 3300, False)
      , (explicit, counts [(CopiedValueElements, 109), (SceneSprites, 1)], True)
      , (explicit, counts [(CopiedValueElements, 108), (SceneSprites, 1)], False)
      , (explicit, counts [(CopiedValueDepth, 6), (SceneDepth, 4)], True)
      , (explicit, counts [(CopiedValueDepth, 5), (SceneDepth, 4)], False)
      ] $ \((observation, pick), profile, carried) →
      withRigConfig (accepting defaultConfig) $ \rig → do
        let service = rgService rig
        host ← openAccepting rig (arenaName rig "modules-test" "main") (widestGround 1)
        _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 1))
        -- the three cells already hold four corners each, so both sides of every entry are the widest
        let ground = CornerSolid (either (error . show) id (mkMaterialId (replicate 63 'm' <> "0"))) (either (error . show) id (mkCornerMask 15))
            entries = [ReceiptEntry (either (error . show) id (tileCoord x 0 0)) ground (widestCell FullCorner) | x ← [0, 16, 32]]
            placing = either (error . show) id (mkReceiptRequest (ArenaId 0) (Revision 0) entries)
        placed ← replaceAt service (hostLease host) (maybe (error "not an operation identity") id (mkOperationId 1)) placing >>= either (fail . show) pure
        await service placed >>= either (fail . show) ((`shouldBe` True) . replacedChanged)
        let steps =
              stepsScript
                (attachNamed "main")
                [ "local function name(i) return string.rep('m', 63) .. i end"
                , "local function wide(fill) return {corner_mask = 15, corners = {nw = {material = name(0), fill = 'full'}, ne = {material = name(1), fill = 'full'}, se = {material = name(2), fill = 'full'}, sw = {material = name(3), fill = fill}}} end"
                , "local function cell(x) return {x = x, y = 0, z = 0, observed = wide('full'), final = wide(7)} end"
                ]
                [Step "widest" ("local ok, r = pcall(api.terrain.replace, A, {operation = 2, " <> observation <> "cells = {cell(0), cell(16), cell(32)}}, " <> pick <> ") if ok then return r end print('refused', string.find(tostring(r), 'busy', 1, true) == nil) return nil") "return v.revision .. ' ' .. tostring(v.changed)"]
        withWorld profile (Layout [("lua/main.lua", scriptSource steps)]) $ \world _ runtime →
          withFvm world runtime (presentationOver rig) $ \fvm → do
            spawned ← spawn world fvm "modules-test" mainPath
            untilPrintedBy world spawned "done"
            printed ← outLines world
            printed `shouldContain` [if carried then "widest\tsuccess\t2 true" else "refused\ttrue"]
            atomically (inspectReceiptsSTM service (hostLease host)) `shouldReturn` Just (if carried then 2 else 1, 0)

  it "refuses at composition a service configured above 1,024 returned runs, so that no column of more runs can be answered" $
    refusesComposition defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = 2048}} "limitReturnedRuns"

  it "enforces a service's smaller returned-run limit through Lua: the failure is too_large from there, and a range within it is answered in full" $
    withRigConfig defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = 600}} $ \rig → do
      _ ← openHost rig "alt" alternatingGround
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
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource quiet)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "alive after an unread failure"
          printed ← outLines world
          printed `shouldContain` ["remove air\tsuccess\tfalse\t0"]
          -- the guard latches the whole session's terminal failure, even after a successful terrain call
          stepUntil world (not . null <$> readTVar (wTerminals world))
