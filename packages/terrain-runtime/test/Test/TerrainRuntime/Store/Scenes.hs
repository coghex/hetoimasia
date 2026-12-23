-- | The discovery scenes the store specs replay, and the driver that runs #661's
-- operations against the page-resident store and against its plain reference
-- ('Retained') on the same candidates.
--
-- A removal or a batch is planned by the production store planner through a window
-- filled page by page from the disk; the reference applies the candidate #661
-- itself produces from its own in-memory records; after every committed step the
-- store's records, read back from pages, must equal the reference's.
--
-- Each scene ('GroundScene') states its cells as a function specification, held with the packed chunks an example's cells lie in or
-- that its queries read.
module Test.TerrainRuntime.Store.Scenes
  ( -- * The scenes
    openingA
  , openingB
  , mixedWallA
  , mixedWallB
  , limitsWith
  , limitsSpec
  , Run (..)
  , removeCell
  , narrowCell
  , Placement (..)
  , placeCells
  , placeUnplanned
  , Rock (..)
  , GroundScene (..)
  , CellRegion
  , groundScene
  , groundEnv
  , groundIdent
  , groundCell
  , withGround
  , supplying
  , newGroundRun
  , stoneBut
  , twoOpeningsGround
  , sealedStackGround
  , mixedFamiliesGround
  , yardGround
  , yardWith
  , stepGround
  , roomsGround
  , junctionGround

    -- * The drivers
  , batchStep
  , batchStepWith
  , drain
  , knowledgeThrough
  , compareKnowledge
  ) where

import Control.DeepSeq (NFData (..))
import Control.Monad (foldM)
import qualified Data.ByteString as BS
import Data.Kind (Type)
import Data.List.NonEmpty (group)
import qualified Data.List.NonEmpty as NonEmpty
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell, Column (..))
import Hetoimasia.Terrain.Changes (CellReplacement, Changes)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue)
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratedSource, GeneratorSpec (..), HeldSource, PackedChunk, Stretch (..), generatedMaterials, holdChunk, holding, noChunks, packChunk, withGenerated)
import Hetoimasia.Terrain.Palette (emptyPalette, internMaterial)
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreSpec, cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead)

-- | The wall and shaft cells at either end of the cave of 'twoOpeningsGround': removing them opens it there.
openingA, openingB ∷ [(Integer, Integer, Integer)]
openingA = [(1, 0, z) | z ← [5 .. 7]]
openingB = [(9, 0, z) | z ← [5 .. 7]]

-- | The west and east wall cells of 'mixedFamiliesGround'; the last east cell is air, so removing it changes nothing.
mixedWallA, mixedWallB ∷ [(Integer, Integer, Integer)]
mixedWallA = [(1, 0, z) | z ← [5 .. 7]]
mixedWallB = [(9, 0, z) | z ← [5 .. 7]]

limitsWith ∷ Integer → DiscoveryLimits
limitsWith = either (error . show) id . mkDiscoveryLimits . limitsSpec

limitsSpec ∷ Integer → DiscoverySpec
limitsSpec batch =
  DiscoverySpec
    { specBatchUpdates = batch
    , specInspectedRecords = 100000
    , specDeltaRecords = 100000
    , specDeltaBytes = 1048576
    , specScratchBytes = 4194304
    , specPendingObligations = 65536
    , specRetainedBytes = 50331648
    , specBoundaryFaces = 1024
    }

-- | The store, its disk, the plain reference and the environment.
data Run = Run
  { runH ∷ H
  , runRef ∷ Retained
  , runEnvOf ∷ DiscoveryLimits → Env
  -- ^ The environment of the run's scene under given limits.
  , runBatch ∷ Integer
  , runEnv ∷ Env
  , runPlans ∷ [Plan]
  }

