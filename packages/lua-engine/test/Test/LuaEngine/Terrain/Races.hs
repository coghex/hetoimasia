{-# LANGUAGE OverloadedStrings #-}

-- | The one arbitration between a script's cancel and the service's commit, and a request's logical position.
--
-- The terrain owner is held, by the probe, at the commit of a removal: after it was staged, before it is offered to the
-- arbitration. Where the owner stands decides which side of each race wins, never how long anything waits.
module Test.LuaEngine.Terrain.Races (spec) where

import qualified Data.Text as Text
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Control.Exception (finally)
import Control.Monad (void, when)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec)
import Hetoimasia.LuaEngine.Terrain (TerrainHooks (..), noTerrainHooks)
import Hetoimasia.Scripting.Lua.Provider (advanceRequestEpoch)
import Hetoimasia.Scripting.Lua.Scheduled (scheduledEndpoint)
import Hetoimasia.Terrain.Residency (RequestId, Revision (..))
import Hetoimasia.Terrain.Runtime (ArenaStatus (..), GrowAnswer (..), Point (..), Probe (..), RetryAnswer (..), StorageState (..), arenaStatus, await, backedAtRestSTM, censusRequests, censusSettled, growArena, inspectCensusSTM, retryArena)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import qualified Data.Set as Set
import Test.Support.Bounded (bounded)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Terrain.Support

-- | A presentation instance: attach and issue a removal.
remover ∷ Script
remover =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate = ["if self.s == 0 then local t = settle(api, self.q) if t then self.arena = t.value self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) print('issued') self.s = 1 end end"]
    }

-- | A presentation instance: attach, issue a removal and stop; cancel it on the next update; then read the cell.
cancelling ∷ Script
cancelling =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) print('issued') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  print('cancel', api.request.cancel(self.r))"
        , "  print('take', api.request.take(self.r).status)"
        , "  self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0})"
        , "  self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('cell', t.value.air, t.value.revision) print('done') self.s = 3 end"
        , "end"
        ]
    }

-- | A presentation instance that attaches to an arena another client created, removes three cells one after
-- another and reads each back.
sharedEditor ∷ Script
sharedEditor =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('shared')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.i = 0 self.s = 1 print('attached') end"
        , "elseif self.s == 1 then"
        , "  self.r = api.terrain.remove(self.arena, {x = self.i, y = 0, z = 0}) self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.r)"
        , "  if t then print('removed', self.i, t.status, t.value.changed) self.q = api.terrain.cell(self.arena, {x = self.i, y = 0, z = 0}) self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    print('cell', self.i, t.value.air)"
        , "    self.i = self.i + 1"
        , "    if self.i < 3 then self.s = 1 else print('done') self.s = 4 end"
        , "  end"
        , "end"
        ]
    }

-- | A presentation instance that removes and waits for the answer, then tries to cancel it.
committing ∷ Script
committing =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  if api.request.ready(self.r) then print('cancel after commit', api.request.cancel(self.r)) print('take', api.request.take(self.r).value.changed) print('done') self.s = 2 end"
        , "end"
        ]
    }

-- | A gameplay instance attaches to an arena (due tick 1) and removes a cell from it (due tick 2); a presentation instance attaches to the
-- same arena and reads the cell over and over, printing what it saw. The gameplay update prints each tick it runs.
logical ∷ Script
logical =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "if api.role == 'gameplay' then self.q = api.terrain.attach('g') end"]
    , scUpdate =
        [ "if api.role == 'gameplay' then"
        , "  local tick = api.time.tick()"
        , "  print('gameplay tick', tick)"
        , "  if self.s == 0 then"
        , "    local t = settle(api, self.q)"
        , "    if t then self.arena = t.value self.q = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0}) print('removal issued at', tick) self.s = 1 end"
        , "  elseif self.s == 1 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('removal settled at', tick, t.status, t.value.changed, t.value.revision) self.s = 2 end"
        , "  end"
        , "else"
        , "  print('heartbeat')"
        , "  if self.s == 0 then self.q = api.terrain.attach('g') self.s = 1"
        , "  elseif self.s == 1 then"
        , "    local t = settle(api, self.q)"
        , "    if t then if t.status == 'success' then self.arena = t.value self.s = 2 else self.s = 0 end end"
        , "  elseif self.s == 2 then self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 3"
        , "  elseif self.s == 3 then"
        , "    local t = settle(api, self.q)"
        , "    if t then print('observed', t.value.air, t.value.revision) self.s = 2 end"
        , "  end"
        , "end"
        ]
    }

