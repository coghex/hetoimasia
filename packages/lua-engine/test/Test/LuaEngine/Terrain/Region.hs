{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE OverloadedStrings #-}

-- | @api.terrain.region@: one whole region's terrain and discovery copied to Lua at one pair of revisions.
--
-- A Lua copy is compared with the native regional snapshot of the same region at the same revisions, cell by cell through the
-- snapshot's own accessors: both sides make the same run-length digest of the dense arrays. What an example asserts is an outcome (the
-- values, the revisions the reply reports, the accounts the service keeps), never an order or a time. The windows of the borrow are
-- decided by what an example does at a causal gate: a request whose copy is made and whose staging has not happened, and one staged
-- and not yet offered to the arbitration. The balances are read from the service's own structures: its regional borrows, its snapshot
-- charges and its retained bank.
module Test.LuaEngine.Terrain.Region (spec) where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (STM, atomically, check, readTVar)
import Control.DeepSeq (NFData)
import Control.Exception (evaluate, finally)
import Control.Monad (forM_, void, when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (group)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Word (Word64)
import GHC.Generics (Generic)
import Hetoimasia.LuaEngine.Profile (ByteLimit (CopiedValueBytes, DataBytes, SceneInputBytes), Count (Count), CountLimit (CopiedValueElements, LuaIntegerMaximum, SceneSprites), Profile, ProfileSpec (specCounts), fixedM1Profile, profileSpec, validateProfile)
import Hetoimasia.LuaEngine.Terrain (TerrainFacade (tfExtraBindings), TerrainHooks (hookAdmitted), noTerrainHooks, terrainCodesFor)
import Hetoimasia.Scripting.Lua.Registration (Binding, asynchronousNativeRequestIn)
import Hetoimasia.Scripting.Lua.Value (Schema (SRecord, SText), Value (VBoolean, VInteger, VList, VRecord, VText))
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), cornerCell, materialIdString, mkColumn, mkMaterialId, mkZRange, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, composeTile, mkLocalCoord, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec, maxPackedChunkBytes)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), RequestId, Revision (..), mkLimits)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Testing (NativeOp (OpReadAt))
import Hetoimasia.Terrain.Query (Run (..), occupiedCell, occupiedLevel)
import Hetoimasia.Terrain.Shape (Corner (..), cornerMaskValue, mkCornerMask)
import Test.Hspec
import Test.LuaEngine.Facade.Support
import Test.LuaEngine.Request.Profiles (bytesOf, counts)
import Test.LuaEngine.Terrain.Seam
import Test.LuaEngine.Terrain.Support
import Test.Support.Bounded (bounded)

-- The native side ---------------------------------------------------------------------------------------------

-- | The cells of a region in the order of the Lua index @1 + x + 16 * y + 256 * z@: x fastest, then y, then z.
tilesOf ∷ RegionCoord → [TileCoord]
tilesOf region = [either (error . show) id (mkLocalCoord x y z >>= composeTile region) | z ← [0 .. 31], y ← [0 .. 15], x ← [0 .. 15]]

-- | A run-length digest: each run of equal keys as @COUNTxKEY@.
runs ∷ [Text] → Text
runs keys = Text.unwords [Text.pack (show (length same)) <> "x" <> key | same@(key : _) ← group keys]

-- | What the Lua scripts print of a reply ('reportPrelude'), made from a native snapshot through its per-cell accessors.
nativeDigest ∷ RegionSnapshot → RegionCoord → Text
nativeDigest snapshot region =
  Text.unwords
    [ Text.pack (show content)
    , Text.pack (show knowledge)
    , "T"
    , part (regionTerrain snapshot region) [terrainKey (regionCell snapshot tile) | tile ← tilesOf region]
    , "K"
    , part (regionKnowledge snapshot region) [knowledgeKey (regionCellKnowledge snapshot tile) | tile ← tilesOf region]
    ]
  where
    Revision content = regionSnapshotContentRevision snapshot
    Revision knowledge = regionSnapshotKnowledgeRevision snapshot
    part available keys = case available of
      PartReady _ → Text.pack (show (length keys)) <> "[" <> runs keys <> "]"
      _ → "unavailablenil"
    terrainKey = \case
      PartReady cell → cellKey cell
      _ → "missing"
    knowledgeKey = \case
      PartReady (D.CellKnowledge solid hollow) → solidText solid <> "/" <> voidText hollow
      _ → "missing"
    solidText = \case D.NoSolid → "none"; D.SolidKnown → "known"; D.SolidUnknown → "unknown"
    voidText = \case D.NoVoidHere → "none"; D.VoidKnown → "known"; D.VoidUnknown → "unknown"

-- | A cell in the words of the scripts' @tkey@.
cellKey ∷ Cell → Text
cellKey = \case
  Air → "air"
  CornerSolid material mask → Text.pack (materialIdString material) <> ":c" <> Text.pack (show (cornerMaskValue mask))
  CornerExact contents → exactText contents

-- | A native request, admitted and settled with success.
settledNative ∷ Service → IO (Either Refused (Pending a)) → IO a
settledNative svc admit = admit >>= either (fail . show) pure >>= await svc >>= either (fail . show) pure

-- | The native digest of one region, read through a borrow released before it returns.
digestOfRegion ∷ Service → ArenaLease → RegionCoord → IO Text
digestOfRegion svc lease region =
  withRegionSnapshot
    svc
    lease
    [region]
    ( \case
        Right snapshot → evaluate (nativeDigest snapshot region)
        Left settlement → fail ("the native regional snapshot did not settle: " <> show settlement)
    )
    >>= either (fail . show) pure

-- | The retained bank's use, once the service is quiescent.
retainedUse ∷ Service → IO Word64
retainedUse svc = quiescent svc >> fst <$> atomically (inspectRetainedChargesSTM svc)

-- | The service holds nothing for a regional read: no borrow, no snapshot charge, no borrower, and the retained bank where it stood.
balancedAt ∷ Service → Word64 → IO ()
balancedAt svc baseline = do
  (charges, held, use, borrowers) ← holdings svc
  (charges, held, use, borrowers) `shouldBe` (0, 0, baseline, 0)

-- | The same without a baseline: a refused request charged nothing.
nothingHeld ∷ Service → IO ()
nothingHeld svc = do
  (charges, held, _, borrowers) ← holdings svc
  (charges, held, borrowers) `shouldBe` (0, 0, 0)

-- | The service's own accounts of regional reads: the borrows it holds, the snapshot charges in its retained bank, that bank's use, and
-- the borrowers its closure would wait for.
holdings ∷ Service → IO (Int, Int, Word64, Int)
holdings svc = do
  quiescent svc
  charges ← atomically (inspectRegionalSTM svc)
  (use, held) ← atomically (inspectRetainedChargesSTM svc)
  census ← atomically (inspectCensusSTM svc)
  pure (length charges, length held, use, fromIntegral (censusBorrows census))

-- The scripts -------------------------------------------------------------------------------------------------

-- | The Lua every region script shares: the report of a reply, which is the digest 'nativeDigest' makes, and whether the reply's shape
-- is exactly the contract's (its four fields, the two keys of a ready part, a terrain cell with exactly its air, or its material or
-- @corner_data@ and its @corner_mask@ and no @shape@, and a knowledge cell with exactly its two).
reportPrelude ∷ [Text]
reportPrelude =
  [ "local function nkeys(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end"
  , "local function rle(cells, key)"
  , "  local out, prev, n = {}, nil, 0"
  , "  for i = 1, #cells do"
  , "    local k = key(cells[i])"
  , "    if k == prev then n = n + 1 else"
  , "      if prev then out[#out + 1] = n .. 'x' .. prev end"
  , "      prev, n = k, 1"
  , "    end"
  , "  end"
  , "  if prev then out[#out + 1] = n .. 'x' .. prev end"
  , "  return table.concat(out, ' ')"
  , "end"
  ]
  <> exactPrelude <>
  [ "local function tkey(c) if c.air then return 'air' end return exact(c) or c.material .. ':c' .. c.corner_mask end"
  , "local function kkey(c) return c.solid .. '/' .. c.void end"
  , "local function part(p, key) if p.state == 'ready' then return #p.cells .. '[' .. rle(p.cells, key) .. ']' end return p.state .. tostring(p.cells) end"
  , "local function wellformed(v)"
  , "  if nkeys(v) ~= 4 then return false end"
  , "  for _, p in ipairs({ v.terrain, v.knowledge }) do"
  , "    if p.state == 'ready' then if nkeys(p) ~= 2 or #p.cells ~= 8192 then return false end"
  , "    elseif p.state ~= 'unavailable' or nkeys(p) ~= 1 then return false end"
  , "  end"
  , "  for _, c in ipairs(v.terrain.cells or {}) do if nkeys(c) ~= (c.air and 1 or 3) or (not c.air and (c.shape ~= nil or c.corner_mask == nil)) then return false end end"
  , "  for _, c in ipairs(v.knowledge.cells or {}) do if nkeys(c) ~= 2 then return false end end"
  , "  return true"
  , "end"
  , "local function report(v)"
  , "  return v.content_revision .. ' ' .. v.knowledge_revision .. ' T ' .. part(v.terrain, tkey) .. ' K ' .. part(v.knowledge, kkey) .. ' ' .. tostring(wellformed(v))"
  , "end"
  , "local R0 = {x = 0, y = 0, z = 0}"
  ]