-- | Remove one cell through the store's planner and apply the reference candidate.
removeCell ∷ Run → TileCoord → Either String Run
removeCell run tile = do
  let h = runH run
      env = runEnv run
      refOutcome = stageRemoval env (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits env)) tile
  (planned, _, _) ← fillWith h (\w → planRemoval env (hStore h) w tile)
  case (refOutcome, planned) of
    (Right NoChange, NoWork) → Right run
    (Right (Staged cand), Planned plan) → do
      ref' ← either (Left . ("reference apply: " <>) . show) Right (applyCandidate cand (runRef run))
      h' ← commitPlan h plan >>= foldHeld
      let run' = run {runH = h', runRef = ref', runPlans = plan : runPlans run}
      compareRecords (retainedRecords ref') h'
      checkH h'
      Right run'
    other → Left ("reference and store disagree: " <> show other)

-- | Narrow one cell to a corner mask through the store's planner and apply the reference candidate. A pair that is not a narrowing is
-- no work on both sides.
narrowCell ∷ Run → TileCoord → CornerMask → Either String Run
narrowCell run tile target = do
  let h = runH run
      env = runEnv run
      refOutcome = stageNarrowing env (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits env)) tile target
  (planned, _, _) ← fillWith h (\w → planNarrowing env (hStore h) w tile target)
  case (refOutcome, planned) of
    (Right NarrowRefused, NoWork) → Right run
    (Right (NarrowStaged cand), Planned plan) → do
      ref' ← either (Left . ("reference apply: " <>) . show) Right (applyCandidate cand (runRef run))
      h' ← commitPlan h plan >>= foldHeld
      let run' = run {runH = h', runRef = ref', runPlans = plan : runPlans run}
      compareRecords (retainedRecords ref') h'
      checkH h'
      Right run'
    other → Left ("reference and store disagree: " <> show other)

-- | One discovery batch through the store, mirrored on the reference with the same
-- number of structural updates.
batchStep ∷ Run → Either String (Run, Bool)
batchStep = batchStepWith (\h env → (\(p, _, _) → (h, p)) <$> fillWith h (planDiscovery env (hStore h)))

-- | 'batchStep' with the plan made by a given planner, which may commit pages of its own (maintenance) and returns the store it
-- planned against.
batchStepWith ∷ (H → Env → Either String (H, Planned)) → Run → Either String (Run, Bool)
batchStepWith planWith run0 = do
  (h, planned) ← planWith (runH run0) (runEnv run0)
  let run = run0 {runH = h}
  case planned of
    NoWork → Right (run, False)
    Planned plan → do
      let n = toInteger (mUpdates (plMeasure plan))
          envN = runEnvOf run (limitsWith n)
      refStep ← either (Left . ("reference: " <>) . show) Right (stepDiscovery envN (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits envN)))
      cand ← case refStep of
        Progress c _ → Right c
        other → Left ("reference did not progress: " <> show other)
      ref' ← either (Left . show) Right (applyCandidate cand (runRef run))
      h' ← commitPlan h plan >>= foldHeld
      compareRecords (retainedRecords ref') h'
      checkH h'
      Right (run {runH = h', runRef = ref', runPlans = plan : runPlans run}, True)
    other → Left ("discovery planning: " <> show other)

-- | Run batches until no obligation remains.
drain ∷ Run → Either String (Run, Int)
drain = go 0
  where
    go n run
      | n > (2000 ∷ Int) = Left "discovery did not drain"
      | otherwise = do
          (run', progressed) ← batchStep run
          if progressed then go (n + 1) run' else Right (run', n)

-- | A knowledge query through the store, fetching pages as the provider needs them.
knowledgeThrough ∷ H → (Provider → Observed a) → Either String a
knowledgeThrough h q = go (storeWindow (hStore h)) (0 ∷ Int)
  where
    go w n
      | n > 500 = Left "query did not settle"
      | otherwise = case either (const (Left (MissingRecord (LookupRecord (KeyTodo 0))))) (\prov → observedValue (q prov)) (providerAt (hStore h) w) of
          Right a → Right a
          Left (MissingRecord key) → case missingAt (hStore h) w key of
            Right (Right (Just p)) → case diskRead (hDisk h) p of
              Nothing → Left ("missing page " <> show p)
              Just bs → either (Left . show) (\w' → go w' (n + 1)) (windowInsert (cfgUsablePages (hCfg h)) p bs w)
            Right (Right Nothing) → Left "record unavailable but no page named"
            Right (Left why) → Left (show why)
            Left refusal → Left (show refusal)
          Left other → Left ("query unresolved: " <> show other)

compareKnowledge ∷ Run → [TileCoord] → Either String ()
compareKnowledge run tiles = foldM one () tiles
  where
    env = runEnv run
    one () t = do
      let expected = observedValue (queryCell env (retainedProvider (runRef run)) t)
      actual ← knowledgeThrough (runH run) (\p → queryCell env p t)
      if expected == Right actual then Right () else Left ("knowledge differs at " <> show t <> ": " <> show (expected, actual))

-- ---------------------------------------------------------------------------
-- The scenes' grounds

-- | The materials of the scenes, in the order they declare them.
data Rock = Stone | Slab
  deriving stock (Bounded, Enum, Eq, Show)

instance NFData Rock where
  rnf material = material `seq` ()

-- | A region of cells: 16 columns by 16 and 32 levels, by floor division.
type CellRegion = (Integer, Integer, Integer)

-- | A function source held with the chunks supplied with it: its specification, for an open by the service, and the same source made
-- once, for the kernel's environment and the pure overlay.
data GroundScene = ∀ (s ∷ Type). GroundScene
  { groundName ∷ String
  , groundGenerator ∷ GeneratorSpec Rock
  , groundSource ∷ GeneratedSource s
  , groundChunks ∷ Map.Map CellRegion (PackedChunk s)
  , groundHeld ∷ Ground s
  }

-- | A scene over a specification, with the chunks of these regions supplied.
groundScene ∷ String → GeneratorSpec Rock → [CellRegion] → GroundScene
groundScene name spec regions =
  withGenerated spec (\e → error ("source refused: " <> show e)) $ \source →
    supplyRegions regions (GroundScene name spec source Map.empty noGround)

supplyRegions ∷ [CellRegion] → GroundScene → GroundScene
supplyRegions regions (GroundScene name spec source chunks held) = GroundScene name spec source (chunks <> added) (foldr (withChunk . groundChunk source) held added)
  where
    added = Map.fromList [(region, packed region) | region ← regions, Map.notMember region chunks]
    packed region@(x, y, z) = either (\e → error ("chunk " <> show region <> " refused: " <> show e)) id (packChunk source (RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)))

