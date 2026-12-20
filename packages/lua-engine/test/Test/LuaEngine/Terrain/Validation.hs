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
                 , -- every refused call above was refused before admission: had one kept a place of the request bank, the sixteen reads below would not all be taken
                   "    local taken = 0"
                 , "    for i = 1, 16 do if api.terrain.cell(A, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
                 , "    print('places after the refusals', taken)"
                 , "    print('done')"
                 , "  end"
                 , "end"
                 ]
        }