-- | A presentation instance: attach and read a cell (the owner is held where that read is captured); then, on the next update, issue a
-- removal behind it and cancel the removal at once; then read the cell again.
cancelsUnprepared ∷ Script
cancelsUnprepared =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then self.arena = t.value self.read = api.terrain.cell(self.arena, {x = 5, y = 0, z = 0}) self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0})"
        , "  print('cancel', api.request.cancel(self.r))"
        , "  print('take', api.request.take(self.r).status)"
        , "  self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.read)"
        , "  if t then self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 3 end"
        , "elseif self.s == 3 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('cell', t.value.air, t.value.revision) print('done') self.s = 4 end"
        , "end"
        ]
    }

-- | The yard with stone where it has soil, so that a cell says which of two arenas it is of.
stoneYard ∷ GeneratorSpec Ground
stoneYard = cellGround groundName Stone (-3, 1) (\_ _ → 1) (\_ _ _ → Just (Stone, FullBlock))

-- | A gameplay instance over two arenas: attached to both, it issues a removal in each once the example has the owner held, both due at
-- the next tick, where it reads what they settled as.
twoArenas ∷ Script
twoArenas =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.x = api.terrain.attach('x')", "self.y = api.terrain.attach('y')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  self.xa = self.xa or settle(api, self.x)"
        , "  self.ya = self.ya or settle(api, self.y)"
        , "  if self.xa and self.ya then print('attached') self.s = 1 end"
        , "elseif self.s == 1 then"
        , "  self.r1 = api.terrain.remove(self.xa.value, {x = 0, y = 0, z = 0})"
        , "  self.r2 = api.terrain.remove(self.ya.value, {x = 0, y = 0, z = 0})"
        , "  print('issued') self.s = 2"
        , "elseif self.s == 2 then"
        , "  local a, b = settle(api, self.r1), settle(api, self.r2)"
        , "  print('r1', a.status, a.value.changed, a.value.revision)"
        , "  print('r2', b.status, b.value.changed, b.value.revision)"
        , "  print('settled') self.s = 3"
        , "end"
        ]
    }

-- | A presentation instance that attaches to an arena of its own and, when the example says so, reads a cell of a region nobody has read and
-- cancels the read on its next update.
holder ∷ Script
holder =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('z')"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.z = t.value"
        , "    TEST_WAIT('go')"
        , "    self.e = api.terrain.cell(self.z, {x = 16, y = 0, z = 0})"
        , "    print('E issued') self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  print('E cancel', api.request.cancel(self.e)) self.s = 2"
        , "end"
        ]
    }

-- | A gameplay instance: attach (due tick 1), then issue a removal (due tick 2) and cancel it in the same update; read the cell at tick 3.
logicalCancel ∷ Script
logicalCancel =
  script
    { scPrelude = terrainPrelude
    , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
    , scUpdate =
        [ "local tick = api.time.tick()"
        , "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value"
        , "    self.r = api.terrain.remove(self.arena, {x = 0, y = 0, z = 0})"
        , "    print('cancel at', tick, api.request.cancel(self.r))"
        , "    self.s = 1"
        , "  end"
        , "elseif self.s == 1 then"
        , "  print('take at', tick, api.request.take(self.r).status)"
        , "  self.q = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0}) self.s = 2"
        , "elseif self.s == 2 then"
        , "  local t = settle(api, self.q)"
        , "  if t then print('cell at', tick, t.value.air, t.value.revision) print('done') self.s = 3 end"
        , "end"
        ]
    }

spec ∷ Spec
spec = arbitration >> racesSpec >> windowsSpec