-- | The materials of the shaped ground.
data Shaped = Rock | Slab | Ore | Loam
  deriving stock (Bounded, Enum, Eq, Generic)
  deriving anyclass (NFData)

shapedName ∷ Shaped → String
shapedName = \case
  Rock → "stone"
  Slab → "slab"
  Ore → "ore"
  -- a name whose characters are of two and three bytes, which no ground holds and an edit may ask for
  Loam → "γῆ"

-- | Stone up to level 8, a cave along X at level 5 beside a sloped slab whose empty side faces nothing the cave reaches (a known
-- solid over an unknown void, once the cave is opened to the sky by removing the shaft that 'shaftSteps' removes), and one floating shaped ore
-- cell at (3, 5, 9), where a transposed axis of the dense array's index would show: its column's sky is above it, every other at level 8.
shapedGround ∷ GeneratorSpec Shaped
shapedGround = cellGround shapedName Rock (-32, 10) (\x y → if (x, y) == (3, 5) then 10 else 8) $ \x y z → case (x, y, z) of
  (_, 1, 5) | x >= 1 && x <= 7 → Nothing
  (4, 0, 5) → Just (Slab, maskShape 12)
  (3, 5, 9) → Just (Ore, maskShape 3)
  _ | z < 8 → Just (Rock, FullBlock)
  _ → Nothing

-- | The removal of the shaft from the cave to the sky: three edits, after which discovery knows the cave.
shaftSteps ∷ [Step]
shaftSteps = [Step ("shaft " <> Text.pack (show z)) ("return api.terrain.remove(A, {x = 0, y = 1, z = " <> Text.pack (show z) <> "})") "return tostring(v.changed)" | z ← [5 .. 7 ∷ Int]]

-- | The wait at which the example reads the native side, with the arena quiet.
quietStep ∷ Text → Step
quietStep name = Step name ("TEST_WAIT(" <> Text.pack (show (Text.unpack name)) <> ") return nil") "return ''"

-- | A region read of this label and region, reported by 'report'.
readStep ∷ Text → Text → Step
readStep label region = Step label ("return api.terrain.region(A, " <> region <> ")") "return report(v)"

-- | The line a read prints: its label, the status and the digest.
readLine ∷ Text → Text → Text
readLine label digest = label <> "\tsuccess\t" <> digest <> " true"

-- | The example's side of a @TEST_WAIT(name)@: the script has reached it, the service is quiet, this is done, and the script goes on.
atWait ∷ Rig → (STM Bool → IO ()) → Text → IO a → IO a
atWait rig drive name action = do
  drive (elem ("entered " <> name) <$> readTVar (rgTrace rig))
  quiescent (rgService rig)
  made ← action
  signalRig rig name
  pure made

-- | A script, run as one instance in a VM of this shape over the rig, for the body.
withScript ∷ Rig → Profile → (Rig → VmShape) → Script → (World → Fvm → IO a) → IO a
withScript rig profile over steps body =
  withWorld profile (Layout [("lua/main.lua", scriptSource steps)]) $ \world _ runtime →
    withFvm world runtime (over rig) $ \fvm → do
      _ ← spawn world fvm "modules-test" mainPath
      body world fvm

-- | A script whose one purpose is to print a line, and when it has, @done@.
finished ∷ World → IO [Text]
finished world = do
  stepUntil world (elem "done" <$> outLinesSTM world)
  outLines world

-- The examples ------------------------------------------------------------------------------------------------

spec ∷ Spec
spec = describe "Lua regional read" $ do
  copySpec
  narrowSpec
  cornerSpec
  overlaidSpec
  exactSpec
  unavailableSpec
  limitsSpec
  refusalSpec
  ownershipSpec
  balanceSpec
  windowSpec
  ceilingSpec
  retirementSpec
  admissionSpec

-- | The copy itself: a fresh record equal to the native snapshot, at the revisions it reports.
copySpec ∷ Spec
copySpec =
  it "copies one region to a fresh record that equals the native snapshot at the same revisions, before and after an edit, from a gameplay instance" $
    withRig $ \rig → do
      host ← openHost rig "main" shapedGround
      let svc = rgService rig
          native = digestOfRegion svc (hostLease host)
          origin = RegionCoord 0 0 0
          steps =
            stepsScript
              (attachNamed "main")
              reportPrelude
              ( [quietStep "hidden", readStep "region hidden" "R0"]
                  <> shaftSteps
                  <> [ quietStep "quiet"
                     , Step
                         "region0"
                         "return api.terrain.region(A, R0)"
                         "local o = v.terrain.cells[1 + 3 + 16 * 5 + 256 * 9] local text = report(v) .. ' ' .. o.material .. ':' .. o.corner_mask .. ' ' .. tostring(v.terrain.cells[1 + 4 + 16 * 5 + 256 * 9].air) v.content_revision = 99 o.material = 'junk' v.terrain.cells[1] = nil v.knowledge.cells = nil return text"
                     , readStep "region again" "R0"
                     , readStep "region below" "{x = -1, y = 0, z = -1}"
                     , Step "edit" "return api.terrain.remove(A, {x = 3, y = 1, z = 0})" "return tostring(v.changed)"
                     , quietStep "edited"
                     , readStep "region edited" "R0"
                     ]
              )
      withScript rig fixedM1Profile gameplayOver steps $ \world fvm → do
        let go = tickUntil fvm
        hidden ← atWait rig go "hidden" (native origin)
        (opened, below) ← atWait rig go "quiet" ((,) <$> native origin <*> native (RegionCoord (-1) 0 (-1)))
        edited ← atWait rig go "edited" (native origin)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        printed `shouldContain` [readLine "region hidden" hidden]
        -- the ore cell at local (3, 5, 9) is element 1 + 3 + 16 * 5 + 256 * 9 of the dense array and its neighbour is air; and what the
        -- script then did to the record it was given is in no later copy
        printed `shouldContain` [readLine "region0" opened <> " ore:3 true", readLine "region again" opened]
        printed `shouldContain` [readLine "region below" below]
        printed `shouldContain` [readLine "region edited" edited]
        below `shouldSatisfy` ("T 8192[8192xstone:c15]" `Text.isInfixOf`)
        -- the cave is air nobody knows of until the shaft opens it
        hidden `shouldSatisfy` ("none/unknown" `Text.isInfixOf`)
        opened `shouldSatisfy` (not . ("none/unknown" `Text.isInfixOf`))
        -- the edit is in the copy that follows it: another version
        edited `shouldNotBe` opened
        -- the ramp is a known solid over an unknown void in what Lua read, as it is in the native snapshots
        [opened, edited] `shouldSatisfy` all ("known/unknown" `Text.isInfixOf`)

-- | A conditional corner edit made natively on the service a Lua instance shares (its Lua submission is another slice), read back by
-- Lua: the cell and the region it copies answer the corner solid the edit left, equal to the native regional snapshot at the same
-- revisions, and the region copy before the edit is the one the earlier version made.
narrowSpec ∷ Spec
narrowSpec =
  it "reads a native conditional corner edit back as the corner solid it left, on a cell read and a region copy equal to the native snapshot" $
    withRig $ \rig → do
      lease ← hostLease <$> openHost rig "main" shapedGround
      let svc = rgService rig
          steps =
            stepsScript
              (attachNamed "main")
              reportPrelude
              [ quietStep "quiet"
              , readStep "region before" "R0"
              , quietStep "narrowed"
              , readStep "region narrowed" "R0"
              , Step "cell narrowed" "return api.terrain.cell(A, R0)" "return tkey(v)"
              ]
          here = either (error . show) id (tileCoord 0 0 0)
          mask n = either (error . show) id (mkCornerMask n)
      withScript rig fixedM1Profile presentationOver steps $ \world _ → do
        let go = stepUntil world
        preEdit ← atWait rig go "quiet" $ digestOfRegion svc lease (RegionCoord 0 0 0)
        narrowed ← atWait rig go "narrowed" $ do
          observed ← cellValue <$> settledNative svc (cellAt svc lease here)
          let firstCell = case observed of
                CornerSolid material _ → cornerCell material (mask 14)
                other → error ("not a corner solid: " <> show other)
          void (settledNative svc (narrowAt svc lease here observed (mask 14) Nothing))
          void (settledNative svc (narrowAt svc lease here firstCell (mask 8) Nothing))
          digestOfRegion svc lease (RegionCoord 0 0 0)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        printed `shouldContain` [readLine "region before" preEdit]
        printed `shouldContain` [readLine "region narrowed" narrowed]
        printed `shouldContain` ["cell narrowed\tsuccess\tstone:c8"]
        narrowed `shouldNotBe` preEdit
        narrowed `shouldSatisfy` ("stone:c8" `Text.isInfixOf`)

