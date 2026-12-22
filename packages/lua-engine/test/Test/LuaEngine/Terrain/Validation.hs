{-# LANGUAGE OverloadedStrings #-}

-- | What a script may hand the terrain calls, and what each rejection is.
--
-- The decode layer is classified here, one case each: every rejection of the copy or the decode is an ordinary Lua error raised before
-- admission, with no request, lease or credit left behind and no metamethod run; a coordinate at either end of the supported range is
-- accepted.
module Test.LuaEngine.Terrain.Validation (spec) where

import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | Rejections of the decode layer: ordinary errors, raised before anything is admitted.
decodeCases ∷ [Case]
decodeCases =
  [ Case "cell: handle a string" "api.terrain.cell('x', { x = 0, y = 0, z = 0 })" (Refused ["expected capability"])
  , Case "cell: one argument" "api.terrain.cell(A)" (Refused ["expected 2 values, found 1"])
  , Case "cell: coordinate a float" "api.terrain.cell(A, { x = 0.0, y = 0, z = 0 })" (Refused ["a float where an integer is declared"])
  , Case "cell: coordinate a string" "api.terrain.cell(A, { x = '0', y = 0, z = 0 })" (Refused ["expected integer"])
  , Case "cell: coordinate out of range" "api.terrain.cell(A, { x = 1 << 62, y = 0, z = 0 })" (Refused ["supported range"])
  , Case "cell: coordinate low boundary" "api.terrain.cell(A, { x = -(1 << 62), y = 0, z = 0 })" Accepted
  , Case "cell: coordinate high boundary" "api.terrain.cell(A, { x = (1 << 62) - 1, y = 0, z = 0 })" Accepted
  , Case "cell: coordinate below the boundary" "api.terrain.cell(A, { x = -(1 << 62) - 1, y = 0, z = 0 })" (Refused ["supported range"])
  , Case "cell: missing field" "api.terrain.cell(A, { x = 0, y = 0 })" (Refused ["z"])
  , Case "cell: extra field" "api.terrain.cell(A, { x = 0, y = 0, z = 0, w = 1 })" (Refused ["w"])
  , Case "cell: a metatable with traps" "api.terrain.cell(A, setmetatable({ x = 0, y = 0, z = 0 }, { __index = function() hit = true end, __len = function() hit = true return 0 end, __pairs = function() hit = true end }))" (Refused ["metatable"])
  , Case "column: inverted range" "api.terrain.column(A, { x = 0, y = 0, z_min = 3, z_max = 3 })" (Refused ["greater than z_min"])
  , Case "column: range upper end above 2^62" "api.terrain.column(A, { x = 0, y = 0, z_min = 0, z_max = (1 << 62) + 1 })" (Refused ["z_max"])
  , Case "surface: extra argument" "api.terrain.surface(A, { x = 0, y = 0 }, nil)" (Refused ["expected 2 values, found 3"])
  , Case "remove: pick a number" "api.terrain.remove(A, { x = 0, y = 0, z = 0 }, 5)" (Refused ["expected capability"])
  , Case "remove: pick a table" "api.terrain.remove(A, { x = 0, y = 0, z = 0 }, {})" (Refused ["expected capability"])
  , Case "remove: pick an arena handle" "api.terrain.remove(A, { x = 0, y = 0, z = 0 }, A)" (Refused ["expected a terrain_pick handle"])
  , Case "release: no arguments" "api.terrain.release()" (Refused ["expected 1 values, found 0"])
  , Case "release: not a handle" "api.terrain.release('x')" (Refused ["expected capability"])
  , Case "attach: empty name" "api.terrain.attach('')" (Refused ["name is empty"])
  , Case "attach: name over the limit" "api.terrain.attach(string.rep('n', 129))" (Refused ["longer than 128"])
  , Case "attach: name with invalid UTF-8" "api.terrain.attach('\\xff')" (Refused ["UTF-8"])
  , Case "attach: a number" "api.terrain.attach(5)" (Refused ["expected"])
  , Case "replace: corners with no corner_mask" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corners = {ne = {material = 'soil', fill = 3}}}}}})" (Refused ["the field corner_mask is required"])
  , Case "replace: exact corner_mask 0" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 0, corners = {}}}}})" (Refused ["must be 1 .. 15"])
  , Case "replace: exact corner_mask 16" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 16, corners = {ne = {material = 'soil', fill = 3}}}}}})" (Refused ["must be 1 .. 15"])
  , Case "replace: exact corner_mask a float" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2.0, corners = {ne = {material = 'soil', fill = 3}}}}}})" (Refused ["a float where an integer is declared"])
  , Case "replace: a raised corner missing" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 3, corners = {ne = {material = 'soil', fill = 3}}}}}})" (Refused ["lack nw"])
  , Case "replace: a corner not raised" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 1, corners = {nw = {material = 'soil', fill = 3}, ne = {material = 'soil', fill = 3}}}}}})" (Refused ["hold ne"])
  , Case "replace: a corner of another name" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3}, north = {material = 'soil', fill = 3}}}}}})" (Refused ["north"])
  , Case "replace: corners a list" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {{material = 'soil', fill = 3}}}}}})" (Refused ["corners"])
  , Case "replace: a corner that is a number" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = 3}}}}})" (Refused ["expected record"])
  , Case "replace: exact beside a material" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3}}, material = 'soil'}}}})" (Refused ["carries no material"])
  , Case "replace: exact beside air" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3}}, air = false}}}})" (Refused ["carries no material and no air"])
  , Case "replace: a corner without a fill" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil'}}}}}})" (Refused ["fill"])
  , Case "replace: a corner without a material" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {fill = 3}}}}}})" (Refused ["material"])
  , Case "replace: a corner with a stray field" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3, tint = 1}}}}}})" (Refused ["tint"])
  , Case "replace: fill 0" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 0}}}}}})" (Refused ["ne fill must be"])
  , Case "replace: fill 16" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 16}}}}}})" (Refused ["ne fill must be"])
  , Case "replace: fill a float" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3.0}}}}}})" (Refused ["a float where an integer is declared"])
  , Case "replace: fill a numeric string" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = '3'}}}}}})" (Refused ["ne fill must be"])
  , Case "replace: fill a boolean" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = true}}}}}})" (Refused ["text or integer"])
  , Case "replace: fill invalid UTF-8" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'soil', fill = '\\xff'}}}}}})" (Refused ["UTF-8"])
  , Case "replace: an empty corner material" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = '', fill = 3}}}}}})" (Refused ["not a terrain material identifier"])
  , Case "replace: a corner material of 65 bytes" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = string.rep('a', 65), fill = 3}}}}}})" (Refused ["not a terrain material identifier"])
  , Case "replace: a corner material with a control character" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = 'a\\1b', fill = 3}}}}}})" (Refused ["not a terrain material identifier"])
  , Case "replace: a corner material of invalid UTF-8" "api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 0, cells = {{x = 0, y = 0, z = 0, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = '\\xce', fill = 3}}}}}})" (Refused ["UTF-8"])
  , Case "narrow: a corner not raised" "api.terrain.narrow(A, {x = 0, y = 0, z = 0}, {corner_mask = 2, corners = {nw = {material = 'soil', fill = 3}, ne = {material = 'soil', fill = 3}}}, 0)" (Refused ["hold nw"])
  , Case "narrow: exact beside a material" "api.terrain.narrow(A, {x = 0, y = 0, z = 0}, {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3}}, material = 'soil'}, 0)" (Refused ["carries no material"])
  , Case "narrow: fill a float" "api.terrain.narrow(A, {x = 0, y = 0, z = 0}, {corner_mask = 2, corners = {ne = {material = 'soil', fill = 3.0}}}, 0)" (Refused ["a float where an integer is declared"])
  , Case "narrow: a corner material with a control character" "api.terrain.narrow(A, {x = 0, y = 0, z = 0}, {corner_mask = 2, corners = {ne = {material = 'a\\1b', fill = 3}}}, 0)" (Refused ["not a terrain material identifier"])
  , Case "decode: one argument" "api.terrain.decode_corners(1)" (Refused ["expected 2 values, found 1"])
  , Case "decode: corner_mask 0" "api.terrain.decode_corners(0, '')" (Refused ["must be 1 .. 15"])
  , Case "decode: corner_mask 16" "api.terrain.decode_corners(16, '04soil0')" (Refused ["must be 1 .. 15"])
  , Case "decode: corner_mask a float" "api.terrain.decode_corners(1.0, '04soil0')" (Refused ["a float where an integer is declared"])
  , Case "decode: data a number" "api.terrain.decode_corners(1, 4)" (Refused ["expected"])
  , Case "decode: empty data" "api.terrain.decode_corners(1, '')" (Refused ["length of nw"])
  , Case "decode: length 00" "api.terrain.decode_corners(1, '000')" (Refused ["length of nw"])
  , Case "decode: length 65" "api.terrain.decode_corners(1, '65' .. string.rep('a', 65) .. '0')" (Refused ["length of nw"])
  , Case "decode: a length of one digit" "api.terrain.decode_corners(1, '4soil0')" (Refused ["length of nw"])
  , Case "decode: a signed length" "api.terrain.decode_corners(1, '+4soil0')" (Refused ["length of nw"])
  , Case "decode: truncated inside a material" "api.terrain.decode_corners(1, '04so')" (Refused ["ends inside nw"])
  , Case "decode: truncated before a fill" "api.terrain.decode_corners(1, '04soil')" (Refused ["ends inside nw"])
  , Case "decode: truncated before a raised corner" "api.terrain.decode_corners(3, '04soil0')" (Refused ["length of ne"])
  , Case "decode: trailing data" "api.terrain.decode_corners(1, '04soil04soil0')" (Refused ["goes on after"])
  , Case "decode: a fill digit in capitals" "api.terrain.decode_corners(1, '04soilF')" (Refused ["fill of nw"])
  , Case "decode: a fill digit past f" "api.terrain.decode_corners(1, '04soilg')" (Refused ["fill of nw"])
  , Case "decode: a length that splits a character" "api.terrain.decode_corners(1, '03\\u{3b3}\\u{1fc6}0')" (Refused ["does not end at a character"])
  , Case "decode: data of invalid UTF-8" "api.terrain.decode_corners(1, '01\\xff0')" (Refused ["UTF-8"])
  , Case "decode: a material with a control character" "api.terrain.decode_corners(1, '03a\\1b0')" (Refused ["not a terrain material identifier"])
  ]

