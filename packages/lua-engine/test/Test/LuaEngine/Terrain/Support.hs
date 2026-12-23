{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the terrain examples share: the real terrain service (TRA-4) in its own worker group, the real adapter over it, and
-- real Lua instances of real supervised owners (the facade's world) that call @api.terrain@.
--
-- The ground is a Haskell function's. A host, a native client of the same service, opens the arena over it and keeps the creator
-- lease ('openHost'); an instance takes its own attachment, either by the name the host opened it under or through the arena the
-- host published to its content root ('publishTo').
--
-- The service, the adapter, the facade, the owners and the Lua are real. What an example injects is only a /window/: the
-- owner's probe, which holds the terrain owner at a named point so that an example decides which side of a race wins by what it
-- does and never by how long it waits; and the adapter's hooks. No example sleeps.
module Test.LuaEngine.Terrain.Support
  ( Rig (..)
  , withRig
  , withRigConfig
  , refusesComposition
  , sendCommand
  , withRigProbe
  , withRigHooks
  , withRigPort
  , holdAt
  , defaultConfigForRaces
  , noProbeForRaces
  , presentationOver
  , presentationOverSession
  , gameplayOver
  , published
  , Ground (..)
  , groundName
  , yardGround
  , cellGround
  , maskShape
  , Host (..)
  , openHost
  , openHostAs
  , openWith
  , accepting
  , openAccepting
  , exactCell
  , exactText
  , exactPrelude
  , widestGround
  , widestNames
  , widestCell
  , publishTo
  , closeHost
  , retryHost
  , terrainPrelude
  , attachNamed
  , attachHost
  , Step (..)
  , stepsScript
  , tightRigConfig
  , signalRig
  , Case (..)
  , Verdict (..)
  , caseLua
  , checkCases
  , limitHeld
  , observeCell
  , arenaName
  , untilPrinted
  , untilPrintedBy
  , Gate
  , newGate
  , gatedProbe
  , removalProbe
  , removalProbeIn
  , awaitReached
  , pumpUntilReached
  , waitUntil
  , quiescentSTM
  , quiescent
  , openGate
  , armGate
  , disarmGate
  ) where

import Control.Concurrent (ThreadId, myThreadId, yield)
import Control.Concurrent.MVar (MVar, newEmptyMVar, takeMVar, tryPutMVar)
import qualified Data.ByteString.Char8 as BC
import Data.ByteString (ByteString)
import Hetoimasia.Foundation.Worker (WorkerGroup)
import Hetoimasia.Terrain.Runtime.Storage (StorageConfig, filesystemOf, minHeadroomBytes, mkStorageConfig)
import Hetoimasia.Terrain.Runtime.Store (StoreSpec (..), defaultStoreSpec, minAllowanceBytes)
import System.IO.Temp (withSystemTempDirectory)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Control.DeepSeq (NFData)
import Control.Concurrent.STM (STM, TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, retry, writeTVar)
import Control.Exception (onException)
import Control.Monad (void, when)
import Data.List (find, genericLength, groupBy)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text (encodeUtf8)
import Data.Unique (Unique, hashUnique, newUnique)
import GHC.Generics (Generic)
import Hetoimasia.Content.Identity (rootKey)
import Hetoimasia.Foundation.Log (LogEntry (entryMessage), Logger, callbackSink, defaultLogFilter, mkLogger)
import Hetoimasia.Foundation.Worker (withWorkerGroup)
import Hetoimasia.LuaEngine.Facade (TerrainInjection, terrainPickType)
import Hetoimasia.LuaEngine.Profile (fixedM1Profile)
import Hetoimasia.Scripting.Lua.Registration (Binding, asynchronousNativeRequestIn)
import qualified Data.Map.Strict as Map
import Hetoimasia.Scripting.Lua.Value (Schema (SCapability, SInteger, SText), Value (VInteger, VText))
import Hetoimasia.LuaEngine.Terrain
import Hetoimasia.Terrain.Cell (Cell (..), CornerContents, CornerFill (..), columnX, columnY, contentsCorners, materialIdString, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisValue, tileCoord)
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..), maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency (Bank (StagingBank), LimitsSpec (..), Revision (..), limitBytes, mkLimits, modelJobs, RequestId)
import Data.Maybe (fromMaybe, listToMaybe)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Shape (Corner (..))
import Test.Hspec (Expectation, expectationFailure, shouldBe, shouldThrow)
import Hetoimasia.Scripting.Lua.Instance (InstanceFailure (failureMessage))
import qualified Hetoimasia.Scripting.Lua.Instance as Instance
import Test.LuaEngine.Facade.Support (Script (..), Spawned, VmShape (..), World, errLines, gameplayShape, outLines, outLinesSTM, phaseOf, presentationShape, script, settledFailure, stepUntil)
import Test.Support.Bounded (bounded)

-- | The real service and the adapter over it.
data Rig = Rig
  { rgService ∷ !Service
  , rgFacade ∷ !TerrainFacade
  , rgSession ∷ !Unique
  , rgPicks ∷ !TerrainPicks
  , rgTrace ∷ !(TVar [Text])
  -- ^ What the fixtures saw, newest first: a script reaching @TEST_WAIT@ and leaving it, for an example that says where a VM stopped.
  , rgCommands ∷ !(TVar (Map.Map Text [Text]))
  -- ^ The commands an example has queued for a scripted instance, by the instance's label: @TEST_CMD(label)@ answers the next, or @none@.
  , rgSignals ∷ !(TVar (Set.Set Text))
  -- ^ The names an example has signalled: @TEST_WAIT(name)@ returns once its name is among them.
  , rgOwnerThread ∷ !(IORef (Maybe ThreadId))
  -- ^ The terrain owner's thread, noted as it starts ('notingOwner'), for the report of a wait that expired.
  }

-- | A logger that keeps nothing, but notes the terrain owner's thread: a sink runs on the thread that logs, and the first thing
-- the owner does, before it looks for work, is to log that it started.
notingOwner ∷ IORef (Maybe ThreadId) → Logger
notingOwner thread =
  mkLogger defaultLogFilter . callbackSink $ \entry →
    when (entryMessage entry == "terrain owner started") (myThreadId >>= writeIORef thread . Just)

-- | The smallest allowance an arena may have (64 MiB), unless the configuration names its own: routine
-- suites never reserve the 1 GiB default.
smallestAllowance ∷ Config → Config
smallestAllowance config
  | configStore config == defaultStoreSpec = config {configStore = defaultStoreSpec {specAllowanceBytes = toInteger minAllowanceBytes}}
  | otherwise = config

-- | A rig over the default service configuration and no probe.
withRig ∷ (Rig → IO a) → IO a
withRig = withRigProbe defaultConfig noProbe

withRigConfig ∷ Config → (Rig → IO a) → IO a
withRigConfig config = withRigProbe config noProbe

-- | A service configured like this is refused at composition, naming the limit that is over what Lua is promised, and no VM or request exists.
refusesComposition ∷ Config → Text → Expectation
refusesComposition config limit =
  withRigConfig config (\_ → pure ())
    `shouldThrow` \(TerrainCompositionRefused why) → limit `Text.isInfixOf` why

withRigProbe ∷ Config → Probe → (Rig → IO a) → IO a
withRigProbe config probe = withRigHooks config probe noTerrainHooks

-- | A rig whose adapter tells these hooks of the windows a race is decided in.
withRigHooks ∷ Config → Probe → TerrainHooks → (Rig → IO a) → IO a
withRigHooks config probe terrainHooks = withRigPort config probe terrainHooks storagePort

-- | A rig whose storage port this makes from the worker group, the qualified storage configuration and the directory: the production
-- port, or one with a test seam ("Hetoimasia.Terrain.Runtime.Testing").
withRigPort ∷ Config → Probe → TerrainHooks → (WorkerGroup → StorageConfig → ByteString → StoragePort) → (Rig → IO a) → IO a
withRigPort config probe terrainHooks port body =
  -- The arenas' private files are real reserved files in a temporary directory, through the production
  -- adapter; the directory's filesystem is named the way the backend reads it and qualified for this run
  -- (the production list is not widened), and an arena reserves the smallest allowance unless the
  -- configuration names its own.
  withSystemTempDirectory "hetoimasia-lua-terrain" $ \dir → do
    let directory = BC.pack dir
    name ← filesystemOf directory >>= either (\f → fail ("cannot name the test filesystem: " <> show f)) pure
    storage ← either (\e → fail (show e)) pure (mkStorageConfig [name] minHeadroomBytes)
    ownerThread ← newIORef Nothing
    withWorkerGroup $ \group →
     withTerrainService (smallestAllowance config) (Ports alwaysAdmitting (standaloneSupervisor group) (notingOwner ownerThread) probe (port group storage directory)) $ \service → do
      facade ← newTerrainFacade fixedM1Profile service
      session ← newUnique
      signals ← newTVarIO Set.empty
      trace ← newTVarIO []
      commands ← newTVarIO Map.empty
      body
        Rig
          { rgService = service
          , rgFacade = facade {tfHooks = terrainHooks, tfExtraBindings = [pickFixture, waitFixture signals trace, awaitSettledFixture service, commandFixture commands]}
          , rgSession = session
          , rgPicks = tfPicks facade
          , rgSignals = signals
          , rgTrace = trace
          , rgCommands = commands
          , rgOwnerThread = ownerThread
          }

presentationOver, gameplayOver ∷ Rig → VmShape
presentationOver = shapeOver presentationShape
gameplayOver = shapeOver gameplayShape

shapeOver ∷ VmShape → Rig → VmShape
shapeOver shape rig =
  shape
    { shTerrain = Just (terrainInjection (rgFacade rig), rgSession rig)
    , shInitialChunks = pickChunk
    , shBeside = [("the terrain owner", rgOwnerThread rig)]
    }

-- | The same VM of another session over the same service: its names are its own.
presentationOverSession ∷ Rig → Unique → VmShape
presentationOverSession rig session = (presentationOver rig) {shTerrain = Just (terrainInjection (rgFacade rig), session)}

-- | How a fixture hands a script a pick authority the host issued: @TEST_PICK(key)@. It is a host-created fixture of the seam
-- and nothing Lua can construct: a real script has no such function.
pickChunk ∷ [Text]
pickChunk = ["TEST_PICK = hetoimasia_engine.terrain_test_pick", "TEST_WAIT = hetoimasia_engine.terrain_test_wait", "TEST_AWAIT_SETTLED = hetoimasia_engine.terrain_test_await_settled", "TEST_CMD = hetoimasia_engine.terrain_test_cmd"]

pickFixture ∷ Binding
pickFixture =
  asynchronousNativeRequestIn "terrain_test_pick" [SInteger] [SCapability terrainPickType] $ \_ values → case values of
    [VInteger key] → pure [pickValue (fromIntegral key)]
    _ → pure []

-- | How a fixture holds a script until the example says so: @TEST_WAIT(name)@ returns once the example has signalled that name
-- ('signalRig'). It runs on the script's own thread and waits on the rig's own state and nothing else; a real script has no such function.
waitFixture ∷ TVar (Set.Set Text) → TVar [Text] → Binding
waitFixture signals trace =
  asynchronousNativeRequestIn "terrain_test_wait" [SText] [] $ \_ values → case values of
    [VText name] → do
      atomically (modifyTVar' trace ("entered " <> name :))
      bounded (atomically (readTVar signals >>= \seen → if Set.member name seen then pure () else retry))
      atomically (modifyTVar' trace ("released " <> name :))
      pure []
    _ → pure []

-- | How a fixture holds a script until the service has settled every request it holds (and holds one): @TEST_AWAIT_SETTLED()@ returns
-- then. The host's record of a request the service settles is settled in the same transaction, so a script may take it at once, within
-- the invocation it was started in, before the owner's next boundary can account its work. It runs on the script's own thread, waits on
-- the service's own state and nothing else, and a real script has no such function.
awaitSettledFixture ∷ Service → Binding
awaitSettledFixture service =
  asynchronousNativeRequestIn "terrain_test_await_settled" [] [] $ \_ _ →
    [] <$ bounded (atomically (inspectCensusSTM service >>= \census → let requests = censusRequests census in if not (null requests) && all censusSettled requests then pure () else retry))

-- | How a fixture hands a scripted instance the next command an example queued for it: @TEST_CMD(label)@ answers it, or the text @none@. It
-- never waits, and a real script has no such function.
commandFixture ∷ TVar (Map.Map Text [Text]) → Binding
commandFixture commands =
  asynchronousNativeRequestIn "terrain_test_cmd" [SText] [SText] $ \_ values → case values of
    [VText label] →
      atomically $
        readTVar commands >>= \queued → case Map.findWithDefault [] label queued of
          next : rest → [VText next] <$ writeTVar commands (Map.insert label rest queued)
          [] → pure [VText "none"]
    _ → pure [VText "none"]

-- | Queue a command for the scripted instance of this label.
sendCommand ∷ Rig → Text → Text → IO ()
sendCommand rig label command = atomically (modifyTVar' (rgCommands rig) (Map.insertWith (\new old → old <> new) label [command]))

-- | Say that this name's moment has come: the scripts waiting on it go on.
signalRig ∷ Rig → Text → IO ()
signalRig rig name = atomically (modifyTVar' (rgSignals rig) (Set.insert name))

-- Ground --------------------------------------------------------------------------------------------------

-- | The materials of the ground the examples share.
data Ground = Soil | Stone
  deriving stock (Bounded, Enum, Eq, Generic, Show)
  deriving anyclass (NFData)

groundName ∷ Ground → String
groundName = \case
  Soil → "soil"
  Stone → "stone"

-- | The yard: stone below level -3, four soil levels from -3 to 1, and open air from 1.
yardGround ∷ GeneratorSpec Ground
yardGround = cellGround groundName Stone (-3, 1) (\_ _ → 1) (\_ _ _ → Just (Soil, FullBlock))

-- | Ground stated cell by cell: the materials' names, the material below the lowest level, the lowest and the highest level (the
-- highest is exclusive), each column's sky level, and what each cell between the two levels holds (nothing is air). The air under a
-- column's sky level is covered: what is known of it comes from loading and discovery, as the air above it does not.
cellGround ∷ Eq m ⇒ (m → String) → m → (Integer, Integer) → (Integer → Integer → Integer) → (Integer → Integer → Integer → Maybe (m, GeneratedShape)) → GeneratorSpec m
cellGround named below (lowest, highest) sky cell =
  GeneratorSpec
    { genMaterialName = named
    , genBelow = BelowBlock below
    , genLowest = lowest
    , genHighest = highest
    , genSkyLevel = \column → sky (toInteger (axisValue (columnX column))) (toInteger (axisValue (columnY column)))
    , genChunk = \region localX localY →
        let x = 16 * toInteger (regionX region) + toInteger localX
            y = 16 * toInteger (regionY region) + toInteger localY
            base = 32 * toInteger (regionZ region)
         in map stretch (groupBy (==) [at x y z | z ← [base .. base + 31]])
    }
  where
    at x y z
      | z < lowest = Just (below, FullBlock)
      | z >= highest = Nothing
      | otherwise = cell x y z
    stretch levels = case levels of
      Just (material, shape) : _ → SolidStretch (genericLength levels) material shape
      _ → AirStretch (genericLength levels)

-- | The shape of each corner mask from 1 to 15 (bits: north-west, north-east, south-east, south-west).
maskShape ∷ Int → GeneratedShape
maskShape mask = [PeakNW, PeakNE, RampN, PeakSE, SaddleNWSE, RampE, DipSW, PeakSW, RampW, SaddleNESW, DipSE, RampS, DipNE, DipNW, FullBlock] !! (mask - 1)

-- The host ------------------------------------------------------------------------------------------------

-- | The host's side of an arena: its client of the service, and the creator lease it keeps. The arena closes with that lease,
-- however much Lua is attached. The service holds a client and a lease for the host, beside what the instances hold.
data Host = Host
  { hostClient ∷ !Client
  , hostLease ∷ !ArenaLease
  }

-- | The host opens an arena over this ground, where an instance of @modules-test@ in the rig's session finds it by this name.
openHost ∷ (Bounded m, Enum m, NFData m) ⇒ Rig → Text → GeneratorSpec m → IO Host
openHost rig = openHostAs rig . arenaName rig "modules-test"

-- | 'openHost' under a service name of the host's own.
openHostAs ∷ (Bounded m, Enum m, NFData m) ⇒ Rig → Text → GeneratorSpec m → IO Host
openHostAs rig name ground = do
  client ← registerClient (rgService rig) >>= either (\refused → fail ("the host's client was refused: " <> show refused)) pure
  openWith rig client name ground

-- | Another arena of a client the host already has, under a service name of the host's own.
openWith ∷ (Bounded m, Enum m, NFData m) ⇒ Rig → Client → Text → GeneratorSpec m → IO Host
openWith rig client name ground = do
  let service = rgService rig
  opening ← openGeneratedArena service client name ground >>= either (\refused → fail ("the host's open was refused: " <> show refused)) pure
  lease ← await service opening >>= either (\settled → fail ("the host's open settled " <> show settled)) pure
  pure (Host client lease)

-- | A service that sets aside what arenas opened to accept exact corner contents take.
accepting ∷ Config → Config
accepting config = config {configFundExactCorners = True}

-- | 'openHostAs' for an arena opened to accept exact corner contents, by a service that funds them ('accepting').
openAccepting ∷ (Bounded m, Enum m, NFData m) ⇒ Rig → Text → GeneratorSpec m → IO Host
openAccepting rig name ground = do
  let service = rgService rig
  client ← registerClient service >>= either (\refused → fail ("the host's client was refused: " <> show refused)) pure
  opening ← openGeneratedArenaCorners service client name ground AcceptExactCorners defaultOpenOptions >>= either (\refused → fail ("the host's open was refused: " <> show refused)) pure
  lease ← await service opening >>= either (\settled → fail ("the host's open settled " <> show settled)) pure
  pure (Host client lease)

-- | The native cell of these raised corners.
exactCell ∷ [(Corner, String, CornerFill)] → Cell
exactCell corners = either (error . show) id (mkCornerCell [(corner, either (error . show) id (mkMaterialId material), fill) | (corner, material, fill) ← corners])

-- | Exact contents in the words the scripts print of a @corners@ table ('exactPrelude').
exactText ∷ CornerContents → Text
exactText contents = Text.intercalate "," [name corner <> "=" <> Text.pack (materialIdString material) <> ":" <> amount fill | (corner, material, fill) ← contentsCorners contents]
  where
    name = \case NorthWest → "nw"; NorthEast → "ne"; SouthEast → "se"; SouthWest → "sw"
    amount = \case FullCorner → "full"; PartialCorner code → Text.pack (show code)

-- | The Lua that says a cell's exact contents: @exact(c)@ is the words of the corners a cell, a run, a surface or a regional cell has (the
-- compact text of the last decoded), or nothing for a cell of one material. @API@ is the script's facade ('stepsScript').
exactPrelude ∷ [Text]
exactPrelude =
  [ "local function exact(c)"
  , "  local held = c.corners or (c.corner_data and API.terrain.decode_corners(c.corner_mask, c.corner_data))"
  , "  if not held then return nil end"
  , "  local out, mask, n = {}, 0, 0"
  , "  for i, name in ipairs({'nw', 'ne', 'se', 'sw'}) do"
  , "    local corner = held[name]"
  , "    if corner then out[#out + 1] = name .. '=' .. corner.material .. ':' .. corner.fill mask = mask + (1 << (i - 1)) end"
  , "  end"
  , "  for _ in pairs(held) do n = n + 1 end"
  , "  if c.material ~= nil or c.air or mask ~= c.corner_mask or n ~= #out then return 'malformed' end"
  , "  return table.concat(out, ',')"
  , "end"
  ]

-- | Four materials whose names have the greatest length.
data Widest = WidestA | WidestB | WidestC | WidestD
  deriving stock (Bounded, Enum, Eq, Generic)
  deriving anyclass (NFData)

widestName ∷ Widest → String
widestName material = replicate 63 'm' <> show (fromEnum material)

widestNames ∷ [Text]
widestNames = map (Text.pack . widestName) [minBound .. maxBound]

-- | The first of those materials from level 0 up to this one, under open air.
widestGround ∷ Integer → GeneratorSpec Widest
widestGround top = cellGround widestName WidestA (0, top) (\_ _ → top) (\_ _ _ → Just (WidestA, FullBlock))

-- | Exact contents of all four materials, the last corner filled like this.
widestCell ∷ CornerFill → Cell
widestCell fill = exactCell (zipWith3 (,,) [minBound .. maxBound] (map widestName [minBound .. maxBound]) [FullCorner, FullCorner, FullCorner, fill])

-- | The host publishes its arena to this content root: the injection a session is composed with.
publishTo ∷ Rig → Text → Host → IO TerrainInjection
publishTo rig root host = do
  key ← either (\refused → fail ("root key refused: " <> show refused)) pure (rootKey (Text.encodeUtf8 root))
  terrainInjectionWithArena (rgFacade rig) key (hostLease host) >>= either (\refused → fail ("the publication was refused: " <> show refused)) pure

-- | The host gives up its creator lease: the arena closes.
closeHost ∷ Rig → Host → IO ()
closeHost rig host = releaseLease (rgService rig) (hostLease host) >>= either (\refused → fail ("the host's release was refused: " <> show refused)) pure

-- | The host asks for the storage of its arena again: every condition that paused it clears.
retryHost ∷ Rig → Host → IO ()
retryHost rig host = do
  retrying ← retryArena (rgService rig) (hostLease host) >>= either (\refused → fail ("the host's retry was refused: " <> show refused)) pure
  settled ← await (rgService rig) retrying
  fmap retriedRemaining settled `shouldBe` Right []

-- | A VM of this shape composed with the injection of a published arena.
published ∷ Rig → TerrainInjection → VmShape → VmShape
published rig injection shape = shape {shTerrain = Just (injection, rgSession rig)}

-- | Lua every terrain example begins with: @settle(api, request)@, which answers the taken record of a request that is ready and
-- nothing otherwise.
terrainPrelude ∷ [Text]
terrainPrelude = ["local function settle(api, r) if r ~= nil and api.request.ready(r) then return api.request.take(r) end end"]

-- | The Lua expression that attaches to the arena of this name, and the one that attaches to the arena the host published.
attachNamed ∷ Text → Text
attachNamed name = "api.terrain.attach('" <> name <> "')"

attachHost ∷ Text
attachHost = "api.terrain.attach_host()"

-- Steps -----------------------------------------------------------------------------------------------------

-- | One step of a 'stepsScript': a label, the body of a Lua function of @(A, api)@ (the script's attachment, and the api) that
-- returns a request or nothing, and the body of a function of the settled value that returns the text to print after the status.
data Step = Step
  { stLabel ∷ Text
  , stStart ∷ Text
  , stShow ∷ Text
  }

-- | A script that attaches with this Lua expression ('attachNamed', 'attachHost'), prints what the attachment settled as, and then runs
-- each step in turn. A step whose function returns a request is read: its label, status and the text its show function makes of the
-- value (or the failure's code) are printed at its settlement, and the value is kept as @V[label]@ for the prelude's functions and later steps. One that returns
-- nothing is unread, and the next step follows at once. @done@ is printed after the last step, or at once when nothing was attached.
stepsScript ∷ Text → [Text] → [Step] → Script
stepsScript attach prelude list =
  script
    { scPrelude =
        terrainPrelude
          <> ["local V, API = {}, nil"]
          <> prelude
          <> ["local STEPS = {"]
          <> [ "  { " <> Text.pack (show (Text.unpack (stLabel step))) <> ", function(A, api) " <> stStart step <> " end, function(v) " <> stShow step <> " end },"
             | step ← list
             ]
          <> ["}", "local label, show, i = nil, nil, 0"]
    , scInit = ["self.s = 0", "self.q = " <> attach]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    print('attach', t.status, t.error and t.error.code)"
        , "    self.q = nil API = api"
        , "    if t.status == 'success' then self.arena = t.value self.s = 1 else print('done') self.s = 2 end"
        , "  end"
        , "elseif self.s == 1 then"
        , "  if self.q then"
        , "    local t = settle(api, self.q)"
        , "    if t then"
        , "      if t.status == 'success' then V[label] = t.value print(label, t.status, show(t.value)) else print(label, t.status, t.error and t.error.code) end"
        , "      self.q = nil"
        , "    end"
        , "  end"
        , "  if not self.q then"
        , "    i = i + 1"
        , "    local step = STEPS[i]"
        , "    if step then label = step[1] show = step[3] self.q = step[2](self.arena, api)"
        , "    else print('done') self.s = 2 end"
        , "  end"
        , "end"
        ]
    }

-- | The service configuration of the offload examples: validated limits whose resident bank holds only a few regions of a small extent, so
-- that touching more of them evicts what was resident and later reads reload it from the generator and the retained removals. The
-- staging bank is the default configuration's, which funds the analysis reservations a chunk provision brings.
tightRigConfig ∷ Config
tightRigConfig = defaultConfig {configLimits = limits, configRetainedBytes = fromInteger retained + receiptTableBytes}
  where
    spare = 2
    edit = 4096
    spec chunk bytes staging =
      LimitsSpec
        { specResidentBytes = bytes
        , specEditBytes = edit
        , specStagingBytes = staging
        , specLoadJobs = 4
        , specQueuedCommands = 6
        , specPinsPerView = 2
        , specAgingQuanta = 3
        , specQueryRegions = 4
        , specExtentX = 2
        , specExtentY = 1
        , specExtentZ = 2
        , specHoldRegions = 2
        , specCameraRegions = 4
        , specChunkBytes = chunk
        }
    valid chunk bytes staging = either (const Nothing) Just (mkLimits (spec chunk bytes staging))
    smallest chunk = fromMaybe (error "no resident bank satisfies the minimum budgets") (listToMaybe [r | r ← [100, 200 .. 4000000], Just _ ← [valid chunk r defaultStaging]])
    defaultStaging = toInteger (limitBytes (configLimits defaultConfig) StagingBank)
    -- the retained figure is the least staging these limits take before any chunk is provided for: a tight one, apart from the staging bank's
    retained = fromMaybe (error "no staging bank satisfies the minimum budgets") (listToMaybe [t | t ← [1000, 2000 .. 4000000], Just _ ← [valid 0 (smallest 0 + spare * 400) t]])
    chunkFigure = toInteger maxPackedChunkBytes
    limits = fromMaybe (error "tight limits are invalid") (valid chunkFigure (smallest chunkFigure + spare * 400) defaultStaging)

-- Gates -----------------------------------------------------------------------------------------------------

-- | A point the terrain owner can be held at, with a signal that it arrived: a flag, raised by an arrival and taken by the wait for
-- it, so that a pump can decide to stop on it in the transaction that would otherwise claim the next update.
data Gate = Gate
  { gateArrived ∷ TVar Bool
  , gateOpen ∷ MVar ()
  , gateArmed ∷ TVar Bool
  }

newGate ∷ IO Gate
newGate = Gate <$> newTVarIO False <*> newEmptyMVar <*> newTVarIO True

-- | An arrival: raise the flag (an arrival before the last was taken is the same signal).
arrive ∷ Gate → IO ()
arrive gate = atomically (writeTVar (gateArrived gate) True)

-- | Whether an arrival is waiting, taking it when one is.
takeArrival ∷ Gate → STM Bool
takeArrival gate = readTVar (gateArrived gate) >>= \arrived → arrived <$ when arrived (writeTVar (gateArrived gate) False)

armGate, disarmGate ∷ Gate → IO ()
armGate gate = atomically (writeTVar (gateArmed gate) True)
disarmGate gate = atomically (writeTVar (gateArmed gate) False)

-- | Hold the owner at the points this selects until the gate is opened.
gatedProbe ∷ (Point → Bool) → Gate → Probe
gatedProbe selects gate = Probe $ \point →
  when (selects point) $ do
    armed ← readTVarIO (gateArmed gate)
    when armed $ do
      arrive gate
      takeMVar (gateOpen gate)

-- | Wait, bounded, until the owner has arrived at the gate, taking the arrival.
awaitReached ∷ Gate → IO ()
awaitReached gate = bounded (atomically (takeArrival gate >>= \arrived → if arrived then pure () else retry))

-- | Step the presentation VMs, one update at a time, until the owner has arrived at the gate, the arrival taken in the transaction
-- that decides to stop ('stepUntil'): for an owner that only reaches it at a boundary an update brings.
pumpUntilReached ∷ World → Gate → IO ()
pumpUntilReached world gate = stepUntil world (takeArrival gate)

-- | Wait, bounded, until a reading the service offers only outside a transaction holds. It wakes nothing: what it waits for is
-- the service's or an owner's own work (a control, a settlement), never an update.
waitUntil ∷ IO Bool → IO ()
waitUntil reading = bounded loop
  where
    loop = reading >>= \done → if done then pure () else yield >> loop

-- | Every request the service holds has settled, its owner is at rest with no work of its own to choose ('backedQuiescentSTM'), and no
-- chunk load is in flight. Discovery in a function arena loads the chunks it needs, and while it waits for one the owner offers
-- nothing: without the last condition the reading holds in the middle of it.
quiescentSTM ∷ Service → STM Bool
quiescentSTM service = do
  requests ← censusRequests <$> inspectCensusSTM service
  rest ← backedQuiescentSTM service
  loads ← modelJobs <$> inspectModelSTM service
  pure (all censusSettled requests && rest && null loads)

-- | Wait, bounded, until the service is quiescent ('quiescentSTM'), saying what it still held when it never was.
quiescent ∷ Service → IO ()
quiescent service =
  bounded (atomically (quiescentSTM service >>= \rested → if rested then pure () else retry))
    `onException` do
      (settled, jobs, loads) ← atomically $ (,,) <$> (map censusSettled . censusRequests <$> inspectCensusSTM service) <*> inspectStorageJobsSTM service <*> (length . modelJobs <$> inspectModelSTM service)
      problems ← inspectBacked service
      defects ← inspectDefects service
      putStrLn ("not quiescent: settled " <> show settled <> "; backed " <> show problems <> "; defects " <> show defects <> "; storage jobs " <> show jobs <> "; chunk loads " <> show loads)

-- | Let a held owner go, and every later arrival through. Idempotent, so a scope can open it as part of its stop.
openGate ∷ Gate → IO ()
openGate gate = disarmGate gate >> void (tryPutMVar (gateOpen gate) ())

-- Cases ---------------------------------------------------------------------------------------------------

-- | What a case's call is expected to do.
data Verdict
  = -- | The call returned (nothing raised).
    Accepted
  | -- | The call raised an ordinary error whose text holds each of these.
    Refused [Text]

-- | A label, the Lua expression the case evaluates under @pcall@, and what it must come to.
data Case = Case Text Text Verdict

-- | The Lua line that runs a case and prints @label => ok ; results@ or @label => false ; error@.
caseLua ∷ Case → Text
caseLua (Case label expression _) = "try(" <> Text.pack (show (Text.unpack label)) <> ", function() return " <> expression <> " end)"

-- | Check what the cases printed against what they must come to, reporting every mismatch together.
checkCases ∷ [Case] → [Text] → Expectation
checkCases cases printed = case concatMap check cases of
  [] → pure ()
  failures → expectationFailure (unlines failures)
  where
    check (Case label _ verdict) = case [Text.drop (Text.length prefix) line | line ← printed, prefix `Text.isPrefixOf` line] of
      [seen] → case verdict of
        Accepted
          | "true" `Text.isPrefixOf` seen → []
          | otherwise → [show label <> " must be accepted, but: " <> Text.unpack seen]
        Refused reasons
          | "false ; " `Text.isPrefixOf` seen && all (`Text.isInfixOf` seen) reasons → []
          | otherwise → [show label <> " must be refused with " <> show reasons <> ", but: " <> Text.unpack seen]
      other → ["the case " <> show label <> " printed " <> show (length other) <> " lines"]
      where
        prefix = label <> " => "

-- | What the service itself holds of a named limit, from its own structures.
limitHeld ∷ Service → String → IO Integer
limitHeld service name = do
  rows ← inspectLimits service
  pure (maybe (-1) (toInteger . limitRowHeld) (find ((== name) . limitRowName) rows))

-- | Step the presentation VMs, one update at a time, until the instance has printed this line, decided in the transaction that
-- would claim the next update ('stepUntil'), so the update after the one that printed it never runs; when it does not come in
-- time, say what was printed.
untilPrinted ∷ World → Text → IO ()
untilPrinted world marker =
  stepUntil world (elem marker <$> outLinesSTM world)
    `onException` do
      printed ← outLines world
      warned ← errLines world
      putStrLn ("waiting for " <> show marker <> "; printed: " <> show printed <> "; warned: " <> show warned)

-- | A probe that holds the owner at the commit of the first removal it stages, and at nothing else: the removal's own request is
-- found at its staging (only a removal is staged through that point), and the gate holds it where it is about to be offered to the
-- arbitration, which for a request on logical time is only once its position has been reached.
removalProbe ∷ Gate → IO Probe
removalProbe gate = fst <$> removalProbeIn gate

-- | 'removalProbe', and whether the held removal holds the session's mutating transaction while it is held: the
-- service's own report that the slot was granted to it ('PointGranted') came before the hold. On the backed service
-- the commit point is the publication decision, after the grant and the writes, so a removal held there holds the
-- slot and its transaction's credits; this is how an example proves it is inside that window rather than asserting
-- it.
removalProbeIn ∷ Gate → IO (Probe, IO Bool)
removalProbeIn gate = do
  removal ← newIORef Nothing
  granted ← newIORef ([] ∷ [RequestId])
  heldInSlot ← newIORef False
  let probe = Probe $ \point → case point of
        PointStaging rid → modifyIORef' removal (\held → maybe (Just rid) Just held)
        PointGranted (Just rid) _ → modifyIORef' granted (rid :)
        PointBeforeCommit rid → do
          mine ← readIORef removal
          when (mine == Just rid) $ do
            armed ← readTVarIO (gateArmed gate)
            when armed $ do
              readIORef granted >>= writeIORef heldInSlot . elem rid
              arrive gate
              takeMVar (gateOpen gate)
        _ → pure ()
  pure (probe, readIORef heldInSlot)

-- | The service's default configuration, and no probe: what an example that holds nothing runs over.
defaultConfigForRaces ∷ Config
defaultConfigForRaces = defaultConfig

noProbeForRaces ∷ Probe
noProbeForRaces = noProbe

-- | The same, naming the instance whose output it is: when the output does not come and the instance has failed, say how.
untilPrintedBy ∷ World → Spawned → Text → IO ()
untilPrintedBy world spawned marker =
  untilPrinted world marker `onException` do
    phase ← phaseOf spawned
    case phase of
      Just Instance.Failed → settledFailure spawned >>= \failure → putStrLn ("the instance failed: " <> show (failureMessage <$> failure))
      other → putStrLn ("the instance is " <> show other)

-- | The action that holds whoever runs it at the gate until it is opened: for a hook of the adapter.
holdAt ∷ Gate → IO ()
holdAt gate = do
  armed ← readTVarIO (gateArmed gate)
  when armed $ do
    arrive gate
    takeMVar (gateOpen gate)

-- | The service's name for the arena a Lua instance of this content root, in the rig's session, asks for by this name.
arenaName ∷ Rig → Text → Text → Text
arenaName rig root name = "s" <> Text.pack (show (hashUnique (rgSession rig))) <> "/" <> root <> "/" <> name

-- | What an independent observer of the service, a client of its own with its own attachment, sees of one cell of a named arena: the
-- content revision, and the cell's material (nothing for air). Read through the service's public port alone.
observeCell ∷ Rig → Text → (Integer, Integer, Integer) → IO (Integer, Maybe String)
observeCell rig key (x, y, z) = do
  let service = rgService rig
  Right client ← registerClient service
  Right attaching ← attachArena service client key
  Right lease ← await service attaching
  Right reading ← cellAt service lease (either (error . show) id (tileCoord x y z))
  Right answer ← await service reading
  endClient service client
  let Revision revision = cellRevision answer
  pure (toInteger revision, case cellValue answer of Air → Nothing; CornerSolid material _ → Just (materialIdString material); CornerExact contents → Just (show (contentsCorners contents)))