-- | Corner solids side by side at level 5 of a stone block eight levels deep: two slopes, a full block, a ramp, an air cell and a
-- diagonal pair; and a stack at (3, 6) of a full block, the two slopes and the ramp, one above another up to level 9.
cornerGround ∷ GeneratorSpec Shaped
cornerGround = cellGround shapedName Rock (0, 9) (\x y → if (x, y) == (3, 6) then 9 else 8) $ \x y z → case (x, y, z) of
  (3, 5, 5) → Just (Slab, maskShape 9)
  (4, 5, 5) → Just (Slab, maskShape 3)
  (5, 5, 5) → Just (Slab, maskShape 15)
  (6, 5, 5) → Just (Slab, maskShape 12)
  (7, 5, 5) → Nothing
  (8, 5, 5) → Just (Slab, maskShape 5)
  (3, 6, 5) → Just (Slab, maskShape 15)
  (3, 6, 6) → Just (Slab, maskShape 9)
  (3, 6, 7) → Just (Slab, maskShape 3)
  (3, 6, 8) → Just (Slab, maskShape 12)
  _ | z < 8 → Just (Rock, FullBlock)
  _ → Nothing

-- | A solid replies with @material@ and @corner_mask@ and no @shape@, and air with neither, on a cell, a column, a surface and a region
-- read alike; the region copy equals the native snapshot's.
cornerSpec ∷ Spec
cornerSpec =
  it "replies with corner_mask and never shape, on cell, column, surface and region reads, equal to the native snapshot" $
    withRig $ \rig → do
      let svc = rgService rig
          cellStep ∷ Text → Int → Int → Int → Step
          cellStep label x y z = Step label ("return api.terrain.cell(A, {x = " <> n x <> ", y = " <> n y <> ", z = " <> n z <> "})") "return ctext(v)"
          n = Text.pack . show
          steps =
            stepsScript (attachNamed "shared") (reportPrelude <> cornerPrelude) (
              [ cellStep "corner slope" 3 5 5
              , cellStep "second slope" 4 5 5
              , cellStep "corner block" 5 5 5
              , cellStep "ramp" 6 5 5
              , cellStep "air cell" 7 5 5
              , cellStep "diagonal pair" 8 5 5
              , Step "column" "return api.terrain.column(A, {x = 3, y = 6, z_min = 4, z_max = 10})" "return runtext(v)"
              , Step "surface" "return api.terrain.surface(A, {x = 3, y = 6})" "return stext(v)"
              , Step "surface of a stone column" "return api.terrain.surface(A, {x = 4, y = 5})" "return stext(v)"
              , readStep "region" "R0"
              ])
      withHostedArena rig cornerGround steps $ \world creator → do
        printed ← finished world
        native ← digestOfRegion svc creator (RegionCoord 0 0 0)
        let line label text = label <> "\tsuccess\t" <> text
        printed `shouldContain` [line "corner slope" "false slab nil 9 4"]
        printed `shouldContain` [line "second slope" "false slab nil 3 4"]
        printed `shouldContain` [line "corner block" "false slab nil 15 4"]
        printed `shouldContain` [line "ramp" "false slab nil 12 4"]
        printed `shouldContain` [line "air cell" "true nil nil nil 2"]
        printed `shouldContain` [line "diagonal pair" "false slab nil 5 4"]
        -- one material with the masks 15, 9, 3 and 12, three of them slopes one above another, is four runs, never joined
        printed
          `shouldContain` [ line
                              "column"
                              "4:5:false:stone:nil:15:5 5:6:false:slab:nil:15:5 6:7:false:slab:nil:9:5 7:8:false:slab:nil:3:5 8:9:false:slab:nil:12:5 9:10:true:nil:nil:nil:3"
                          ]
        printed `shouldContain` [line "surface" "true 8 slab nil 12 5"]
        -- a column that tops out at the stone layer reports its corner mask
        printed `shouldContain` [line "surface of a stone column" "true 7 stone nil 15 5"]
        -- the region copy equals what the native snapshot holds, a corner solid keyed by its mask
        printed `shouldContain` [readLine "region" native]
        native `shouldSatisfy` ("xslab:c9" `Text.isInfixOf`)
        native `shouldSatisfy` ("xslab:c12" `Text.isInfixOf`)
        native `shouldSatisfy` ("xslab:c3" `Text.isInfixOf`)

-- | A presentation instance over an arena the host opened as @shared@, for the body, which is given the host's own lease on it.
withHostedArena ∷ (Bounded m, Enum m, NFData m) ⇒ Rig → GeneratorSpec m → Script → (World → ArenaLease → IO a) → IO a
withHostedArena rig ground steps body = do
  creator ← hostLease <$> openHost rig "shared" ground
  withScript rig fixedM1Profile presentationOver steps (\world _ → body world creator)

-- | The Lua that reads a corner reply: the discriminators a record carries, and its keys.
cornerPrelude ∷ [Text]
cornerPrelude =
  [ "local function ctext(c) return tostring(c.air) .. ' ' .. tostring(c.material) .. ' ' .. tostring(c.shape) .. ' ' .. tostring(c.corner_mask) .. ' ' .. nkeys(c) end"
  , "local function runtext(v)"
  , "  local out = {}"
  , "  for _, r in ipairs(v.runs) do"
  , "    out[#out + 1] = r.z_min .. ':' .. r.z_max .. ':' .. tostring(r.air) .. ':' .. tostring(r.material) .. ':' .. tostring(r.shape) .. ':' .. tostring(r.corner_mask) .. ':' .. nkeys(r)"
  , "  end"
  , "  return table.concat(out, ' ')"
  , "end"
  , "local function stext(v) return tostring(v.occupied) .. ' ' .. tostring(v.z) .. ' ' .. tostring(v.material) .. ' ' .. tostring(v.shape) .. ' ' .. tostring(v.corner_mask) .. ' ' .. nkeys(v) end"
  ]

-- | An exact cell, a masked cell and an air cell the edits retained, each at coordinates that differ along every axis, so
-- that the copy's runs reach Lua's dense array in its own order: x fastest, then y, then z.
overlaidSpec ∷ Spec
overlaidSpec =
  it "copies exact, masked and air cells the edits retained to their places in the dense array, x fastest" $
    withRig $ \rig → do
      let svc = rgService rig
          place ∷ Integer → Integer → Integer → TileCoord
          place x y z = either (error . show) id (tileCoord x y z)
          index ∷ Int → Int → Int → Text
          index x y z = "tkey(v.terrain.cells[" <> Text.pack (show (1 + x + 16 * y + 256 * z)) <> "])"
          slab = either (error . show) id (mkMaterialId "slab")
          mask n = either (error . show) id (mkCornerMask n)
          operation = maybe (error "not an operation identity") id (mkOperationId 1)
          request =
            either (error . show) id $
              mkReceiptRequest (ArenaId 0) (Revision 0) [ReceiptEntry (place 3 5 20) Air (cornerCell slab (mask 9))]
          steps =
            stepsScript
              (attachNamed "shared")
              (reportPrelude <> cornerPrelude)
              [ quietStep "edited"
              , Step
                  "region"
                  "return api.terrain.region(A, {x = 0, y = 0, z = 0})"
                  ("return report(v) .. ' ' .. " <> index 3 5 20 <> " .. ' ' .. " <> index 6 2 7 <> " .. ' ' .. " <> index 9 4 7 <> " .. ' ' .. " <> index 5 3 20)
              ]
      withHostedArena rig cornerGround steps $ \world creator → do
        let go = stepUntil world
        native ← atWait rig go "edited" $ do
          _ ← settledNative svc (replaceAt svc creator operation request)
          observed ← cellValue <$> settledNative svc (cellAt svc creator (place 6 2 7))
          _ ← settledNative svc (narrowAt svc creator (place 6 2 7) observed (mask 14) Nothing)
          _ ← settledNative svc (removeAt svc creator (place 9 4 7) Nothing)
          -- discovery drains what the edits opened: both sides read one knowledge revision
          quiescent svc
          digestOfRegion svc creator (RegionCoord 0 0 0)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        printed `shouldContain` [readLine "region" native <> " slab:c9 stone:c14 air air"]

