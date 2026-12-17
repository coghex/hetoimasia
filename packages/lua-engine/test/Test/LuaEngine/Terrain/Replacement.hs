{-# LANGUAGE OverloadedStrings #-}

-- | @api.terrain.replace@, @incarnation@ and @acknowledge@: conditional replacement through the stock facade, over an arena the
-- host published, beside a native client of the same arena.
--
-- Every example runs real Lua instances over the production service. What an example asserts is an outcome: what a settlement
-- carries, what both clients read back, what the receipt table holds and what an application that records before it
-- acknowledges has credited. The windows (a request in flight, a cancellation, the ceiling) are held by gates and seams.
module Test.LuaEngine.Terrain.Replacement (spec) where

import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (ExceptionWithContext (ExceptionWithContext), SomeException, evaluate, finally)
import Control.Monad (forM_, unless, void)
import qualified Data.ByteString.Char8 as BC
import Data.List (nub)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Content.Identity (rootKey)
import Hetoimasia.LuaEngine.Profile (CountLimit (LuaIntegerMaximum, RequestsPerInstance, RequestsPerVm), fixedM1Profile)
import Hetoimasia.LuaEngine.Terrain
import Hetoimasia.Terrain.Cell (Cell (..), cellShapeKey, materialIdString, mkColumn, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Geometry (surfaceHeight)
import Hetoimasia.Terrain.Query (Occupied (..))
import Hetoimasia.Terrain.Residency
  ( ArenaId (..), LimitsSpec (..), RegionDemand (..), RegionInfo (..), Revision (..), coverageBox, limitEditCells, mkLimits, modelLimits
  , modelRegions )
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner, mkCornerMask)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (counts)
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support
import Test.Support.Bounded (bounded)

-- The scenes -------------------------------------------------------------------------------------------------

-- | Stone below level -3 and soil from -3 up to the open yard at level 1.
yardSpec ∷ SourceSpec
yardSpec =
  SourceSpec
    { specMaterials = ["soil", "stone"]
    , specLayers =
        [ CornerLayerSpec {layerMin = Nothing, layerMax = Just (-3), layerMaterial = "stone", layerCorner = 15}
        , CornerLayerSpec {layerMin = Just (-3), layerMax = Just 1, layerMaterial = "soil", layerCorner = 15}
        ]
    , specPatches = []
    }

-- | The same ground with a pit two cells deep at x = 16: its upper cell is the only way into the cell below.
doorwaySpec ∷ SourceSpec
doorwaySpec = yardSpec {specPatches = [PatchSpec 16 0 (-1) 1 SpecAir]}

-- | What every script of these examples shares: the values of a replacement, an entry, a request, the text of a receipt and of a
-- cell, and the application's ledger, which records an operation's credit once.
replacementPrelude ∷ [Text]
replacementPrelude =
  [ "local AIR = {air = true}"
  , "local SOIL = {material = 'soil', corner_mask = 15}"
  , "local SLOPE = {material = 'soil', corner_mask = 12}"
  , "local BANK = {material = 'soil', corner_mask = 1}"
  , "local function entry(x, z, observed, final) return {x = x, y = 0, z = z, observed = observed, final = final} end"
  , "local function asking(op, revision, cells) return {operation = op, incarnation = V.inc.incarnation, revision = revision, cells = cells} end"
  , "local function rtext(v) return v.operation .. ' ' .. v.incarnation .. ' ' .. v.revision .. ' ' .. tostring(v.changed) end"
  , "local function key(v) if v.air then return 'air' end if v.shape ~= nil then return 'shape' end return v.material .. ':' .. v.corner_mask end"
  , "local CREDIT, TOTAL = {}, 0"
  , "local function credit(v) if not CREDIT[v.operation] then CREDIT[v.operation] = true TOTAL = TOTAL + 10 end return rtext(v) end"
  -- the two cells of both regions the pairs touch, as a regional read has them: terrain and knowledge, by their dense index
  , "local function region(v, i) local t, k = v.terrain.cells[i], v.knowledge.cells[i] return key(t) .. '/' .. k.solid .. '/' .. k.void end"
  ]

-- | A script that attaches to the host's arena, reads its incarnation as @V.inc@, and then runs each step, printing what each
-- settles under its label, and @done@. A step that returns nothing is not waited for.
hostScript ∷ [Step] → Script
hostScript list =
  script
    { scPrelude =
        terrainPrelude
          <> ["local V = {}"]
          <> replacementPrelude
          <> ["local STEPS = {"]
          <> [ "  { " <> Text.pack (show (Text.unpack (stLabel step))) <> ", function(A, api) " <> stStart step <> " end, function(v) " <> stShow step <> " end },"
             | step ← Step "inc" "return api.terrain.incarnation(A)" "return tostring(v.incarnation)" : list
             ]
          <> ["}", "local label, show, i = nil, nil, 0"]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach_host()"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.q = nil"
        , "    if t.status == 'success' then self.arena = t.value self.s = 1 else print('attach', t.status) print('done') self.s = 2 end"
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

-- | A step that asks for a replacement and records its credit when it succeeds.
replacing ∷ Text → Text → Step
replacing label request = Step label ("return api.terrain.replace(A, " <> request <> ")") "return credit(v)"

-- | A step that only prints, under its label, what the expression answers now.
now ∷ Text → Text → Step
now label expression = Step label ("print(" <> Text.pack (show (Text.unpack label)) <> ", " <> expression <> ") return nil") "return ''"

-- | A step that holds the script until the example signals this name.
hold ∷ Text → Step
hold name = Step name ("TEST_WAIT(" <> Text.pack (show (Text.unpack name)) <> ") return nil") "return ''"

cellStep ∷ Text → Integer → Integer → Step
cellStep label x z = Step label ("return api.terrain.cell(A, {x = " <> number x <> ", y = 0, z = " <> number z <> "})") "return key(v) .. ' ' .. v.revision"

number ∷ Integer → Text
number = Text.pack . show

-- The host and its native client ------------------------------------------------------------------------------

-- | The host opens an arena under a name of its own and publishes it to this content root.
publish ∷ Rig → SourceSpec → IO (ArenaLease, TerrainInjection)
publish rig source = do
  let service = rgService rig
  Right client ← registerClient service
  Right opening ← openArena service client "host/native" source
  Right lease ← await service opening
  key ← either (\refused → fail ("root key refused: " <> show refused)) pure (rootKey (BC.pack "modules-test"))
  injection ← terrainInjectionWithArena (rgFacade rig) key lease >>= either (\refused → fail ("the publication was refused: " <> show refused)) pure
  pure (lease, injection)

-- | A published arena and one instance of its root running these steps, for the body: given the host's lease and the world.
withShared ∷ Rig → SourceSpec → [Step] → [Text] → (ArenaLease → World → IO a) → IO a
withShared rig source steps held body = do
  (lease, injection) ← publish rig source
  withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (hostScript steps))]) $ \world _ runtime →
    withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm →
      (`finally` mapM_ (signalRig rig) held) $ do
        _ ← spawn world fvm "modules-test" mainPath
        body lease world

finished ∷ World → IO [Text]
finished world = do
  untilPrinted world "done"
  outLines world

