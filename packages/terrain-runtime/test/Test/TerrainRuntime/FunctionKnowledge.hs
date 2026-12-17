-- | What is known of a cell of a function arena, read through the service over the cave's world of
-- "Test.TerrainRuntime.RevealChain": each answer is compared with the kernel's own over a store it builds here from every chunk the
-- generator was asked for. A cell's first read may load chunks, and loads reveal, so the compared answers are those of a second
-- read, submitted once the arena's discovery is idle. The examples assert outcomes, never order, timing, step counts or how often
-- a function was called.
module Test.TerrainRuntime.FunctionKnowledge (spec) where

import Control.Monad (forM_, void)
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (packChunk, withGenerated)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), mkLimits)
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.RevealChain hiding (spec)

spec ∷ Spec
spec = describe "Knowledge reads over a function arena" $ do
  forM_
    [ ("the view over the mouth and then the sideways cell", \svc client lease → mouthView svc client lease <* restIdle svc lease <* readCellIn svc lease sideCell)
    , ("the sideways cell and then the view over the mouth", \svc client lease → readCellIn svc lease sideCell >> restIdle svc lease >> mouthView svc client lease)
    ]
    $ \(order, loads) →
      it ("answers what the kernel does of the cave and the rock and sky round it, and the same once every chunk left memory, after " <> order) $ do
        rig ← newRig
        withCave rig caveConfig $ \svc client lease → do
          view ← loads svc client lease
          restIdle svc lease
          answers ← readTwice svc lease caveCells
          generated ← chunksGenerated rig
          reference generated caveCells >>= (answers `shouldBe`)
          revision ← knowledgeOf svc lease
          void $ okOf (setViewDemand svc view lease [])
          void (evict svc lease (Set.toList generated))
          restIdle svc lease
          -- one at a time, each at rest: in the full bank a read's admission makes another region leave, and a read of a region that is
          -- leaving is refused
          again ← mapM (\cell → readAll svc lease [cell] <* restIdle svc lease) caveCells
          concat again `shouldBe` answers
          knowledgeOf svc lease `shouldReturn` revision
          onOwner rig `shouldReturn` []
          settleChecks svc

  it "asks for a cell's chunk and those across the faces it lies on, and for no other" $ do
    rig ← newRig
    withCave rig (facesConfig 4) $ \svc _ lease → do
      answers ← readTwice svc lease faceCells
      generated ← chunksGenerated rig
      generated `shouldBe` Set.fromList (cornerChunks <> [RegionCoord 6 3 1, westChunk, RegionCoord 11 3 1, RegionCoord 12 0 1, RegionCoord 12 0 2])
      reference generated faceCells >>= (answers `shouldBe`)
      map (D.cellSolid . snd) (filter ((`elem` [corner, underShaft]) . fst) (zip faceCells answers)) `shouldBe` [D.SolidUnknown, D.SolidKnown]
      settleChecks svc
    capped ← newRig
    withCave capped (facesConfig 2) $ \svc _ lease → do
      refusedWith <$> knowledgeAt svc lease corner >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      void (readAll svc lease [inside])
      settleChecks svc

  it "fails with the chunk across a face when the generator throws for it, and answers a cell inside the chunk after" $ do
    rig ← newRig
    setFault rig westChunk (Just Throws)
    withCave rig (facesConfig 4) $ \svc _ lease → do
      okOf (knowledgeAt svc lease westFace) >>= await svc >>= (`shouldBe` Left (Failed (Generator (ChunkThrew westChunk)))) . fmap knowledgeValue
      void (readAll svc lease [tile 104 56 40])
      restIdle svc lease
      inspectInvariants svc >>= (`shouldBe` [])
      inspectBacked svc >>= (`shouldBe` [])

-- ---------------------------------------------------------------------------
-- The cells

-- | The tunnel's air, its walls, rock away from it, and open sky.
caveCells ∷ [TileCoord]
caveCells = [tile 16 8 8, tile 17 8 8, tile 16 8 7, tile 16 8 9, tile 16 7 8, tile 17 7 8, tile 16 0 4, tile 0 0 4, tile 16 8 100]

-- | A full block at a chunk's corner with rock on every side; one on a chunk's west face; one inside a chunk; a cell above its sky
-- level; and the full block under the floor of a shaft open to the sky, across the top face of its chunk.
corner, westFace, inside, aboveSky, underShaft ∷ TileCoord
corner = tile 48 48 32
westFace = tile 96 56 40
inside = tile 184 56 40
aboveSky = tile 56 56 100
underShaft = tile 200 8 63