-- | Where in its life a removal is when it is cancelled: before the owner has prepared it, after it was prepared and before it was
-- published as staged, and on the logical timeline before its position. The epoch of the owner's requests ends one the same way.
windowsSpec ∷ Spec
windowsSpec = describe "Terrain cancel windows" $ do
  it "leaves no edit for a removal cancelled before the owner prepared it" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointCaptured {} → True; _ → False) gate) $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource cancelsUnprepared)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          -- the owner stands where the earlier read is captured; the script's next update issues the removal behind it and cancels it, so it
          -- is not prepared when it is cancelled
          pumpUntilReached world gate
          untilPrinted world "take\tcancelled"
          openGate gate
          untilPrinted world "done"
          printed ← outLines world
          printed `shouldContain` ["cancel\tcancelled", "take\tcancelled", "cell\tfalse\t0"]

  it "leaves no edit for a removal cancelled after the owner prepared it, before it was published as staged" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointStaging _ → True; _ → False) gate) $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource cancelling)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          awaitReached gate
          untilPrinted world "cancel\tcancelled"
          openGate gate
          untilPrinted world "done"
          outLines world >>= \printed → printed `shouldContain` ["take\tcancelled", "cell\tfalse\t0"]

  it "leaves terrain unchanged for a logical removal cancelled before its position, and lets its tick begin" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource logicalCancel)]) $ \world _ runtime →
        withFvm world runtime (gameplayOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          tickUntil fvm (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          printed `shouldContain` ["cancel at\t1\tcancelled", "take at\t2\tcancelled"]
          -- the cell is as authored when the later tick reads it, and the ticks went on past the cancelled removal's position
          printed `shouldSatisfy` any (\line → "cell at\t" `Text.isPrefixOf` line && "\tfalse\t0" `Text.isSuffixOf` line)

  it "commits the logical removals of two arenas at their tick, each invisible until then, though both were prepared before it, behind a held load" $ do
    gate ← newGate
    armed ← newIORef True
    staged ← newTVarIO (Set.empty ∷ Set.Set RequestId)
    let -- the owner is held where the one region the holder's read asks for is loaded, so that the removals arrive behind it
        probe = Probe $ \point → case point of
          PointJob _ region
            | region == RegionCoord 1 0 0 → do
                go ← atomicModifyIORef' armed (\a → (False, a))
                when go (holdAt gate)
          PointStaging rid → atomically (modifyTVar' staged (Set.insert rid))
          _ → pure ()
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "x" yardGround
      _ ← openHost rig "y" stoneYard
      _ ← openHost rig "z" yardGround
      let observed name = observeCell rig (arenaName rig "modules-test" name) (0, 0, 0)
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource twoArenas), ("lua/holder.lua", scriptSource holder)]) $ \world _ runtime →
        withFvm world runtime (gameplayOver rig) $ \gameplayVm →
          withFvm world runtime (presentationOver rig) $ \shown → (`finally` openGate gate) $ do
            _ ← spawn world gameplayVm "modules-test" mainPath
            _ ← admitOnly world shown "modules-test" "lua/holder.lua"
            tickUntil gameplayVm (elem "attached" <$> outLinesSTM world)
            -- the holder reads a cell of a region nobody has read, and the owner is held loading it
            signalRig rig "go"
            pumpUntilReached world gate
            -- the holder cancels that read while its job is held; the next tick issues the two removals, which wait behind the job
            untilPrinted world "E cancel\tcancelled"
            tickUntil gameplayVm (elem "issued" <$> outLinesSTM world)
            readTVarIO staged `shouldReturn` Set.empty
            -- the job is released and the owner prepares both removals: neither shows before their tick is granted
            openGate gate
            bounded (atomically (readTVar staged >>= check . (== 2) . Set.size))
            observed "x" `shouldReturn` (0, Just "soil")
            observed "y" `shouldReturn` (0, Just "stone")
            -- the tick settles both, and each arena shows its own edit
            tickUntil gameplayVm (elem "settled" <$> outLinesSTM world)
            printed ← outLines world
            printed `shouldContain` ["r1\tsuccess\ttrue\t1", "r2\tsuccess\ttrue\t1"]
            observed "x" `shouldReturn` (1, Nothing)
            observed "y" `shouldReturn` (1, Nothing)

  it "cancels a staged removal when the owner's request epoch changes, and commits nothing" $ do
    gate ← newGate
    (probe, heldInSlot) ← removalProbeIn gate
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource remover)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          awaitReached gate
          -- the owner stands at the commit (the publication decision) of the staged removal, which holds the session's
          -- mutating transaction: its writes are done and its credits are reserved; the owner's requests move to a new epoch
          heldInSlot `shouldReturn` True
          -- (the epoch change is the owner's own control, applied when it looks at its controls: no update is woken for it)
          void (advanceRequestEpoch (scheduledEndpoint (fvOwner fvm)))
          openGate gate
          observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "soil")
          -- the transaction was aborted with no publication: the slot and its credits are returned
          bounded (atomically (backedAtRestSTM (rgService rig) >>= check))