-- | Wait until the script is held at this name's wait.
entered ∷ Rig → World → Text → IO ()
entered rig world name = stepUntil world (elem ("entered " <> name) <$> readTVar (rgTrace rig))

soil ∷ Cell
soil = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 15))

-- | The soil corner solid of mask 12: the slope that rises to the south.
slope ∷ Cell
slope = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 12))

-- | The soil corner solid of mask 1: the bank of one high corner.
bank ∷ Cell
bank = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 1))

-- | An entry of a native request: where, what was observed and what is asked.
type Edit = (Integer, Integer, Cell, Cell)

requestAt ∷ Integer → [Edit] → ReceiptRequest
requestAt revision edits =
  either (error . show) id $
    mkReceiptRequest (ArenaId 0) (Revision (fromIntegral revision)) [ReceiptEntry (either (error . show) id (tileCoord x 0 z)) observed final | (x, z, observed, final) ← edits]

operation ∷ Integer → OperationId
operation n = maybe (error "not an operation identity") id (mkOperationId n)

-- | The native client's replacement through the host's lease: the receipt as @(operation, incarnation, revision, changed)@, or
-- how it failed.
nativeReplace ∷ Service → ArenaLease → Integer → ReceiptRequest → IO (Either String (Integer, ArenaId, Revision, Bool))
nativeReplace service lease n request =
  replaceAt service lease (operation n) request >>= \case
    Left refused → pure (Left (show refused))
    Right asked →
      await service asked >>= \case
        Left failed → pure (Left (show failed))
        Right answer → pure (Right (operationIdValue (replacedOperation answer), replacedIncarnation answer, replacedRevision answer, replacedChanged answer))

nativeCell ∷ Service → ArenaLease → Integer → Integer → IO Text
nativeCell service lease x z = do
  asked ← cellAt service lease (either (error . show) id (tileCoord x 0 z)) >>= either (fail . show) pure
  cellText . cellValue <$> (await service asked >>= either (fail . show) pure)

-- | A cell in the words the script's @key@ prints.
cellText ∷ Cell → Text
cellText = \case
  Air → "air"
  CornerSolid material corners → Text.pack (materialIdString material) <> ":" <> number (toInteger (cornerMaskValue corners))

-- | What is known of a cell, in the words the script's @region@ prints after the cell.
knownText ∷ D.CellKnowledge → Text
knownText found = solidWord (D.cellSolid found) <> "/" <> voidWord (D.cellVoid found)
  where
    solidWord = \case
      D.NoSolid → "none"
      D.SolidKnown → "known"
      D.SolidUnknown → "unknown"
    voidWord = \case
      D.NoVoidHere → "none"
      D.VoidKnown → "known"
      D.VoidUnknown → "unknown"

nativeRemove ∷ Service → ArenaLease → Integer → Integer → IO ()
nativeRemove service lease x z = do
  asked ← removeAt service lease (either (error . show) id (tileCoord x 0 z)) Nothing >>= either (fail . show) pure
  await service asked >>= either (fail . show) (const (pure ()))

nativeAcknowledge ∷ Service → ArenaLease → Integer → IO Acknowledgment
nativeAcknowledge service lease n = acknowledgeReceipt service lease (operation n) >>= either (fail . show) pure

-- | The receipt slots held and, of them, reserved.
slots ∷ Service → ArenaLease → IO (Maybe (Int, Int))
slots service lease = atomically (inspectReceiptsSTM service lease)

-- | Discovery limits holding one unfinished obligation: a pair with two shape changes could never be admitted.
oneObligation ∷ D.DiscoveryLimits
oneObligation = either (error . show) id (D.mkDiscoveryLimits (D.DiscoverySpec 64 100000 100000 1048576 4194304 1 50331648 1024))

-- The yard and the doorway -------------------------------------------------------------------------------------

-- | The approved profile with an explicit reserve of one small region: no edit of two cells fits it.
oneCellConfig ∷ Config
oneCellConfig = defaultConfig {configLimits = either (error . show) id (mkLimits oneRegion)}
  where
    mib = 1024 * 1024
    oneRegion =
      LimitsSpec
        { specResidentBytes = 256 * mib
        , specEditBytes = 64 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 128
        , specQueuedCommands = 256
        , specPinsPerView = 2
        , specAgingQuanta = 8
        , specQueryRegions = 1
        , specExtentX = 1
        , specExtentY = 1
        , specExtentZ = 1
        , specHoldRegions = 256
        , specCameraRegions = 16384
        , specChunkBytes = 0
        }

yardPair ∷ Text
yardPair = "asking(101, 0, {entry(15, 0, SOIL, AIR), entry(16, 1, AIR, SOIL)})"

yardPairNative ∷ [Edit]
yardPairNative = [(16, 1, Air, soil), (15, 0, soil, Air)]

yardSteps ∷ [Step]
yardSteps =
  [ -- the reply of the pair is lost: the script discards it once it has settled, and credits nothing
    Step "sent" ("V.sent = api.terrain.replace(A, " <> yardPair <> ") TEST_AWAIT_SETTLED() return nil") "return ''"
  , now "discarded" "api.request.cancel(V.sent)"
  , -- a removal and a narrowing of a source alone add only void
    replacing "source removal" "asking(102, 1, {entry(14, 0, SOIL, AIR)})"
  , replacing "source narrowing" "asking(103, 2, {entry(13, 0, SOIL, {material = 'soil', corner_mask = 14})})"
  , hold "native replayed"
  , -- the script replays what the native client asked for, its own entries reversed, after later edits
    replacing "lua replays native" "asking(201, 4, {entry(17, 1, AIR, SOIL), entry(12, 0, SOIL, AIR)})"
  , replacing "again" "asking(201, 4, {entry(12, 0, SOIL, AIR), entry(17, 1, AIR, SOIL)})"
  , now "credited" "TOTAL"
  , now "ack native" "api.terrain.acknowledge(A, 201)"
  , now "ack again" "api.terrain.acknowledge(A, 201)"
  , now "ack never held" "api.terrain.acknowledge(A, 999)"
  , cellStep "source" 15 0
  , cellStep "yard" 16 1
  , cellStep "narrowed" 13 0
  , Step "west" "return api.terrain.region(A, {x = 0, y = 0, z = 0})" "return region(v, 16)"
  , Step "east" "return api.terrain.region(A, {x = 1, y = 0, z = 0})" "return region(v, 257)"
  ]

