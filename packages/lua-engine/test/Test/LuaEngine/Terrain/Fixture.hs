{-# LANGUAGE OverloadedStrings #-}

-- | Ground of every corner mask: stone under a stack of fifteen solid levels, one of each mask, with an air gap above every one; and
-- beside it an arena with nothing in it. Whole-slope removal, an unchanged neighbourhood, a removal of air, and the script's own
-- tables mutated after a call.
module Test.LuaEngine.Terrain.Fixture (spec) where

import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Hetoimasia.Terrain.Coordinate (axisMinValue)
import Hetoimasia.Terrain.Generated (GeneratorSpec (..))
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | Stone below level 0; then, for each corner mask @m@ from 1 to 15, one solid level @2 (m - 1)@ of that mask (stone and soil
-- alternating) with an air gap at the level above it; and open air from level 29.
maskGround ∷ GeneratorSpec Ground
maskGround = cellGround groundName Stone (0, 29) (\_ _ → 29) $ \_ _ z →
  let (index, gap) = fromInteger z `divMod` 2
   in if gap == 1 then Nothing else Just (if even index then Stone else Soil, maskShape (index + 1))

-- | Ground with nothing in it: every supported level of every column is air.
emptyGround ∷ GeneratorSpec Ground
emptyGround = cellGround groundName Stone (axisMinValue, axisMinValue) (\_ _ → axisMinValue) (\_ _ _ → Nothing)

-- | Lua that puts an answer's revision and cells in a line.
reading ∷ [Text]
reading =
  [ "local function runs(v)"
  , "  local out = {}"
  , "  for _, r in ipairs(v.runs) do out[#out + 1] = r.z_min .. ':' .. r.z_max .. ':' .. tostring(r.air) .. ':' .. tostring(r.material) .. ':' .. tostring(r.corner_mask) end"
  , "  return v.revision .. ' ' .. table.concat(out, ',')"
  , "end"
  , "local function cell(v) return v.revision .. ' ' .. tostring(v.air) .. ' ' .. tostring(v.material) .. ' ' .. tostring(v.corner_mask) end"
  ]

-- | The runs of the column (0, 0) from level 0 to 32, as the ground states them: the fifteen solid levels with their masks and
-- materials, and an air gap after each, the last gap running to the end of the range.
authoredRuns ∷ Text
authoredRuns = Text.intercalate "," (concat [solid i <> gap i | i ← [0 .. 14 ∷ Int]])
  where
    material i = if even i then "stone" else "soil"
    solid i = [Text.pack (show (2 * i)) <> ":" <> Text.pack (show (2 * i + 1)) <> ":false:" <> material i <> ":" <> Text.pack (show (i + 1))]
    gap i = [Text.pack (show (2 * i + 1)) <> ":" <> Text.pack (show (if i == 14 then 32 else 2 * i + 2)) <> ":true:nil:nil"]

spec ∷ Spec
spec = describe "Terrain fixture" $
  it "reads back ground of all fifteen corner masks with an air gap above each, complete, with an absent surface and a whole-slope removal that leaves its neighbours" $
    withRig $ \rig → do
      _ ← openHost rig "main" maskGround
      _ ← openHost rig "empty" emptyGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource program)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          spawned ← spawn world fvm "modules-test" mainPath
          untilPrintedBy world spawned "done"
          printed ← outLines world
          -- the stated runs, shapes and materials, air gaps included, and nothing coalesced across them
          printed `shouldContain` ["column\tsuccess\t0 " <> authoredRuns]
          -- ground with nothing in it has no surface; a column that has ground has its highest solid level
          printed `shouldContain` ["empty attached\tsuccess\tok", "no surface\tsuccess\t0 false"]
          printed `shouldContain` ["surface\tsuccess\t0 true 28 stone 15"]
          -- the slope of mask 6 at level 10 goes entirely; the air gap above it, the solid below, and a neighbouring column stay as they were
          printed `shouldContain` ["slope removal\tsuccess\ttrue 1"]
          printed `shouldContain` ["slope after\tsuccess\t1 true nil nil"]
          printed `shouldContain` ["gap above\tsuccess\t1 true nil nil", "solid below\tsuccess\t1 false stone 5", "neighbour column\tsuccess\t1 false soil 6", "neighbour level\tsuccess\t1 false stone 7"]
          -- a removal of air changes nothing and keeps the revision
          printed `shouldContain` ["air removal\tsuccess\tfalse 1"]
          -- the script's own tables, mutated after a call, changed neither the request nor a later answer
          printed `shouldContain` ["argument mutated\tsuccess\t1 true nil nil", "result mutated\tsuccess\t1 true nil nil", "again\tsuccess\t1 true nil nil"]

-- | The program of the example.
program ∷ Script
program =
  stepsScript
    (attachNamed "main")
    reading
    [ Step "column" "return api.terrain.column(A, {x = 0, y = 0, z_min = 0, z_max = 32})" "return runs(v)"
    , Step "empty attached" "return api.terrain.attach('empty')" "return 'ok'"
    , Step "no surface" "return api.terrain.surface(V['empty attached'], {x = 1, y = 1})" "return v.revision .. ' ' .. tostring(v.occupied)"
    , Step "surface" "return api.terrain.surface(A, {x = 0, y = 0})" "return v.revision .. ' ' .. tostring(v.occupied) .. ' ' .. tostring(v.z) .. ' ' .. tostring(v.material) .. ' ' .. tostring(v.corner_mask)"
    , Step "slope removal" "return api.terrain.remove(A, {x = 0, y = 0, z = 10})" "return tostring(v.changed) .. ' ' .. v.revision"
    , Step "slope after" "return api.terrain.cell(A, {x = 0, y = 0, z = 10})" "return cell(v)"
    , Step "gap above" "return api.terrain.cell(A, {x = 0, y = 0, z = 11})" "return cell(v)"
    , Step "solid below" "return api.terrain.cell(A, {x = 0, y = 0, z = 8})" "return cell(v)"
    , Step "neighbour column" "return api.terrain.cell(A, {x = 1, y = 0, z = 10})" "return cell(v)"
    , Step "neighbour level" "return api.terrain.cell(A, {x = 0, y = 0, z = 12})" "return cell(v)"
    , Step "air removal" "return api.terrain.remove(A, {x = 0, y = 0, z = 11})" "return tostring(v.changed) .. ' ' .. v.revision"
    , Step "argument mutated" "local at = {x = 0, y = 0, z = 10} local r = api.terrain.cell(A, at) at.x = 99 at.z = 7 return r" "return cell(v)"
    , Step "result mutated" "return api.terrain.cell(A, {x = 0, y = 0, z = 10})" "local before = cell(v) v.revision = 12345 v.air = false v.material = 'junk' return before"
    , Step "again" "return api.terrain.cell(A, {x = 0, y = 0, z = 10})" "return cell(v)"
    ]
