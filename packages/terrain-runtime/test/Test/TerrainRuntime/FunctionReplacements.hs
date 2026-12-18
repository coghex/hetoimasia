-- | Replacements of a function arena: one or two observed cells exchanged over generated ground. A replacement asks for the chunk
-- of each of its cells between the stated levels, is judged from the held chunks, plans in hand over them analysed and commits as
-- over a recipe arena, never sealing; then the reads that follow it, a knowledge read across a built cell's faces and a surface read
-- above its sky level among them. Over the labelled generator of "Test.TerrainRuntime.FunctionArena.Rig" and the worlds the examples
-- state; they assert outcomes against stated values, never order, timing or step counts.
module Test.TerrainRuntime.FunctionReplacements (spec) where

import Control.Concurrent.STM
import Control.Monad (forM_, void)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisMinValue)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Residency (LimitsSpec (..), Revision (..))
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.FunctionEdits (block, configOf, editConfig, leaveMemory, onThread, onThreads, openOver, readColumn, readKnowledge, runsOf, smallConfig, surfaceOf)
import Test.TerrainRuntime.FunctionKnowledge (referenceWith)
import Test.TerrainRuntime.Replacements (Edit, answer, asking, replaced, tileOf)
import Test.TerrainRuntime.RevealChain (chunksGenerated, restIdle)

spec ∷ Spec
spec = describe "Replacements of a function arena" $ do
  it "replaces a solid into open sky and a cell of the ground in two regions, replays it from its receipt, settles a stale view with no revision, and calls no function on the owner or the submitter's thread" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      let exchange = [((0, 0, 45), Air, block "rock"), ((16, 0, 20), block "dirt", block "rock")]
      (answers, submitter) ← onThread $ do
        first ← replaced svc lease 1 (asking 0 exchange)
        again ← replaced svc lease 1 (asking 0 exchange)
        stale ← replaced svc lease 2 (asking 1 [((16, 0, 20), block "dirt", Air)])
        pure [first, again, stale]
      answers `shouldBe` [Right (answer 1 1 True), Right (answer 1 1 True), Left (Failed StaleView)]
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 45, tile 16 0 20] `shouldReturn` [block "rock", block "rock"]
      statusContentRevision <$> atomically (heldStatusSTM svc lease) `shouldReturn` Revision 1
      owner ← ownerThreads rig
      onThreads rig (Set.insert submitter owner) `shouldReturn` []
      settleChecks svc

  it "commits a solid placed in the one way out of a shaft, which a recipe arena would seal, as any other" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      lease ← openOver svc rig "main" shaftWorld
      replaced svc lease 1 (asking 0 [((0, 0, 39), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      cellValue <$> readCell svc lease (tile 0 0 39) `shouldReturn` block "rock"
      settleChecks svc

  it "answers what was built from a column's sky level up and above the highest stated level by cell, column and surface reads, the same once its regions left memory" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "rock"), ((0, 0, 41), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((1, 0, 128), Air, block "dirt")]) >>= (`shouldBe` Right (answer 2 2 True))
      built svc lease `shouldReturn` ([block "rock", block "rock", block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 42, Just "rock"), (42, 44, Nothing)], [Just (41, "rock"), Just (128, "dirt")])
      -- the top of the built column taken away
      replaced svc lease 3 (asking 2 [((0, 0, 41), block "rock", Air)]) >>= (`shouldBe` Right (answer 3 3 True))
      let rebuilt = ([block "rock", Air, block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 41, Just "rock"), (41, 44, Nothing)], [Just (40, "rock"), Just (128, "dirt")])
      built svc lease `shouldReturn` rebuilt
      -- the built column's region and the one of the highest solid, which needs no chunk; far reads at level 39, between the stated
      -- levels and under every column's sky level, so that each holds a chunk
      mapM_ (leaveMemory 39 svc lease) [RegionCoord 0 0 1, RegionCoord 0 0 4]
      built svc lease `shouldReturn` rebuilt
      settleChecks svc
    -- both stated levels the lowest supported: a surface read's demand is empty, and it still finds the solid placed above them
    low ← newRig
    withRigService low smallConfig $ \svc → do
      lease ← openSpec svc ((generator low) {genLowest = axisMinValue, genHighest = axisMinValue})
      replaced svc lease 1 (asking 0 [((0, 0, 5), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (5, "rock")
      readTVarIO (rigCalls low) `shouldReturn` []
      settleChecks svc

  it "answers a knowledge read of a solid built and closed in at the highest stated level as the kernel does, recording no defect" $ do
    rig ← newRig
    withRigService rig closedConfig $ \svc → do
      lease ← openOver svc rig "main" flatWorld
      forM_ (zip [1 ..] closing) $ \(n, edits) →
        replaced svc lease n (asking (fromIntegral n - 1) edits) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
      -- the first read loads what it asks for and reveals; the second is compared
      void (readKnowledge svc lease middle)
      restIdle svc lease
      known ← readKnowledge svc lease middle
      generated ← chunksGenerated rig
      referenceWith flatWorld [[CellReplacement (tileOf at) observed final | (at, observed, final) ← edits] | edits ← closing] generated [middle] `shouldReturn` [known]
      settleChecks svc

  it "answers the ground again where a solid placed at a column's sky level is replaced by air, and the region stays edited" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "dirt")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((0, 0, 40), block "dirt", Air)]) >>= (`shouldBe` Right (answer 2 2 True))
      cellValue <$> readCell svc lease (tile 0 0 40) `shouldReturn` Air
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (35, "dirt")
      edited ← okOf (editedIn svc lease [RegionCoord 0 0 1]) >>= await svc >>= expectSuccess
      regionEdited edited (RegionCoord 0 0 1) `shouldBe` Just True
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Worlds and cells

