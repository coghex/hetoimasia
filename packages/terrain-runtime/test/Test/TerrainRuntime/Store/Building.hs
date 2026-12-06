-- | Closures driven through the store: the fixture its specs and the regional ones share.
--
-- A build is begun, stepped from an empty window each time (so whatever the last step worked out is gone), and committed to the store
-- one plan after another, every page accounted for after each. The oracle of a cut is the in-memory staging of the same request
-- ('stageClosure') from the same records.
module Test.TerrainRuntime.Store.Building
  ( must
  , tile
  , stone
  , slab
  , entriesOf
  , committed
  , comparable
  , begin
  , Pace (..)
  , brisk
  , slow
  , step
  , runOut
  , exhaust
  , Place (..)
  , placeOf
  , stepPlan
  , finish
  , until'
  , stepFrom
  , inRootWalk
  , inIndexBuild
  , seal
  , junction
  , cleaned
  , leftOver
  , worked
  , workedIn
  ) where

import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Discovery.Stored
import Hetoimasia.Terrain.Cell (mkMaterialId)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Taking (..), StoreSpec, Private (..), Roots (rPrivate, rRetiredPages, rWork), cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Data.Word (Word64)
import Test.Hspec hiding (after)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, slab ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))
slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkCornerMask 15))

-- | The request that replaces cells, observing what the reference holds.
entriesOf ∷ Run → [(TileCoord, Cell)] → [CellReplacement]
entriesOf run cells =
  [ CellReplacement t (either (error . show) id (observedValue (queryResolvedCell (runEnv run) (retainedProvider (runRef run)) t))) final
  | (t, final) ← cells
  ]

-- | Commit a plan, and account for every page afterwards.
committed ∷ H → Plan → Either String H
committed h plan = do
  h' ← commitPlan h plan
  h' <$ checkH h'

-- | A header with the store revision left out: it counts publications, which a build has several of.
comparable ∷ Header → Header
comparable hdr = hdr {hAuthority = (hAuthority hdr) {authStore = Revision 0}}

-- | Begin a build and commit its first private records.
begin ∷ Run → [CellReplacement] → Either String H
begin run entries = fst <$> beginPlan run entries

beginPlan ∷ Run → [CellReplacement] → Either String (H, Plan)
beginPlan run entries =
  placeUnplanned h (\w → planClosure (runEnv run) (hStore h) w entries) >>= \case
    PlacedBy (Planned plan) → (\h' → (h', plan)) <$> committed h plan
    other → Left ("no build began: " <> take 400 (show other))
  where
    h = runH run

-- | One step of the live build from the committed store alone: what it committed, or nothing when no build is live. Every step starts
-- from an empty window, so whatever the last one worked out is gone.
step ∷ Pace → Env → H → Either String (Maybe H)
step pace env h = fmap fst <$> stepPlan pace env h

stepPlan ∷ Pace → Env → H → Either String (Maybe (H, Plan))
stepPlan pace env h = stepFrom (storeWindow (hStore h)) pace env h

-- | The same from a given empty window.
stepFrom ∷ Window → Pace → Env → H → Either String (Maybe (H, Plan))
stepFrom empty (Pace bounds halvings) env h = case planBuildStepWith bounds env (hStore h) start of
  BuildEnded → Right Nothing
  _ →
    fillFrom h start (\w → case planBuildStepWith bounds env (hStore h) w of BuildBy planned → planned; BuildExhausted _ planned → planned; BuildEnded → NoWork) >>= \case
      (Planned plan, _, _) → Just . (\h' → (h', plan)) <$> committed h plan
      (other, _, _) → Left ("a build step was not planned: " <> take 400 (show other))
  where
    start = iterate (`reduceWork` empty) empty !! halvings

-- | How much a step takes on: the bounds it is planned under, and how many times the work of its window is halved.
data Pace = Pace !Bounds !Int

brisk, slow ∷ Pace
brisk = Pace standardBounds 0
slow = Pace standardBounds {bdMaxReads = publicationReads} 6

-- | Where a build stood when the builder was discarded.
data Place = Closing !Phase | Applying !Int | Ended
  deriving stock (Eq, Show)