-- | The doorway's readings, before and after: both cells with what is known of them, and the arena's two revisions.
doorwayReadings ∷ Text → [Step]
doorwayReadings when' =
  [ Step (when' <> " west") "return api.terrain.region(A, {x = 0, y = 0, z = 0})" "return region(v, 16)"
  , Step (when' <> " east") "return api.terrain.region(A, {x = 1, y = 0, z = 0})" "return region(v, 1)"
  , Step (when' <> " status") "return api.terrain.status(A)" "return v.content_revision .. ' ' .. v.knowledge_revision"
  ]

doorwaySteps ∷ [Step]
doorwaySteps =
  -- a receipt retained before the sealing pair: it asks for what the cell holds, so it advances nothing
  [replacing "kept" "asking(4, 0, {entry(14, 0, SOIL, SOIL)})"]
    <> doorwayReadings "before"
    <> [ hold "observed"
       , -- the reply of the sealing pair is lost: the script discards it once it has settled, and credits nothing
         Step "sent" "V.sent = api.terrain.replace(A, asking(5, 0, {entry(15, 0, SOIL, AIR), entry(16, 0, AIR, SOIL)})) TEST_AWAIT_SETTLED() return nil" "return ''"
       , now "discarded" "api.request.cancel(V.sent)"
       ]
    <> doorwayReadings "after"
    <> [ hold "sealed"
       , -- a later edit the local test certifies
         replacing "later" "asking(6, 1, {entry(13, 0, SOIL, {material = 'soil', corner_mask = 14})})"
       , now "credited" "TOTAL"
       , hold "replayed"
       , now "ack after native" "api.terrain.acknowledge(A, 5)"
       ]

-- | What the native client observes of the doorway's two readings and the arena's two revisions, in the words the script prints.
observeDoorway ∷ Service → ArenaLease → IO [(Text, Text)]
observeDoorway service lease = do
  west ← known 15
  east ← known 16
  view ← inspectArena service lease >>= maybe (fail "the arena has closed") pure
  let Revision content = viewRevision view
      Revision knowledge = viewKnowledgeRevision view
  pure [("west", west), ("east", east), ("status", number (toInteger content) <> " " <> number (toInteger knowledge))]
  where
    known x = do
      cell ← nativeCell service lease x 0
      asked ← knowledgeAt service lease (either (error . show) id (tileCoord x 0 0)) >>= either (fail . show) pure
      answer ← await service asked >>= either (fail . show) pure
      pure (cell <> "/" <> knownText (knowledgeValue answer))

-- Staleness, identities and tags ----------------------------------------------------------------------------

staleSteps ∷ [Step]
staleSteps =
  [ replacing "stale destination" "asking(1, 0, {entry(15, 0, SOIL, AIR), entry(16, 1, SOIL, AIR)})"
  , replacing "stale revision" "asking(1, 7, {entry(15, 0, SOIL, AIR)})"
  , replacing "stale incarnation" "{operation = 1, incarnation = V.inc.incarnation + 1, revision = 0, cells = {entry(15, 0, SOIL, AIR)}}"
  , replacing "another mask" "asking(1, 0, {entry(15, 0, SLOPE, AIR)})"
  , Step "stale pick" "return api.terrain.replace(A, {operation = 1, cells = {entry(15, 0, SOIL, AIR)}}, TEST_PICK(2))" "return credit(v)"
  , cellStep "source kept" 15 0
  , cellStep "yard kept" 16 1
  , Step "picked" "return api.terrain.replace(A, {operation = math.maxinteger, cells = {entry(15, 0, SOIL, SLOPE)}}, TEST_PICK(1))" "return credit(v)"
  , cellStep "slope" 15 0
  , replacing "back to soil" "asking(2, 1, {entry(15, 0, SLOPE, SOIL)})"
  , cellStep "soil" 15 0
  , replacing "conflict" "asking(2, 2, {entry(15, 0, SOIL, AIR)})"
  , -- the retry with the pick is the identical request, whatever has been edited since
    Step "picked again" "return api.terrain.replace(A, {operation = math.maxinteger, cells = {entry(15, 0, SOIL, SLOPE)}}, TEST_PICK(1))" "return credit(v)"
  , now "credited" "TOTAL"
  ]

refusals ∷ [Case]
refusals =
  [ Case "no arguments" "api.terrain.replace()" (Refused ["expected 3 values, found 0"])
  , Case "four arguments" "api.terrain.replace(A, R(), nil, nil)" (Refused ["expected 3 values, found 4"])
  , Case "operation zero" "api.terrain.replace(A, R({operation = 0}))" (Refused ["at least 1"])
  , Case "operation negative" "api.terrain.replace(A, R({operation = -1}))" (Refused ["at least 1"])
  , Case "operation a float" "api.terrain.replace(A, R({operation = 1.0}))" (Refused ["a float where an integer is declared"])
  , Case "a negative revision" "api.terrain.replace(A, R({revision = -1}))" (Refused ["revision must not be negative"])
  , Case "no incarnation" "api.terrain.replace(A, {operation = 1, revision = 0, cells = {E}})" (Refused ["or a pick"])
  , Case "a pick and an observation" "api.terrain.replace(A, R(), TEST_PICK(1))" (Refused ["leave both out"])
  , Case "no cells" "api.terrain.replace(A, R({cells = {}}))" (Refused ["one or two cells"])
  , Case "three cells" "api.terrain.replace(A, R({cells = {E, entry(1, 0, SOIL, AIR), entry(2, 0, SOIL, AIR)}}))" (Refused ["one or two cells"])
  , Case "one cell twice" "api.terrain.replace(A, R({cells = {E, E}}))" (Refused ["names one cell twice"])
  , Case "an unknown field" "api.terrain.replace(A, R({tint = 1}))" (Refused ["tint"])
  , Case "no final" "api.terrain.replace(A, R({cells = {{x = 0, y = 0, z = 0, observed = SOIL}}}))" (Refused ["final"])
  , Case "an observed shape" "api.terrain.replace(A, R({cells = {entry(0, 0, {material = 'soil', shape = 0}, AIR)}}))" (Refused ["shape"])
  , Case "an observed shape beside a corner_mask" "api.terrain.replace(A, R({cells = {entry(0, 0, {material = 'soil', shape = 0, corner_mask = 15}, AIR)}}))" (Refused ["shape"])
  , Case "a final shape" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'soil', shape = 0})}}))" (Refused ["shape"])
  , Case "a final shape beside a corner_mask" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'soil', shape = 3, corner_mask = 12})}}))" (Refused ["shape"])
  , Case "a shape in each cell of a pair" "api.terrain.replace(A, R({cells = {entry(0, 0, {material = 'soil', shape = 0}, SOIL), entry(1, 0, SOIL, {material = 'soil', shape = 0})}}))" (Refused ["shape"])
  , Case "a shape in the second cell of a pair" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, AIR), entry(1, 0, {material = 'soil', shape = 0}, AIR)}}))" (Refused ["shape"])
  , Case "a final without a corner_mask" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'soil'})}}))" (Refused ["corner_mask"])
  , Case "air with a material" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {air = true, material = 'soil'})}}))" (Refused ["that is air carries no material or corner_mask"])
  , Case "an undeclared material" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'ghost', corner_mask = 15})}}))" (Refused ["material the arena does not hold"])
  , Case "a corner solid of mask 0" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'soil', corner_mask = 0})}}))" (Refused ["a solid with no corner"])
  , Case "a material with a control character" "api.terrain.replace(A, R({cells = {entry(0, 0, SOIL, {material = 'a\\1b', corner_mask = 15})}}))" (Refused ["not a terrain material identifier"])
  , Case "a cell outside the range" "api.terrain.replace(A, R({cells = {entry(1 << 62, 0, SOIL, AIR)}}))" (Refused ["outside the supported range"])
  , Case "a forged pick" "api.terrain.replace(A, {operation = 1, cells = {E}}, TEST_PICK(99))" (Refused ["a terrain_pick handle that has ended"])
  , Case "another instance's pick" "api.terrain.replace(A, {operation = 1, cells = {E}}, TEST_PICK(2))" (Refused ["belongs to another instance"])
  , Case "acknowledge zero" "api.terrain.acknowledge(A, 0)" (Refused ["at least 1"])
  , Case "acknowledge a float" "api.terrain.acknowledge(A, 1.0)" (Refused ["a float where an integer is declared"])
  , Case "acknowledge a string arena" "api.terrain.acknowledge('main', 1)" (Refused ["expected capability"])
  , Case "acknowledge nothing" "api.terrain.acknowledge(A)" (Refused ["expected 2 values, found 1"])
  , Case "an incarnation of no arena" "api.terrain.incarnation('main')" (Refused ["expected capability"])
  ]

