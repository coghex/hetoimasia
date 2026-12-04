-- | Closures prepared through the page-resident store: a cut that may seal is built in private pages beside the committed records, a
-- bounded step at a time, and replaces them in one switch.
--
-- The oracle is the in-memory staging of the same request ('stageClosure') from the same records.
module Test.TerrainRuntime.Store.Closure (spec) where

import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Cell (mkMaterialId)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Shape (mkShapeId)
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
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

-- | One step of the live build: what it committed, or nothing when no build is live.
step ∷ Env → H → Either String (Maybe H)
step env h = case planBuildStep env (hStore h) (storeWindow (hStore h)) of
  BuildEnded → Right Nothing
  _ →
    fillWith h (\w → case planBuildStep env (hStore h) w of BuildBy planned → planned; BuildEnded → NoWork) >>= \case
      (Planned plan, _, _) → Just <$> committed h plan
      (other, _, _) → Left ("a build step was not planned: " <> take 400 (show other))

-- | Run the live build to its end.
finish ∷ Env → H → Either String H
finish env = go (0 ∷ Int)
  where
    go n h
      | n > 4000 = Left "the build did not finish"
      | otherwise = step env h >>= maybe (Right h) (go (n + 1))

spec ∷ Spec
spec = describe "closures through the page-resident store" $ do
  it "seals a doorway: the stored records and header equal the in-memory staging's" $ do
    let run = newRun smallSpec (rooms [3]) 64
        entries = entriesOf run [(tile 5 3 2, stone)]
        ref = runRef run
    candidate ← case stageClosure (runEnv run) (retainedHeader ref) (retainedProvider ref) (allowanceOf (envLimits (runEnv run))) entries of
      Right (PlaceStaged c) → pure c
      other → expectationFailure ("the reference did not stage it: " <> take 200 (show other)) >> fail "reference"
    ref' ← must (either (Left . show) Right (applyCandidate candidate ref))
    begun ← must (begin run entries)
    done ← must (finish (runEnv run) begun)
    must (compareRecords (retainedRecords ref') done)
    comparable (storeHeader (hStore done)) `shouldBe` comparable (retainedHeader ref')
