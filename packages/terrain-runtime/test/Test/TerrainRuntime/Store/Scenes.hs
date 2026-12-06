-- | The discovery scenes the store specs replay, and the driver that runs #661's
-- operations against the page-resident store and against its plain reference
-- ('Retained') on the same candidates.
--
-- A removal or a batch is planned by the production store planner through a window
-- filled page by page from the disk; the reference applies the candidate #661
-- itself produces from its own in-memory records; after every committed step the
-- store's records, read back from pages, must equal the reference's.
module Test.TerrainRuntime.Store.Scenes
  ( Scene (..)
  , twoOpenings
  , openingA
  , openingB
  , sealedStack
  , mixedFamilies
  , mixedWallA
  , mixedWallB
  , limitsWith
  , limitsSpec
  , envFor
  , Run (..)
  , newRun
  , removeCell
  , narrowCell
  , Placement (..)
  , placeCells
  , placeUnplanned
  , identFor
  , yard
  , rooms
  , batchStep
  , batchStepWith
  , drain
  , knowledgeThrough
  , compareKnowledge
  ) where

import Control.Monad (foldM)
import qualified Data.ByteString as BS
import Hetoimasia.Terrain.Connectivity (defaultConnectivityLimits, prepareConnectivity)
import Hetoimasia.Terrain.Changes (CellReplacement)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Palette (emptyPalette, internSourceMaterials)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..), defaultSourceLimits, mkSource)
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreSpec, cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead)

-- | A source and the cells the specs remove.
data Scene = Scene
  { sceneName ∷ String
  , sceneSpec ∷ SourceSpec
  }

-- | A cave along X with a side branch, sealed in stone below a sky at level 8: the
-- two ends are opened by removing the wall and shaft cells at either end.
twoOpenings ∷ Scene
twoOpenings =
  Scene "two openings" $
    SourceSpec
      ["stone", "slab"]
      [CornerLayerSpec Nothing (Just 8) "stone" 15]
      ([PatchSpec x 0 5 6 SpecAir | x ← [2 .. 8]] <> [PatchSpec 5 y 5 6 SpecAir | y ← [1 .. 3]])

openingA, openingB ∷ [(Integer, Integer, Integer)]
openingA = [(1, 0, z) | z ← [5 .. 7]]
openingB = [(9, 0, z) | z ← [5 .. 7]]

-- | Solid ground to a sky at level 8 with no cave: a stack of cells removed in one
-- column makes a shaft that joins runs.
sealedStack ∷ Scene
sealedStack = Scene "sealed stack" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing (Just 8) "stone" 15] [])

-- | The cave of 'twoOpenings' with both families authored into its walls and floor: a corner block, a
-- side ramp and a corner slope in the west wall, a corner slope and an authored corner zero (air) in the
-- east wall, and a NW-high corner bank under the cave floor.
mixedFamilies ∷ Scene
mixedFamilies =
  Scene "mixed families" $
    SourceSpec
      ["stone", "slab"]
      [CornerLayerSpec Nothing (Just 8) "stone" 15]
      ( [PatchSpec x 0 5 6 SpecAir | x ← [2 .. 8]]
          <> [PatchSpec 5 y 5 6 SpecAir | y ← [1 .. 3]]
          <> [ PatchSpec 1 0 5 6 (SpecCorner "stone" 15)
             , PatchSpec 1 0 6 7 (SpecCorner "slab" 3)
             , PatchSpec 1 0 7 8 (SpecCorner "slab" 9)
             , PatchSpec 9 0 6 7 (SpecCorner "slab" 6)
             , PatchSpec 9 0 7 8 (SpecCorner "slab" 0)
             , PatchSpec 4 0 4 5 (SpecCorner "slab" 1)
             ]
      )

-- | The west and east wall cells of 'mixedFamilies'; the last east cell is an authored corner zero, which
-- is air, so removing it changes nothing.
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

envFor ∷ DiscoveryLimits → Scene → Env
envFor limits scene = case mkSource defaultSourceLimits (sceneSpec scene) of
  Left e → error ("source refused: " <> show e)
  Right src → case prepareConnectivity defaultConnectivityLimits src of
    Left e → error ("compilation refused: " <> show e)
    Right (conn, _) → mkEnv limits src conn

-- | The store, its disk, the plain reference and the environment.
data Run = Run
  { runH ∷ H
  , runRef ∷ Retained
  , runScene ∷ Scene
  , runBatch ∷ Integer
  , runEnv ∷ Env
  , runPlans ∷ [Plan]
  }

-- | A fresh store and reference for a scene, with the batch size of its
-- environment.
newRun ∷ StoreSpec → Scene → Integer → Run
newRun spec scene batch = Run (newH spec (identFor scene)) (newRetained (ArenaId 1)) scene batch (envFor (limitsWith batch) scene) []

-- | The identity of a scene's store: its arena and source numbers and the palette of the scene's own materials, interned in authored order
-- as an arena interns its source.
identFor ∷ Scene → StoreIdentity
identFor scene = case mkSource defaultSourceLimits (sceneSpec scene) of
  Left e → error ("source refused: " <> show e)
  Right src → case internSourceMaterials src emptyPalette of
    Left e → error ("palette refused: " <> show e)
    Right palette → ident0 {siPalette = palette}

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
          envN = envFor (limitsWith n) (runScene run)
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

-- | Stone below level 4 and open sky above it: a flat yard where a pile can stand anywhere.
yard ∷ Scene
yard = Scene "yard" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing (Just 4) "stone" 15] [])

-- | Two rooms of one level at level 2, x 1 to 4 and x 6 to 9, over y 1 to 13, joined through the wall at x 5 by the doorways given by
-- their y. Everything else is stone, up to the top of the world.
rooms ∷ [Integer] → Scene
rooms doors = Scene "rooms" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] ([PatchSpec x y 2 3 SpecAir | x ← [1 .. 4] <> [6 .. 9], y ← [1 .. 13]] <> [PatchSpec 5 y 2 3 SpecAir | y ← doors]))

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