-- | Rock to level 40 under a sky at level 40, but for the column @(0, 0)@: a shaft of air from level 30 up, whose one way out is
-- its cell at level 39.
shaftWorld ∷ World
shaftWorld = World (const 40) $ \(RegionCoord x y z) lx ly → case z of
  0 | (x, y, lx, ly) == (0, 0, 0, 0) → [SolidStretch 30 Rock FullBlock]
  0 → [SolidStretch 32 Rock FullBlock]
  1 | (x, y, lx, ly) == (0, 0, 0, 0) → []
  1 → [SolidStretch 8 Rock FullBlock]
  _ → []

-- | Rock up to the highest stated level, 128, which is every column's sky level.
flatWorld ∷ World
flatWorld = World (const 128) (\_ _ _ → [SolidStretch 32 Rock FullBlock])

-- | A cell at the highest stated level of 'flatWorld', over its ground.
middle ∷ TileCoord
middle = tile 5 5 128

-- | Solids placed at 'middle', on its four sides and on top of it, two to a replacement.
closing ∷ [[Edit]]
closing =
  [ [((5, 5, 128), Air, block "rock"), ((4, 5, 128), Air, block "rock")]
  , [((6, 5, 128), Air, block "rock"), ((5, 4, 128), Air, block "rock")]
  , [((5, 6, 128), Air, block "rock"), ((5, 5, 129), Air, block "rock")]
  ]

-- ---------------------------------------------------------------------------
-- Limits and readings

-- | The rig's limits ('generatedSpec') with an extent of whole regions, which the cells around 'middle' lie in, over a resident bank
-- that holds every chunk the example loads.
closedConfig ∷ Config
closedConfig = configOf ((generatedSpec 2 0) {specExtentX = 16, specExtentY = 16}) (16 * 1024 * 1024)

-- | An arena over a generator: the built-by-hand and restored examples state the lowest level 32, so that a surface read's demand,
-- from the level under it to the sky level, is two regions, as the rig's queries are ('smallConfig').
openSpec ∷ Service → GeneratorSpec Mat → IO ArenaLease
openSpec svc given = do
  client ← okOf (registerClient svc)
  okOf (openGeneratedArena svc client "main" given) >>= await svc >>= expectSuccess

-- | What the built-by-hand example reads: the cells it placed, the built column's levels 34 to 43, and the surfaces of both columns.
built ∷ Service → ArenaLease → IO ([Cell], [(Integer, Integer, Maybe String)], [Maybe (Integer, String)])
built svc lease = do
  cells ← mapM (fmap cellValue . readCell svc lease) [tile 0 0 40, tile 0 0 41, tile 1 0 128]
  runs ← runsOf <$> readColumn svc lease (column 0 0) (range 34 44)
  surfaces ← mapM (surfaceOf svc lease) [column 0 0, column 1 0]
  pure (cells, runs, surfaces)
