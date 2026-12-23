-- | A function arena's reveal chain: the owner's work that stages the chunks the arena holds and works their obligations, so
-- covered air becomes known when air touching it is known. Over the rig of "Test.TerrainRuntime.FunctionArena.Rig" with a world
-- of rock under a sky at level 80, in which air is carved: a cave whose mouth is open to the sky in one chunk, runs down through
-- the two chunks under it, and from the lowest runs sideways into the next footprint and up one chunk there; and smaller pieces
-- of hidden air apart from it. The examples observe the chain by the chunks generated, by whether the knowledge revision moved and by status, each read once the owner is at rest. They assert
-- outcomes, never order, timing, step counts or how often a function was called.
module Test.TerrainRuntime.RevealChain
  ( family
  , revealing
  , analysedSize

    -- * The cave's world and its readings, for "Test.TerrainRuntime.FunctionKnowledge"
  , caveWorld
  , cave
  , sideCell
  , withCave
  , mouthView
  , readCellIn
  , evict
  , chunksGenerated
  , onOwner
  , threadOf
  , knowledgeOf
  , restIdle
  ) where

import Control.Concurrent (ThreadId)
import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.DeepSeq (force)
import Control.Monad (void)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Word (Word8)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..), packChunk, withGenerated)
import Hetoimasia.Terrain.Pockets (pocketList)
import Hetoimasia.Terrain.Residency (Bank (..), CameraCount (..), Coverage, LimitsSpec (..), RegionDemand (..), RegionInfo (..), Revision, coverageBox, limitBytes, limitChunkBytes, limitExplicitResidentBytes, limitRegionStoredBytes, mkLimits, modelCameraCount, modelJobs, modelLimits, modelRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.Heap (Retained (..), retainedDataBeside)
import qualified Test.TerrainRuntime.Storage.Harness as H

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "A function arena's reveal chain"

-- | The chain itself, worked by the owner and the generation workers.
revealing ∷ Spec
revealing = do
  it "reveals down from a mouth a view loads, generating only the chunks under it, and across and up once the sideways chunk is read" $ do
    rig ← newRig
    withCave rig defaultConfig $ \svc client lease → do
      atFirst ← knowledgeOf svc lease
      void (mouthView svc client lease)
      restIdle svc lease
      first ← knowledgeOf svc lease
      first `shouldSatisfy` (> atFirst)
      chunksGenerated rig `shouldReturn` Set.fromList [mouth, under1, under2]
      readCellIn svc lease sideCell
      restIdle svc lease
      knowledgeOf svc lease >>= (`shouldSatisfy` (> first))
      chunksGenerated rig >>= (`shouldSatisfy` Set.member sideAbove)
      onOwner rig `shouldReturn` []
      settleChecks svc

  it "reveals the same chunks when the sideways chunk was read first and left memory before the view" $ do
    rig ← newRig
    withCave rig small $ \svc client lease → do
      atFirst ← knowledgeOf svc lease
      readCellIn svc lease sideCell
      restIdle svc lease
      knowledgeOf svc lease `shouldReturn` atFirst
      chunksGenerated rig `shouldReturn` Set.fromList [side]
      fillers ← evict svc lease [side]
      void (mouthView svc client lease)
      restIdle svc lease
      chunksGenerated rig `shouldReturn` Set.fromList ([mouth, under1, under2, side, sideAbove] <> fillers)
      settleChecks svc

  it "reveals nothing more and uses no more bytes when every chunk left memory and the same view and read bring them back" $ do
    rig ← newRig
    withCave rig small $ \svc client lease → do
      view ← mouthView svc client lease
      restIdle svc lease
      readCellIn svc lease sideCell
      restIdle svc lease
      revealed ← (,) <$> knowledgeOf svc lease <*> usedOf svc lease
      void $ okOf (setViewDemand svc view lease [])
      void (evict svc lease cave)
      void $ okOf (setViewDemand svc view lease [mouthDemand])
      readCellIn svc lease sideCell
      restIdle svc lease
      ((,) <$> knowledgeOf svc lease <*> usedOf svc lease) `shouldReturn` revealed
      settleChecks svc

  it "writes nothing for ground with no covered air, writes hidden pockets that meet across a face without a reveal, and joins nothing where openings on two faces miss" $ do
    rig ← newRig
    withCave rig defaultConfig $ \svc client lease → do
      start ← (,) <$> knowledgeOf svc lease <*> usedOf svc lease
      view ← okOf (openView svc client)
      void $ okOf (setViewDemand svc view lease [RegionDemand solidRegion (box 0 16 0 16) False])
      restIdle svc lease
      ((,) <$> knowledgeOf svc lease <*> usedOf svc lease) `shouldReturn` start
      -- two chunks whose hidden pockets meet across their shared face
      readCellIn svc lease (tile 70 8 8)
      restIdle svc lease
      grown ← usedOf svc lease
      readCellIn svc lease (tile 85 8 8)
      restIdle svc lease
      usedOf svc lease >>= (`shouldSatisfy` (> grown))
      knowledgeOf svc lease `shouldReturn` fst start
      -- a pocket open on two side faces, towards two chunks loaded before it whose openings lie at other cells
      readCellIn svc lease (tile 125 3 8)
      readCellIn svc lease (tile 146 12 8)
      restIdle svc lease
      readCellIn svc lease (tile 136 8 8)
      restIdle svc lease
      knowledgeOf svc lease `shouldReturn` fst start
      settleChecks svc

  it "reveals a shaft read after the rock under its floor, generating no chunk but those two" $ do
    rig ← newRig
    withCave rig defaultConfig $ \svc _ lease → do
      readCellIn svc lease (tile 200 8 40)
      restIdle svc lease
      readCellIn svc lease (tile 200 8 70)
      restIdle svc lease
      chunksGenerated rig `shouldReturn` Set.fromList [RegionCoord 12 0 1, RegionCoord 12 0 2]
      settleChecks svc

  it "comes to rest with the work pending when the chunk under the mouth throws, and answers a read elsewhere" $ do
    rig ← newRig
    setFault rig under1 (Just Throws)
    withCave rig defaultConfig $ \svc client lease → do
      void (mouthView svc client lease)
      waitDrain (atRest svc)
      statusDiscovery <$> atomically (heldStatusSTM svc lease) `shouldReturn` DiscoveryPending
      readCellIn svc lease (tile 40 40 8)
      -- and what is known of a cell, which waits for no chain
      void (okOf (knowledgeAt svc lease (tile 40 40 8)) >>= await svc >>= expectSuccess)
      statusDiscovery <$> atomically (heldStatusSTM svc lease) `shouldReturn` DiscoveryPending
      waitDrain (atRest svc)
      inspectInvariants svc >>= (`shouldBe` [])
      inspectBacked svc >>= (`shouldBe` [])

  it "goes on with a comparison whose chunk failed to load once that chunk is loaded another way" $ do
    rig ← newRig
    withCave rig small $ \svc _ lease → do
      -- two chunks whose hidden pockets meet across their shared face: the first is loaded, and leaves memory
      readCellIn svc lease (tile 64 0 4)
      restIdle svc lease
      void (evict svc lease [meetFirst])
      setFault rig meetFirst (Just Throws)
      readCellIn svc lease (tile 80 0 4)
      waitDrain (atRest svc)
      statusDiscovery <$> atomically (heldStatusSTM svc lease) `shouldReturn` DiscoveryPending
      -- staging the first again changes nothing in the store: only its arrival lets the comparison go on
      setFault rig meetFirst Nothing
      readCellIn svc lease (tile 64 0 4)
      restIdle svc lease
      settleChecks svc

  it "stages no chunk while the arena is paused, and goes on to the mouth's rest once the pause ends" $ do
    rig ← newRig
    storage ← H.newProbe
    withRigServicePort rig defaultConfig noProbe (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      (client, lease) ← openCave svc rig
      atFirst ← knowledgeOf svc lease
      -- the next write fails, as the I/O fixtures fail one: the staging of a chunk whose hidden pocket opens on a face pauses
      -- the arena
      H.addRule storage 1 (\case OpWriteAt _ _ → True; _ → False) (H.FailWith (Errno 5))
      readCellIn svc lease (tile 70 8 8)
      waitDrain (atRest svc >> heldStatusSTM svc lease >>= \st → check (statusStorage st /= StorageReady))
      -- nothing is staged while paused: the store's pending items do not move
      pendingAtPause ← statusPendingItems <$> atomically (heldStatusSTM svc lease)
      void (mouthView svc client lease)
      waitDrain (atRest svc)
      knowledgeOf svc lease `shouldReturn` atFirst
      chunksGenerated rig >>= (`shouldSatisfy` Set.notMember under1)
      statusPendingItems <$> atomically (heldStatusSTM svc lease) `shouldReturn` pendingAtPause
      void $ okOf (retryArena svc lease) >>= await svc >>= expectSuccess
      restIdle svc lease
      knowledgeOf svc lease >>= (`shouldSatisfy` (> atFirst))
      chunksGenerated rig `shouldReturn` Set.fromList [RegionCoord 4 0 0, mouth, under1, under2]
      settleChecks svc

  it "waits for room while a second view holds the camera's share full, and goes on to the mouth's rest once it is cleared" $ do
    rig ← newRig
    withCave rig roomy $ \svc client lease → do
      -- the second view demands two far regions and comes to rest, nothing of its demand pending
      let far = [RegionCoord (20 + i) 20 0 | i ← [0, 1]]
      second ← okOf (openView svc client)
      void $ okOf (setViewDemand svc second lease [RegionDemand r (box 0 2 0 1) True | r ← far])
      waitDrain (atRest svc)
      atFirst ← knowledgeOf svc lease
      -- the test borrows them: the camera's share then has less room than a chain's ask needs
      void . okOf $ withSnapshot svc lease far $ \_ → do
        askFitsShare svc `shouldReturn` False
        -- the mouth comes in by a cell read, explicit work with its own reserve: the chain starts against the full share
        readCellIn svc lease (tile 0 0 70)
        waitDrain (atRest svc)
        statusDiscovery <$> atomically (heldStatusSTM svc lease) `shouldReturn` DiscoveryPending
        chunksGenerated rig >>= (`shouldSatisfy` Set.notMember under1)
      void $ okOf (setViewDemand svc second lease [])
      restIdle svc lease
      knowledgeOf svc lease >>= (`shouldSatisfy` (> atFirst))
      chunksGenerated rig >>= (`shouldSatisfy` (\generated → all (`Set.member` generated) [mouth, under1, under2]))
      settleChecks svc

  it "knows the air below a plate, however deep, once a dig goes through the plate, and rests with nothing owed and nothing asked for there" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" (generatorOver rig plateWorld) {genBelow = BelowAir}) >>= await svc >>= expectSuccess
      readCellIn svc lease (tile 8 8 3)
      restIdle svc lease
      -- a cell of a region far below and away from the dig, in a copy of that region and by a knowledge read
      let far = tile 52 84 (-1273)
          farBelow = do
            copied ← okOf . withRegionSnapshot svc lease [RegionCoord 3 5 (-40)] $ \case
              Right snapshot → pure (Just (regionCell snapshot far, regionCellKnowledge snapshot far))
              Left _ → pure Nothing
            asked ← knowledgeValue <$> (okOf (knowledgeAt svc lease far) >>= await svc >>= expectSuccess)
            copied `shouldBe` Just (PartReady Air, PartReady asked)
            pure (D.cellVoid asked)
      farBelow `shouldReturn` D.VoidUnknown
      mapM_ (\z → okOf (removeAt svc lease (tile 8 8 z) Nothing) >>= await svc >>= expectSuccess) [5, 4 .. 0]
      restIdle svc lease
      farBelow `shouldReturn` D.VoidKnown
      -- at rest no chunk is wanted; and none was made below the plate
      restIdle svc lease
      Set.filter (\(RegionCoord _ _ rz) → rz < 0) <$> chunksGenerated rig `shouldReturn` Set.empty
      settleChecks svc

-- | The size of one chunk analysed by itself: no service runs.
analysedSize ∷ Spec
analysedSize =
  it "keeps alive, beside its packed chunk, at most the bytes reserved for one analysed chunk, over the chunk with the most pockets" $
    withGenerated slopes (\e → expectationFailure (show e)) $ \source → case packChunk source (RegionCoord 0 0 0) of
      Left failure → expectationFailure (show failure)
      Right packed → do
        chunk ← evaluate packed
        analysed ← evaluate (force (D.groundChunk source chunk))
        length (pocketList (D.groundChunkPockets analysed)) `shouldBe` 16 * 16 * 32
        (walked, _) ← retainedDataBeside [] [] chunk analysed
        retThunks walked `shouldBe` 0
        toInteger (retBytes walked) `shouldSatisfy` (<= toInteger analysedChunkBytes)

-- ---------------------------------------------------------------------------
-- The world

-- | The sky level of every column.
sky ∷ Integer
sky = 80

-- | The cave's chunks: the mouth, the two under it, the sideways chunk and the one above it.
mouth, under1, under2, side, sideAbove, solidRegion ∷ RegionCoord
mouth = RegionCoord 0 0 2
under1 = RegionCoord 0 0 1
under2 = RegionCoord 0 0 0
side = RegionCoord 1 0 0
sideAbove = RegionCoord 1 0 1
-- | A chunk of rock with no covered air.
solidRegion = RegionCoord 3 3 0

-- | The first of the two chunks whose hidden pockets meet across their shared face; the second is the next region east.
meetFirst ∷ RegionCoord
meetFirst = RegionCoord 4 0 0

cave ∷ [RegionCoord]
cave = [mouth, under1, under2, side, sideAbove]

-- | A cell of the sideways chunk, in a column the small configuration's extent allows.
sideCell ∷ TileCoord
sideCell = tile 16 0 4

-- | The air carved below the sky in a column, as level ranges @[lo, hi)@.
carved ∷ Integer → Integer → [(Integer, Integer)]
carved x y = case (x, y) of
  -- the cave: a shaft from the sky down to level 8, a tunnel east at level 8, and a riser up to level 40
  (8, 8) → [(8, sky)]
  (20, 8) → [(8, 40)]
  _ | y == 8 && x > 8 && x < 20 → [(8, 9)]
  -- two hidden pockets that meet across the face between regions 4 and 5
  _ | y == 8 && x >= 70 && x < 86 → [(8, 9)]
  -- a hidden tunnel across all of region 8, and the tunnels of regions 7 and 9 that open towards it at other cells
  _ | y == 8 && x >= 128 && x < 144 → [(8, 9)]
  _ | y == 3 && x >= 120 && x < 128 → [(8, 9)]
  _ | y == 12 && x >= 144 && x < 151 → [(8, 9)]
  -- a shaft open to the sky whose floor is the bottom of its chunk
  (200, 8) → [(64, sky)]
  _ → []

-- | Whether a column is in the far chunks the examples fill the resident bank with: rock and dirt, no covered air.
filling ∷ Integer → Integer → Bool
filling x y = x >= 320 && y >= 320

-- | A cell of the world: its material, or nothing for air.
cellOf ∷ Integer → Integer → Integer → Maybe Mat
cellOf x y z
  | z >= sky = Nothing
  | any (\(lo, hi) → z >= lo && z < hi) (carved x y) = Nothing
  | filling x y = Just (if odd ((x * 7 + y * 13 + z * (x `mod` 5 + 1) + x * y) `div` 2) then Rock else Dirt)
  | otherwise = Just Rock

caveWorld ∷ World
caveWorld = World (const sky) chunkOfWorld
  where
    chunkOfWorld (RegionCoord rx ry rz) lx ly =
      let x = 16 * toInteger rx + toInteger lx
          y = 16 * toInteger ry + toInteger ly
          base = 32 * toInteger rz
       in stretchesOf [cellOf x y z | z ← [base .. base + 31]]
    stretchesOf = \case
      [] → []
      c : rest →
        let (same, others) = span (== c) rest
            n = fromIntegral (1 + length same)
         in maybe (AirStretch n) (\m → SolidStretch n m FullBlock) c : stretchesOf others

-- | A plate of rock six levels thick on the lowest stated level, 0, under open sky.
plateWorld ∷ World
plateWorld = World (const 6) (\(RegionCoord _ _ rz) _ _ → [SolidStretch 6 Rock FullBlock | rz == 0])

-- | The chunk of 'D.groundChunk' with the most pockets a generator can return: every covered cell a slope of its own.
slopes ∷ GeneratorSpec Mat
slopes = GeneratorSpec (\case Rock → "rock"; Dirt → "dirt") (BelowBlock Rock) 0 1000 (const 1000) (\_ (_ ∷ Word8) (_ ∷ Word8) → replicate 32 (SolidStretch 1 Rock DipNW))

-- ---------------------------------------------------------------------------
-- Services and readings

-- | A service over the cave, with an arena over it and the client that opened it; the owner never chose a piece of work again
-- after a step of it that changed nothing.
withCave ∷ Rig → Config → (Service → Client → ArenaLease → IO a) → IO a
withCave rig config body = withRigService rig config $ \svc → do
  (client, lease) ← openCave svc rig
  result ← body svc client lease
  atomically (inspectIdleRepeatsSTM svc) >>= (`shouldBe` [])
  pure result

openCave ∷ Service → Rig → IO (Client, ArenaLease)
openCave svc rig = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client "main" (generatorOver rig caveWorld)) >>= await svc >>= expectSuccess
  pure (client, lease)

-- | A small resident bank: the examples that make chunks leave memory fill it with far chunks.
small ∷ Config
small = generatedConfig 2 (smallestResident 2 + 4 * chunkFigure)

-- | The smallest resident bank, with views of up to sixteen regions: one view's demand can hold the camera's share full.
roomy ∷ Config
roomy = defaultConfig {configLimits = either (error . show) id (mkLimits ((generatedSpec 2 (smallestResident 2)) {specCameraRegions = 16}))}

-- | A view over the mouth's region alone.
mouthView ∷ Service → Client → ArenaLease → IO View
mouthView svc client lease = do
  view ← okOf (openView svc client)
  void $ okOf (setViewDemand svc view lease [mouthDemand])
  pure view

mouthDemand ∷ RegionDemand
mouthDemand = RegionDemand mouth (box 0 2 0 1) False

box ∷ Int → Int → Int → Int → Coverage
box x0 x1 y0 y1 = either (error . show) id (coverageBox x0 x1 y0 y1 0 32)

readCellIn ∷ Service → ArenaLease → TileCoord → IO ()
readCellIn svc lease at = void (okOf (cellAt svc lease at) >>= await svc >>= expectSuccess)

-- | Read cells of far chunks, one chunk after another, until none of the given chunks is held: the far chunks read.
evict ∷ Service → ArenaLease → [RegionCoord] → IO [RegionCoord]
evict svc lease targets = go (0 ∷ Integer) []
  where
    go i read'
      | i >= 64 = expectationFailure "the chunks did not leave memory" >> pure read'
      | otherwise = do
          held ← chunksHeld svc targets
          if Set.null held
            then pure read'
            else do
              let r = RegionCoord (fromInteger (20 + i)) 20 0
              readCellIn svc lease (tile (16 * (20 + i)) 320 4)
              go (i + 1) (r : read')

-- | The given chunks the model charges the arena for.
chunksHeld ∷ Service → [RegionCoord] → IO (Set RegionCoord)
chunksHeld svc regions = do
  m ← inspectModel svc
  pure (Set.fromList [regionCoord i | i ← modelRegions m, regionCoord i `elem` regions, regionChunkBytes i /= Nothing])

chunksGenerated ∷ Rig → IO (Set RegionCoord)
chunksGenerated rig = Set.fromList <$> chunkCalls rig

-- | The calls of either function that ran on the owner thread.
onOwner ∷ Rig → IO [Call]
onOwner rig = do
  owner ← ownerThreads rig
  filter (\c → Set.member (threadOf c) owner) <$> readTVarIO (rigCalls rig)

threadOf ∷ Call → ThreadId
threadOf = \case
  ChunkCall _ t → t
  SkyCall _ t → t

knowledgeOf ∷ Service → ArenaLease → IO Revision
knowledgeOf svc lease = statusKnowledgeRevision <$> atomically (heldStatusSTM svc lease)

usedOf ∷ Service → ArenaLease → IO Integer
usedOf svc lease = toInteger . statusUsedBytes <$> atomically (heldStatusSTM svc lease)

-- | The owner is at rest: quiescent, every chain with no step to take and no analysis being made, and no load job.
atRest ∷ Service → STM ()
atRest svc = do
  quiescent ← backedQuiescentSTM svc
  m ← inspectModelSTM svc
  check (quiescent && null (modelJobs m))

-- | Whether a chain's ask (a region's stored maximum and the chunk figure) fits the camera's resident share as it stands: the
-- resident bank less the explicit reserve, less what the camera's count holds.
askFitsShare ∷ Service → IO Bool
askFitsShare svc = do
  m ← inspectModel svc
  let CameraCount regions reserved chunks = modelCameraCount m
      limits = modelLimits m
      share = toInteger (limitBytes limits ResidentBank) - toInteger (limitExplicitResidentBytes limits)
      ask = toInteger (limitRegionStoredBytes limits) + toInteger (limitChunkBytes limits)
  pure (share - toInteger (regions + reserved + chunks) >= ask)

-- | At rest, with the arena's chain owing nothing.
restIdle ∷ Service → ArenaLease → IO ()
restIdle svc lease = waitDrain (atRest svc >> heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery)