racesSpec ∷ Spec
racesSpec = describe "Terrain races" $ do
  it "commits nothing when the removal's instance ends while its transaction holds the slot, and returns the slot and its credits" $ do
    gate ← newGate
    (held, heldInSlot) ← removalProbeIn gate
    committed ← newIORef ([] ∷ [Revision])
    let probe = Probe $ \point → do
          case point of
            PointCommitted _ revision → modifyIORef' committed (revision :)
            _ → pure ()
          probePoint held point
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource remover)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          spawned ← admitOnly world fvm "modules-test" mainPath
          pumpUntilReached world gate
          -- the removal's transaction holds the slot at its decision; its instance ends there
          heldInSlot `shouldReturn` True
          stopSpawned spawned
          -- the instance's end reaches the service: its removal is cancelled (its command slot freed) while the
          -- decision is still held
          waitUntil ((== 0) <$> limitHeld (rgService rig) "command slots")
          openGate gate
          -- the attachment went with its instance, and nothing advanced the host's arena past its opening revision: the decision
          -- found the removal's request gone and committed nothing
          waitUntil ((== 1) <$> limitHeld (rgService rig) "leases")
          bounded (atomically (backedAtRestSTM (rgService rig) >>= check))
          readIORef committed >>= (`shouldSatisfy` all (== Revision 0))
          observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "soil")

  it "edits and reads from a Lua client while the host asks the arena's status, grows its allowance and retries it, on the same arena" $
    withRig $ \rig → do
      let service = rgService rig
          mib = 1024 * 1024 ∷ Integer
      -- the host creates the arena (the creator's authority is what grows and retries it); the Lua client attaches
      lease ← hostLease <$> openHost rig "shared" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource sharedEditor)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "attached"
          -- the host's storage operations, on the arena the Lua client is editing and reading
          Right status ← arenaStatus service lease
          statusStorage status `shouldBe` StorageReady
          Right growing ← growArena service lease (128 * mib)
          grown ← await service growing
          fmap grownAllowance grown `shouldBe` Right (fromInteger (128 * mib))
          Right retrying ← retryArena service lease
          retried ← await service retrying
          fmap retriedRemaining retried `shouldBe` Right []
          untilPrinted world "done"
          printed ← outLines world
          printed `shouldContain` [line | i ← ["0", "1", "2"], line ← ["removed\t" <> i <> "\tsuccess\ttrue", "cell\t" <> i <> "\ttrue"]]
          Right final ← arenaStatus service lease
          (statusStorage final, statusReservedBytes final, statusContentRevision final) `shouldBe` (StorageReady, fromInteger (128 * mib), Revision 3)
          bounded (atomically (backedAtRestSTM service >>= check))

  it "holds a late removal's tick while the presentation VM keeps reading, changes nothing before the position, and releases the tick when it commits" $ do
    gate ← newGate
    probe ← removalProbe gate
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "g" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource logical)]) $ \world control runtime →
        withFvm world runtime (gameplayOver rig) $ \logicalVm →
          withFvm world runtime (presentationOver rig) $ \shown → (`finally` openGate gate) $ do
            _ ← spawn world logicalVm "modules-test" mainPath
            _ ← spawn world shown "modules-test" mainPath
            -- tick 1: the attachment settles at its position, and the update issues the removal (due tick 2)
            tickBy control logicalVm 1
            untilPrinted world "removal issued at\t1"
            -- the presentation instance finds the arena and reads soil at revision 0: the removal is only staged
            untilPrinted world "observed\tfalse\t0"
            -- tick 2 is granted, and the owner stands at the removal's commit: the tick must not begin
            grantTick logicalVm
            awaitReached gate
            tickTwos ← length . filter (== "gameplay tick\t2") <$> outLines world
            tickTwos `shouldBe` 0
            -- the presentation VM carries on meanwhile: no Lua callback waits for the held request, so its updates keep running
            beats ← length . filter (== "heartbeat") <$> outLines world
            stepUntil world ((>= beats + 3) . length . filter (== "heartbeat") <$> outLinesSTM world)
            outLines world >>= \printed → printed `shouldNotContain` ["gameplay tick\t2"]
            -- the commit goes through: the tick begins, the removal settles at it, and the arena shows the edit
            openGate gate
            awaitTickDone control logicalVm
            untilPrinted world "removal settled at\t2\tsuccess\ttrue\t1"
            untilPrinted world "observed\ttrue\t1"
            printed ← outLines world
            -- the edit was never visible before the removal's commit, and never undone after
            let observed = [line | line ← printed, "observed" `Text.isPrefixOf` line]
            observed `shouldSatisfy` (\seen → "observed\ttrue\t1" `elem` seen && all (`elem` ["observed\tfalse\t0", "observed\ttrue\t1"]) seen)
            reverse (dropWhile (== "observed\ttrue\t1") (reverse observed)) `shouldSatisfy` all (== "observed\tfalse\t0")

  it "leaves no edit when the script's cancel wins before the commit, and answers already_settled when the commit won" $ do
    gate ← newGate
    (probe, heldInSlot) ← removalProbeIn gate
    withRigProbe defaultConfigForRaces probe $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource cancelling)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          -- the removal is staged and the owner holds it at the commit, inside its transaction (slot granted, writes
          -- done, credits reserved); the script's cancel is next
          awaitReached gate
          heldInSlot `shouldReturn` True
          untilPrinted world "cancel\tcancelled"
          openGate gate
          untilPrinted world "done"
          printed ← outLines world
          -- the cancel won: nothing was edited, and the cell is as it was; the slot and its credits are returned
          printed `shouldContain` ["take\tcancelled", "cell\tfalse\t0"]
          bounded (atomically (backedAtRestSTM (rgService rig) >>= check))
    -- and with the owner not held, the commit wins the race
    disarmGate gate
    withRigProbe defaultConfigForRaces noProbeForRaces $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource committing)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "done"
          printed ← outLines world
          printed `shouldContain` ["cancel after commit\talready_settled", "take\ttrue"]

