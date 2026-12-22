-- | What is known of a cell of a function arena, read through the service over the cave's world of
-- "Test.TerrainRuntime.RevealChain": each answer is compared with the kernel's own over a store it builds here from every chunk the
-- generator was asked for. A cell's first read may load chunks, and loads reveal, so the compared answers are those of a second
-- read, submitted once the arena's discovery is idle. The examples assert outcomes, never order, timing, step counts or how often
-- a function was called.
module Test.TerrainRuntime.FunctionKnowledge
  ( spec

    -- * Shared with the replacements of a function arena
  , referenceWith
  ) where

import Control.Concurrent.STM
import Control.Monad (forM_, void)
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Changes (CellReplacement)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (GeneratedShape (..), Stretch (..), packChunk, withGenerated)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), mkLimits)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.ExactCells (withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.RevealChain hiding (analysedSize, family, revealing)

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

  it "fails with the chunk across a face when the generator throws for it, answers a cell inside the chunk after, and fails with the chunk when its analysis throws" $ do
    rig ← newRig
    setFault rig westChunk (Just Throws)
    withCave rig (facesConfig 4) $ \svc _ lease → do
      okOf (knowledgeAt svc lease westFace) >>= await svc >>= (`shouldBe` Left (Failed (Generator (ChunkThrew westChunk)))) . fmap knowledgeValue
      void (readAll svc lease [tile 104 56 40])
      restIdle svc lease
      -- the chunk is held: the sky level of a column of it, none of the read's own, is asked by its analysis alone
      setSkyFault rig (column 96 48) (Just SkyThrows)
      okOf (knowledgeAt svc lease (tile 104 56 40)) >>= await svc >>= (`shouldBe` Left (Failed (Generator (ChunkThrew (RegionCoord 6 3 1))))) . fmap knowledgeValue
      setSkyFault rig (column 96 48) Nothing
      void (readAll svc lease [tile 104 56 40])
      inspectInvariants svc >>= (`shouldBe` [])
      inspectBacked svc >>= (`shouldBe` [])

  it "counts the analysis of a read cancelled while it is made until it ends, and then answers the read that waited" $ do
    rig ← newRig
    withCave rig (facesConfig 4) $ \svc _ lease → do
      known ← readTwice svc lease [inside, westFace]
      -- both reads' chunks are held: a column of the first's chunk, none of the read's own, holds its analysis
      holdSky rig (column 176 48)
      host ← newHost False
      cancelled ← okOf (knowledgeWith svc (hostEndpoint svc Nothing host) lease inside)
      awaitSkyHeld rig (column 176 48)
      waiting ← okOf (knowledgeAt svc lease westFace)
      cancel svc cancelled `shouldReturn` CancelWon
      settledOf host `shouldReturn` [Cancelled]
      analysed svc `shouldReturn` [1]
      inspectInvariants svc `shouldReturn` []
      releaseSky rig (column 176 48)
      answer ← knowledgeValue <$> (await svc waiting >>= expectSuccess)
      [answer] `shouldBe` drop 1 known
      restIdle svc lease
      analysed svc `shouldReturn` [0]
      settleChecks svc

  it "reads again an answer that waits for its host while the cell becomes known" $ do
    rig ← newRig
    withCave rig (facesConfig 4) $ \svc client lease → do
      hidden ← readTwice svc lease [tunnel]
      map D.cellVoid hidden `shouldBe` [D.VoidUnknown]
      host ← newHost False
      request ← okOf (knowledgeWith svc (hostEndpoint svc Nothing host) lease tunnel)
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      void (mouthView svc client lease)
      restIdle svc lease
      grant host
      _ ← waitFor (readTVar (hostSettled host) >>= check . not . null)
      revision ← knowledgeOf svc lease
      settledOf host >>= \case
        [Succeeded (AKnowledge answer)] → (D.cellVoid (knowledgeValue answer), knowledgeRevision answer) `shouldBe` (D.VoidKnown, revision)
        other → expectationFailure ("settled as " <> show other)
      atomically (takeSTM svc request) `shouldReturn` Taken
      settleChecks svc

  it "takes each neighbour's sky level from its own column, and fails with that column when it throws or is outside the levels" $ do
    rig ← newRig
    withRigService rig (wholeConfig 16 4) $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" (generatorOver rig stepWorld)) >>= await svc >>= expectSuccess
      forM_ [SkyThrows, SkyOutside] $ \fault → do
        setSkyFault rig (column 95 56) (Just fault)
        okOf (knowledgeAt svc lease westFace) >>= await svc >>= (`shouldBe` Left (Failed (Generator (ColumnSkyFailed (column 95 56))))) . fmap knowledgeValue
      setSkyFault rig (column 95 56) Nothing
      chunksGenerated rig `shouldReturn` Set.empty
      -- under its own column's sky the block's west neighbour is open: it needs no chunk, and the block is known by it
      first ← readTwice svc lease [westFace]
      map D.cellSolid first `shouldBe` [D.SolidKnown]
      chunksGenerated rig `shouldReturn` Set.fromList [RegionCoord 6 3 1]
      -- and the block beside it, the other way: covered by its east neighbour's column, not by its own
      second ← readTwice svc lease [tile 95 56 39, tile 95 56 40]
      generated ← chunksGenerated rig
      generated `shouldBe` Set.fromList [RegionCoord 6 3 1, westChunk]
      referenceOf stepWorld generated [westFace, tile 95 56 39, tile 95 56 40] >>= (first <> second `shouldBe`)
      settleChecks svc

-- ---------------------------------------------------------------------------
-- The cells

-- | A cell of the tunnel's air, hidden until the mouth is loaded.
tunnel ∷ TileCoord
tunnel = tile 16 8 8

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

-- | Rock without a hole, under a sky at level 40 over the region west of 'westFace' and at level 80 elsewhere.
stepWorld ∷ World
stepWorld = World (\c → if decomposedX c == 5 then 40 else 80) $ \(RegionCoord x _ z) _ _ → case z of
  0 → [SolidStretch 32 Rock FullBlock]
  1 → [SolidStretch (if x == 5 then 8 else 32) Rock FullBlock]
  2 | x /= 5 → [SolidStretch 16 Rock FullBlock]
  _ → []
  where
    decomposedX c = axisValue (columnX c) `div` 16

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
facesConfig = wholeConfig 9

-- | The same with the given number of columns along x.
wholeConfig ∷ Integer → Integer → Config
wholeConfig columns regions = knowledgeConfig ((generatedSpec 2 0) {specQueryRegions = regions, specQueuedCommands = 9, specExtentX = columns, specExtentY = 9}) (16 * 1024 * 1024)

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

-- | The analysed chunks counted for knowledge reads.
analysed ∷ Service → IO [Integer]
analysed svc = (\rows → [toInteger (limitRowCounted r) | r ← rows, limitRowName r == "knowledge reads' analysed chunks"]) <$> inspectLimits svc

-- | What the kernel answers of the cells over a store it builds from these chunks, each staged and its obligations worked to the end,
-- with all of them supplied.
reference ∷ Set RegionCoord → [TileCoord] → IO [D.CellKnowledge]
reference = referenceOf caveWorld

referenceOf ∷ World → Set RegionCoord → [TileCoord] → IO [D.CellKnowledge]
referenceOf world = referenceWith world []

-- | 'referenceOf' over a store whose replacements (the materials of "Test.TerrainRuntime.ExactCells" among those they may name), each staged and its obligations worked to the end, come before the chunks.
referenceWith ∷ World → [[CellReplacement]] → Set RegionCoord → [TileCoord] → IO [D.CellKnowledge]
referenceWith world placed chunks cells = do
  rig ← newRig
  withGenerated (withMore (generatorOver rig world)) (fail . show) $ \source → do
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
        place store entries = case D.stageReplacement env (D.retainedHeader store) (D.retainedProvider store) allowance entries of
          Right (D.PlaceStaged candidate) → work (applied candidate store)
          other → error ("the reference's replacement " <> show entries <> ": " <> show other)
        built = foldl' stage (foldl' place (D.newRetained (ArenaId 0)) placed) (Set.toList chunks)
    mapM (either (fail . show) pure . D.observedValue . D.queryCell env (D.retainedProvider built)) cells