-- | The scene with the chunks of these tiles supplied as well.
supplying ∷ [TileCoord] → GroundScene → GroundScene
supplying tiles = supplyRegions (Set.toList (Set.fromList [(level x `div` 16, level y `div` 16, level z `div` 32) | TileCoord x y z ← tiles]))
  where
    level = toInteger . axisValue

-- | The kernel's environment over a scene, its chunks supplied.
groundEnv ∷ DiscoveryLimits → GroundScene → Env
groundEnv limits (GroundScene {groundSource = source, groundHeld = held}) = mkFunctionEnv limits source held

-- | A scene's source with its chunks held, for the pure overlay.
withGround ∷ GroundScene → (∀ (s ∷ Type). HeldSource s → r) → r
withGround (GroundScene {groundSource = source, groundChunks = chunks}) k = k (holding source (foldr holdChunk noChunks chunks))

-- | The cell the pure overlay gives at a tile.
groundCell ∷ GroundScene → Changes → TileCoord → Cell
groundCell scene changes t = withGround scene (\held → either (\e → error ("no cell at " <> show t <> ": " <> show e)) id (cellAt held changes t))

-- | The identity of a scene's store, its palette the scene's materials interned in the order they are declared.
groundIdent ∷ GroundScene → StoreIdentity
groundIdent (GroundScene {groundSource = source}) =
  ident0 {siPalette = either (\e → error ("palette refused: " <> show e)) id (foldM (\palette m → snd <$> internMaterial m palette) emptyPalette (generatedMaterials source))}

-- | A fresh store and reference for a scene, with the batch size of its environment.
newGroundRun ∷ StoreSpec → GroundScene → Integer → Run
newGroundRun spec scene batch = Run (newH spec (groundIdent scene)) (newRetained (ArenaId 1)) (`groundEnv` scene) batch (groundEnv (limitsWith batch) scene) []