faceCells ∷ [TileCoord]
faceCells = [corner, westFace, inside, aboveSky, underShaft]

-- | The corner block's chunk and the three across its faces.
cornerChunks ∷ [RegionCoord]
cornerChunks = [RegionCoord 3 3 1, RegionCoord 2 3 1, RegionCoord 3 2 1, RegionCoord 3 3 0]

-- | The chunk across the west face of 'westFace'.
westChunk ∷ RegionCoord
westChunk = RegionCoord 5 3 1

-- ---------------------------------------------------------------------------
-- The limits

-- | The rig's limits for reads of up to four regions, nine of them in flight at once, of the columns @x < 2@, @y < 9@ of a region:
-- the cell across a west face lies outside that extent. Its bank is the smallest accepted and eight chunks, which the far chunks
-- 'evict' reads can fill.
caveConfig ∷ Config
caveConfig = knowledgeConfig caveSpec (smallestOf caveSpec + 8 * chunkFigure)
  where
    caveSpec = (generatedSpec 2 0) {specQueryRegions = 4, specQueuedCommands = 9, specExtentY = 9}

-- | The rig's limits for queries of the given number of regions, of the columns @x < 9@, @y < 9@ of a region, over a bank that
-- holds every chunk the examples load.
facesConfig ∷ Integer → Config
facesConfig regions = knowledgeConfig ((generatedSpec 2 0) {specQueryRegions = regions, specQueuedCommands = 9, specExtentX = 9, specExtentY = 9}) (16 * 1024 * 1024)

knowledgeConfig ∷ LimitsSpec → Integer → Config
knowledgeConfig given resident = defaultConfig {configLimits = either (error . show) id (mkLimits given {specResidentBytes = resident})}

-- | The smallest resident bank, to the hundred bytes, the model accepts with the other figures given.
smallestOf ∷ LimitsSpec → Integer
smallestOf given = until (\bytes → either (const False) (const True) (mkLimits given {specResidentBytes = bytes})) (+ 100) 1000

-- ---------------------------------------------------------------------------
-- Readings

-- | What is known of the cells, by reads all submitted before any is awaited.
readAll ∷ Service → ArenaLease → [TileCoord] → IO [D.CellKnowledge]
readAll svc lease cells = do
  requests ← mapM (okOf . knowledgeAt svc lease) cells
  mapM (\request → knowledgeValue <$> (await svc request >>= expectSuccess)) requests

-- | The answers of the cells' second reads, submitted once everything their first reads loaded has been worked.
readTwice ∷ Service → ArenaLease → [TileCoord] → IO [D.CellKnowledge]
readTwice svc lease cells = do
  void (readAll svc lease cells)
  restIdle svc lease
  readAll svc lease cells <* restIdle svc lease

-- | What the kernel answers of the cells over a store it builds from these chunks, each staged and its obligations worked to the end,
-- with all of them supplied.
reference ∷ Set RegionCoord → [TileCoord] → IO [D.CellKnowledge]
reference chunks cells = do
  rig ← newRig
  withGenerated (generatorOver rig caveWorld) (fail . show) $ \source → do
    packed ← mapM (either (fail . show) pure . packChunk source) (Set.toList chunks)
    let env = D.mkFunctionEnv D.defaultDiscoveryLimits source (foldr (D.withChunk . D.groundChunk source) D.noGround packed)
        allowance = D.allowanceOf (D.envLimits env)
        applied candidate = either (error . show) id . D.applyCandidate candidate
        work store = case D.stepDiscovery env (D.retainedHeader store) (D.retainedProvider store) allowance of
          Right D.Idle → store
          Right (D.Progress candidate _) → work (applied candidate store)
          other → error ("the reference's obligations: " <> show other)
        stage store chunk = case D.stageChunk env (D.retainedHeader store) (D.retainedProvider store) allowance chunk of
          Right (D.ChunkStaged candidate) → work (applied candidate store)
          Right D.ChunkUnchanged → store
          other → error ("the reference's chunk " <> show chunk <> ": " <> show other)
        built = foldl' stage (D.newRetained (ArenaId 0)) (Set.toList chunks)
    mapM (either (fail . show) pure . D.observedValue . D.queryCell env (D.retainedProvider built)) cells