placeOf ∷ H → Either String Place
placeOf h = case rPrivate (storeRoots (hStore h)) of
  Building _ _ (Just (Clearing _ taken)) → Right (Applying (takenWrites taken))
  Building _ _ (Just (Writing _ taken)) → Right (Applying (takenWrites taken))
  Building {} → go (storeWindow (hStore h))
  _ → Right Ended
  where
    roots = storeRoots (hStore h)
    go w = case workRecord (workFor w roots) WorkProgress of
      WorkFound (WorkState progress) → Right (Closing (progressPhase progress))
      WorkUnavailable key → case missingWork w roots key of
        Right (Just p) | Just bytes ← diskRead (hDisk h) p → either (Left . show) go (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
        other → Left ("no page for the control record: " <> show other)
      other → Left ("no control record: " <> show other)

-- | Steps of the live build until one is refused, with the refusal.
runOut ∷ Pace → Env → H → Either String (H, String)
runOut pace env h = case stepPlan pace env h of
  Right (Just (h', _)) → runOut pace env h'
  Right Nothing → Left "the build ended with no refusal"
  Left why → Right (h, why)

-- | Steps of the live build until the backing cannot hold the next: the build ended, why, and what the same step is when the plan that ends
-- the build may hold one byte less than it needs.
exhaust ∷ Pace → Env → H → Either String (H, CapacityWhy, BuildStep)
exhaust pace@(Pace bounds _) env h = do
  (planned, win, _) ← fillFrom h (storeWindow (hStore h)) (\w → case planBuildStepWith bounds env (hStore h) w of BuildBy p → p; BuildExhausted _ p → p; BuildEnded → NoWork)
  case (planned, planBuildStepWith bounds env (hStore h) win) of
    (Planned plan, BuildExhausted why _) → (\h' → (h', why, planBuildStepWith bounds {bdRamBytes = ramTotal (mRam (plMeasure plan)) - 1} env (hStore h) win)) <$> committed h plan
    (Planned plan, _) → committed h plan >>= exhaust pace env
    (other, _) → Left ("the build was not ended: " <> take 400 (show other))

-- | Run the live build to its end, with every place the builder was discarded at.
finish ∷ Pace → Env → H → Either String (H, [Place], [Plan])
finish pace env = go [] []
  where
    go places plans h
      | length places > 4000 = Left "the build did not finish"
      | otherwise = do
          place ← placeOf h
          stepPlan pace env h >>= maybe (Right (h, reverse places, plans)) (\(h', plan) → go (place : places) (plan : plans) h')

-- | Seal cells through the store and through the in-memory staging, and compare every record and the header.
seal ∷ Pace → Run → [(TileCoord, Cell)] → IO (Run, [Place])
seal pace run cells = do
  let entries = entriesOf run cells
      ref = runRef run
      env = runEnv run
  candidate ← case stageClosure env (retainedHeader ref) (retainedProvider ref) (allowanceOf (envLimits env)) entries of
    Right (PlaceStaged c) → pure c
    other → expectationFailure ("the reference did not stage it: " <> take 200 (show other)) >> fail "reference"
  ref' ← must (either (Left . show) Right (applyCandidate candidate ref))
  (begun, first) ← must (beginPlan run entries)
  (done, places, plans) ← must (finish pace env begun)
  must (compareRecords (retainedRecords ref') done)
  comparable (storeHeader (hStore done)) `shouldBe` comparable (retainedHeader ref')
  pure (run {runH = done, runRef = ref', runPlans = plans <> (first : runPlans run)}, places)

-- | A six-way junction at (8, 8, 4) with an arm of three cells each way, in rock to the top of the world.
junction ∷ Scene
junction =
  Scene "junction" . SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] $
    [PatchSpec x 8 4 5 SpecAir | x ← [5 .. 11]]
      <> [PatchSpec 8 y 4 5 SpecAir | y ← [5 .. 7] <> [9 .. 11]]
      <> [PatchSpec 8 8 1 4 SpecAir, PatchSpec 8 8 5 8 SpecAir]

-- | Reclaim what can be reclaimed, and account for every page afterwards.
cleaned ∷ H → Either String H
cleaned h = do
  (h', _) ← reclaimAll h
  h' <$ checkH h'

-- | What is left of a build and its pages: nothing, once it has been cleaned up.
leftOver ∷ H → (Private, Maybe PageNo, Word64)
leftOver h = let r = storeRoots (hStore h) in (rPrivate r, rWork r, rRetiredPages r)

-- | Steps of the live build until one ends at a place that satisfies a test.
until' ∷ (Place → Bool) → Env → H → Either String H
until' found env = go (0 ∷ Int)
  where
    go n h
      | n > 4000 = Left "no such place was reached"
      | otherwise = do
          place ← placeOf h
          if found place then Right h else step slow env h >>= maybe (Left "the build ended first") (go (n + 1))

-- | The junction after ordinary edits and a certified pair, one edit not yet discovered.
worked ∷ IO Run
worked = workedIn smallSpec

workedIn ∷ StoreSpec → IO Run
workedIn spec = do
  run1 ← must (removeCell (newRun spec junction 64) (tile 11 9 4))
  (run2, _) ← must (drain run1)
  -- the end of an arm is filled with the rock beside it replaced
  run3 ← must (placeCells run2 (entriesOf run2 [(tile 8 11 4, stone), (tile 9 11 4, slab)])) >>= \case
    Placed run' → pure run'
    other → expectationFailure ("not placed: " <> show other) >> fail "pair"
  must (removeCell run3 (tile 5 7 4))

inRootWalk, inIndexBuild ∷ Place → Bool
inRootWalk = \case
  Closing (Roots _) → True
  Closing (Links _) → True
  Closing (SourceCheck {}) → True
  Closing (Counts _) → True
  _ → False
inIndexBuild = \case
  Closing (SplitArea _ _) → True
  Closing (NewAreas (Just _) _) → True
  _ → False