-- | Exact contents written, read and narrowed by a script, each reading beside the native one of the same revision.
exactSpec ∷ Spec
exactSpec =
  it "writes, reads and narrows exact corner contents as the native client reads them: on cell, column, surface and region, with runs apart by one fill, survivors kept and one material full at every corner an ordinary solid" $
    withRigConfig (accepting defaultConfig) $ \rig → do
      host ← openAccepting rig (arenaName rig "modules-test" "main") shapedGround
      let svc = rgService rig
          creator = hostLease host
          at x y z = "{x = " <> n x <> ", y = " <> n y <> ", z = " <> n z <> "}"
          n = Text.pack . show @Integer
          place x y z = either (error . show) id (tileCoord x y z)
          entry x y z observed final = "{x = " <> n x <> ", y = " <> n y <> ", z = " <> n z <> ", observed = " <> observed <> ", final = " <> final <> "}"
          replacing label op revision entries = Step label ("return api.terrain.replace(A, {operation = " <> n op <> ", incarnation = 0, revision = " <> n revision <> ", cells = {" <> Text.intercalate ", " entries <> "}})") "return tostring(v.changed) .. ' ' .. v.revision"
          cellOf label x y z = Step label ("return api.terrain.cell(A, " <> at x y z <> ")") "return tkey(v) .. ' ' .. nkeys(v)"
          narrowing label observed target = Step label ("return api.terrain.narrow(A, " <> at 5 4 7 <> ", " <> observed <> ", " <> n target <> ")") "return tostring(v.changed) .. ' ' .. v.revision"
          steps =
            stepsScript
              (attachNamed "main")
              ( reportPrelude
                  <> [ "local ROCK = {material = 'stone', corner_mask = 15}"
                     , "local function mixed(fill) return {corner_mask = 15, corners = {nw = {material = 'stone', fill = 'full'}, ne = {material = 'γῆ', fill = fill}, se = {material = 'slab', fill = 'full'}, sw = {material = 'γῆ', fill = 15}}} end"
                     ]
              )
              [ quietStep "generated"
              , replacing "placed" 1 0 [entry 5 4 7 "ROCK" "mixed(3)", entry 5 4 6 "ROCK" "mixed(4)"]
              , -- one more level of the lower contents, and one material full at every raised corner, stated by corners on both sides
                replacing
                  "joined and collapsed"
                  2
                  1
                  [ entry 5 4 5 "ROCK" "mixed(4)"
                  , entry 6 4 7 "{corner_mask = 15, corners = {nw = {material = 'stone', fill = 'full'}, ne = {material = 'stone', fill = 'full'}, se = {material = 'stone', fill = 'full'}, sw = {material = 'stone', fill = 'full'}}}" "{corner_mask = 3, corners = {nw = {material = 'slab', fill = 'full'}, ne = {material = 'slab', fill = 'full'}}}"
                  ]
              , cellOf "upper" 5 4 7
              , cellOf "lower" 5 4 6
              , cellOf "collapsed" 6 4 7
              , Step "column" "return api.terrain.column(A, {x = 5, y = 4, z_min = 3, z_max = 10})" "local o = {} for i, r in ipairs(v.runs) do o[i] = r.z_min .. '-' .. r.z_max .. '|' .. tkey(r) end return table.concat(o, ' ')"
              , Step "surface" "return api.terrain.surface(A, {x = 5, y = 4})" "return v.z .. '|' .. tkey(v) .. ' ' .. nkeys(v)"
              , quietStep "placed quiet"
              , readStep "region" "R0"
              , narrowing "another fill" "mixed(4)" 10
              , narrowing "undeclared material" "{corner_mask = 15, corners = {nw = {material = 'ghost', fill = 1}, ne = {material = 'γῆ', fill = 3}, se = {material = 'slab', fill = 'full'}, sw = {material = 'γῆ', fill = 15}}}" 10
              , cellOf "kept" 5 4 7
              , narrowing "two survive" "mixed(3)" 10
              , cellOf "survivors" 5 4 7
              , narrowing "one survives" "{corner_mask = 10, corners = {ne = {material = 'γῆ', fill = 3}, sw = {material = 'γῆ', fill = 15}}}" 8
              , cellOf "survivor" 5 4 7
              , quietStep "narrowed quiet"
              , readStep "region narrowed" "R0"
              , narrowing "none survives" "{corner_mask = 8, corners = {sw = {material = 'γῆ', fill = 15}}}" 0
              , cellOf "cleared" 5 4 7
              , -- the survivor of a mixed cell may be the ordinary solid
                Step "to one material" ("return api.terrain.narrow(A, " <> at 5 4 6 <> ", mixed(4), 1)") "return tostring(v.changed) .. ' ' .. v.revision"
              , cellOf "one material" 5 4 6
              ]
          native x y z = cellKey . cellValue <$> settledNative svc (cellAt svc creator (place x y z))
          mixed fill = [(NorthWest, "stone", FullCorner), (NorthEast, "γῆ", PartialCorner fill), (SouthEast, "slab", FullCorner), (SouthWest, "γῆ", PartialCorner 15)]
          four fill = "nw=stone:full,ne=γῆ:" <> n fill <> ",se=slab:full,sw=γῆ:15"
      withScript rig fixedM1Profile presentationOver steps $ \world _ → do
        let go = stepUntil world
            line label text = label <> "\tsuccess\t" <> text
        atWait rig go "generated" (pure ())
        (region, column, surface, cells) ← atWait rig go "placed quiet" $ do
          region ← digestOfRegion svc creator (RegionCoord 0 0 0)
          column ← settledNative svc (columnAt svc creator (either (error . show) id (mkColumn 5 4)) (either (error . show) id (mkZRange 3 10)))
          surface ← settledNative svc (surfaceAt svc creator (either (error . show) id (mkColumn 5 4)))
          cells ← mapM (\(x, z) → native x 4 z) [(5, 7), (5, 6), (6, 7)]
          found ← cellValue <$> settledNative svc (cellAt svc creator (place 5 4 7))
          found `shouldBe` exactCell (mixed 3)
          pure (region, column, surface, cells)
        narrowed ← atWait rig go "narrowed quiet" $ do
          native 5 4 7 `shouldReturn` "sw=γῆ:15"
          digestOfRegion svc creator (RegionCoord 0 0 0)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        cells `shouldBe` [four 3, four 4, "slab:c3"]
        printed `shouldContain` ["placed\tsuccess\ttrue 1", "joined and collapsed\tsuccess\ttrue 2"]
        printed `shouldContain` [line label (cell <> " 4") | (label, cell) ← zip ["upper", "lower", "collapsed"] cells]
        -- two levels of one mask and the same materials, one fill apart, are two runs; two equal ones are one
        let runText (Run range cell) = n (zRangeLo range) <> "-" <> n (zRangeHi range) <> "|" <> cellKey cell
        Text.unwords (map runText (columnAnswerRuns column)) `shouldBe` Text.unwords ["3-5|stone:c15", "5-7|" <> four 4, "7-8|" <> four 3, "8-10|air"]
        printed `shouldContain` [line "column" (Text.unwords (map runText (columnAnswerRuns column)))]
        [(axisValue (occupiedLevel top), cellKey (occupiedCell top)) | Just top ← [surfaceTop surface]] `shouldBe` [(7, four 3)]
        printed `shouldContain` [line "surface" ("7|" <> four 3 <> " 5")]
        printed `shouldContain` [readLine "region" region]
        region `shouldSatisfy` (("1x" <> four 3) `Text.isInfixOf`)
        -- a narrowing that observed another fill changes nothing, and one that observed the cell keeps what it does not clear
        printed `shouldContain` ["another fill\tfailure\tstale_view", "undeclared material\tfailure\tstale_view", line "kept" (four 3 <> " 4"), "two survive\tsuccess\ttrue 3"]
        printed `shouldContain` [line "survivors" "ne=γῆ:3,sw=γῆ:15 4", "one survives\tsuccess\ttrue 4", line "survivor" "sw=γῆ:15 4"]
        printed `shouldContain` [readLine "region narrowed" narrowed]
        printed `shouldContain` ["none survives\tsuccess\ttrue 5", line "cleared" "air 2", "to one material\tsuccess\ttrue 6", line "one material" "stone:c1 4"]