-- | The window between a script's cancel winning in the host and the service being told: the service's commit is attempted there, and
-- the request's eligibility alone decides it. The owner is held at the commit and the cancelling thread at the telling; the owner is
-- let go first, and its commit must find the request already settled and make no edit.
arbitration ∷ Spec
arbitration = describe "Terrain arbitration" $
  it "refuses a commit attempted after the host settled the request as cancelled and before the service was told" $ do
    commitGate ← newGate
    tellGate ← newGate
    probe ← removalProbe commitGate
    withRigHooks defaultConfigForRaces probe noTerrainHooks {hookCancelling = holdAt tellGate} $ \rig → do
      _ ← openHost rig "main" yardGround
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource cancelling)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` (openGate commitGate >> openGate tellGate)) $ do
          _ ← spawn world fvm "modules-test" mainPath
          untilPrinted world "issued"
          awaitReached commitGate
          -- the script's next update cancels: the host settles it, and the cancelling thread stops before telling the service. One
          -- step wakes exactly that update, whenever its registration appears (the update that printed "issued" may still be ending)
          stepOnce world
          awaitReached tellGate
          -- the owner attempts the commit now: the request is settled in the host, so it is not eligible and nothing is committed
          openGate commitGate
          -- the owner was held inside the removal's transaction, at its decision: that transaction has ended only once the decision is
          -- made. The service still has the request, which nobody has told it is cancelled, and the cell is as it was
          bounded (atomically (backedAtRestSTM (rgService rig) >>= check))
          (any (not . censusSettled) . censusRequests <$> atomically (inspectCensusSTM (rgService rig))) `shouldReturn` True
          observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "soil")
          -- the telling goes on and the script reads the cell: no edit was made
          openGate tellGate
          untilPrinted world "done"
          outLines world >>= \printed → printed `shouldContain` ["cell\tfalse\t0"]
