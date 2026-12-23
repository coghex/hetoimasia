-- | The draw input over generated ground held as chunks: what a window of a
-- column, the highest solid cell, the follow camera and a cell plan answer when
-- the ground is a function source's packed chunks, some of them not held.
--
-- Every expected run and level is stated here from the ground's own
-- description, never read back from the kernel. Each example also checks that
-- its reads call neither of the ground's two functions.
module Test.TerrainRender2D.GeneratedFacts (spec) where

import Control.DeepSeq (NFData (..))
import Control.Monad (forM)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate
import Hetoimasia.Terrain.Generated
import Hetoimasia.Terrain.Query (QueryError (..), QueryLimits (..), defaultQueryLimits)
import Hetoimasia.Terrain.Render2D.Camera
import Hetoimasia.Terrain.Render2D.Cells
import Hetoimasia.Terrain.Render2D.Facts
import Hetoimasia.Terrain.Render2D.Knowledge
import Hetoimasia.Terrain.Shape (ViewFacing (..))
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec
import Test.TerrainRender2D.CellFixtures (Scene (..), camera0, knowledgeOf, loadAssets, planScene)
import Test.TerrainRender2D.Fixtures (axis, column, maskNo, setup, versions)

spec ∷ Spec
spec = describe "Facts over generated ground" $ do
  windows
  surfaces
  changed
  cameras
  plans

-- ---------------------------------------------------------------------------
-- The ground

data Strata = Stone | Loam
  deriving stock (Eq, Show, Bounded, Enum)

instance NFData Strata where
  rnf material = material `seq` ()