spec ∷ Spec
spec = describe "Terrain validation" $ do
  it "refuses every copy and decode rejection as an ordinary error, before admission, and runs no metamethod" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource checks)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          stepUntil world (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          checkCases decodeCases printed
          -- No metamethod ran.
          printed `shouldContain` ["trap\tfalse"]
          printed `shouldContain` ["decoded\tnw=soil:full:integer se=soil:full:integer", "decoded\tne=γῆ:15:integer sw=soil:1:integer"]
          -- and no refusal kept a place of the request bank: the accepted boundary cases hold theirs, and every other place is free
          let accepted = length [() | Case _ _ Accepted ← decodeCases]
          printed `shouldContain` ["places after the refusals\t" <> Text.pack (show (16 - accepted))]
          -- Nothing a refused call did reached the service: the host's arena, its lease and the instance's are all it holds.
          limitHeld (rgService rig) "arenas" `shouldReturn` 1
          limitHeld (rgService rig) "leases" `shouldReturn` 2
  where
    -- The arena the handle cases use is attached first; the cases run in the update that finds it attached.
    checks =
      script
        { scPrelude = terrainPrelude <> ["hit = false", "local A"]
        , scInit = ["self.q = api.terrain.attach('main')"]
        , scUpdate =
            [ "if not self.ran then"
            , "  local t = settle(api, self.q)"
            , "  if t then"
            , "    self.ran = true"
            , "    A = t.value"
            ]
              <> map (("    " <>) . caseLua) decodeCases
              <> [ "    print('trap', hit)"
                 , "    local function said(mask, data) local o = {} for name, c in pairs(api.terrain.decode_corners(mask, data)) do o[#o + 1] = name .. '=' .. c.material .. ':' .. c.fill .. ':' .. math.type(c.fill == 'full' and 0 or c.fill) end table.sort(o) return table.concat(o, ' ') end"
                 , -- the literal corners, one material full at every one included; and a name of two- and three-byte characters
                   "    print('decoded', said(5, '04soil004soil0'))"
                 , "    print('decoded', said(10, '05\\u{3b3}\\u{1fc6}f04soil1'))"
                 , -- every refused call above was refused before admission: had one kept a place of the request bank, the sixteen reads below would not all be taken
                   "    local taken = 0"
                 , "    for i = 1, 16 do if api.terrain.cell(A, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
                 , "    print('places after the refusals', taken)"
                 , "    print('done')"
                 , "  end"
                 , "end"
                 ]
        }
