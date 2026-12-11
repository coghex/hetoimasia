-- | An arena over the game's generator: its open, its reads and the loads they need, generation on the service's workers, chunks
-- dropped and generated again, the typed failures, and the workers' lifecycle. Over the labelled generator of
-- "Test.TerrainRuntime.FunctionArena.Rig"; the examples assert outcomes and the model's figures, never order or timing.
module Test.TerrainRuntime.FunctionArena (spec) where

import Control.Concurrent.STM
import Control.Monad (forM_, void)
import qualified Data.Set as Set
import Control.DeepSeq (NFData (..))
import Hetoimasia.Terrain.Cell (Column (..), ZRange, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Generated (ChunkFailure (..), GeneratedError (..), GeneratorSpec (..))
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Residency (RegionInfo (..), coverageSubset, modelRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Source (SourceError (..), SourceLimits (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig

spec ∷ Spec
spec = describe "A function arena" $ do
  opening
  reading
  dropping
  lifecycle

-- ---------------------------------------------------------------------------
-- The open

opening ∷ Spec
opening = do
  it "opens with a lease and calls neither function; a refused or throwing specification settles typed and claims no name; the definition bytes are counted as a recipe's" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      _ ← okOf (openGeneratedArena svc client "main" (generator rig)) >>= await svc >>= expectSuccess
      chunkCalls rig `shouldReturn` []
      skyCalls rig `shouldReturn` []
      -- 4,096 materials: refused, and the name is free
      okOf (openGeneratedArena svc client "many" (manySpec rig)) >>= await svc >>= (`shouldBe` Left (Failed (Generator (SpecificationRefused (GeneratedTooManyMaterials 4095))))) . void'
      _ ← okOf (openGeneratedArena svc client "many" (generator rig)) >>= await svc >>= expectSuccess
      -- a mapping that throws: typed, and the name is free
      okOf (openGeneratedArena svc client "thrown" (throwingNames rig)) >>= await svc >>= (`shouldBe` Left (Failed (Generator SpecificationThrew))) . void'
      _ ← okOf (openGeneratedArena svc client "thrown" (generator rig)) >>= await svc >>= expectSuccess
      -- the throw wins over inverted levels, and an invalid specification over a name in use
      okOf (openGeneratedArena svc client "main" (throwingNames rig) {genLowest = 200}) >>= await svc >>= (`shouldBe` Left (Failed (Generator SpecificationThrew))) . void'
      settleChecks svc
    -- the header, two materials' records and the identifiers "rock" and "dirt"
    let count = 64 + 2 * 16 + 4 + 4
    withRigService rig defaultConfig {configSourceLimits = (configSourceLimits defaultConfig) {limitDefinitionBytes = count}} $ \svc → do
      client ← okOf (registerClient svc)
      void (okOf (openGeneratedArena svc client "exact" (generator rig)) >>= await svc >>= expectSuccess)
    withRigService rig defaultConfig {configSourceLimits = (configSourceLimits defaultConfig) {limitDefinitionBytes = count - 1}} $ \svc → do
      client ← okOf (registerClient svc)
      okOf (openGeneratedArena svc client "over" (generator rig)) >>= await svc >>= (`shouldBe` Left (Failed (Definition (DefinitionTooLarge (toInteger count) (count - 1))))) . void'
      okOf (attachArena svc client "over") >>= await svc >>= (`shouldBe` Left (Failed NotFound)) . void'

  it "is refused before admission when the chunk figure is zero, where a recipe arena opens and reads" $ do
    rig ← newRig
    withRigService rig (configWith id) $ \svc → do
      (_, lease) ← openMain svc "recipe"
      void (readCell svc lease (tile 0 0 0))
      client ← okOf (registerClient svc)
      refusedWith <$> openGeneratedArena svc client "generated" (generator rig) >>= (`shouldSatisfy` isInvalid)
      chunkCalls rig `shouldReturn` []

  it "records no call on a generation worker in a service that opens only a recipe arena" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openMain svc "recipe"
      void (readCell svc lease (tile 0 0 0))
      readTVarIO (rigCalls rig) `shouldReturn` []

-- ---------------------------------------------------------------------------
-- Reads

reading ∷ Spec
reading = do
  it "answers a cell from its region's chunk, generated on a worker; a cell at the sky level calls no chunk, and one outside the stated levels calls nothing" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      materialOf . cellValue <$> readCell svc lease (tile 1 2 12) `shouldReturn` expectedCell 1 2 12
      chunkCalls rig `shouldReturn` [region 0 0 0]
      workers ← workerThreads rig
      calls ← readTVarIO (rigCalls rig)
      [t | ChunkCall _ t ← calls, not (Set.member t workers)] `shouldBe` []
      -- at its column's sky level (x = 1: 41): air, and no chunk
      materialOf . cellValue <$> readCell svc lease (tile 1 2 41) `shouldReturn` Nothing
      chunkCalls rig `shouldReturn` [region 0 0 0]
      -- below the lowest level and at the highest, over a sky-level function that throws: no call of either
      atomically (writeTVar (rigSkyAll rig) True)
      callsBefore ← length <$> readTVarIO (rigCalls rig)
      materialOf . cellValue <$> readCell svc lease (tile 3 3 (-5)) `shouldReturn` Just "rock"
      materialOf . cellValue <$> readCell svc lease (tile 3 3 128) `shouldReturn` Nothing
      length <$> readTVarIO (rigCalls rig) `shouldReturn` callsBefore
      -- a range over the limit is refused before the function is called
      refusedWith <$> columnAt svc lease (column 3 3) (range 0 8193) >>= (`shouldSatisfy` isInvalid)
      length <$> readTVarIO (rigCalls rig) `shouldReturn` callsBefore
      noSkyOnOwner rig
      settleChecks svc

  it "answers a column across chunks, asking none above the sky level; the largest column read; returned-run limits as the kernel answers them" $ do
    rig ← newRig
    withRigService rig defaultConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      runsOf <$> readColumn svc lease (column 2 0) (range (-4) 100) `shouldReturn` expectedRuns 2 0 (-4) 100
      Set.fromList <$> chunkCalls rig `shouldReturn` Set.fromList [region 0 0 0, region 0 0 1]
      -- the largest range under the default limits
      runsOf <$> readColumn svc lease (column 5 5) (range (-4096) 4096) `shouldReturn` expectedRuns 5 5 (-4096) 4096
      settleChecks svc
    let oneRun = defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitReturnedRuns = 1}}
    rig1 ← newRig
    withRigService rig1 oneRun $ \svc → do
      (_, lease) ← openGenerated svc rig1 "main"
      settledColumn svc lease (column 0 0) (range 0 64) >>= (`shouldSatisfy` isTooLarge)
      setFault rig1 (region 0 1 1) (Just SolidAbove)
      settledColumn svc lease (column 0 16) (range 0 64) >>= (`shouldBe` Left (Failed (Generator (ChunkRefused (region 0 1 1) (SolidAboveSky (column 0 16))))))
      noSkyOnOwner rig1
    let noRuns = defaultConfig {configQueryLimits = Q.defaultQueryLimits {Q.limitReturnedRuns = 0}}
    rig0 ← newRig
    withRigService rig0 noRuns $ \svc → do
      (_, lease) ← openGenerated svc rig0 "main"
      atomically (writeTVar (rigSkyAll rig0) True)
      settledColumn svc lease (column 0 0) (range (-10) 20) >>= (`shouldSatisfy` isTooLarge)
      skyCalls rig0 `shouldReturn` []

-- ---------------------------------------------------------------------------
-- Dropping and generating again

dropping ∷ Spec
dropping = do
  it "keeps the resident bank within its limit as reads over more regions than fit drop chunks, and generates a dropped chunk again" $ do
    rig ← newRig
    withRigService rig (generatedConfig 1 (smallestResident 1)) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      forM_ [0 .. 19] $ \i → do
        materialOf . cellValue <$> readCellPatient svc lease (tile (16 * i) 0 12) `shouldReturn` expectedCell (16 * i) 0 12
        residentWithinLimit svc
        inspectInvariants svc >>= (`shouldBe` [])
      materialOf . cellValue <$> readCellPatient svc lease (tile 0 0 12) `shouldReturn` expectedCell 0 0 12
      chunkCallsOf rig (region 0 0 0) `shouldReturn` 2
      settleChecks svc

  it "drops a chunk alone and keeps its region's detail; the cell at the sky level above the detail reads no chunk; a read that needs the chunk generates it again" $ do
    rig ← newRig
    withChunkDroppedAlone rig 1 noProbe $ \svc lease → do
      kept ← droppedInfo svc
      regionChunkBytes kept `shouldBe` Nothing
      (regionBytes kept > 0) `shouldBe` True
      inspectInvariants svc >>= (`shouldBe` [])
      calls ← chunkCallsOf rig droppedRegion
      materialOf . cellValue <$> readCellPatient svc lease (tile 0 0 40) `shouldReturn` Nothing
      chunkCallsOf rig droppedRegion `shouldReturn` calls
      merged ← droppedInfo svc
      coverageSubset (regionCoverage kept) (regionCoverage merged) `shouldBe` True
      runsOf <$> readColumn svc lease droppedColumn (range 32 42) `shouldReturn` expectedRuns 0 0 32 42
      chunkCallsOf rig droppedRegion `shouldReturn` calls + 1
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Lifecycle

lifecycle ∷ Spec
lifecycle = pure ()

-- ---------------------------------------------------------------------------
-- Helpers

-- | The generator with 4,096 materials.
manySpec ∷ Rig → GeneratorSpec Many
manySpec rig =
  GeneratorSpec
    { genMaterialName = \(Many n) → "m" <> show n
    , genBelowMaterial = Many 0
    , genLowest = 0
    , genHighest = 128
    , genSkyLevel = genSkyLevel (generator rig)
    , genChunk = \_ _ _ → []
    }

newtype Many = Many Int
  deriving stock (Eq, Show)

instance Bounded Many where
  minBound = Many 0
  maxBound = Many 4095

instance Enum Many where
  fromEnum (Many n) = n
  toEnum = Many

instance NFData Many where
  rnf (Many n) = n `seq` ()

-- | The rig's generator whose material-name mapping throws.
throwingNames ∷ Rig → GeneratorSpec Mat
throwingNames rig = (generator rig) {genMaterialName = \_ → throwErrorCall "the material-name mapping threw"}
  where
    throwErrorCall = errorWithoutStackTrace

void' ∷ Either Settlement a → Either Settlement ()
void' = fmap (const ())

isInvalid ∷ Maybe Refused → Bool
isInvalid = \case
  Just (RefusedInvalid _) → True
  _ → False

isTooLarge ∷ Either Settlement a → Bool
isTooLarge = \case
  Left (Failed (TooLarge _)) → True
  _ → False

readColumn ∷ Service → ArenaLease → Column → ZRange' → IO ColumnAnswer
readColumn svc lease c r = okOf (columnAt svc lease c r) >>= await svc >>= expectSuccess

settledColumn ∷ Service → ArenaLease → Column → ZRange' → IO (Either Settlement ())
settledColumn svc lease c r = void' <$> (okOf (columnAt svc lease c r) >>= await svc)

type ZRange' = ZRange

runsOf ∷ ColumnAnswer → [(Integer, Integer, Maybe String)]
runsOf answer = [(zRangeLo (Q.runRange r), zRangeHi (Q.runRange r), materialOf (Q.runCell r)) | r ← columnAnswerRuns answer]

-- | What the model has of 'droppedRegion'.
droppedInfo ∷ Service → IO RegionInfo
droppedInfo svc = do
  m ← inspectModel svc
  case [i | i ← modelRegions m, regionCoord i == droppedRegion] of
    i : _ → pure i
    [] → expectationFailure "the dropped region is not resident" >> fail "unreachable"

-- | No call of the sky-level function ran on the owner thread.
noSkyOnOwner ∷ Rig → IO ()
noSkyOnOwner rig = do
  owner ← ownerThreads rig
  calls ← skyCalls rig
  [c | (c, t) ← calls, Set.member t owner] `shouldBe` []