-- | Levels 0 to 96: stone at levels 0 to 35 and loam at 36 to 39 in every
-- column, the sky level 40; column (5, 5) also holds air at 40 to 63 and stone
-- at 64 to 71, its sky level 72. Each function adds one to the count at every
-- call.
strata ∷ IORef Int → GeneratorSpec Strata
strata calls =
  GeneratorSpec
    { genMaterialName = \case
        Stone → "stone"
        Loam → "loam"
    , genBelow = BelowBlock Stone
    , genLowest = 0
    , genHighest = 96
    , genSkyLevel = \(Column x y) → counted (if (axisValue x, axisValue y) == (5, 5) then 72 else 40)
    , genChunk = \(RegionCoord rx ry rz) lx ly → counted $ case rz of
        1 → [SolidStretch 4 Stone FullBlock, SolidStretch 4 Loam FullBlock]
        2 → [SolidStretch 8 Stone FullBlock | (rx, ry, lx, ly) == (0, 0, 5, 5)]
        _ → [SolidStretch 32 Stone FullBlock | rz <= 0]
    }
  where
    counted ∷ a → a
    counted answer = unsafePerformIO (answer <$ modifyIORef' calls (+ 1))
    {-# NOINLINE counted #-}

-- | The chunks over columns 0 to 15: levels 0 to 31, 32 to 63 and 64 to 95.
data Held = First | Second | Third
  deriving stock (Eq, Enum, Bounded)

-- | An example over the ground with the chunks it lists held. The calls counted
-- when its chunks are packed are still the count when it ends.
overGround ∷ (([Held] → HeldGround) → IO ()) → IO ()
overGround body = do
  calls ← newIORef 0
  held ← withGenerated (strata calls) (fail . show) $ \source → do
    chunks ← forM [minBound .. maxBound] $ \name →
      either (fail . show) (\chunk → pure (name, chunk)) (packChunk source (RegionCoord 0 0 (fromIntegral (fromEnum name))))
    pure (\names → heldGround source (foldr holdChunk noChunks [chunk | (name, chunk) ← chunks, name `elem` names]))
  packed ← readIORef calls
  packed `shouldSatisfy` (> 0)
  body held
  readIORef calls `shouldReturn` packed

-- | Facts over held ground with the sky levels stated, every level ready.
facts ∷ HeldGround → [((Integer, Integer), Integer)] → Changes → TerrainFacts
facts ground skies changes = TerrainFacts versions (GeneratedGround ground (Map.fromList [(column x y, sky) | ((x, y), sky) ← skies])) changes AllKnown

-- | The runs of a column over @[lo, hi)@, as plain triples.
runs ∷ TerrainFacts → (Integer, Integer) → Integer → Integer → [(Integer, Integer, FKind)]
runs given (x, y) lo hi = case columnFacts defaultQueryLimits given (column x y) lo hi of
  Left refusal → error ("the window was refused: " <> show refusal)
  Right found → [(a, b, kind) | FRun a b kind ← found]

-- | Limits of 96 levels a window and this many returned runs.
limited ∷ Int → QueryLimits
limited count = QueryLimits {limitReturnedRuns = count, limitRangeLevels = 96}

stone, loam ∷ FKind
stone = block "stone"
loam = block "loam"

block ∷ String → FKind
block name = case cellOccupant (blockCell name) of
  Nothing → FAir
  Just (UniformMaterial material, key) → FSolid material key
  Just (PerCornerMaterials contents, key) → FExact contents key

blockCell ∷ String → Cell
blockCell name = CornerSolid (checked (mkMaterialId name)) (maskNo 15)

checked ∷ Show e ⇒ Either e a → a
checked = either (error . show) id

-- | Changes of column (0, 0) from its runs.
changesAt00 ∷ [(Integer, Integer, ChangeRun)] → Changes
changesAt00 stored = checked (changesFromRuns (ChangeLimits 100) [(column 0 0, checked (mkZRange lo hi), run) | (lo, hi, run) ← stored])

-- | The surface is missing at this level of the chunk of columns 0 to 15.
missingAt ∷ Integer → SurfaceResult
missingAt level = SurfaceUnavailable (ChunkKey 0 0) (Just (axis level))

-- ---------------------------------------------------------------------------

windows ∷ Spec
windows = do
  it "answers a window of a column from the three held chunks, with no sky level stated" $ overGround $ \held → do
    let given = facts (held [First, Second, Third]) [] emptyChanges
    runs given (0, 0) (-4) 100 `shouldBe` [(-4, 36, stone), (36, 40, loam), (40, 100, FAir)]
    runs given (5, 5) 32 96 `shouldBe` [(32, 36, stone), (36, 40, loam), (40, 64, FAir), (64, 72, stone), (72, 96, FAir)]
    -- the limits hold for the whole window: five runs over the three chunks, at most three in any one
    columnFacts (limited 5) given (column 5 5) 0 96 `shouldBe` Right [FRun 0 36 stone, FRun 36 40 loam, FRun 40 64 FAir, FRun 64 72 stone, FRun 72 96 FAir]
    columnFacts (limited 4) given (column 5 5) 0 96 `shouldBe` Left (TooManyRuns 4)
    columnFacts (limited 5) given (column 5 5) 0 97 `shouldBe` Left (RangeTooLarge 97 96)
  it "answers unknown for the levels of a chunk that is not held" $ overGround $ \held → do
    runs (facts (held [First, Third]) [] emptyChanges) (0, 0) 0 96 `shouldBe` [(0, 32, stone), (32, 64, FUnknown), (64, 96, FAir)]
    -- two chunks that are not held are one unknown run
    columnFacts (limited 1) (facts (held [First]) [] emptyChanges) (column 0 0) 32 96 `shouldBe` Right [FRun 32 96 FUnknown]
  it "needs no chunk at or above a stated sky level" $ overGround $ \held → do
    runs (facts (held [First, Second]) [((0, 0), 40)] emptyChanges) (0, 0) 0 96 `shouldBe` [(0, 36, stone), (36, 40, loam), (40, 96, FAir)]
    -- the facts' own map states the levels, not a level the ground was given before
    runs (facts (statedSky 40 (held [First, Second])) [] emptyChanges) (0, 0) 0 96 `shouldBe` [(0, 36, stone), (36, 40, loam), (40, 64, FAir), (64, 96, FUnknown)]

surfaces ∷ Spec
surfaces = it "answers the highest solid cell, or the level whose chunk it lacks" $ overGround $ \held → do
  let whole = facts (held [First, Second, Third]) [] emptyChanges
      partial skies = facts (held [First, Second]) skies emptyChanges
  surfaceAt whole (column 0 0) `shouldBe` SurfacePresent (axis 39)
  surfaceAt whole (column 5 5) `shouldBe` SurfacePresent (axis 71)
  surfaceAt (partial []) (column 0 0) `shouldBe` missingAt 95
  surfaceAt (facts (statedSky 40 (held [First, Second])) [] emptyChanges) (column 0 0) `shouldBe` missingAt 95
  surfaceAt (partial [((0, 0), 40)]) (column 0 0) `shouldBe` SurfacePresent (axis 39)

changed ∷ Spec
changed = do
  it "reads a stored removal and a stored block over held ground" $ overGround $ \held → do
    let stored = changesAt00 [(39, 40, Tagged ReplaceAir), (50, 51, Exact (blockCell "stone"))]
        given = facts (held [First, Second]) [((0, 0), 40)] stored
    runs given (0, 0) 32 64 `shouldBe` [(32, 36, stone), (36, 39, loam), (39, 50, FAir), (50, 51, stone), (51, 64, FAir)]
    surfaceAt given (column 0 0) `shouldBe` SurfacePresent (axis 50)
  it "reads stored changes that fix their own cells where the chunk is not held" $ overGround $ \held → do
    let stored = changesAt00 [(38, 39, Exact (blockCell "stone")), (39, 40, Tagged ReplaceAir)]
        given = facts (held [First, Third]) [((0, 0), 40)] stored
    runs given (0, 0) 32 64 `shouldBe` [(32, 38, FUnknown), (38, 39, stone), (39, 64, FAir)]
    surfaceAt given (column 0 0) `shouldBe` SurfacePresent (axis 38)

cameras ∷ Spec
cameras = it "follows the surface of held ground, and demands the level whose chunk it lacks" $ overGround $ \held → do
  let followed names = do
        camera ← newCamera defaultCameraConfig (axis 0) (axis 0) (axis 0)
        stepFollow <$> refollow defaultCameraConfig (facts (held names) [] emptyChanges) camera
  followed [First, Second, Third] `shouldBe` Right (FollowAdopted (axis 39))
  followed [First, Second] `shouldBe` Right (FollowUnavailable (demandFrom [(ChunkKey 0 0, 95, 96)]))

plans ∷ Spec
plans = it "keeps the levels of a chunk that is not held pending in a cell plan, and demands them" $ overGround $ \held → do
  assets ← loadAssets 5
  let plan =
        planScene
          assets
          Scene
            { sceneFacts = facts (held [First, Third]) [] emptyChanges
            , sceneKnowledge = knowledgeOf 1 CellDiscovered []
            , sceneCamera = camera0 FaceSouth 0 0 39
            , sceneSetup = setup 320 240
            , sceneConfig = defaultCellConfig
            }
      demand = cellPlanDemand plan
      covers level (lo, hi) = lo <= level && level < hi
      atOrigin (TileCoord x y _) = (x, y) == (axis 0, axis 0)
      levelOf (TileCoord _ _ z) = toInteger (axisValue z)
  cellPlanProgress plan `shouldBe` Settled
  cdTruncated demand `shouldBe` False
  [pendingLevels span' | span' ← cellPlanPending plan, pendingColumn span' == Just (column 0 0)] `shouldSatisfy` any (covers 39)
  [levelOf tile | Just tile ← map quadCell (cellPlanQuads plan), atOrigin tile, covers (levelOf tile) (32, 40)] `shouldBe` []
  [demandIntervals chunk | chunk ← demandChunks (cdVisible demand), demandChunk chunk == ChunkKey 0 0] `shouldSatisfy` any (any (covers 39))
  cdPrefetch demand `shouldBe` emptyDemand
