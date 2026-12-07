-- | The count of the cells of a region that are under a retained terrain run, which the store keeps in its links tree beside the records
-- it is made of: every history here is checked, after every commit, against an oracle that reads the parsed pages of every tree (the
-- partition checker's 'regionViolations') and against a model that counts the cells one by one, and a reader pinned at an earlier version
-- keeps answering as that version did.
module Test.TerrainRuntime.Store.Regions (spec) where

import Control.Monad (forM_)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Cell (mkColumn, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Source (LayerSpec (..), PatchSpec (..), CellSpec (..), SourceSpec (..))
import Hetoimasia.Terrain.Discovery (Node (..), Record (..), RecordKey (..), RunBody (..), RunValue (..), observedValue, queryNodeClass, retainedProvider, retainedRecords, retainedRemovals)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.Store.Building (tile)
import Test.TerrainRuntime.Store.Harness
import qualified Test.TerrainRuntime.Store.Scenes as Sc

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

-- | One run of a column: its lower and upper level, and whether a regional copy keeps it (an air run or a mask run; a run that only names
-- a void holds no terrain).
data Run = Run Integer Integer Integer Integer Bool
  deriving stock (Show)

recordOf ∷ Run → (RecordKey, Record)
recordOf (Run x y lo hi retained)
  | retained && even lo = (runKey x y lo, runRec hi)
  | retained = (runKey x y lo, RecMaskRun (fromInteger hi) (either (error . show) id (mkCornerMask 3)))
  -- a run that names a void covers one level, and names its node
  | otherwise = (runKey x y lo, RecRunWith (fromInteger lo + 1) (RunValue BodySource (Just (CellNode (columnAt x y) (fromInteger lo)))))

-- | The cells of each region that the retained runs cover, counted one cell at a time.
model ∷ Map.Map (Integer, Integer, Integer) Run → Map.Map (Integer, Integer, Integer) Int
model runs = Map.fromListWith (+) [((x `div` 16, y `div` 16, z `div` 32), 1) | Run x y lo hi True ← Map.elems runs, z ← [lo .. hi - 1]]

commitWrites ∷ H → [(RecordKey, Maybe Record)] → Either String H
commitWrites h ws = do
  (h', out) ← commitDelta h Ordinary (deltaFor (hStore h) True False 1 ws)
  case out of
    Committed _ → Right h'
    Nothing' → Right h'
    Refusal' why → Left ("refused: " <> show why)

-- | The count of a region, as 'regionCountAt' reads it.
countAt ∷ H → ReaderToken → (Integer, Integer, Integer) → Either String (Maybe Int)
countAt h tok (x, y, z) = regionCountAt h tok (RegionCoord (fromInteger x) (fromInteger y) (fromInteger z))

-- | Up to so many maintenance transactions, the store checked after each: a reclamation in the middle of a history is a version too.
reclaimChecked ∷ Int → H → Either String H
reclaimChecked 0 h = Right h
reclaimChecked n h = do
  (p, _, _) ← fillWith h (planMaintenance (hStore h))
  case p of
    Planned plan → commitPlan h plan >>= \h' → checkH h' >> reclaimChecked (n - 1) h'
    NoWork → Right h
    BlockedByReader {} → Right h
    other → Left ("maintenance did not plan: " <> take 200 (show other))

-- | Every region that any step of the histories touches.
probes ∷ [(Integer, Integer, Integer)]
probes = [(x, y, z) | x ← [-1, 0, 1, 2], y ← [-1, 0, 1], z ← [-1, 0, 1, 2]]

-- | Apply a step to the model and the store, then compare the oracle, the model and a reader pinned at the new version.
data Step = Put Run | Drop (Integer, Integer, Integer)

history ∷ [Step]
history =
  [ Put (Run 3 (-4) 5 9 True)
  , Put (Run 3 (-4) 41 51 True)
  -- two columns of one region, and a run that ends where the region does
  , Put (Run 20 20 30 32 True)
  , Put (Run 21 20 0 32 True)
  , Put (Run 3 (-4) 5 12 True)
  , Put (Run 20 20 30 31 True)
  , Put (Run 3 (-4) 41 51 False)
  , Put (Run 15 0 0 1 True)
  , Put (Run 16 0 0 1 True)
  , Put (Run 15 0 0 1 True)
  -- runs that touch where a region starts are two runs, one for each region
  , Put (Run 4 4 31 32 True)
  , Put (Run 4 4 32 33 True)
  , Put (Run 4 4 31 32 False)
  , Put (Run 4 4 31 32 True)
  , Drop (3, -4, 5)
  , Drop (20, 20, 30)
  , Drop (21, 20, 0)
  , Drop (16, 0, 0)
  , Drop (15, 0, 0)
  , Drop (4, 4, 31)
  , Drop (4, 4, 32)
  , Drop (3, -4, 41)
  ]

spec ∷ Spec
spec = describe "the count of the cells of a region under a retained terrain run" $ do
  it "is kept exact by every write of a run, in step with the oracle, the model and a reader at each version, and is gone with the last cell" $ do
    let step (h, runs, pinned) (i, s) = do
          (h1, runs1) ← case s of
            Put r@(Run x y lo _ _) → (\h' → (h', Map.insert (x, y, lo) r runs)) <$> commitWrites h [second Just (recordOf r)]
            Drop k@(x, y, lo) → (\h' → (h', Map.delete k runs)) <$> commitWrites h [(runKey x y lo, Nothing)]
          checkH h1
          h1' ← reclaimChecked (if even i then 2 else 0) h1
          (tok, s1) ← either (Left . show) Right (acquireReader (hStore h1'))
          let h2 = h1' {hStore = s1}
              expected = model runs1
          counts ← mapM (\r → (,) r <$> countAt h2 tok r) probes
          let wrong = [(r, c, Map.lookup r expected) | (r, c) ← counts, c /= Map.lookup r expected]
          if null wrong then Right () else Left ("a count is not the cells' number: " <> show (take 3 wrong))
          -- three versions stay pinned for the check after the later commits, and the others are released
          if i `elem` [2, 5, 9 ∷ Int]
            then Right (h2, runs1, (tok, expected) : pinned)
            else Right (h2 {hStore = snd (releaseReader tok s1)}, runs1, pinned)
    (h0, _, pinned) ← must (foldlM' step (newH smallSpec ident0, Map.empty, []) (zip [0 ..] history))
    -- every later commit and reclamation was checked against every pinned version's own pages; drain what is left and check it once more
    h ← must (reclaimChecked 400 h0)
    -- a reader pinned at an earlier version still answers as that version did, after every later commit
    stale ← must (mapM (\(tok, expected) → mapM (\r → (,,) r (Map.lookup r expected) <$> countAt h tok r) probes) pinned)
    [(r, want, got) | seen ← stale, (r, want, got) ← seen, want /= got] `shouldBe` []
  it "keeps the count of each region of a run that was cut at the levels that start one, and moves it by the cells a change makes" $ do
    let regionsOf = [(0, 0, z) | z ← [0 .. 4]]
        counts h = do
          (tok, s1) ← either (Left . show) Right (acquireReader (hStore h))
          mapM (countAt h {hStore = s1} tok) regionsOf
        cut = [(runKey 3 3 (32 * z), Just (runRec (32 * z + 32))) | z ← [0 .. 4]]
    h0 ← must (commitWrites (newH smallSpec ident0) cut)
    must (checkH h0)
    must (counts h0) `shouldReturn` replicate 5 (Just 32)
    -- a removal at level 31 beside the run that starts at 32 leaves a run in each region, and only the first region's count moves
    h1 ← must (commitWrites h0 [(runKey 3 3 0, Just (runRec 31))])
    must (checkH h1)
    must (counts h1) `shouldReturn` (Just 31 : replicate 4 (Just 32))
    -- a cell put at 31 again, and the run that starts at 64 limited at its lower end: one count moves by one each time
    h2 ← must (commitWrites h1 [(runKey 3 3 0, Just (runRec 32))])
    must (counts h2) `shouldReturn` replicate 5 (Just 32)
    h3 ← must (commitWrites h2 [(runKey 3 3 64, Nothing), (runKey 3 3 65, Just (runRec 96))])
    must (checkH h3)
    must (counts h3) `shouldReturn` [Just 32, Just 32, Just 31, Just 32, Just 32]
  it "sums the cells of every column of a region that one transaction changes, in one count" $ do
    let h0 = newH smallSpec ident0
    h1 ← must (commitWrites h0 [(runKey x 3 0, Just (runRec 8)) | x ← [0 .. 15]])
    must (checkH h1)
    (tok, s1) ← either (fail . show) pure (acquireReader (hStore h1))
    countAt h1 {hStore = s1} tok (0, 0, 0) `shouldBe` Right (Just 128)
  it "cuts the run a removal would join at the level that starts a region: one run for each region, both counted, every cell as it was" $ do
    let scene =
          Sc.Scene "two regions" . SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] $
            [PatchSpec 8 8 0 64 SpecAir]
        column = either (error . show) id (mkColumn 9 8)
        runsOf run = [(lo, hi) | (KeyRun col lo, RecRun hi) ← retainedRecords (Sc.runRef run), col == column]
    below ← must (Sc.removeCell (Sc.newRun smallSpec scene 64) (tile 9 8 32))
    run ← must (Sc.removeCell below (tile 9 8 31))
    -- the cell at 31 is a run of its own beside the run that starts at 32, and not one run of two levels
    runsOf run `shouldBe` [(31, 32), (32, 33)]
    -- the consumers of the runs still read the one interval they read before
    [(lo, hi) | (col, range) ← retainedRemovals (Sc.runRef run), col == column, let lo = zRangeLo range, let hi = zRangeHi range] `shouldBe` [(31, 33)]
    -- the two runs are one connected void for discovery, in the store and in the reference that replays the retained records, before any
    -- replacement: both nodes name one class, and the cells around the cut answer as the reference says
    let classOf node = (,) (observedValue (queryNodeClass (Sc.runEnv run) (retainedProvider (Sc.runRef run)) node)) <$> Sc.knowledgeThrough (Sc.runH run) (\p → queryNodeClass (Sc.runEnv run) p node)
    (refLow, storeLow) ← must (classOf (RunNode column 31))
    (refHigh, storeHigh) ← must (classOf (RunNode column 32))
    (refLow, refHigh) `shouldBe` (Right (RunNode column 31), Right (RunNode column 31))
    (storeLow, storeHigh) `shouldBe` (RunNode column 31, RunNode column 31)
    must (Sc.compareKnowledge run [tile 9 8 z | z ← [30 .. 34]])
    (tok, s1) ← either (fail . show) pure (acquireReader (hStore (Sc.runH run)))
    mapM (countAt (Sc.runH run) {hStore = s1} tok) [(0, 0, 0), (0, 0, 1)] `shouldBe` Right [Just 1, Just 1]
    must (checkH (Sc.runH run))
  it "refuses a run that crosses the level that starts a region, and leaves the store as it was" $ do
    let h0 = newH smallSpec ident0
    h1 ← must (commitWrites h0 [(runKey 1 1 0, Just (runRec 8))])
    forM_ [(0, 33), (31, 33), (-1, 1), (100, 2 ^ (40 ∷ Int))] $ \(lo, hi) → case commitWrites h1 [(runKey 1 1 lo, Just (runRec hi))] of
      Left why → why `shouldContain` "MalformedWrite"
      Right _ → expectationFailure ("a run from " <> show lo <> " to " <> show hi <> " was committed")
    must (checkH h1)
  where
    second f (a, b) = (a, f b)
    foldlM' f z xs = go z xs
      where
        go acc [] = Right acc
        go acc (y : ys) = f acc y >>= \acc' → go acc' ys