refusalScript ∷ Script
refusalScript =
  script
    { scPrelude =
        terrainPrelude
          <> ["local V = {}"]
          <> replacementPrelude
          <> [ "local A"
             , "local E = entry(0, 0, SOIL, AIR)"
             , "local function R(changes) local r = {operation = 1, incarnation = 0, revision = 0, cells = {E}} for k, v in pairs(changes or {}) do r[k] = v end return r end"
             ]
    , scInit = ["self.open = api.terrain.open('main', DEF)"]
    , scUpdate =
        [ "if not self.ran then"
        , "  local t = settle(api, self.open)"
        , "  if t then"
        , "    self.ran = true"
        , "    A = t.value"
        ]
          <> map (("    " <>) . caseLua) refusals
          <> [ "    print('done')"
             , "  end"
             , "end"
             ]
    }

-- The table ---------------------------------------------------------------------------------------------------

-- | A request that asks for what the cell holds: it commits unchanged and keeps a receipt.
keeping ∷ Integer → Text
keeping n = "asking(" <> number n <> ", 0, {entry(0, 0, SOIL, SOIL)})"

tableSteps ∷ [Step]
tableSteps =
  [replacing ("kept " <> number n) (keeping n) | n ← [1 .. 8]]
    <> [ replacing "full" (keeping 9)
       , replacing "replay while full" (keeping 1)
       , replacing "conflict while full" "asking(1, 0, {entry(1, 0, SOIL, SOIL)})"
       , hold "native acknowledged"
       , replacing "freed by native" (keeping 9)
       , now "ack lua" "api.terrain.acknowledge(A, 9)"
       , replacing "slot reused" (keeping 10)
       , hold "closed"
       , now "ack closed" "api.terrain.acknowledge(A, 3)"
       , replacing "replace closed" (keeping 11)
       , Step "incarnation closed" "return api.terrain.incarnation(A)" "return 'ok'"
       , Step "released" "api.terrain.release(A) print('ack released', pcall(api.terrain.acknowledge, A, 3)) return nil" "return ''"
       ]

-- | A replacement held in flight: acknowledged and repeated while it is, then cancelled.
flightSteps ∷ [Step]
flightSteps =
  [ Step "sent" ("V.sent = api.terrain.replace(A, " <> flightPair <> ") TEST_WAIT('in flight') return nil") "return ''"
  , now "ack in flight" "api.terrain.acknowledge(A, 7)"
  , replacing "identical in flight" flightPair
  , now "cancel" "api.request.cancel(V.sent)"
  , now "take" "api.request.take(V.sent).status"
  , hold "released"
  , cellStep "source after" 15 0
  , cellStep "yard after" 16 1
  , now "ack after" "api.terrain.acknowledge(A, 7)"
  , replacing "asked again" flightPair
  ]
  where
    flightPair = "asking(7, 0, {entry(15, 0, SOIL, AIR), entry(16, 1, AIR, SOIL)})"

-- | Through the creator's own lease, which alone may retry: the first arena of a fresh service is incarnation 0.
storageSteps ∷ [Step]
storageSteps =
  [ Step "io" ("TEST_WAIT('io') return api.terrain.replace(A, " <> pair <> ")") "return credit(v)"
  , cellStep "unchanged" 15 0
  , Step "retry" "return api.terrain.retry_storage(A)" "return v.storage.state"
  , replacing "again" pair
  , now "credited" "TOTAL"
  ]
  where
    pair = "{operation = 2, incarnation = 0, revision = 0, cells = {entry(15, 0, SOIL, AIR), entry(16, 1, AIR, SOIL)}}"

ceilingScript ∷ Script
ceilingScript =
  script
    { scPrelude =
        terrainPrelude
          <> ["local V = {}"]
          <> replacementPrelude
          <> [ "local FIRST = {operation = 1, incarnation = 0, revision = 39, cells = {entry(15, 0, SOIL, AIR)}}"
             , "local SAME = {operation = 2, incarnation = 0, revision = 40, cells = {entry(14, 0, SOIL, SOIL)}}"
             , "local PAST = {operation = 3, incarnation = 0, revision = 40, cells = {entry(14, 0, SOIL, AIR)}}"
             , "local ASKS = {FIRST, SAME, FIRST, PAST}"
             ]
    , scInit = ["self.s = 0", "self.q = api.terrain.attach_host()"]
    , scUpdate =
        [ "if self.s == 0 then"
        , "  local t = settle(api, self.q)"
        , "  if t then"
        , "    self.arena = t.value self.s = 1 self.n = 1"
        , "    try('above the ceiling', function() return api.terrain.replace(self.arena, {operation = 41, incarnation = 0, revision = 39, cells = FIRST.cells}) end)"
        , "    self.r = api.terrain.replace(self.arena, ASKS[1])"
        , "  end"
        , "elseif self.s == 1 then"
        , "  local r = settle(api, self.r)"
        , "  if r then"
        , "    print('answer ' .. self.n, r.status, rtext(r.value))"
        , "    self.n = self.n + 1"
        , "    self.r = api.terrain.replace(self.arena, ASKS[self.n])"
        , "    if self.n == 4 then print('issued') self.s = 2 end"
        , "  end"
        , "end"
        ]
    }

-- The bank ----------------------------------------------------------------------------------------------------

