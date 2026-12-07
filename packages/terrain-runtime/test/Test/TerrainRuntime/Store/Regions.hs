-- | The count of the cells of a region that are under a retained terrain run, which the store keeps in its links tree beside the records
-- it is made of: every history here is checked, after every commit, against an oracle that reads the parsed pages of every tree (the
-- partition checker's 'regionViolations') and against a model that counts the cells one by one, and a reader pinned at an earlier version
-- keeps answering as that version did.
module Test.TerrainRuntime.Store.Regions (spec) where

import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Discovery (Node (..), Record (..), RecordKey (..), RunBody (..), RunValue (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.Store.Harness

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
  , Put (Run 20 20 30 70 True)
  , Put (Run 3 (-4) 5 12 True)
  , Put (Run 20 20 30 40 True)
  , Put (Run 3 (-4) 41 51 False)
  , Put (Run 15 0 0 1 True)
  , Put (Run 16 0 0 1 True)
  , Put (Run 15 0 0 1 True)
  , Put (Run 4 4 31 33 True)
  , Put (Run 4 4 31 33 False)
  , Put (Run 4 4 31 33 True)
  , Drop (3, -4, 5)
  , Drop (20, 20, 30)
  , Drop (16, 0, 0)
  , Drop (15, 0, 0)
  , Drop (4, 4, 31)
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
  it "nets a split or a join of a run longer than a transaction may count to the cells that change, never refusing the levels it moves" $ do
    let mask3 = either (error . show) id (mkCornerMask 3)
        regionsOf = [(0, 0, z) | z ← [0, 1, 191, 192, 383]]
        counts h = do
          (tok, s1) ← either (Left . show) Right (acquireReader (hStore h))
          mapM (countAt h {hStore = s1} tok) regionsOf
    h0 ← must (commitWrites (newH smallSpec ident0) [(runKey 3 3 0, Just (runRec 6144))])
    -- the run grows by as many levels as a transaction may count, twice over: 384 regions in one run
    h1 ← must (commitWrites h0 [(runKey 3 3 0, Just (runRec 12288))])
    must (checkH h1)
    must (counts h1) `shouldReturn` replicate 5 (Just 32)
    -- one cell at its lower end is limited to a mask: the run's long tail moves to a new key and every cell is still covered
    h2 ← must (commitWrites h1 [(runKey 3 3 0, Just (RecMaskRun 1 mask3)), (runKey 3 3 1, Just (runRec 12288))])
    must (checkH h2)
    must (counts h2) `shouldReturn` replicate 5 (Just 32)
    -- the join back, and then a removal of the lowest cell: one count changes by one
    h3 ← must (commitWrites h2 [(runKey 3 3 1, Nothing), (runKey 3 3 0, Just (runRec 12288))])
    must (checkH h3)
    h4 ← must (commitWrites h3 [(runKey 3 3 0, Nothing), (runKey 3 3 1, Just (runRec 12288))])
    must (checkH h4)
    must (counts h4) `shouldReturn` (Just 31 : replicate 4 (Just 32))
  it "refuses a run that spans more regions than a transaction can account, and leaves the store as it was" $ do
    let h0 = newH smallSpec ident0
    h1 ← must (commitWrites h0 [(runKey 1 1 0, Just (runRec 8))])
    case commitWrites h1 [(runKey 1 1 100, Just (runRec (2 ^ (40 ∷ Int))))] of
      Left why → why `shouldContain` "MalformedWrite"
      Right _ → expectationFailure "a run of 2^35 regions was committed"
    must (checkH h1)
  where
    second f (a, b) = (a, f b)
    foldlM' f z xs = go z xs
      where
        go acc [] = Right acc
        go acc (y : ys) = f acc y >>= \acc' → go acc' ys
