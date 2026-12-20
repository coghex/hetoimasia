{-# LANGUAGE OverloadedStrings #-}

-- | The namespace of a name is the session's and the instance's content root: a name a host opened only under another root or session is
-- not found, and the miss says nothing of it.
module Test.LuaEngine.Terrain.Isolation (spec) where

import Data.Text (Text)
import Data.Unique (newUnique)
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Hetoimasia.Terrain.Generated (GeneratedShape (FullBlock))
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | An instance that attaches to @x@, and says under this label what it found: the cell at the origin, or the failure.
lookup' ∷ Text → Script
lookup' label =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('x')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t and t.status == 'success' then self.q = api.terrain.cell(t.value, {x = 0, y = 0, z = 0}) self.s = 1"
        , "  elseif t then print('" <> label <> "', t.status, t.error.code) self.s = 2 end"
        , "elseif self.s == 1 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('" <> label <> "', t.status, t.value.material) self.s = 2 end"
        , "end"
        ]
    }

spec ∷ Spec
spec = describe "Terrain isolation" $ do
  it "finds a name only under its own content root and its own session, and says nothing of the others" $
    withRig $ \rig → do
      otherSession ← newUnique
      host ← openHost rig "x" yardGround
      let scripts = [("lua/main.lua", "here"), ("lua/root.lua", "other root"), ("lua/session.lua", "other session")]
      withWorld fixedM1Profile (Layout [(path, scriptSource (lookup' label)) | (path, label) ← scripts]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shRoots = ["modules-test", "other-root"]}) $ \roots →
          withFvm world runtime (presentationOverSession rig otherSession) $ \elsewhere → do
            here ← spawn world roots "modules-test" mainPath
            untilPrinted world "here\tsuccess\tsoil"
            -- another content root of the same session and VM: the name opened under the first is not found
            _ ← spawn world roots "other-root" "lua/root.lua"
            untilPrinted world "other root\tfailure\tnot_found"
            -- another session over the same service: the same root and name are not found there either, though the service holds the name
            _ ← spawn world elsewhere "modules-test" "lua/session.lua"
            untilPrinted world "other session\tfailure\tnot_found"
            -- the same name opened under the other root is that root's own arena
            stopSpawned here
            stepUntil world ((== Just Instance.Stopped) <$> phaseOfSTM here)
            forgetInstance (fvFacade roots) (spId here)
            _ ← openWith rig (hostClient host) (arenaName rig "other-root" "x") (cellGround groundName Stone (0, 1) (\_ _ → 1) (\_ _ _ → Just (Stone, FullBlock)))
            _ ← spawn world roots "other-root" "lua/root.lua"
            untilPrinted world "other root\tsuccess\tstone"