-- | Whole regions, which a regional read needs, over the smallest resident bank that is valid for them, in steps of 4 KiB: a view of
-- other regions evicts the pair's.
wholeRegionConfig ∷ Config
wholeRegionConfig = case [limits | bytes ← [4096, 8192 .. 16 * mib], Right limits ← [mkLimits (spec' bytes)]] of
  limits : _ → defaultConfig {configLimits = limits}
  [] → error "no resident bank of up to 16 MiB is valid"
  where
    mib = 1024 * 1024
    spec' bytes =
      LimitsSpec
        { specResidentBytes = bytes
        , specEditBytes = 64 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 4
        , specQueuedCommands = 6
        , specPinsPerView = 2
        , specAgingQuanta = 3
        , specQueryRegions = 1
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 1
        , specCameraRegions = 8
        , specChunkBytes = 0
        }

-- | The regions of the pair's source, (1, 0, 0), and of its destination, (16, 0, 1), which stands on (16, 0, 0).
pairRegions ∷ [RegionCoord]
pairRegions = [RegionCoord 0 0 0, RegionCoord 1 0 0]

destination ∷ TileCoord
destination = either (error . show) id (tileCoord 16 0 1)

-- | What a client reads of the destination's column at one version.
data Stack = Stack
  { stackContent ∷ Integer
  , stackKnowledge ∷ Integer
  , stackCells ∷ Text
  -- ^ The destination and the block below it, each with what is known of it.
  , stackSurface ∷ Text
  }
  deriving stock (Eq, Show)

-- | The lines a script's 'stackReadings' print when it reads this.
stackLines ∷ Text → Stack → [Text]
stackLines at (Stack content knowledge cells top) =
  [ at <> " region\tsuccess\t" <> number content <> " " <> number knowledge <> " " <> cells
  , at <> " surface\tsuccess\t" <> number content <> " " <> top
  ]

stackReadings ∷ Text → [Step]
stackReadings at =
  [ Step (at <> " region") "return api.terrain.region(A, {x = 1, y = 0, z = 0})" "return v.content_revision .. ' ' .. v.knowledge_revision .. ' ' .. region(v, 257) .. ' ' .. region(v, 1)"
  , Step (at <> " surface") "return api.terrain.surface(A, {x = 16, y = 0})" "return v.revision .. ' ' .. v.z .. ':' .. key(v)"
  ]

-- | What the native client reads of it once discovery has nothing left to do, which the script reads next at the same version.
observeStack ∷ Service → ArenaLease → IO Stack
observeStack service lease = do
  bounded . atomically $ do
    status ← arenaStatusSTM service lease >>= either (error . show) pure
    check (statusDiscovery status == DiscoveryIdle && statusPendingReclaimBytes status == 0)
    backedAtRestSTM service >>= check
  (Revision content, Revision knowledge, cells) ←
    withRegionSnapshot service lease [RegionCoord 1 0 0] (either (fail . show) read') >>= either (fail . show) pure
  asked ← surfaceAt service lease (either (error . show) id (mkColumn 16 0)) >>= either (fail . show) pure
  answer ← await service asked >>= either (fail . show) pure
  surfaceRevision answer `shouldBe` Revision content
  top ← case surfaceTop answer of
    Nothing → fail "the column is empty"
    Just (Occupied level material shape) → pure (number (toInteger (axisValue level)) <> ":" <> cellText (CornerSolid material (keyCorner shape)))
  pure (Stack (toInteger content) (toInteger knowledge) cells top)
  where
    read' snapshot = do
      cells ← evaluate (Text.unwords [part (regionCell snapshot tile) cellText <> "/" <> part (regionCellKnowledge snapshot tile) knownText | tile ← [destination, either (error . show) id (tileCoord 16 0 0)]])
      pure (regionSnapshotContentRevision snapshot, regionSnapshotKnowledgeRevision snapshot, cells)
    part found text = case found of
      PartReady value → text value
      _ → "unavailable"

-- | Move a host view over other regions, loading each whole, until neither of the pair's is resident.
evictPair ∷ Service → IO ()
evictPair service = do
  client ← registerClient service >>= either (fail . show) pure
  (`finally` endClient service client) $ do
    lease ← attachArena service client "host/native" >>= either (fail . show) pure >>= await service >>= either (fail . show) pure
    view ← openView service client >>= either (fail . show) pure
    let look [] = fail "the pair's regions stayed resident"
        look (next : rest) = do
          _ ← setViewDemand service view lease [RegionDemand region whole False | region ← next] >>= either (fail . show) pure
          gone ← bounded . atomically $ do
            regions ← modelRegions <$> inspectModelSTM service
            let evicted = all (`notElem` map regionCoord regions) pairRegions
                loaded = all (`elem` [regionCoord info | info ← regions, regionCoverage info == whole]) next
            check (evicted || loaded)
            pure evicted
          unless gone (look rest)
    look [[RegionCoord x y 0 | x ← [4 .. 11]] | y ← [0 .. 63]]
  where
    whole = either (error . show) id (coverageBox 0 16 0 16 0 32)

-- | A step that ends the script's update: the next step starts in an update that only the example's next step of the world wakes, so
-- the example works for as long as it needs in between.
pause ∷ Text → Step
pause name = now name "'paused'"

-- | Step the world to this name's pause.
paused ∷ World → Text → IO ()
paused world name = untilPrinted world (name <> "\tpaused")

-- | The pair moves a block from (1, 0, 0) onto (16, 0, 0), and the script edits it in turn with the native client. At each pause the
-- native client makes its edit, if it has one, and reads; the script then reads the same version.
bankSteps ∷ [Step]
bankSteps =
  [replacing "moved" offloadPair]
    <> observed "covered"
    <> observed "narrowed"
    <> -- an observation from before the narrowing, for an operation never asked
    [replacing "stale" "asking(2, 1, {entry(16, 1, SOIL, AIR)})"]
    <> observed "refused"
    <> [ pause "evicted"
       , cellStep "source reloaded" 1 0
       , cellStep "bank reloaded" 16 1
       , -- the pair, asked again after the narrowing
         replacing "replayed" offloadPair
       ]
    <> observed "reloaded"
    <> [replacing "sealing" "asking(3, 2, {entry(16, 1, BANK, SOIL)})"]
    <> observed "sealed"
    <> observed "removed"
  where
    offloadPair = "asking(1, 0, {entry(1, 0, SOIL, AIR), entry(16, 1, AIR, SOIL)})"
    observed at = pause at : stackReadings at

spec ∷ Spec
spec = describe "Terrain replacement" $ do
  it "settles an open-yard pair across regions and source-only edits, replays a lost reply from the other client with its entries reversed, and credits and acknowledges once" $
    withRig $ \rig → do
      let service = rgService rig
      withShared rig yardSpec yardSteps ["native replayed"] $ \lease world → do
        entered rig world "native replayed"
        -- the script's lost pair, replayed natively after its two later edits and one more of the host's
        nativeRemove service lease 11 0
        nativeReplace service lease 101 (requestAt 0 yardPairNative) `shouldReturn` Right (101, ArenaId 0, Revision 1, True)
        nativeAcknowledge service lease 101 `shouldReturn` Acknowledged
        nativeAcknowledge service lease 101 `shouldReturn` NotRetained
        -- and the other way round: the host asks, its reply is lost, and another edit follows
        nativeReplace service lease 201 (requestAt 4 [(12, 0, soil, Air), (17, 1, Air, soil)]) `shouldReturn` Right (201, ArenaId 0, Revision 5, True)
        nativeRemove service lease 10 0
        signalRig rig "native replayed"
        printed ← finished world
        printed `shouldContain` ["inc\tsuccess\t0"]
        printed `shouldContain` ["discarded\talready_settled"]
        printed `shouldContain` ["source removal\tsuccess\t102 0 2 true", "source narrowing\tsuccess\t103 0 3 true"]
        printed `shouldContain` ["lua replays native\tsuccess\t201 0 5 true", "again\tsuccess\t201 0 5 true"]
        -- the script's ledger holds its two source edits and the replayed pair, each once; the pair whose reply it lost it never recorded
        printed `shouldContain` ["credited\t30", "ack native\tacknowledged", "ack again\tnot_retained", "ack never held\tnot_retained"]
        printed `shouldSatisfy` any ("west\tsuccess\tair/" `Text.isPrefixOf`)
        printed `shouldSatisfy` any ("east\tsuccess\tsoil:15/" `Text.isPrefixOf`)
        slots service lease `shouldReturn` Just (2, 0)
        printed `shouldContain` ["source\tsuccess\tair 6", "yard\tsuccess\tsoil:15 6", "narrowed\tsuccess\tsoil:14 6"]
        nativeCell service lease 15 0 `shouldReturn` "air"
        nativeCell service lease 16 1 `shouldReturn` "soil:15"
        nativeCell service lease 13 0 `shouldReturn` "soil:14"

  it "commits the exchange into a sole doorway as the native client reads it, and recovers its lost reply natively after a later edit, crediting it once" $
    withRig $ \rig → do
      let service = rgService rig
      withShared rig doorwaySpec doorwaySteps ["observed", "sealed", "replayed"] $ \lease world → do
        entered rig world "observed"
        seen ← observeDoorway service lease
        signalRig rig "observed"
        entered rig world "sealed"
        sealed ← observeDoorway service lease
        signalRig rig "sealed"
        entered rig world "replayed"
        -- the native client asks the lost pair again, its entries reversed, and credits what its receipt says, once
        let recover = nativeReplace service lease 5 (requestAt 0 [(16, 0, Air, soil), (15, 0, soil, Air)])
        receipts ← sequence [recover, recover]
        nub receipts `shouldBe` [Right (5, ArenaId 0, Revision 1, True)]
        -- the application's ledger is keyed by operation, with the two edits the script credited already: each receipt
        -- credits its operation only if it is not there
        let credit ledger (Right (recovered, _, _, _)) | recovered `notElem` map fst ledger = ledger <> [(recovered, 10 ∷ Int)]
            credit ledger _ = ledger
        foldl credit [(4, 10), (6, 10)] receipts `shouldBe` [(4, 10), (6, 10), (5, 10)]
        nativeAcknowledge service lease 5 `shouldReturn` Acknowledged
        nativeAcknowledge service lease 5 `shouldReturn` NotRetained
        signalRig rig "replayed"
        printed ← finished world
        printed `shouldContain` ["discarded\talready_settled"]
        -- the script recorded the two edits whose replies it read, and not the one it lost
        printed `shouldContain` ["later\tsuccess\t6 0 2 true", "credited\t20"]
        printed `shouldContain` ["ack after native\tnot_retained"]
        -- the script read both cells, what is known of them and the revisions before and after, and read what the native client reads
        forM_ [("before", seen), ("after", sealed)] $ \(at, observed) →
          forM_ observed $ \(what, found) → printed `shouldContain` [at <> " " <> what <> "\tsuccess\t" <> found]
        nativeCell service lease 15 0 `shouldReturn` "air"
        nativeCell service lease 16 0 `shouldReturn` "soil:15"
        slots service lease `shouldReturn` Just (2, 0)

  it "settles stale_view for a stale cell, revision, incarnation or pick with neither cell changed, keeps air and every mask apart, and keeps identities exact" $
    withRig $ \rig → do
      let service = rgService rig
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 0))
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 5))
      withShared rig yardSpec staleSteps [] $ \lease world → do
        printed ← finished world
        forM_ ["stale destination", "stale revision", "stale incarnation", "another mask", "stale pick"] $ \label →
          printed `shouldContain` [label <> "\tfailure\tstale_view"]
        printed `shouldContain` ["source kept\tsuccess\tsoil:15 0", "yard kept\tsuccess\tair 0"]
        printed `shouldContain` ["picked\tsuccess\t9223372036854775807 0 1 true", "slope\tsuccess\tsoil:12 1"]
        printed `shouldContain` ["back to soil\tsuccess\t2 0 2 true", "soil\tsuccess\tsoil:15 2"]
        printed `shouldContain` ["conflict\tfailure\tidentity_conflict"]
        printed `shouldContain` ["picked again\tsuccess\t9223372036854775807 0 1 true", "credited\t20"]
        -- the native client names the pick's observation to be the identical request
        nativeReplace service lease 9223372036854775807 (requestAt 0 [(15, 0, soil, slope)])
          `shouldReturn` Right (9223372036854775807, ArenaId 0, Revision 1, True)
        nativeAcknowledge service lease 9223372036854775807 `shouldReturn` Acknowledged

  it "refuses every malformed or invalid replacement and acknowledgment as an ordinary error that keeps nothing" $
    withRig $ \rig → do
      _ ← issuePick (rgPicks rig) "inst-1" (Precondition (ArenaId 0) (Revision 0))
      _ ← issuePick (rgPicks rig) "inst-2" (Precondition (ArenaId 0) (Revision 0))
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource refusalScript)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          printed ← finished world
          checkCases refusals printed
          observeCell rig (arenaName rig "modules-test" "main") (0, 0, 0) `shouldReturn` (0, Just "soil")

  it "refuses a pair with more shape changes than the discovery limits hold as an ordinary error naming EditTooLarge, and commits one that fits" $
    withRigConfig defaultConfig {configDiscovery = oneObligation} $ \rig → do
      let steps =
            [ now "too large" "pcall(api.terrain.replace, A, asking(1, 0, {entry(15, 0, SOIL, AIR), entry(14, 0, SOIL, AIR)}))"
            , replacing "one change" "asking(1, 0, {entry(15, 0, SOIL, AIR), entry(14, 0, SOIL, SOIL)})"
            ]
      withShared rig yardSpec steps [] $ \_ world → do
        printed ← finished world
        printed `shouldSatisfy` any (\line → "too large\tfalse\t" `Text.isPrefixOf` line && "EditTooLarge" `Text.isInfixOf` line)
        printed `shouldContain` ["one change\tsuccess\t1 0 1 true"]

  it "answers a full table with receipt_capacity while retained receipts replay, frees a slot by either client's acknowledgment, and reads a closed arena as closed" $
    withRig $ \rig → do
      let service = rgService rig
      withShared rig yardSpec tableSteps ["native acknowledged", "closed"] $ \lease world → do
        entered rig world "native acknowledged"
        slots service lease `shouldReturn` Just (8, 0)
        nativeAcknowledge service lease 2 `shouldReturn` Acknowledged
        signalRig rig "native acknowledged"
        entered rig world "closed"
        -- the creator's last owner lease closes the arena under the script's attachment
        void (releaseLease service lease)
        signalRig rig "closed"
        printed ← finished world
        forM_ [1 .. 8] $ \n → printed `shouldContain` ["kept " <> number n <> "\tsuccess\t" <> number n <> " 0 0 false"]
        printed `shouldContain` ["full\tfailure\treceipt_capacity", "replay while full\tsuccess\t1 0 0 false", "conflict while full\tfailure\tidentity_conflict"]
        printed `shouldContain` ["freed by native\tsuccess\t9 0 0 false", "ack lua\tacknowledged", "slot reused\tsuccess\t10 0 0 false"]
        printed `shouldContain` ["ack closed\tarena_closed", "replace closed\tfailure\tarena_closed", "incarnation closed\tfailure\tarena_closed"]
        -- a released handle is no handle at all
        printed `shouldSatisfy` any ("ack released\tfalse\t" `Text.isPrefixOf`)

  it "answers not_settled and receipt_capacity for an operation in flight, and a cancellation that wins keeps neither cell nor receipt" $ do
    gate ← newGate
    withRigProbe defaultConfigForRaces (gatedProbe (\p → case p of PointStaging _ → True; _ → False) gate) $ \rig → do
      let service = rgService rig
      withShared rig yardSpec flightSteps ["in flight", "released"] $ \lease world → (`finally` openGate gate) $ do
        entered rig world "in flight"
        awaitReached gate
        signalRig rig "in flight"
        entered rig world "released"
        openGate gate
        -- the reservation ends with the cancelled request, at the owner's safe point at the latest
        bounded . atomically $ inspectReceiptsSTM service lease >>= \held → if held == Just (0, 0) then pure () else retry
        signalRig rig "released"
        printed ← finished world
        printed `shouldContain` ["ack in flight\tnot_settled"]
        printed `shouldContain` ["identical in flight\tfailure\treceipt_capacity"]
        printed `shouldContain` ["cancel\tcancelled", "take\tcancelled"]
        printed `shouldContain` ["source after\tsuccess\tsoil:15 0", "yard after\tsuccess\tair 0", "ack after\tnot_retained", "asked again\tsuccess\t7 0 1 true"]

  it "settles storage_io for a replacement whose write fails, changes neither cell and keeps no receipt, and commits it after the retry" $ do
    faults ← newFaults
    withRigPort defaultConfig noProbe noTerrainHooks (seamPort faults) $ \rig → do
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (stepsScript "DEF" replacementPrelude storageSteps))]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → (`finally` signalRig rig "io") $ do
          _ ← spawn world fvm "modules-test" mainPath
          entered rig world "io"
          addRule faults 1 isWrite (FailWith 5)
          signalRig rig "io"
          printed ← finished world
          printed `shouldContain` ["io\tfailure\tstorage_io", "unchanged\tsuccess\tsoil:15 0", "retry\tsuccess\tready", "again\tsuccess\t2 0 1 true", "credited\t10"]

  it "commits a replacement that reaches the revision ceiling, answers an unchanged one and a replay there, and settles one that would pass it as the host's defect with nothing committed" $ do
    (_, ExceptionWithContext _ raised) ←
      fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource ceilingScript)]) $ \world control runtime →
        withRigConfig defaultConfig {configFirstRevision = 39} $ \rig → do
          let service = rgService rig
          (lease, injection) ← publish rig yardSpec
          withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → do
            _ ← spawn world fvm "modules-test" mainPath
            untilPrinted world "issued"
            printed ← outLines world
            printed `shouldSatisfy` any ("above the ceiling => false ; " `Text.isPrefixOf`)
            printed `shouldContain` ["answer 1\tsuccess\t1 0 40 true", "answer 2\tsuccess\t2 0 40 false", "answer 3\tsuccess\t1 0 40 true"]
            void (awaitEnded control fvm)
            -- the host's own lease keeps the arena: the replacement that would have passed the ceiling changed nothing
            nativeCell service lease 14 0 `shouldReturn` "soil:15"
            (fmap viewRevision <$> inspectArena service lease) `shouldReturn` Just (Revision 40)
    show (raised ∷ SomeException) `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack

  it "replays a receipt the ceiling holds after the arena has passed it, and makes a receipt above it the host's defect without failing the service" $ do
    let moved = "{operation = 1, incarnation = 0, revision = 39, cells = {entry(15, 0, SOIL, AIR)}}"
        high = "{operation = 2, incarnation = 0, revision = 40, cells = {entry(14, 0, SOIL, AIR)}}"
        steps = [replacing "moved" moved, hold "past", replacing "replayed" moved, replacing "above" high]
    (_, ExceptionWithContext _ raised) ←
      fatalWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource (hostScript steps))]) $ \world control runtime →
        withRigConfig defaultConfig {configFirstRevision = 39} $ \rig → do
          let service = rgService rig
          (lease, injection) ← publish rig yardSpec
          withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → (`finally` signalRig rig "past") $ do
            _ ← spawn world fvm "modules-test" mainPath
            entered rig world "past"
            -- a native receipt committed above what this VM can be handed
            nativeReplace service lease 2 (requestAt 40 [(14, 0, soil, Air)]) `shouldReturn` Right (2, ArenaId 0, Revision 41, True)
            signalRig rig "past"
            untilPrinted world "replayed\tsuccess\t1 0 40 true"
            void (awaitEnded control fvm)
            nativeReplace service lease 2 (requestAt 40 [(14, 0, soil, Air)]) `shouldReturn` Right (2, ArenaId 0, Revision 41, True)
    show (raised ∷ SomeException) `shouldSatisfy` Text.isInfixOf "ProviderDefect" . Text.pack

  it "frees nothing when the session stops between an acknowledgment's check and the service" $ do
    gate ← newGate
    takes ← newTVarIO True
    withRigHooks defaultConfig noProbe noTerrainHooks {hookAcknowledging = holdAt gate} $ \rig → do
      let service = rgService rig
          steps = [replacing "kept" "asking(1, 0, {entry(14, 0, SOIL, SOIL)})", now "ack" "pcall(api.terrain.acknowledge, A, 1)"]
      (lease, injection) ← publish rig yardSpec
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource (hostScript steps))]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig), shTakesWork = readTVar takes}) $ \fvm → (`finally` openGate gate) $ do
          _ ← spawn world fvm "modules-test" mainPath
          pumpUntilReached world gate
          atomically (writeTVar takes False)
          openGate gate
          printed ← finished world
          printed `shouldSatisfy` any (\line → "ack\tfalse\t" `Text.isPrefixOf` line && "takes no new work" `Text.isInfixOf` line)
          slots service lease `shouldReturn` Just (1, 0)
          nativeReplace service lease 1 (requestAt 0 [(14, 0, soil, soil)]) `shouldReturn` Right (1, ArenaId 0, Revision 0, False)

  forM_ ["incarnation", "status"] $ \call →
    it ("refuses " <> Text.unpack call <> " as an ordinary error when the service closes between its check and the hand-off") $ do
      gate ← newGate
      disarmGate gate
      withRigHooks defaultConfig noProbe noTerrainHooks {hookSubmitting = holdAt gate} $ \rig →
        withShared rig yardSpec [hold "armed", now "closing" ("pcall(api.terrain." <> call <> ", A)")] ["armed"] $ \_ world → (`finally` openGate gate) $ do
          entered rig world "armed"
          armGate gate
          signalRig rig "armed"
          pumpUntilReached world gate
          closeService (rgService rig)
          openGate gate
          printed ← finished world
          printed `shouldSatisfy` any (\line → "closing\tfalse\t" `Text.isPrefixOf` line && "the terrain service is closed" `Text.isInfixOf` line)

  it "refuses a permanently invalid replacement as an ordinary error while the request bank is full, and answers a held identity by the arena's rules" $
    withRigConfig defaultConfig {configDiscovery = oneObligation} $ \rig → do
      let service = rgService rig
          two = "{entry(15, 0, SOIL, AIR), entry(14, 0, SOIL, AIR)}"
          asked label expression = "print('" <> label <> "', pcall(api.terrain.replace, A, " <> expression <> ")) "
          busy label expression = "print('" <> label <> "', (select(2, api.terrain.replace(A, " <> expression <> "))).code) "
          full =
            Step
              "bank"
              ( "local n = 0 while api.terrain.cell(A, {x = 0, y = 0, z = 0}) do n = n + 1 end "
                  <> busy "valid" "asking(1, 0, {entry(15, 0, SOIL, AIR)})"
                  <> asked "oversized" ("asking(2, 0, " <> two <> ")")
                  <> asked "unheld material" "asking(3, 0, {entry(15, 0, SOIL, {material = 'ghost', corner_mask = 15})})"
                  <> asked "no corner" "asking(4, 0, {entry(15, 0, SOIL, {material = 'soil', corner_mask = 0})})"
                  <> busy "held" ("asking(5, 0, " <> two <> ")")
                  <> busy "held unheld material" "asking(5, 0, {entry(15, 0, SOIL, {material = 'ghost', corner_mask = 15})})"
                  <> "return nil"
              )
              "return ''"
      (lease, injection) ← publish rig yardSpec
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource (hostScript [replacing "kept" "asking(5, 0, {entry(14, 0, SOIL, SOIL)})", full]))]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          printed ← finished world
          printed `shouldContain` ["valid\tbusy"]
          let refused label why = printed `shouldSatisfy` any (\line → (label <> "\tfalse\t") `Text.isPrefixOf` line && why `Text.isInfixOf` line)
          refused "oversized" "EditTooLarge"
          refused "unheld material" "material the arena does not hold"
          refused "no corner" "no corner"
          -- a held identity is no permanent refusal: its conflict is an ordinary request, which the full bank has no place for
          printed `shouldContain` ["held\tbusy"]
          printed `shouldContain` ["held unheld material\tbusy"]
          slots service lease `shouldReturn` Just (1, 0)

  it "refuses a pair over the one-cell edit limit as an ordinary error while the request bank is full" $
    withRigConfig oneCellConfig $ \rig → do
      let service = rgService rig
          full =
            Step
              "bank"
              ( "while api.terrain.cell(A, {x = 0, y = 0, z = 0}) do end "
                  <> "print('valid', (select(2, api.terrain.replace(A, asking(1, 0, {entry(0, 0, SOIL, SOIL)})))).code) "
                  <> "print('two cells', pcall(api.terrain.replace, A, asking(2, 0, {entry(0, 0, SOIL, SOIL), entry(16, 0, SOIL, SOIL)}))) "
                  <> "return nil"
              )
              "return ''"
      (limitEditCells . modelLimits <$> inspectModel service) `shouldReturn` 1
      (_, injection) ← publish rig yardSpec
      withWorld (counts [(RequestsPerInstance, 2), (RequestsPerVm, 2)]) (Layout [("lua/main.lua", scriptSource (hostScript [full]))]) $ \world _ runtime →
        withFvm world runtime ((presentationOver rig) {shTerrain = Just (injection, rgSession rig)}) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          printed ← finished world
          printed `shouldContain` ["valid\tbusy"]
          printed `shouldSatisfy` any (\line → "two cells\tfalse\t" `Text.isPrefixOf` line && "EditTooLarge 2 1" `Text.isInfixOf` line)

  it "answers a held identity asked for a cell outside the extent with identity_conflict, and refuses a free one as an ordinary error" $
    withRigConfig tightRigConfig $ \rig → do
      let service = rgService rig
          outside = "{entry(2, 0, SOIL, AIR)}"
          steps =
            [ replacing "kept" "asking(5, 0, {entry(1, 0, SOIL, SOIL)})"
            , replacing "held outside" ("asking(5, 0, " <> outside <> ")")
            , now "free outside" ("pcall(api.terrain.replace, A, asking(6, 0, " <> outside <> "))")
            ]
      withShared rig yardSpec steps [] $ \lease world → do
        printed ← finished world
        printed `shouldContain` ["held outside\tfailure\tidentity_conflict"]
        printed `shouldSatisfy` any (\line → "free outside\tfalse\t" `Text.isPrefixOf` line)
        slots service lease `shouldReturn` Just (1, 0)

  it "reads a bank, the block it uncovers and the column's surface alike natively and in Lua as each edits it, through a stale request, its eviction and reload, a replay, its sealing and its removal" $
    withRigConfig wholeRegionConfig $ \rig → do
      let service = rgService rig
      withShared rig yardSpec bankSteps [] $ \lease world → do
        let at name act = do
              paused world name
              () ← act
              observeStack service lease
            resident = withSnapshot service lease [RegionCoord 1 0 0] (\snapshot → pure (snapshotRevision snapshot, snapshotCell snapshot destination))
        covered ← at "covered" (pure ())
        narrowed ← at "narrowed" $ do
          asked ← narrowAt service lease destination soil (either (error . show) id (mkCornerMask 1)) Nothing >>= either (fail . show) pure
          answer ← await service asked >>= either (fail . show) pure
          removeRevision answer `shouldBe` Revision 2
        refused ← at "refused" (slots service lease `shouldReturn` Just (1, 0))
        paused world "evicted"
        nativeCell service lease 16 1 `shouldReturn` "soil:1"
        resident `shouldReturn` Right (Revision 2, Known bank)
        evictPair service
        reloaded ← at "reloaded" $ do
          -- the script's reads have rebuilt it
          rebuilt ← resident
          rebuilt `shouldBe` Right (Revision 2, Known bank)
          -- an equal quarter's bank still rises here, where a fold along the diagonal is at the base
          [surfaceHeight (cellShapeKey cell) (5 / 8) (5 / 8) | Right (_, Known cell) ← [rebuilt]] `shouldBe` [Right (Just (1 / 8))]
          nativeCell service lease 1 0 `shouldReturn` "air"
          nativeReplace service lease 1 (requestAt 0 [(16, 1, Air, soil), (1, 0, soil, Air)]) `shouldReturn` Right (1, ArenaId 0, Revision 1, True)
          slots service lease `shouldReturn` Just (1, 0)
        sealed ← at "sealed" (pure ())
        removed ← at "removed" (nativeRemove service lease 16 1)
        printed ← finished world
        let seen = [("covered", covered), ("narrowed", narrowed), ("refused", refused), ("reloaded", reloaded), ("sealed", sealed), ("removed", removed)]
            banked = (2, "soil:1/known/known soil:15/known/none", "1:soil:1")
        [(name, (stackContent stack, stackCells stack, stackSurface stack)) | (name, stack) ← seen]
          `shouldBe` [ ("covered", (1, "soil:15/known/none soil:15/unknown/none", "1:soil:15"))
                     , ("narrowed", banked)
                     , ("refused", banked)
                     , ("reloaded", banked)
                     , ("sealed", (3, "soil:15/known/none soil:15/unknown/none", "1:soil:15"))
                     , ("removed", (4, "air/none/known soil:15/known/none", "0:soil:15"))
                     ]
        -- the same bank at the same two revisions, whatever was refused, evicted or replayed
        [refused, reloaded] `shouldBe` [narrowed, narrowed]
        forM_ seen $ \(name, stack) → forM_ (stackLines name stack) $ \line → printed `shouldContain` [line]
        forM_ ["moved\tsuccess\t1 0 1 true", "stale\tfailure\tstale_view", "source reloaded\tsuccess\tair 2", "bank reloaded\tsuccess\tsoil:1 2", "replayed\tsuccess\t1 0 1 true", "sealing\tsuccess\t3 0 3 true"] $ \line →
          printed `shouldContain` [line]