-- | Stone below a sky at a level that every column shares, but for the cells stated, which hold a shape of a material or air. Level 0 is
-- the lowest stated level: below it all is stone.
stoneBut ∷ Integer → [((Integer, Integer, Integer), Maybe (Rock, GeneratedShape))] → GeneratorSpec Rock
stoneBut sky stated =
  GeneratorSpec
    { genMaterialName = \case
        Stone → "stone"
        Slab → "slab"
    , genBelow = BelowBlock Stone
    , genLowest = 0
    , genHighest = sky
    , genSkyLevel = const sky
    , genChunk = \(RegionCoord rx ry rz) lx ly →
        let x = toInteger rx * 16 + toInteger lx
            y = toInteger ry * 16 + toInteger ly
            base = toInteger rz * 32
         in [stretch (fromIntegral (NonEmpty.length levels)) (NonEmpty.head levels) | levels ← group [at x y z | z ← [base .. base + 31]]]
    }
  where
    cells = Map.fromList stated
    at x y z
      | z >= sky = Nothing
      | otherwise = fromMaybe (Just (Stone, FullBlock)) (Map.lookup (x, y, z) cells)
    stretch thickness = maybe (AirStretch thickness) (uncurry (SolidStretch thickness))

-- | The regions that hold the cells of the scenes about the origin and the cells beside them, of the given layers of regions.
aroundOrigin ∷ [Integer] → [CellRegion]
aroundOrigin layers = [(x, y, z) | x ← [-1 .. 1], y ← [-1 .. 1], z ← layers]

air ∷ [(Integer, Integer, Integer)] → [((Integer, Integer, Integer), Maybe (Rock, GeneratedShape))]
air cells = [(cell, Nothing) | cell ← cells]

caveCells ∷ [(Integer, Integer, Integer)]
caveCells = [(x, 0, 5) | x ← [2 .. 8]] <> [(5, y, 5) | y ← [1 .. 3]]

-- | A cave along X with a side branch, sealed in stone below a sky at level 8: the two ends are opened by removing the wall and shaft
-- cells at either end.
twoOpeningsGround ∷ GroundScene
twoOpeningsGround = groundScene "two openings" (stoneBut 8 (air caveCells)) (aroundOrigin [0])

-- | Solid ground to a sky at level 8 with no cave: a stack of cells removed in one column makes a shaft that joins runs.
sealedStackGround ∷ GroundScene
sealedStackGround = groundScene "sealed stack" (stoneBut 8 []) (aroundOrigin [0])

-- | The cave of 'twoOpeningsGround' with shaped cells in its walls and floor: a full block and two ramps in the west wall, a ramp and an
-- air cell in the east wall, and a peak under the cave floor. Its side branch is the same.
mixedFamiliesGround ∷ GroundScene
mixedFamiliesGround = groundScene "mixed families" (stoneBut 8 (air caveCells <> shaped)) (aroundOrigin [0])
  where
    shaped =
      [ ((1, 0, 5), Just (Stone, FullBlock))
      , ((1, 0, 6), Just (Slab, RampN))
      , ((1, 0, 7), Just (Slab, RampW))
      , ((9, 0, 6), Just (Slab, RampE))
      , ((9, 0, 7), Nothing)
      , ((4, 0, 4), Just (Slab, PeakNW))
      ]

-- | Stone below level 4 and open sky above it: a flat yard where a pile can stand anywhere.
yardGround ∷ GroundScene
yardGround = yardWith (aroundOrigin [0])

-- | The yard with the chunks of these regions supplied and no other.
yardWith ∷ [CellRegion] → GroundScene
yardWith = groundScene "yard" (stoneBut 4 [])

-- | The step of the design's strike: the yard with one full block standing on it at (15, 15, 4), where four regions meet, under open sky.
stepGround ∷ GroundScene
stepGround = groundScene "step" ground (aroundOrigin [0])
  where
    ground = (stoneBut 5 (air [(x, y, 4) | x ← [-16 .. 31], y ← [-16 .. 31], (x, y) /= (15, 15)])) {genSkyLevel = \(Column x y) → if (toInteger (axisValue x), toInteger (axisValue y)) == (15, 15) then 5 else 4}

-- | The level the rock of 'roomsGround' and 'junctionGround' ends at, above every level the examples edit.
rockTop ∷ Integer
rockTop = 96

