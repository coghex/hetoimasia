{-# LANGUAGE OverloadedStrings #-}

-- | A model test of the terrain lifecycle: one bounded random sequence of two VMs' operations (both roles) on small service limits, with the
-- service's use checked after every operation against what the live handles account for.
--
-- A host opens the arena. The two VMs are a presentation VM and a gameplay VM (logical time), and the instance of each attaches to it.
-- Each instance is a scripted one: it runs the commands the example queues for it (start a read, take the oldest, cancel it, release its
-- attachment, attach again, idle), and says each one's outcome, so the example knows which handles are live. Between commands the example
-- also changes an owner's epoch, and ends and replaces the gameplay instance. Nothing sleeps: the clocks and ticks are driven, and every
-- wait is for a line the instances print or for what the service holds.
--
-- After every operation, once the service is quiescent:
--
-- * the service holds no more requests and command slots than the reads the live handles can still take (nothing is charged for work that
--   has ended and been taken or discarded), one lease for each live attachment beside the host's own, and the live instances' clients
--   beside the host's; and
-- * when every handle has been taken or discarded, released and ended, the service holds what the host alone holds: its client, its lease
--   and its arena, and nothing once it closes the arena.
module Test.LuaEngine.Terrain.Model (spec) where

import Control.Concurrent.STM (atomically)
import Control.Exception (onException)
import Control.Monad (forM_, unless, void, when)
import Data.Bits (shiftR, (.&.))
import Data.List (find)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import qualified Data.Text as Text
import Data.Text (Text)
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Hetoimasia.Scripting.Lua.Provider (advanceRequestEpoch)
import Hetoimasia.Scripting.Lua.Scheduled (AccountingWait (AccountingComplete), awaitScheduledAccounting, scheduledEndpoint)
import Hetoimasia.LuaEngine.Profile (CountLimit (RequestsPerInstance, RequestsPerVm))
import Hetoimasia.Terrain.Runtime (Config (..), censusRequests, defaultConfig, inspectCensusSTM)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Support

-- | A scripted instance: it runs the commands queued for its label.
scripted ∷ Text → Script
scripted label =
  script
    { scPrelude = terrainPrelude <> ["local ME = '" <> label <> "'"]
    , scInit = ["self.reqs = {}"]
    , scUpdate =
        [ "local function ack(n, what) print('ack', n, what) end"
        , "if self.attaching then"
        , "  local t = settle(api, self.attaching)"
        , "  if t then"
        , "    self.attaching = nil"
        , "    if t.status == 'success' then self.arena = t.value end"
        , "    print('attached', ME, t.status)"
        , "  end"
        , "end"
        , "local c = TEST_CMD(ME)"
        , "while c ~= 'none' do"
        , "  local n, cmd = c:match('^(%d+) (.*)$')"
        , "  if cmd == 'attach' then self.attaching = api.terrain.attach('m') ack(n, 'attach')"
        , "  elseif cmd == 'read' then"
        , "    if self.arena then"
        , "      local r, e = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0})"
        , "      if r then self.reqs[#self.reqs + 1] = r ack(n, 'read ok') else ack(n, 'read ' .. e.code) end"
        , "    else ack(n, 'read noarena') end"
        , "  elseif cmd == 'take' then"
        , "    local r = self.reqs[1]"
        , "    if r and api.request.ready(r) then"
        , "      local t = api.request.take(r)"
        , "      table.remove(self.reqs, 1)"
        , "      ack(n, 'take ' .. t.status)"
        , "    else ack(n, r and 'take pending' or 'take none') end"
        , "  elseif cmd == 'cancel' then"
        , "    local r = self.reqs[1]"
        , "    if r then ack(n, 'cancel ' .. tostring(api.request.cancel(r))) else ack(n, 'cancel none') end"
        , "  elseif cmd == 'readtake' then"
        , "    -- started, seen complete and taken within one invocation, before the owner's next boundary can account its work"
        , "    local r, e = api.terrain.cell(self.arena, {x = 0, y = 0, z = 0})"
        , "    if r then TEST_AWAIT_SETTLED() ack(n, 'readtake ' .. api.request.take(r).status) else ack(n, 'readtake ' .. e.code) end"
        , "  elseif cmd == 'forget' then self.reqs = {} ack(n, 'forget')"
        , "  elseif cmd == 'release' then"
        , "    if self.arena then ack(n, 'release ' .. tostring(api.terrain.release(self.arena))) self.arena = nil else ack(n, 'release none') end"
        , "  else ack(n, 'idle') end"
        , "  c = TEST_CMD(ME)"
        , "end"
        ]
    }

-- | What the model knows of one VM: whether its instance holds the arena handle, and how many reads it started and has not taken.
data Side = Side {sdHandle ∷ IORef Bool, sdReads ∷ IORef Int}

-- | A deterministic stream of numbers from a seed.
next ∷ Int → Int
next x = (x * 1103515245 + 12345) .&. 0x7fffffff

spec ∷ Spec
spec = describe "Terrain lifecycle model" $
  it "keeps the service's use equal to what the live handles account for, over a bounded random sequence of two VMs' operations (seed 1)" $
    withRigConfig defaultConfig {configMaxClients = 8, configMaxLeases = 6, configMaxArenas = 2} $ \rig → do
      host ← openHost rig "m" yardGround
      let service = rgService rig
          holds name = limitHeld service name
      -- what the host holds is accounted apart from what the instances do
      hostHolds ← mapM holds ["clients", "leases", "arenas", "command slots"]
      hostHolds `shouldBe` [1, 1, 1, 0]
      withWorld (counts [(RequestsPerInstance, 3), (RequestsPerVm, 5)]) (Layout [("lua/p.lua", scriptSource (scripted "p")), ("lua/g.lua", scriptSource (scripted "g"))]) $ \world control runtime →
        withFvm world runtime (presentationOver rig) $ \pv →
          withFvm world runtime (gameplayOver rig) $ \gv → do
            serial ← newIORef (0 ∷ Int)
            -- the operations that had their effect, by name
            done ← newIORef (Map.empty ∷ Map.Map Text Int)
            p ← Side <$> newIORef False <*> newIORef 0
            g ← Side <$> newIORef False <*> newIORef 0
            pSpawn ← spawn world pv "modules-test" "lua/p.lua"
            gSpawnRef ← spawn world gv "modules-test" "lua/g.lua" >>= newIORef
            -- the clients of the live instances: each has its own, and one more it attaches as
            instanceClients ← newIORef (2 ∷ Integer)
            let -- one gameplay tick, then one presentation step, until the condition holds: both VMs move, one update at a time
                advance = tickAndStepUntil gv world
                sideOf label = if label == "p" then p else g
                did what = modifyIORef' done (Map.insertWith (+) what 1)
                -- Queue a command for a label, and wait for the instance's answer to it. For p, also for p's owner to account for the
                -- update that answered: the step pump wakes p and goes on, the ack is printed inside p's update, and what the update ended
                -- (a read started and taken in it, 'readtake') is accounted at the boundary after p's turn, by the providers' polling and
                -- the credit release there. The owner's accounting acknowledgement is written as the last step of a boundary that begins
                -- after the wait does, so it follows the answering update's boundary whether that update is still running or not; it wakes
                -- p's owner for a boundary only, never for another update.
                command label text = do
                  modifyIORef' serial (+ 1)
                  n ← readIORef serial
                  sendCommand rig label (Text.pack (show n) <> " " <> text)
                  let wanted = "ack\t" <> Text.pack (show n) <> "\t"
                  advance (any (Text.isPrefixOf wanted) <$> outLinesSTM world)
                  when (label == "p") (bounded (awaitScheduledAccounting control (fvOwner pv)) >>= (`shouldBe` AccountingComplete))
                  printed ← outLines world
                  pure (maybe "" (Text.drop (Text.length wanted)) (find (Text.isPrefixOf wanted) printed))
                -- What the service holds now, beside what the live handles account for.
                reading = do
                  quiet ← atomically (quiescentSTM service)
                  requests ← toInteger . length . censusRequests <$> atomically (inspectCensusSTM service)
                  held ← mapM holds ["command slots", "leases", "clients", "arenas"]
                  reads' ← toInteger <$> ((+) <$> readIORef (sdReads p) <*> readIORef (sdReads g))
                  handles ← toInteger . length . filter id <$> mapM (readIORef . sdHandle) [p, g]
                  clients ← readIORef instanceClients
                  pure (quiet, (requests, held), (reads', [reads', 1 + handles, 1 + clients, 1]))
                accounted (quiet, (requests, held), (reads', allowed)) =
                  quiet && requests <= reads' && take 1 held <= take 1 allowed && drop 1 held == drop 1 allowed
                -- The service comes to hold what the live handles account for, and nothing more: the gameplay VM is ticked until it does.
                settled ∷ Text → IO ()
                settled what =
                  let loop = reading >>= \now → unless (accounted now) (tickBy control gv 1 >> loop)
                   in bounded loop `onException` (reading >>= \now → putStrLn (Text.unpack what <> ": the service and the live handles disagree: " <> show now))
                attach label = do
                  earlier ← attachments label
                  command label "attach" `shouldReturn` "attach"
                  advance ((> earlier) . length . filter (== "attached\t" <> label <> "\tsuccess") <$> outLinesSTM world)
                  writeIORef (sdHandle (sideOf label)) True
                attachments label = length . filter (== "attached\t" <> label <> "\tsuccess") <$> outLines world
                startRead label = do
                  outcome ← command label "read"
                  when (outcome == "read ok") (modifyIORef' (sdReads (sideOf label)) (+ 1) >> did "read")
                -- Take the oldest read of a side, if it is ready, and say whether there was one.
                takeOne label = do
                  outcome ← command label "take"
                  when ("take " `Text.isPrefixOf` outcome && outcome `notElem` ["take pending", "take none"]) $ do
                    modifyIORef' (sdReads (sideOf label)) (subtract 1)
                    did "take"
                  pure (outcome /= "take none")
                drain label = bounded (let loop = takeOne label >>= \some → when some loop in loop)
                -- End an instance, and give up the control's receipt, which holds one of the owner's few places for controls. The facade
                -- forgets an ended instance (the session does so in the host), and its clients go with it.
                end fvm spawned = do
                  receipt ←
                    Instance.requestInstanceControl (scheduledEndpoint (fvOwner fvm)) (spInstance spawned) Instance.InstanceStop >>= \case
                      Instance.InstanceControlAccepted receipt → pure receipt
                      refused → fail ("the stop was refused: " <> show refused)
                  advance ((== Just Instance.Stopped) <$> phaseOfSTM spawned)
                  Instance.forgetInstanceControl receipt
                  forgetInstance (fvFacade fvm) (spId spawned)
                -- One operation on a side.
                operation ∷ Text → Int → IO ()
                operation label choice = do
                  let side = sideOf label
                  started ← readIORef (sdReads side)
                  handle ← readIORef (sdHandle side)
                  case choice of
                    0 | handle && started < 3 → startRead label
                    1 | started > 0 → void (takeOne label)
                    2 | handle → do
                      -- a cancel needs a read to cancel: start one when there is none
                      when (started == 0) (startRead label)
                      now ← readIORef (sdReads side)
                      when (now > 0) (void (command label "cancel") >> did "cancel")
                    4 → do
                      void (advanceRequestEpoch (scheduledEndpoint (fvOwner (if label == "p" then pv else gv))))
                      void (command label "forget")
                      writeIORef (sdReads side) 0
                      did "epoch"
                    5 | handle && label == "p" → do
                      -- only when nothing else is pending anywhere: the wait is for every request the service holds to be settled
                      others ← (+) <$> readIORef (sdReads p) <*> readIORef (sdReads g)
                      when (others == 0) ((command label "readtake" `shouldReturn` "readtake success") >> did "read and take at once")
                    6 | label == "g" && handle → do
                      -- the gameplay instance ends and is replaced: everything it held goes with it, and the new instance attaches again
                      old ← readIORef gSpawnRef
                      end gv old
                      writeIORef (sdHandle g) False
                      writeIORef (sdReads g) 0
                      -- the gameplay instance's two clients (its own and the one it attached as) went with it, and only those
                      modifyIORef' instanceClients (subtract 2)
                      settled "g after its instance ended"
                      spawn world gv "modules-test" "lua/g.lua" >>= writeIORef gSpawnRef
                      attach "g"
                      modifyIORef' instanceClients (+ 2)
                      did "replace the instance"
                    7 | handle && started < 3 → do
                      -- the attachment is released, its lease with it, and the instance attaches again
                      _ ← command label "release"
                      writeIORef (sdHandle side) False
                      settled (label <> " after its release")
                      attach label
                      did "release and attach again"
                    _ → void (command label "idle")
                  settled (label <> " op " <> Text.pack (show choice))
            attach "p"
            attach "g"
            writeIORef instanceClients 4
            settled "both attached"
            -- a bounded random sequence of operations over both VMs
            -- (the first eight operations cover every kind once; the rest are drawn)
            seed ← newIORef 1
            forM_ [0 .. 31 ∷ Int] $ \step → do
              modifyIORef' seed next
              a ← readIORef seed
              modifyIORef' seed next
              b ← readIORef seed
              let kind = if step < 8 then (step + 1) `mod` 8 else (b `shiftR` 8) `mod` 8
                  label
                    | kind == 5 = "p"
                    | kind == 6 = "g"
                    | (a `shiftR` 8) `mod` 2 == 0 = "p"
                    | otherwise = "g"
              operation label kind
            -- each VM can always make progress: with every outstanding read taken, it starts and takes a fresh one
            forM_ (["p", "g"] ∷ [Text]) drain
            settled "every read taken"
            forM_ (["g", "p"] ∷ [Text]) $ \label → do
              startRead label
              readIORef (sdReads (sideOf label)) `shouldReturn` 1
              drain label
              settled (label <> " after a fresh read")
            -- the sequence reached every operation
            reached ← Map.keys <$> readIORef done
            reached `shouldMatchList` ["cancel", "epoch", "read", "read and take at once", "release and attach again", "replace the instance", "take"]
            -- every handle taken or discarded and released: the host's holdings and the instances' clients are what is left
            forM_ (["g", "p"] ∷ [Text]) $ \label → do
              void (command label "release")
              writeIORef (sdHandle (sideOf label)) False
            settled "both released"
            gSpawn ← readIORef gSpawnRef
            end pv pSpawn
            end gv gSpawn
            writeIORef instanceClients 0
            settled "both instances ended"
            mapM holds ["clients", "leases", "arenas", "command slots"] `shouldReturn` hostHolds
            closeHost rig host
            waitUntil ((== 0) <$> holds "arenas")
            holds "leases" `shouldReturn` 0