-- | A failed page makes unavailable each part that needed it, independently of the other, in the copy as in the native snapshot.
unavailableSpec ∷ Spec
unavailableSpec =
  it "reports the knowledge unavailable beside a ready terrain when a page only it needed fails, as the native snapshot does, and both ready once the page reads again" $ do
    faults ← newFaults
    seen ← newIORef []
    withRigPort (accepting defaultConfig) noProbe noTerrainHooks (seamPort faults) $ \rig → do
      lease ← hostLease <$> openAccepting rig (arenaName rig "modules-test" "main") shapedGround
      let -- one removal in each of the 64 columns beside the region: the knowledge of the region reads their runs and its terrain does not
          ring ∷ [(Int, Int)]
          ring = [(-1, y) | y ← [0 .. 15]] <> [(16, y) | y ← [0 .. 15]] <> [(x, -1) | x ← [0 .. 15]] <> [(x, 16) | x ← [0 .. 15]]
          removals = [Step ("remove " <> Text.pack (show (x, y))) ("return api.terrain.remove(A, {x = " <> Text.pack (show x) <> ", y = " <> Text.pack (show y) <> ", z = 0})") "return ''" | (x, y) ← ring]
          steps =
            stepsScript
              (attachNamed "main")
              reportPrelude
              ( removals
                  <> shaftSteps
                  <> [ -- exact contents in the region, which the ready part beside the unavailable one still states
                       Step "exact" "return api.terrain.replace(A, {operation = 1, incarnation = 0, revision = 67, cells = {{x = 9, y = 9, z = 7, observed = {material = 'stone', corner_mask = 15}, final = {corner_mask = 9, corners = {nw = {material = 'ore', fill = 'full'}, sw = {material = 'γῆ', fill = 6}}}}}})" "return tostring(v.changed)"
                     , quietStep "quiet"
                     , Step "faulted" "TEST_WAIT('fault') return api.terrain.region(A, R0)" "return report(v)"
                     , Step "healed" "TEST_WAIT('heal') return api.terrain.region(A, R0)" "return report(v)"
                     ]
              )
          svc = rgService rig
          pagesRead region = do
            earlier ← length <$> nativeOps faults
            _ ← digestOfRegion svc lease region
            ops ← drop earlier <$> nativeOps faults
            pure (Set.fromList [offset | OpReadAt offset _ ← ops])
          unavailable key digest = (key <> " unavailablenil") `Text.isInfixOf` digest
          failing page = addRule faults (-1) (\case OpReadAt offset _ → offset == page; _ → False) (FailWith 5)
      withScript rig fixedM1Profile presentationOver steps $ \world _ → do
        let go = stepUntil world
        -- the pages the region's build reads, and what failing each of them alone makes of the native snapshot's two parts
        outcomes ← atWait rig go "quiet" $ do
          pages ← pagesRead (RegionCoord 0 0 0)
          pages `shouldSatisfy` (not . Set.null)
          forM_ (Set.toList pages) $ \page → do
            clearRules faults
            failing page
            digest ← digestOfRegion svc lease (RegionCoord 0 0 0)
            clearRules faults
            modifyIORef' seen ((page, (unavailable "T" digest, unavailable "K" digest)) :)
          readIORef seen
        -- the parts are independent: a page only the knowledge needed leaves the terrain ready and the knowledge unavailable
        page ← case [candidate | (candidate, (False, True)) ← outcomes] of
          found : _ → pure found
          [] → fail ("no page of the region's build leaves the terrain ready and the knowledge unavailable: " <> show outcomes)
        faulted ← atWait rig go "fault" $ do
          failing page
          digestOfRegion svc lease (RegionCoord 0 0 0)
        healed ← atWait rig go "heal" $ do
          clearRules faults
          digestOfRegion svc lease (RegionCoord 0 0 0)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        printed `shouldContain` [readLine "faulted" faulted]
        printed `shouldContain` [readLine "healed" healed]
        -- the fault made something unavailable and the page that reads again made nothing so
        "unavailable" `Text.isInfixOf` faulted `shouldBe` True
        "unavailable" `Text.isInfixOf` healed `shouldBe` False
        -- the ready terrain part is the native snapshot's, cell for cell, beside the unavailable knowledge (the digests above carry both)
        (unavailable "T" faulted, unavailable "K" faulted) `shouldBe` (False, True)
        faulted `shouldSatisfy` ("1xnw=ore:full,sw=γῆ:6" `Text.isInfixOf`)

-- | The worst-case region on the stock profile, and a profile too tight for it.
limitsSpec ∷ Spec
limitsSpec = do
  it "carries a worst-case region on the stock profile: every cell a corner solid of the longest material" $
    withRig $ \rig → do
      let longest = replicate 64 'm'
          everywhere = cellGround (\() → longest) () (0, 32) (\_ _ → 32) (\_ _ _ → Just ((), FullBlock))
          steps = stepsScript (attachNamed "shared") reportPrelude [readStep "region" "R0"]
      withHostedArena rig everywhere steps $ \world creator → do
        printed ← finished world
        native ← digestOfRegion (rgService rig) creator (RegionCoord 0 0 0)
        printed `shouldContain` [readLine "region" native]
        -- all 8,192 cells of the terrain part are the one solid
        native `shouldSatisfy` Text.isInfixOf ("T 8192[8192x" <> Text.replicate 64 "m" <> ":c15]")
  it "admits the worst region of an arena that accepts exact contents at exactly the bytes its reply takes, 268 of compact text in every cell beside ready knowledge, carries and decodes that reply, and refuses it one byte below, where an ordinary arena's is still served" $
    withRigConfig (accepting defaultConfig) $ \rig → do
      _ ← openAccepting rig (arenaName rig "modules-test" "exact") (widestGround 1)
      _ ← openHost rig "main" yardGround
      let steps more =
            stepsScript
              (attachNamed "main")
              exactPrelude
              ( [ Step "exact" "return api.terrain.attach('exact')" "return 'ok'"
                , Step "ordinary" "return api.terrain.region(A, {x = 0, y = 0, z = 0})" "return v.terrain.state"
                ]
                  <> more
              )
          -- the service's own reply, taken at the limit: the region with one cell of the greatest contents, which the script wrote
          settled =
            [ Step "inc" "return api.terrain.incarnation(V['exact'])" "return ''"
            , Step "written" "local function full(n) return {material = string.rep('m', 63) .. n, fill = 'full'} end return api.terrain.replace(V['exact'], {operation = 1, incarnation = V.inc.incarnation, revision = 0, cells = {{x = 3, y = 0, z = 0, observed = {material = string.rep('m', 63) .. '0', corner_mask = 15}, final = {corner_mask = 15, corners = {nw = full('0'), ne = full('1'), se = full('2'), sw = full('3')}}}}})" "return tostring(v.changed)"
            , Step "worst" "return api.terrain.region(V['exact'], {x = 0, y = 0, z = 0})" "local n, found = 0, nil for i, c in ipairs(v.terrain.cells) do local said = exact(c) if said then n = n + 1 found = i .. ' ' .. said end end return v.content_revision .. ' ' .. #v.terrain.cells .. ' ' .. #v.knowledge.cells .. ' ' .. n .. ' ' .. tostring(found)"
            ]
          refused = Step "worst" "print('worst', pcall(api.terrain.region, V['exact'], {x = 0, y = 0, z = 0})) return nil" "return ''"
          reply = Step "reply" "local v, first, n = TEST_WIDEST().value, nil, 0 for _, c in ipairs(v.terrain.cells) do first = first or exact(c) if #c.corner_data == 268 and exact(c) == first then n = n + 1 end end print('reply', n, #v.knowledge.cells, first) return nil" "return ''"
          widestOver over = (presentationOver over {rgFacade = (rgFacade over) {tfExtraBindings = widestFixture : tfExtraBindings (rgFacade over)}}) {shInitialChunks = shInitialChunks (presentationOver over) <> ["TEST_WIDEST = hetoimasia_engine.terrain_test_widest"]}
          run bytes more = withScript rig (bytesOf [(CopiedValueBytes, fromIntegral bytes), (DataBytes, 65536), (SceneInputBytes, 65536)]) widestOver (steps more) (\world _ → finished world)
      atBound ← run widestRegionBytes (settled <> [reply])
      atBound `shouldContain` ["written\tsuccess\ttrue", "worst\tsuccess\t1 8192 8192 1 4 " <> cellKey (widestCell FullCorner)]
      atBound `shouldContain` ["reply\t8192\t8192\t" <> cellKey (widestCell FullCorner)]
      below ← run (widestRegionBytes - 1) [refused]
      below `shouldSatisfy` any (\line → "worst\tfalse" `Text.isPrefixOf` line && "copied-value limits cannot carry" `Text.isInfixOf` line)
      forM_ [atBound, below] (`shouldContain` ["ordinary\tsuccess\tready"])
      nothingHeld (rgService rig)
  it "refuses a region before admission, as an ordinary error that takes no request place, on a profile whose copied-value limits cannot carry the worst reply" $
    withRig $ \rig → do
      _ ← openHost rig "main" yardGround
      let checks =
            script
              { scPrelude = terrainPrelude
              , scInit = ["self.open = api.terrain.attach('main')"]
              , scUpdate =
                  [ "if not self.ran then"
                  , "  local t = settle(api, self.open)"
                  , "  if t then"
                  , "    self.ran = true"
                  , "    local A = t.value"
                  , "    " <> caseLua (Case "region" "api.terrain.region(A, {x = 0, y = 0, z = 0})" (Refused ["copied-value limits cannot carry"]))
                  , "    " <> caseLua (Case "cell" "api.terrain.cell(A, {x = 0, y = 0, z = 0})" Accepted)
                  , "    for i = 1, 20 do pcall(api.terrain.region, A, {x = 0, y = 0, z = 0}) end"
                  , "    local taken = 0"
                  , "    for i = 1, 16 do if api.terrain.cell(A, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
                  , "    print('places after the refusals', taken)"
                  , "    print('done')"
                  , "  end"
                  , "end"
                  ]
              }
      withScript rig tightProfile presentationOver checks $ \world _ → do
        printed ← finished world
        checkCases [Case "region" "" (Refused ["copied-value limits cannot carry"]), Case "cell" "" Accepted] printed
        -- the cell read of the case holds one place; the twenty refusals held none
        printed `shouldContain` ["places after the refusals\t15"]
        nothingHeld (rgService rig)