-- | Two rooms of one level at level 2, x 1 to 4 and x 6 to 9, over y 1 to 13, joined through the wall at x 5 by the doorways given by
-- their y. Everything else is stone, up to 'rockTop'.
roomsGround ∷ [Integer] → GroundScene
roomsGround doors = groundScene "rooms" (stoneBut rockTop (air cells)) (aroundOrigin [0 .. 2])
  where
    cells = [(x, y, 2) | x ← [1 .. 4] <> [6 .. 9], y ← [1 .. 13]] <> [(5, y, 2) | y ← doors]

-- | A six-way junction at (8, 8, 4) with an arm of three cells each way, in rock up to 'rockTop'.
junctionGround ∷ GroundScene
junctionGround = groundScene "junction" (stoneBut rockTop (air cells)) (aroundOrigin [0])
  where
    cells = [(x, 8, 4) | x ← [5 .. 11]] <> [(8, y, 4) | y ← [5 .. 7] <> [9 .. 11]] <> [(8, 8, z) | z ← [1 .. 3] <> [5 .. 7]]

-- | What a request to replace observed cells came to, on the reference and on the store alike.
data Placement
  = -- | Both staged it and the store committed what the reference applied: the new run.
    Placed Run
  | -- | Both refused it as 'MaySeal': the store's committed roots and records are as they were.
    MaySealed
  | -- | Neither had anything to do (the request changes no cell).
    Unchanged
  | -- | The request is not one the source can hold, or an observed cell is stale: both said so and nothing was planned.
    NotPlanned

instance Show Placement where
  show = \case
    Placed _ → "Placed"
    MaySealed → "MaySealed"
    Unchanged → "Unchanged"
    NotPlanned → "NotPlanned"

-- | Plan a replacement through a window filled page by page from the disk, continuing a plan that outgrows its window through a fresh
-- window that keeps what it established, as a caller of the public API does.
placeUnplanned ∷ H → (Window → Placed) → Either String Placed
placeUnplanned h f = go (storeWindow (hStore h)) (0 ∷ Int)
  where
    total = cfgUsablePages (hCfg h)
    go w n
      | n > 40000 = Left "planning did not settle: too many pending pages"
      | otherwise = case f w of
          PlacedBy (Plan.Pending p) → case diskRead (hDisk h) p of
            Nothing → Left ("pending page not on disk: " <> show p)
            Just bs → either (\e → Left ("page " <> show p <> " refused: " <> show e)) (\w' → go w' (n + 1)) (windowInsert total p bs w)
          PlacedBy (Plan.PendingProbes ps) → go (foldl (\w' p → windowProbe total p (maybe BS.empty id (diskRead (hDisk h) p)) w') w ps) (n + 1)
          PlacedBy (Plan.Checkpoint fs) → go (windowCheckpoint fs w) (n + 1)
          other → Right other

-- | Replace observed cells through the store's planner and apply the reference candidate. After a committed exchange the store's records,
-- read back from its pages, and its header must equal the reference's; after a refusal they must be as they were.
placeCells ∷ Run → [CellReplacement] → Either String Placement
placeCells run entries = do
  let h = runH run
      env = runEnv run
      refOutcome = stageReplacement env (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits env)) entries
  placed ← placeUnplanned h (\w → planReplacement env (hStore h) w entries)
  before ← storeRecords h
  case (refOutcome, placed) of
    (Right MaySeal, PlacedMaySeal) → MaySealed <$ (compareRecords before h >> compareRecords (retainedRecords (runRef run)) h)
    (Right PlaceUnchanged, PlacedBy NoWork) → Right Unchanged
    (Right PlaceStale, PlacedStale) → Right NotPlanned
    (Right PlaceInvalid, PlacedInvalid) → Right NotPlanned
    (Right (PlaceStaged cand), PlacedBy (Planned plan)) → do
      ref' ← either (Left . ("reference apply: " <>) . show) Right (applyCandidate cand (runRef run))
      h' ← commitPlan h plan >>= foldHeld
      let run' = run {runH = h', runRef = ref', runPlans = plan : runPlans run}
      compareRecords (retainedRecords ref') h'
      if storeHeader (hStore h') == retainedHeader ref' then Right () else Left ("headers differ: " <> show (storeHeader (hStore h'), retainedHeader ref'))
      checkH h'
      Right (Placed run')
    other → Left ("reference and store disagree: " <> show other)
