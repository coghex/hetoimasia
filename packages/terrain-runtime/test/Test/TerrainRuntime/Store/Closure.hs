-- | Closures prepared through the page-resident store: a cut that may seal is built in private pages beside the committed records, a
-- bounded step at a time, and replaces them in one switch.
--
-- The oracle is the in-memory staging of the same request ('stageClosure') from the same records.
module Test.TerrainRuntime.Store.Closure (spec) where

import Hetoimasia.Terrain.Cell (Cell (..), mkColumn)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Connectivity (Axis (..))
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Cell (mkMaterialId)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Private (..), Roots (rPrivate, rRetiredPages, rWork), cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Hetoimasia.Terrain.Shape (mkShapeId)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import Test.Hspec hiding (after)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone ∷ Cell
stone = Solid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkShapeId 0))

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
begin run entries =
  placeUnplanned h (\w → planClosure (runEnv run) (hStore h) w entries) >>= \case
    PlacedBy (Planned plan) → committed h plan
    other → Left ("no build began: " <> take 400 (show other))
  where
    h = runH run

-- | One step of the live build from the committed store alone: what it committed, or nothing when no build is live. Every step starts
-- from an empty window, so whatever the last one worked out is gone.
step ∷ Pace → Env → H → Either String (Maybe H)
step (Pace bounds halvings) env h = case planBuildStepWith bounds env (hStore h) start of
  BuildEnded → Right Nothing
  _ →
    fillFrom h start (\w → case planBuildStepWith bounds env (hStore h) w of BuildBy planned → planned; BuildEnded → NoWork) >>= \case
      (Planned plan, _, _) → Just <$> committed h plan
      (other, _, _) → Left ("a build step was not planned: " <> take 400 (show other))
  where
    start = iterate (\w → reduceWork w (storeWindow (hStore h))) (storeWindow (hStore h)) !! halvings

-- | How much a step takes on: the bounds it is planned under, and how many times the work of its window is halved.
data Pace = Pace !Bounds !Int

brisk, slow ∷ Pace
brisk = Pace standardBounds 0
slow = Pace standardBounds {bdMaxReads = 60} 4

-- | Where a build stood when the builder was discarded.
data Place = Closing !Phase | Applying !Int | Ended
  deriving stock (Eq, Show)