-- | A fixture that hands a script, across the bridge a taken reply crosses, a region reply of the greatest size: both parts ready, and in every
-- terrain cell four corners of the longest names. No ground is written cell by cell to hold it.
widestFixture ∷ Binding
widestFixture =
  asynchronousNativeRequestIn "terrain_test_widest" [] [SRecord [("status", SText), ("value", terrainRegionValueSchema)]] $ \_ _ →
    pure
      [ VRecord
          [ ("status", VText "success")
          , ( "value"
            , VRecord
                [ ("content_revision", VInteger maxBound)
                , ("knowledge_revision", VInteger maxBound)
                , ("terrain", part (VRecord [("air", VBoolean False), ("corner_mask", VInteger 15), ("corner_data", VText (Text.concat ["64" <> name <> "0" | name ← widestNames]))]))
                , ("knowledge", part (VRecord [("solid", VText "unknown"), ("void", VText "unknown")]))
                ]
            )
          ]
      ]
  where
    part cell = VRecord [("state", VText "ready"), ("cells", VList (replicate 8192 cell))]

-- | The encoding of the largest reply of an arena that accepts exact contents, as a script takes it. A table is 5 bytes, an entry of a list
-- 9 more and a field 5 and its name; a text is 5 and its bytes, an integer 9 and a boolean 1.
widestRegionBytes ∷ Int
widestRegionBytes = envelope + 8192 * (9 + terrainCell) + 8192 * (9 + knowledgeCell)
  where
    field name size = 5 + length (name ∷ String) + size
    text bytes = 5 + bytes
    terrainCell = 5 + field "air" 1 + field "corner_mask" 9 + field "corner_data" (text 268)
    knowledgeCell = 5 + field "solid" (text 7) + field "void" (text 7)
    part = 5 + field "state" (text 5) + field "cells" 5
    value = 5 + field "content_revision" 9 + field "knowledge_revision" 9 + field "terrain" part + field "knowledge" part
    envelope = 5 + field "status" (text 7) + field "value" value

-- | The stock profile with a copied-value element limit under the worst region's 57,355.
tightProfile ∷ Profile
tightProfile = either (error . ("the tight profile is invalid: " <>) . show) id (validateProfile base {specCounts = tighter})
  where
    base = profileSpec fixedM1Profile
    tighter limit = case limit of
      CopiedValueElements → Count 50000
      SceneSprites → Count 512
      _ → specCounts base limit

-- | What a script may hand the call, and what the service's own configuration refuses before any bank is asked.
refusalSpec ∷ Spec
refusalSpec = do
  it "declares the arena's closure and the generator's failure as the expected failures of the kind, and no storage code: an unreadable page is an unavailable part" $
    terrainCodesFor "terrain_region" `shouldBe` ["arena_closed", "generator_failure"]
  it "refuses every bad address, shape and released handle as an ordinary error before admission, and takes no request place" $
    withRig $ \rig → do
      mapM_ (\name → openHost rig name yardGround) ["main", "gone"]
      let cases =
            [ Case "colon call" "api.terrain:region(A, R0)" (Refused ["terrain_region"])
            , Case "no arguments" "api.terrain.region()" (Refused ["expected 2 values, found 0"])
            , Case "one argument" "api.terrain.region(A)" (Refused ["expected 2 values, found 1"])
            , Case "three arguments" "api.terrain.region(A, R0, nil)" (Refused ["expected 2 values, found 3"])
            , Case "handle a string" "api.terrain.region('x', R0)" (Refused ["expected capability"])
            , Case "region a number" "api.terrain.region(A, 5)" (Refused ["expected record"])
            , Case "region without z" "api.terrain.region(A, {x = 0, y = 0})" (Refused ["z"])
            , Case "region with an extra field" "api.terrain.region(A, {x = 0, y = 0, z = 0, w = 1})" (Refused ["w"])
            , Case "x a float" "api.terrain.region(A, {x = 0.0, y = 0, z = 0})" (Refused ["a float where an integer is declared"])
            , Case "y a string" "api.terrain.region(A, {x = 0, y = '0', z = 0})" (Refused ["expected integer"])
            , Case "x above the last region" "api.terrain.region(A, {x = 1 << 58, y = 0, z = 0})" (Refused ["x is outside the supported region indices"])
            , Case "x below the first region" "api.terrain.region(A, {x = -(1 << 58) - 1, y = 0, z = 0})" (Refused ["x is outside the supported region indices"])
            , Case "y above the last region" "api.terrain.region(A, {x = 0, y = 1 << 58, z = 0})" (Refused ["y is outside the supported region indices"])
            , Case "z above the last region" "api.terrain.region(A, {x = 0, y = 0, z = 1 << 57})" (Refused ["z is outside the supported region indices"])
            , Case "z below the first region" "api.terrain.region(A, {x = 0, y = 0, z = -(1 << 57) - 1})" (Refused ["z is outside the supported region indices"])
            , Case "a released handle" "api.terrain.region(G, R0)" (Refused ["handle that has ended"])
            ]
          checks =
            script
              { scPrelude = terrainPrelude <> ["local A, G, R0 = nil, nil, {x = 0, y = 0, z = 0}"]
              , scInit = ["self.open = api.terrain.attach('main')", "self.gone = api.terrain.attach('gone')"]
              , scUpdate =
                  [ "if not self.ran then"
                  , "  self.a = self.a or settle(api, self.open)"
                  , "  self.g = self.g or settle(api, self.gone)"
                  , "  if self.a and self.g then"
                  , "    self.ran = true"
                  , "    A, G = self.a.value, self.g.value"
                  , "    api.terrain.release(G)"
                  ]
                    <> map (("    " <>) . caseLua) cases
                    <> [ "    local taken = 0"
                       , "    for i = 1, 16 do if api.terrain.cell(A, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
                       , "    print('places after the refusals', taken)"
                       , "    print('done')"
                       , "  end"
                       , "end"
                       ]
              }
      withScript rig fixedM1Profile presentationOver checks $ \world _ → do
        printed ← finished world
        checkCases cases printed
        printed `shouldContain` ["places after the refusals\t16"]
        nothingHeld (rgService rig)
  mapM_
    (\(label, config, reason) → it ("refuses every region as an ordinary error, never as busy, from a service " <> label) $ withRigConfig config $ \rig → refusedBy rig reason)
    [ ("whose extent is not a whole region", tightRigConfig, "extent is not a whole region")
    , ("whose hold admits no region", holdless, "hold admits no region")
    ]
  it "answers nil and busy, with a place, a lease and a charge left to nobody, when the retained bank cannot make the reservation" $
    withRigConfig defaultConfig {configRetainedBytes = 600000} $ \rig → do
      _ ← openHost rig "main" yardGround
      let checks =
            script
              { scPrelude = terrainPrelude
              , scInit = ["self.open = api.terrain.attach('main')"]
              , scUpdate =
                  [ "if not self.ran then"
                  , "  local t = settle(api, self.open)"
                  , "  if t then"
                  , "    self.ran = true"
                  , "    local n = select('#', api.terrain.region(t.value, {x = 0, y = 0, z = 0}))"
                  , "    local r, e = api.terrain.region(t.value, {x = 0, y = 0, z = 0})"
                  , "    print('busy', n, r == nil, e.code, type(e.message))"
                  , "    local taken = 0"
                  , "    for i = 1, 16 do if api.terrain.cell(t.value, {x = i, y = 0, z = 0}) ~= nil then taken = taken + 1 end end"
                  , "    print('places after the refusals', taken)"
                  , "    print('done')"
                  , "  end"
                  , "end"
                  ]
              }
      withScript rig fixedM1Profile presentationOver checks $ \world _ → do
        printed ← finished world
        printed `shouldContain` ["busy\t2\ttrue\tbusy\tstring", "places after the refusals\t16"]
        nothingHeld (rgService rig)
  where
    refusedBy rig reason = do
      _ ← openHost rig "main" yardGround
      let cases = [Case "region" "api.terrain.region(A, {x = 0, y = 0, z = 0})" (Refused [reason])]
          checks =
            script
              { scPrelude = terrainPrelude <> ["local A"]
              , scInit = ["self.open = api.terrain.attach('main')"]
              , scUpdate =
                  [ "if not self.ran then"
                  , "  local t = settle(api, self.open)"
                  , "  if t then"
                  , "    self.ran = true"
                  , "    A = t.value"
                  ]
                    <> map (("    " <>) . caseLua) cases
                    <> ["    print('done')", "  end", "end"]
              }
      withScript rig fixedM1Profile presentationOver checks $ \world _ → do
        printed ← finished world
        checkCases cases printed
        nothingHeld (rgService rig)

