{-# LANGUAGE OverloadedStrings #-}

-- | Two instances of one VM attached to one arena a host opened: each its own lease, a peer's handle refused, one attachment's release
-- leaving the arena to the other, the host's closure an expected failure of the requests of the attachments that remain and not an
-- error, and a fresh incarnation when the host opens the name again.
module Test.LuaEngine.Terrain.Ownership (spec) where

import Control.Exception (finally)
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | Instance 1 (A) and instance 2 (B) both attach. The two coordinate through a global table, which is shared by the instances of one VM
-- and is the only thing they share: the handles are their own. The host closes the arena while the VM waits for @closed@, and opens its
-- name again while the VM waits for @reopened@.
twoInstances ∷ Script
twoInstances =
  script
    { scPrelude = terrainPrelude <> ["SHARED = {}", "local ORIGIN = {x = 0, y = 0, z = 0}"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('shared')"]
    , scUpdate =
        [ "if api.instance_id == 'inst-1' then"
        , "  if self.s == 0 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('A attach', t.status) self.arena = t.value SHARED.arena_a = t.value self.s = 1 end"
        , "  elseif self.s == 1 and SHARED.b_checked then"
        , "    print('A release', api.terrain.release(self.arena)) SHARED.a_released = true self.s = 2"
        , "  elseif self.s == 2 and SHARED.b_closed_seen then"
        , "    TEST_WAIT('reopened') self.q = api.terrain.attach('shared') self.s = 3"
        , "  elseif self.s == 3 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('A attach again', t.status) self.q = api.terrain.cell(t.value, ORIGIN) self.s = 4 end"
        , "  elseif self.s == 4 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('A cell of the new arena', t.status, t.value.material) SHARED.a_reattached = true self.s = 5 end"
        , "  end"
        , "else"
        , "  if self.s == 0 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('B attach', t.status) self.arena = t.value self.q = api.terrain.cell(self.arena, ORIGIN) self.s = 1 end"
        , "  elseif self.s == 1 and SHARED.arena_a then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      print('B cell', t.status, t.value.material)"
        , "      try('B foreign cell', api.terrain.cell, SHARED.arena_a, ORIGIN)"
        , "      try('B foreign release', api.terrain.release, SHARED.arena_a)"
        , "      SHARED.b_checked = true self.s = 2"
        , "    end"
        , "  elseif self.s == 2 and SHARED.a_released then"
        , "    self.q = api.terrain.cell(self.arena, ORIGIN) self.s = 3"
        , "  elseif self.s == 3 then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      print('B cell after the release of A', t.status, t.value.material)"
        , "      TEST_WAIT('closed') self.q = api.terrain.cell(self.arena, ORIGIN) self.s = 4"
        , "    end"
        , "  elseif self.s == 4 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('B closed cell', t.status, t.error and t.error.code) SHARED.b_closed_seen = true self.s = 5 end"
        , "  elseif self.s == 5 and SHARED.a_reattached then"
        , "    self.q = api.terrain.cell(self.arena, ORIGIN) self.s = 6"
        , "  elseif self.s == 6 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('B old lease after reopening', t.status, t.error and t.error.code) print('B release', api.terrain.release(self.arena)) print('B alive') self.s = 7 end"
        , "  end"
        , "end"
        ]
    }

spec ∷ Spec
spec = describe "Terrain ownership" $ do
  it "gives each instance its own lease, refuses a peer's handle, leaves the arena open when one attachment is released, closes it with the host's lease and never revives it" $
    withRig $ \rig → do
      host ← openHost rig "shared" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource twoInstances)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` mapM_ (signalRig rig) ["closed", "reopened"]) $ do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "B cell after the release of A\tsuccess\tsoil"
          -- one attachment is released and the other reads on: the host's lease and B's are what the arena has
          limitHeld (rgService rig) "leases" `shouldReturn` 2
          closeHost rig host
          signalRig rig "closed"
          untilPrinted world "B closed cell\tfailure\tarena_closed"
          limitHeld (rgService rig) "arenas" `shouldReturn` 0
          _ ← openWith rig (hostClient host) (arenaName rig "modules-test" "shared") yardGround
          signalRig rig "reopened"
          untilPrinted world "B alive"
          printed ← outLines world
          printed
            `shouldMatchList` [ "A attach\tsuccess"
                              , "B attach\tsuccess"
                              , "B cell\tsuccess\tsoil"
                              , -- another instance's handle is an ordinary error, for a query and for a release alike
                                "B foreign cell => false ; hetoimasia_engine.terrain_cell: the arena belongs to another instance"
                              , "B foreign release => false ; hetoimasia_engine.terrain_release: the arena belongs to another instance"
                              , "A release\tdone"
                              , "B cell after the release of A\tsuccess\tsoil"
                              , -- the attached lease is still B's; the arena it named is closed: an expected failure, never an error
                                "B closed cell\tfailure\tarena_closed"
                              , "A attach again\tsuccess"
                              , "A cell of the new arena\tsuccess\tsoil"
                              , -- the same name again is a fresh incarnation: the old lease is not revived
                                "B old lease after reopening\tfailure\tarena_closed"
                              , "B release\tdone"
                              , "B alive"
                              ]
          -- Both instances are still running: the failures failed neither.
          limitHeld (rgService rig) "arenas" `shouldReturn` 1