placeOf ∷ H → Either String Place
placeOf h = case rPrivate (storeRoots (hStore h)) of
  Building _ (Just taken) → Right (Applying (takenWrites taken))
  Building _ Nothing →
    go (storeWindow (hStore h))
  _ → Right Ended
  where
    roots = storeRoots (hStore h)
    go w = case workRecord (workFor w roots) WorkProgress of
      WorkFound (WorkState progress) → Right (Closing (progressPhase progress))
      WorkUnavailable key → case missingWork w roots key of
        Right (Just p) | Just bytes ← diskRead (hDisk h) p → either (Left . show) go (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
        other → Left ("no page for the control record: " <> show other)
      other → Left ("no control record: " <> show other)

-- | Run the live build to its end, with every place the builder was discarded at.
finish ∷ Pace → Env → H → Either String (H, [Place])
finish pace env = go []
  where
    go places h
      | length places > 4000 = Left "the build did not finish"
      | otherwise = do
          place ← placeOf h
          step pace env h >>= maybe (Right (h, reverse places)) (go (place : places))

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
  begun ← must (begin run entries)
  (done, places) ← must (finish pace env begun)
  must (compareRecords (retainedRecords ref') done)
  comparable (storeHeader (hStore done)) `shouldBe` comparable (retainedHeader ref')
  pure (run {runH = done, runRef = ref'}, places)

-- | A six-way junction at (8, 8, 4) with an arm of three cells each way, in rock to the top of the world.
junction ∷ Scene
junction =
  Scene "junction" . SourceSpec ["stone", "slab"] [LayerSpec Nothing Nothing "stone" 0] $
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

-- | The junction after two removals, one of them not yet discovered.
worked ∷ IO Run
worked = do
  run1 ← must (removeCell (newRun smallSpec junction 64) (tile 11 9 4))
  (run2, _) ← must (drain run1)
  must (removeCell run2 (tile 5 7 4))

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

-- | What a lookup answers through a window that is given only the pages the store names for it, one at a time, from none. Anything but a
-- lookup the store can serve is an error: an answer from no page at all (every tree asked here exists), or one it names no page for.
lookedUp ∷ H → (Window → Either String (Either (Either IntegrityWhy (Maybe PageNo)) a)) → Either String a
lookedUp h ask = go (storeWindow (hStore h)) (0 ∷ Int)
  where
    go w n
      | n > 60 = Left "a lookup did not settle"
      | otherwise =
          ask w >>= \case
            Right answer
              | n == 0 → Left "a lookup answered before any page was supplied"
              | otherwise → Right answer
            Left (Right (Just p)) | Just bytes ← diskRead (hDisk h) p → either (Left . show) (\w' → go w' (n + 1)) (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
            Left other → Left ("no page was named: " <> show other)

-- | A lookup of the committed records through such a window.
fromRecords ∷ (Provider → Fetch a) → H → Either String (Maybe a)
fromRecords f h = lookedUp h $ \w → do
  prov ← either (Left . show) Right (providerAt (hStore h) w)
  case f prov of
    Found a → Right (Right (Just a))
    Absent → Right (Right Nothing)
    Unavailable missing → either (Left . show) (Right . Left) (missingAt (hStore h) w missing)

-- | A lookup of the private records through such a window.
fromWork ∷ (WorkProvider → WorkFetch a) → H → Either String (Maybe a)
fromWork f h = lookedUp h $ \w → case f (workFor w (storeRoots (hStore h))) of
  WorkFound a → Right (Right (Just a))
  WorkAbsent → Right (Right Nothing)
  WorkUnavailable key → Right (Left (missingWork w (storeRoots (hStore h)) key))

spec ∷ Spec
spec = describe "closures through the page-resident store" $ do
  it "seals a doorway: the stored records and header equal the in-memory staging's" $ do
    (run, _) ← seal brisk (newRun smallSpec (rooms [3]) 64) [(tile 5 3 2, stone)]
    storeHeader (hStore (runH run)) `shouldSatisfy` hRebuilt
  it "cuts a junction while a reader is pinned, losing the builder in a root walk, in the index of areas and while the outputs are applied" $ do
    run ← worked
    (tok, pinned) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    let held = retainedRecords (runRef run)
        reading h = readAll h tok
    (sealed, places) ← seal slow run {runH = (runH run) {hStore = pinned}} [(tile 8 8 4, stone)]
    (any inRootWalk places, any inIndexBuild places, length [() | Applying n ← places, n > 0] > 1) `shouldBe` (True, True, True)
    -- the reader's version is untouched by the switch and by any cleanup that runs while it is held
    waiting' ← must (cleaned (runH sealed))
    fmap Map.fromList (reading waiting') `shouldBe` Right (Map.fromList held)
    leftOver waiting' `shouldSatisfy` (\(p, _, _) → p /= NoBuild)
    -- its pages are given back after the release
    let (_, released) = releaseReader tok (hStore waiting')
    after ← must (cleaned waiting' {hStore = released})
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef sealed)) after)
    -- a second cut meets the areas the first one wrote, and discovery goes on from there
    (again, _) ← seal slow sealed {runH = after} [(tile 10 8 4, stone)]
    (drained, _) ← must (drain again)
    must (compareKnowledge drained [tile x 8 4 | x ← [5 .. 11]])
  it "abandons a build: the records and the pending work are as they were, its pages are given back, and the same cut can begin again" $ do
    run ← worked
    let env = runEnv run
        entries = entriesOf run [(tile 8 8 4, stone)]
    halfway ← must (begin run entries >>= until' inIndexBuild env)
    ended ← must (fillWith halfway (planAbandon (hStore halfway)) >>= \case (Planned plan, _, _) → committed halfway plan; (other, _, _) → Left (take 300 (show other)))
    after ← must (cleaned ended)
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef run)) after)
    comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef run))
    _ ← seal brisk run {runH = after} [(tile 8 8 4, stone)]
    pure ()
  it "ends a build that an ordinary edit overtakes: the edit's version stands with its pending work, and the build's pages are given back" $ do
    run ← worked
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    edited ← must (removeCell run {runH = halfway} (tile 8 12 4))
    let h = runH edited
    planBuildStep (runEnv run) (hStore h) (storeWindow (hStore h)) `shouldBe` BuildEnded
    after ← must (cleaned h)
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef edited)) after)
    comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef edited))
    pendingObligations (storeHeader (hStore after)) `shouldSatisfy` (> 0)

  it "answers every lookup from the pages it names, exactly as the in-memory provider does, never as absent without them" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let h = runH cut
        prov = retainedProvider (runRef cut)
        tiles = [tile x y z | x ← [3 .. 13], y ← [3 .. 13], z ← [0 .. 9]]
        keys = map fst (retainedRecords (runRef cut))
        value = \case Found a → Just a; _ → Nothing
        same ∷ (Eq a, Show a) ⇒ [(Provider → Fetch a)] → Expectation
        same fs = sequence_ [fromRecords f h `shouldBe` Right (value (f prov)) | f ← fs]
    same [\p → fetchArea p t | t ← tiles]
    same [\p → fetchNext p k | k ← Nothing : map Just keys]
    same [\p → fetchRecord p k | k ← keys]
    same [\p → fetchBound p kind axis up v | kind ← [Content, Name], axis ← [AxisX, AxisY, AxisZ], up ← [True, False], v ← [-1 .. 14]]
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inIndexBuild (runEnv run))
    let above from = must (fromWork (\w → workAbove w from) halfway)
        chain from = above from >>= maybe (pure []) (\(k, v) → ((k, v) :) <$> chain k)
    records ← chain WorkProgress
    records `shouldSatisfy` (not . null)
    sequence_ [fromWork (\w → workRecord w k) halfway `shouldBe` Right (Just v) | (k, v) ← records]
    fromWork (\w → workRecord w (WorkCount (RunNode (either (error . show) id (mkColumn 99 99)) 99))) halfway `shouldBe` Right Nothing

  it "answers a component's readers and a class query from the committed closure as the in-memory provider does" $ do
    run ← worked
    -- the component of the junction's arms, as the untouched source names it
    component ← case observedValue (queryCellClass (runEnv run) (retainedProvider (newRetained (ArenaId 1))) (tile 5 8 4)) of
      Right (Just (SrcNode key)) → pure key
      other → expectationFailure ("no source component: " <> show other) >> fail "component"
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    (cutAgain, _) ← do
      ready ← must (cleaned (runH cut))
      seal brisk cut {runH = ready} [(tile 10 8 4, stone)]
    let env = runEnv cutAgain
        ref = runRef cutAgain
        h = runH cutAgain
        through' ∷ (Eq a, Show a) ⇒ (Provider → Observed a) → Expectation
        through' q = knowledgeThrough h q `shouldBe` either (Left . show) Right (observedValue (q (retainedProvider ref)))
    through' (\p → queryComponentParts env p component)
    through' (\p → queryComponentKnown env p component)
    through' (\p → queryKnownBoundary env p component boundaryStart)
    through' (\p → queryObligation env (storeHeader (hStore h)) p (hHead (storeHeader (hStore h))))
    sequence_ [through' (\p → queryCellClass env p t) | t ← [tile x 8 4 | x ← [5 .. 11]]]
    node ← case observedValue (queryCellClass env (retainedProvider ref) (tile 5 8 4)) of
      Right (Just n) → pure n
      other → expectationFailure ("no class: " <> show other) >> fail "class"
    through' (\p → queryNodeClass env p node)