-- | The service's own limits with a hold that admits no region.
holdless ∷ Config
holdless = defaultConfig {configLimits = either (error . ("the hold-less limits are invalid: " <>) . show) id (mkLimits spec')}
  where
    spec' =
      LimitsSpec
        { specResidentBytes = 256 * 1024 * 1024
        , specEditBytes = 64 * 1024 * 1024
        , specStagingBytes = 128 * 1024 * 1024
        , specLoadJobs = 128
        , specQueuedCommands = 256
        , specPinsPerView = 2
        , specAgingQuanta = 8
        , specQueryRegions = 257
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 0
        , specCameraRegions = 16384
        , specChunkBytes = toInteger maxPackedChunkBytes
        }

-- | A peer's arena handle is refused as an ordinary error, whatever it names.
ownershipSpec ∷ Spec
ownershipSpec =
  it "refuses another instance's arena handle as an ordinary error before admission" $
    withRig $ \rig → do
      _ ← openHost rig "shared" yardGround
      let peers =
            script
              { scPrelude = terrainPrelude <> ["SHARED = {}"]
              , scInit = ["self.s = 0", "if api.instance_id == 'inst-1' then self.q = api.terrain.attach('shared') end"]
              , scUpdate =
                  [ "if api.instance_id == 'inst-1' then"
                  , "  if self.s == 0 then local t = settle(api, self.q) if t then SHARED.arena = t.value self.s = 1 end end"
                  , "else"
                  , "  if SHARED.arena and self.s == 0 then"
                  , "    try('foreign region', api.terrain.region, SHARED.arena, {x = 0, y = 0, z = 0})"
                  , "    print('done') self.s = 1"
                  , "  end"
                  , "end"
                  ]
              }
      withWorld fixedM1Profile (Layout [("lua/main.lua", scriptSource peers)]) $ \world _ runtime →
        withFvm world runtime (presentationOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          _ ← spawn world fvm "modules-test" mainPath
          printed ← finished world
          printed `shouldContain` ["foreign region => false ; hetoimasia_engine.terrain_region: the arena belongs to another instance"]
          nothingHeld (rgService rig)

-- | What the service keeps for a copy that succeeded and is not taken, and what a copy that was taken outlives.
balanceSpec ∷ Spec
balanceSpec =
  it "gives the borrow back when the request settles, before Lua takes the result, and the taken copy stays coherent through an edit and the arena's closure" $
    withRig $ \rig → do
      host ← openHost rig "main" shapedGround
      let steps =
            stepsScript
              (attachNamed "main")
              reportPrelude
              [ quietStep "quiet"
              , Step "issue" "V.r = api.terrain.region(A, R0) api.request.wait(V.r) TEST_WAIT('settled') return nil" "return ''"
              , Step "edit" "return api.terrain.remove(A, {x = 3, y = 1, z = 0})" "return tostring(v.changed)"
              , Step "closed" "TEST_WAIT('close') return api.terrain.cell(A, R0)" "return ''"
              , Step "taken" "return V.r" "return report(v)"
              ]
      withScript rig fixedM1Profile presentationOver steps $ \world _ → do
        let go = stepUntil world
            svc = rgService rig
        baseline ← atWait rig go "quiet" (retainedUse svc)
        -- the request has settled and nobody has taken its result: the borrow is already given back, with its charge
        expected ← atWait rig go "settled" $ do
          balancedAt svc baseline
          digestOfRegion svc (hostLease host) (RegionCoord 0 0 0)
        atWait rig go "close" (closeHost rig host)
        printed ← go (elem "done" <$> outLinesSTM world) >> outLines world
        -- the copy is the version it was read at, whatever was committed or closed since
        printed `shouldContain` [readLine "taken" expected]
        printed `shouldContain` ["edit\tsuccess\ttrue", "closed\tfailure\tarena_closed"]
        (length <$> atomically (inspectRegionalSTM svc)) `shouldReturn` 0

-- | The two windows of a borrow, each ended by a script's cancel and by its arena's closure: the copy made and the answer not staged,
-- and the answer staged and not offered to the arbitration.
windowSpec ∷ Spec
windowSpec =
  forM_ [("its copy is made and the answer is not staged", \case PointPrepared _ → True; _ → False), ("its answer is staged and not offered to the arbitration", \case PointBeforeCommit _ → True; _ → False)] $ \(window, selects) →
    forM_ [("the script cancels the request", "print('cancel', api.request.cancel(self.r))", False), ("the script releases its attachment and the host closes the arena", "print('release', api.terrain.release(self.arena))", True)] $ \(action, act, closes) →
      it ("settles once and gives every charge back when " <> action <> " while " <> window) $ do
        gate ← newGate
        disarmGate gate
        withRigProbe defaultConfig (gatedProbe selects gate) $ \rig → do
          vacant ← retainedUse (rgService rig)
          host ← openHost rig "main" yardGround
          let held =
                script
                  { scPrelude = terrainPrelude
                  , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
                  , scUpdate =
                      [ "if self.s == 0 then"
                      , "  local t = settle(api, self.q)"
                      , "  if t then self.arena = t.value print('attached') self.s = 1 end"
                      , "elseif self.s == 1 then"
                      , "  TEST_WAIT('go')"
                      , "  self.r = api.terrain.region(self.arena, {x = 0, y = 0, z = 0})"
                      , "  print('issued') self.s = 2"
                      , "elseif self.s == 2 then"
                      , "  " <> act
                      , "  print('acted') self.s = 3"
                      , "elseif self.s == 3 then"
                      , "  local t = settle(api, self.r)"
                      , "  if t then print('taken', t.status) print('done') self.s = 4 end"
                      , "end"
                      ]
                  }
              svc = rgService rig
          withScript rig fixedM1Profile presentationOver held $ \world _ → (`finally` openGate gate) $ do
            untilPrinted world "attached"
            baseline ← retainedUse svc
            armGate gate
            signalRig rig "go"
            untilPrinted world "issued"
            awaitReached gate
            -- the owner is held: the borrow is the request's, charged beyond the bank's baseline
            charges ← atomically (inspectRegionalSTM svc)
            length charges `shouldBe` 1
            untilPrinted world "acted"
            when closes (closeHost rig host)
            openGate gate
            untilPrinted world "done"
            printed ← outLines world
            -- one terminal outcome, the script's: a release cancels the request as a cancel does, and the host's closure after it changes nothing
            [line | line ← printed, "taken\t" `Text.isPrefixOf` line] `shouldBe` ["taken\tcancelled"]
            -- a borrow whose request ended while its copy was made is released at the owner's safe point: wait for that release, then read
            bounded (atomically (inspectRegionalSTM svc >>= check . null))
            -- the host's closure returns what the arena held, its receipt table's charge with it; a cancellation leaves the arena open
            baseline - vacant `shouldSatisfy` (>= receiptTableBytes)
            balancedAt svc (if closes then vacant else baseline)
            limitHeld svc "arenas" `shouldReturn` (if closes then 0 else 1)

-- | A copy staged at the revision ceiling settles with its pinned revisions after the arena has moved past it: the revisions that count
-- are the snapshot's, never the live arena's.
ceilingSpec ∷ Spec
ceilingSpec =
  it "settles a copy staged at the profile's integer ceiling when the arena has advanced past the ceiling before its tick, with the revisions of the copy" $ do
    prepared ← newEmptyMVar
    building ← newIORef (Set.empty ∷ Set.Set RequestId)
    let -- the answer of the request whose regional build the owner has stepped
        probe = Probe $ \point → case point of
          PointRegionStep rid _ → modifyIORef' building (Set.insert rid)
          PointPrepared rid → readIORef building >>= \regional → when (Set.member rid regional) (void (tryPutMVar prepared ()))
          _ → pure ()
        reader =
          script
            { scPrelude = terrainPrelude <> reportPrelude
            , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')"]
            , scUpdate =
                [ "if self.s == 0 then"
                , "  local t = settle(api, self.q)"
                , "  if t then self.r = api.terrain.region(t.value, R0) print('issued') self.s = 1 end"
                , "elseif self.s == 1 then"
                , "  local t = settle(api, self.r)"
                , "  if t then print('region', t.status, t.status == 'success' and report(t.value) or t.error.code) print('done') self.s = 2 end"
                , "end"
                ]
            }
    withRigProbe defaultConfig {configFirstRevision = 40} probe $ \rig → do
      host ← openHost rig "main" yardGround
      withWorld (counts [(LuaIntegerMaximum, 40)]) (Layout [("lua/main.lua", scriptSource reader)]) $ \world _ runtime →
        withFvm world runtime (gameplayOver rig) $ \fvm → do
          _ ← spawn world fvm "modules-test" mainPath
          tickUntil fvm (elem "issued" <$> outLinesSTM world)
          -- the copy has been made at revision 40, the ceiling; the arena then moves to 41, which no Lua integer of this VM holds
          bounded (takeMVar prepared)
          moved ← settledNative (rgService rig) (removeAt (rgService rig) (hostLease host) (either (error . show) id (tileCoord 0 0 0)) Nothing)
          removeRevision moved `shouldBe` Revision 41
          tickUntil fvm (elem "done" <$> outLinesSTM world)
          printed ← outLines world
          [line | line ← printed, "region\tsuccess\t40 " `Text.isPrefixOf` line] `shouldSatisfy` (not . null)

-- | The end of a script in this state: once the example says the borrow is released, reads are asked for until they hold all sixteen of
-- the instance's request places (a taken request's place comes back at a later boundary), and then @done@.
refills ∷ Int → [Text]
refills state =
  [ "elseif self.s == " <> Text.pack (show state) <> " then"
  , "  TEST_WAIT('released')"
  , "  while #self.cells < 16 do"
  , "    local r = api.terrain.cell(self.arena, {x = #self.cells, y = 0, z = 0})"
  , "    if r == nil then break end"
  , "    self.cells[#self.cells + 1] = r"
  , "  end"
  , "  if #self.cells == 16 then print('done') self.s = " <> Text.pack (show (state + 1)) <> " end"
  , "end"
  ]

-- | A request that ended while its copy was made keeps its place until the service has released its borrow.
retirementSpec ∷ Spec
retirementSpec =
  it "keeps the place of a cancelled and taken request charged until the service has released its borrow, and gives it back after" $ do
    gate ← newGate
    disarmGate gate
    withRigProbe defaultConfig (gatedProbe (\case PointPrepared _ → True; _ → False) gate) $ \rig → do
      _ ← openHost rig "main" yardGround
      let held =
            script
              { scPrelude = terrainPrelude
              , scInit = ["self.s = 0", "self.q = api.terrain.attach('main')", "self.cells = {}"]
              , scUpdate =
                  [ "if self.s == 0 then"
                  , "  local t = settle(api, self.q)"
                  , "  if t then self.arena = t.value print('attached') self.s = 1 end"
                  , "elseif self.s == 1 then"
                  , "  TEST_WAIT('go')"
                  , "  self.r = api.terrain.region(self.arena, {x = 0, y = 0, z = 0})"
                  , "  print('issued') self.s = 2"
                  , "elseif self.s == 2 then"
                  , "  api.request.cancel(self.r)"
                  , "  print('taken', api.request.take(self.r).status)"
                  , "  local accepted = 0"
                  , "  for i = 1, 16 do"
                  , "    local r = api.terrain.cell(self.arena, {x = i, y = 0, z = 0})"
                  , "    if r ~= nil then accepted = accepted + 1 self.cells[accepted] = r end"
                  , "  end"
                  , "  print('accepted while the borrow is held', accepted)"
                  , "  for _, r in ipairs(self.cells) do api.request.cancel(r) api.request.take(r) end"
                  , "  self.cells = {} print('counted') self.s = 3"
                  ]
                    <> refills 3
              }
          svc = rgService rig
      withScript rig fixedM1Profile presentationOver held $ \world _ → (`finally` openGate gate) $ do
        untilPrinted world "attached"
        baseline ← retainedUse svc
        armGate gate
        signalRig rig "go"
        untilPrinted world "issued"
        awaitReached gate
        untilPrinted world "counted"
        printed ← outLines world
        -- the cancelled request's place is not given back while the owner still holds the borrow: one of the sixteen is taken
        printed `shouldContain` ["accepted while the borrow is held\t15"]
        openGate gate
        bounded (atomically (inspectRegionalSTM svc >>= check . null))
        signalRig rig "released"
        untilPrinted world "done"
        balancedAt svc baseline

-- | The window between the service's admission of a regional request and the host's record of it: the arena closes there, while the
-- service's gather still holds the borrow, and the request is failed and taken before the host can ask about its borrow.
admissionSpec ∷ Spec
admissionSpec =
  it "keeps the place of a regional request that the arena's closure failed before the host recorded it, until the service has released its borrow" $ do
    admitted ← newGate
    owner ← newGate
    disarmGate admitted
    disarmGate owner
    withRigHooks defaultConfig (gatedProbe (\case PointPrepared _ → True; _ → False) owner) noTerrainHooks {hookAdmitted = holdAt admitted} $ \rig → do
      let svc = rgService rig
          attached =
            script
              { scPrelude = terrainPrelude
              , scInit = ["self.s = 0", "self.q = api.terrain.attach('shared')", "self.cells = {}"]
              , scUpdate =
                  [ "if self.s == 0 then"
                  , "  local t = settle(api, self.q)"
                  , "  if t then self.arena = t.value print('attached') self.s = 1 end"
                  , "elseif self.s == 1 then"
                  , "  TEST_WAIT('go')"
                  , "  self.r = api.terrain.region(self.arena, {x = 0, y = 0, z = 0})"
                  , "  print('issued') self.s = 2"
                  , "elseif self.s == 2 then"
                  , "  local t = settle(api, self.r)"
                  , "  if t then"
                  , "    print('taken', t.status, t.error and t.error.code)"
                  , "    local accepted = 0"
                  , "    for i = 1, 16 do"
                  , "      local r = api.terrain.cell(self.arena, {x = i, y = 0, z = 0})"
                  , "      if r ~= nil then accepted = accepted + 1 self.cells[accepted] = r end"
                  , "    end"
                  , "    print('accepted while the borrow is held', accepted)"
                  , "    for _, r in ipairs(self.cells) do api.request.cancel(r) api.request.take(r) end"
                  , "    self.cells = {} print('counted') self.s = 3"
                  , "  end"
                  ]
                    <> refills 3
              }
      -- the host's creator lease is what closes the arena the instance is attached to
      host ← openHost rig "shared" yardGround
      withScript rig fixedM1Profile presentationOver attached $ \world _ → (`finally` (openGate admitted >> openGate owner)) $ do
        untilPrinted world "attached"
        stepUntil world (elem "entered go" <$> readTVar (rgTrace rig))
        armGate admitted
        armGate owner
        signalRig rig "go"
        -- the service's gather has built the copy and is held; the host has not recorded the request
        awaitReached owner
        closeHost rig host
        openGate admitted
        untilPrinted world "counted"
        printed ← outLines world
        printed `shouldContain` ["taken\tfailure\tarena_closed", "accepted while the borrow is held\t15"]
        openGate owner
        bounded (atomically (inspectRegionalSTM svc >>= check . null))
        signalRig rig "released"
        untilPrinted world "done"
        nothingHeld svc
