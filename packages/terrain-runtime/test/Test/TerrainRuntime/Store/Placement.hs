-- | Certified replacements through the page-resident store: a pair of observed cells replaced by their exact final cells in one
-- transaction, each step planned by the production planner against pages read back from the disk and compared with the pure model's
-- reference ('Retained') that applies the very candidate the model produced.
--
-- After every committed step the store's records, read back from its pages, and its header equal the reference's, origins included.
-- The cells the stored runs give with the immutable source are compared with the pure overlay ('replaceCells', 'removeCell',
-- 'narrowCell') that the model's own run values are checked against, tile by tile over a window that holds the region boundary.
module Test.TerrainRuntime.Store.Placement (spec) where

import Control.Monad (foldM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Short (toShort)
import Data.List (isInfixOf, maximumBy, sortOn)
import Data.Maybe (listToMaybe)
import Data.Ord (comparing)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), CornerFill (..), mkColumn, mkCornerCell, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), ChangeRun (..), Changes, ReplaceOutcome (..), changesFromRuns, emptyChanges, narrowedCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue, tileCoord, translateTile)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Runtime.Backed.Gather (startGather)
import Hetoimasia.Terrain.Runtime.Backed.Query (startQuery)
import Hetoimasia.Terrain.Runtime.Backed.Regional (startBuild)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo (..), storeCells, TreeId (..), StoreIdentity (..), maxLevel, maxTxnPages, minNodeBytes, pagePayloadBytes, probeBytes, worstUpdatePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Protocol as P
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (le32)
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Page (..), Body (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Bounds (..), CapacityWhy (..), Effects (..), Measure (..), PlanRefusal (..), Plan (..), Planned (..), ramTotal, standardBounds)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Private (..), Roots (..), bookkeepingReserve, functionHeldCap, maxMemoBytes, maxPendingEntries, mkStoreConfig, cfgUsablePages, maxClaimPages, maxEditReads, maxEditWrites, maxRetiredPages, maxWindowBytes, maxWindowPages, reservePages, txnRamLimit, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Facts, Window, emptyWindow, memoBaseBytes, memoBoundBytes, memoListCellBytes, readFactOverheadBytes, recordFactBytes, windowCheckpoint, windowInsert, windowSize)
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Test.Hspec
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (RefBody (..), RefPage (..), diskRead, parsePage)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, slab ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))
slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkCornerMask 15))

mask ∷ Int → CornerMask
mask n = either (error . show) id (mkCornerMask n)

stoneCorner ∷ Int → Cell
stoneCorner n = case stone of
  CornerSolid m _ → CornerSolid m (mask n)
  other → other

-- | A full stone and a partial slab across a cell's south side, its north side open: exact corner contents that differ in one fill.
mixedCorners ∷ Int → Cell
mixedCorners fill = either (error . show) id (mkCornerCell [(SouthEast, material "stone", FullCorner), (SouthWest, material "slab", PartialCorner fill)])
  where
    material name = either (error . show) id (mkMaterialId name)

-- | A run of a scene over a function source's store that takes exact corner contents.
openRun ∷ GroundScene → Run
openRun scene = let run = newGroundRun smallSpec scene 64 in run {runH = newH smallSpec (openIdent scene)}

openIdent ∷ GroundScene → StoreIdentity
openIdent scene = (groundIdent scene) {siExactCorners = AcceptExactCorners}

-- | An entry observing the cell the pure overlay holds at the tile.
entry ∷ GroundScene → Changes → TileCoord → Cell → CellReplacement
entry source changes t = CellReplacement t (groundCell source changes t)

-- | The runs of the store's committed records, as the overlay a reader builds from them.
storeChanges ∷ Run → Either String Changes
storeChanges run = do
  rs ← allRecords (runH run)
  runs ← sequence [(\z → (c, z, kept)) <$> either (Left . show) Right (mkZRange (toInteger lo) (toInteger hi)) | (KeyRun c lo, r) ← rs, Just (hi, v) ← [recordRun r], Just kept ← [runRetained v]]
  either (Left . show) Right (changesFromRuns (ChangeLimits maxBound) runs)

-- | The cell every tile of a window holds, from the source and an overlay.
cellsIn ∷ GroundScene → Changes → [TileCoord] → [Cell]
cellsIn source changes = map (groundCell source changes)

-- | A window over the region boundary at x 15 and 16, around the levels the specs edit.
window ∷ [TileCoord]
window = [tile x y z | x ← [14 .. 17], y ← [1 .. 3], z ← [2 .. 9]]

-- | The pure overlay of a request, by 'replaceCells'.
oracle ∷ GroundScene → Changes → [CellReplacement] → Changes
oracle source changes entries = case withGround source (\held → replaceCells (ChangeLimits maxBound) held entries changes) of
  Right (Right outcome) → replaceResult outcome
  Right (Left failure) → error ("the pure overlay did not replace: " <> show failure)
  Left needed → error ("the pure overlay asked for ground: " <> show needed)

placed ∷ Run → [CellReplacement] → IO Run
placed run entries = must (placeCells run entries) >>= \case
  Placed run' → pure run'
  other → expectationFailure ("not placed: " <> show other) >> fail "not placed"

-- | A read of a pinned version through a window filled page by page from the disk.
through ∷ Show a ⇒ H → ReaderToken → (Window → ReadOutcome a) → Either String a
through h tok f = either (const (Left "stale reader")) go (readerWindow (hStore h) tok)
  where
    go w = case f w of
      Read a → Right a
      ReadNeeds p → case diskRead (hDisk h) p of
        Nothing → Left ("missing page " <> show p)
        Just bs → either (Left . show) go (windowInsert (cfgUsablePages (hCfg h)) p bs w)
      other → Left (show other)

spec ∷ Spec
spec = do
  pairSpec
  functionSpec
  integritySpec
  boundsSpec

pairSpec ∷ Spec
pairSpec = describe "certified replacements through the page-resident store" $ do
  let yardRun = newGroundRun smallSpec yardGround 64
      pile = tile 16 2 4
      columnAt' x y = either (error . show) id (mkColumn x y)
      exactRunsAt ref c = [r | (c', r, _) ← retainedExactRuns ref, c' == c]
      support = tile 15 2 3
      request changes = [entry yardGround changes support (stoneCorner 7), entry yardGround changes pile stone]
  it "stores a pile that reaches one full cell across a region boundary, and the stored cells equal the pure overlay's" $ do
    run ← placed yardRun (request emptyChanges)
    changes ← must (storeChanges run)
    changes `shouldBe` oracle yardGround emptyChanges (request emptyChanges)
    cellsIn yardGround changes window `shouldBe` cellsIn yardGround (oracle yardGround emptyChanges (request emptyChanges)) window
    groundCell yardGround changes pile `shouldBe` stone
    groundCell yardGround changes support `shouldBe` stoneCorner 7
  it "plans no third cell, which the staging of the same ground takes, for a replacement or a closure, and plans the pair" $
    forM_ [yardRun, openRun yardGround] $ \run → do
      let h = runH run
          third = entry yardGround emptyChanges (tile 15 3 4) stone
          planning plan entries = must (placeUnplanned h (\w → plan (runEnv run) (hStore h) w entries))
      case stageReplacement (runEnv run) (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits (runEnv run))) (third : request emptyChanges) of
        Right (PlaceStaged _) → pure ()
        other → expectationFailure ("the three cells were not staged: " <> show other)
      forM_ [third : request emptyChanges, cycle (third : request emptyChanges)] $ \entries → do
        planning planReplacement entries `shouldReturn` PlacedInvalid
        planning planClosure entries `shouldReturn` PlacedInvalid
      planning planReplacement (request emptyChanges) >>= (`shouldSatisfy` \case PlacedBy (Planned _) → True; _ → False)
  it "reloads the same cells, origins, knowledge and pending work after eviction, and replays one more ordinary edit of each kind" $ do
    run1 ← placed yardRun (request emptyChanges)
    pendingAfterPair ← pure (pendingObligations (retainedHeader (runRef run1)))
    pendingAfterPair `shouldSatisfy` (> 0)
    -- eviction: every read below starts from an empty window over the disk
    must (compareRecords (retainedRecords (runRef run1)) (runH run1))
    -- one narrowing of a source cell in a column that holds the pile's exact run
    changes1 ← must (storeChanges run1)
    groundCell yardGround changes1 pile `shouldBe` stone
    exactRunsAt (runRef run1) (columnAt' 16 2) `shouldSatisfy` (not . null)
    run2 ← must (narrowCell run1 (tile 16 2 3) (mask 12))
    must (compareRecords (retainedRecords (runRef run2)) (runH run2))
    changes2 ← must (storeChanges run2)
    Just narrowed ← pure (narrowedCell (groundCell yardGround changes1 (tile 16 2 3)) (mask 12))
    groundCell yardGround changes2 (tile 16 2 3) `shouldBe` narrowed
    groundCell yardGround changes2 pile `shouldBe` stone
    -- then the removal that reopens the filled cell
    run3 ← must (removeCell run2 pile)
    must (compareRecords (retainedRecords (runRef run3)) (runH run3))
    changes3 ← must (storeChanges run3)
    groundCell yardGround changes3 pile `shouldBe` Air
    groundCell yardGround changes3 (tile 16 2 3) `shouldBe` narrowed
    -- the pending discovery drains to the model's own knowledge
    (run4, _) ← must (drain run3)
    must (compareKnowledge run4 [pile, support, tile 15 2 4, tile 16 2 5, tile 16 2 3])
  it "marks, through the public planEdit, the region of each cell a staged pair across a region's side changes, and only those" $ do
    let staged entries = case stageReplacement (runEnv yardRun) (retainedHeader (runRef yardRun)) (retainedProvider (runRef yardRun)) (allowanceOf (envLimits (runEnv yardRun))) entries of
          Right (PlaceStaged c) → pure c
          other → expectationFailure ("the pair was not staged: " <> show other) >> fail "not staged"
        committedFor cand = do
          let h = runH yardRun
          (planned, _, _) ← must (fillWith h (\w → planEdit (hStore h) w cand))
          plan ← case planned of
            Planned p → pure p
            other → expectationFailure ("the pair was not planned: " <> take 200 (show other)) >> fail "not planned"
          h' ← must (commitPlan h plan >>= foldHeld)
          must (checkH h')
          (tok, s1) ← must (either (Left . show) Right (acquireReader (hStore h')))
          pure (h' {hStore = s1}, tok)
        regions = [RegionCoord 0 0 0, RegionCoord 1 0 0, RegionCoord 2 0 0, RegionCoord 0 0 1]
    -- the support is in x = 15, the pile in x = 16: both cells change, and both regions are marked
    (both, tokBoth) ← staged (request emptyChanges) >>= committedFor
    must (marksH both) `shouldReturn` Set.fromList [(0, 0, 0), (1, 0, 0)]
    must (mapM (markedAt both tokBoth) regions) `shouldReturn` [True, True, False, False]
    -- the support's entry asks for the stone it holds: only the pile changes, and only its region is marked
    (one, tokOne) ← staged [entry yardGround emptyChanges support stone, entry yardGround emptyChanges pile stone] >>= committedFor
    must (marksH one) `shouldReturn` Set.fromList [(1, 0, 0)]
    must (mapM (markedAt one tokOne) regions) `shouldReturn` [False, True, False, False]
    -- a candidate of three cells, which the ground's staging makes, is refused by the count, and one prepared against another
    -- revision for that, as a pair's is
    let third = entry yardGround emptyChanges (tile 15 3 4) stone
        planOn h cand = (\(planned, _, _) → planned) <$> must (fillWith h (\w → planEdit (hStore h) w cand))
    triple ← staged (third : request emptyChanges)
    pair ← staged (request emptyChanges)
    planOn (runH yardRun) triple `shouldReturn` Refused (Invalid (Plan.TooManyCells 3))
    forM_ [triple, pair] $ \cand → planOn one cand >>= (`shouldSatisfy` \case Refused (Stale _) → True; _ → False)
  it "stores alternating exact payloads at every level of a column, one placement after another" $ do
    let levels = [4 .. 9]
        cellAtLevel z = if even z then stone else slab
        step run z = do
          changes ← must (storeChanges run)
          placed run [entry yardGround changes (tile 16 2 z) (cellAtLevel z)]
    run ← foldM step yardRun levels
    changes ← must (storeChanges run)
    forM_ levels $ \z → groundCell yardGround changes (tile 16 2 z) `shouldBe` cellAtLevel z
    -- one run for every level that differs from its neighbour: nothing coalesced that carries another cell
    length [() | (KeyRun c _, r) ← either (const []) id (allRecords (runH run)), c == columnOf 16 2, Just _ ← [recordRun r]] `shouldSatisfy` (>= 6)
  it "keeps two adjacent partial fills of one known void as two runs, and reloads them" $ do
    -- each retains the void it fills, so each covers one level: the model keeps them apart and so must the pages, with pending discovery
    run1 ← placed yardRun [entry yardGround emptyChanges (tile 3 3 4) (stoneCorner 7)]
    changes1 ← must (storeChanges run1)
    run2 ← placed run1 [entry yardGround changes1 (tile 3 3 5) (stoneCorner 7)]
    changes2 ← must (storeChanges run2)
    cellsIn yardGround changes2 [tile 3 3 4, tile 3 3 5] `shouldBe` [stoneCorner 7, stoneCorner 7]
    pendingObligations (retainedHeader (runRef run2)) `shouldSatisfy` (> 0)
    must (compareRecords (retainedRecords (runRef run2)) (runH run2))
    (run3, _) ← must (drain run2)
    must (compareKnowledge run3 [tile 3 3 4, tile 3 3 5, tile 3 3 6])
  it "keeps an older pinned version's answers while a later pair is committed, and reads the new one as the reference does" $ do
    (tok, pinnedStore) ← must (either (Left . show) Right (acquireReader (hStore (runH yardRun))))
    let h0 = (runH yardRun) {hStore = pinnedStore}
    run ← placed yardRun {runH = h0} (request emptyChanges)
    -- the committed version holds the pile; the pinned one reads no run in the column
    through (runH run) tok (\w → readerFloorRun (hStore (runH run)) tok w (columnOf 16 2) 4) `shouldBe` Right Nothing
    (tok2, store2) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    let h2 = (runH run) {hStore = store2}
    case through h2 tok2 (\w → readerFloorRun (hStore h2) tok2 w (columnOf 16 2) 4) of
      Right (Just (lo, hi, RunValue (BodyExact c) _)) → ((lo, hi), c) `shouldBe` ((4, 5), stone)
      other → expectationFailure ("the new version's run: " <> show other)
  it "stores a pair of exact corner contents in a store that takes them, reads its cells and origins back through fresh and replayed windows, and keeps an older pin's fill" $ do
    let pair changes = [entry yardGround changes support (mixedCorners 3), entry yardGround changes pile (mixedCorners 9)]
        first = oracle yardGround emptyChanges (pair emptyChanges)
    -- the records, origins included, and the header equal the reference's, read through a window that holds nothing before
    run1 ← placed (openRun yardGround) (pair emptyChanges)
    changes1 ← must (storeChanges run1)
    changes1 `shouldBe` first
    map (groundCell yardGround changes1) [support, pile] `shouldBe` [mixedCorners 3, mixedCorners 9]
    must (storeRecords (runH run1)) >>= \rs → length [() | (_, RecRunWith _ (RunValue (BodyExact (CornerExact _)) (Just _))) ← rs] `shouldSatisfy` (> 0)
    -- a reader's checkpoint drops every page and keeps the packed answers to a record, a floor and a successor lookup of each run: each is the
    -- whole run, its cell and its origin
    records ← must (storeRecords (runH run1))
    let s1 = hStore (runH run1)
        runs = [(c, lo, hi, value, r) | (KeyRun c lo, r) ← records, Just (hi, value) ← [recordRun r]]
        asked = concat [[LookupRecord (KeyRun c lo), LookupFloor c lo, LookupNext (Just (KeyRun c (lo - 1)))] | (c, lo, _, _, _) ← runs]
    (tok, pinned) ← must (either (Left . show) Right (acquireReader s1))
    let refusing ∷ Show e ⇒ Either e a → Either String a
        refusing = either (Left . show) Right
        filled w key = refusing (readerMissing pinned tok w key) >>= \case
          Right (Just p) → maybe (Left ("missing page " <> show p)) Right (diskRead (hDisk (runH run1)) p) >>= \bs → refusing (windowInsert (cfgUsablePages (hCfg (runH run1))) p bs w) >>= (`filled` key)
          Right Nothing → Right w
          Left why → Left (show why)
    paged ← must (refusing (readerWindow pinned tok) >>= \w → foldM filled w asked)
    replayed ← must (refusing (readerCheckpoint pinned tok paged asked) >>= maybe (Left "nothing was carried") Right)
    (windowSize paged > 0, windowSize replayed) `shouldBe` (True, 0)
    answers ← must (refusing (readerProviderFor pinned tok replayed))
    [(fetchRecord answers (KeyRun c lo), fetchFloorRun answers c lo, fetchNext answers (Just (KeyRun c (lo - 1)))) | (c, lo, _, _, _) ← runs]
      `shouldBe` [(Found r, Found (lo, hi, value), Found (KeyRun c lo, r)) | (c, lo, hi, value, r) ← runs]
    -- only the fill of one corner changes: the committed version holds the new one, a reader of the older version still the old
    run2 ← placed run1 {runH = (runH run1) {hStore = pinned}} [entry yardGround changes1 pile (mixedCorners 10)]
    changes2 ← must (storeChanges run2)
    map (groundCell yardGround changes2) [support, pile] `shouldBe` [mixedCorners 3, mixedCorners 10]
    let held token h = (\case Just (_, _, RunValue body _) → Just body; Nothing → Nothing) <$> through h token (\w → readerFloorRun (hStore h) token w (columnOf 16 2) 4)
    held tok (runH run2) `shouldBe` Right (Just (BodyExact (mixedCorners 9)))
    (tok2, now) ← must (either (Left . show) Right (acquireReader (hStore (runH run2))))
    held tok2 (runH run2) {hStore = now} `shouldBe` Right (Just (BodyExact (mixedCorners 10)))
    -- a gather, a query and a regional build begin on such a store as on any other
    either (Just . show) (const Nothing) (startGather s1 [(columnOf 16 2, 0, 8)]) `shouldBe` Nothing
    either (Just . show) (const Nothing) (startQuery s1 (\p → queryCell (runEnv run1) p pile)) `shouldBe` Nothing
    either (Just . show) (const Nothing) (startBuild s1 (runEnv run1) [RegionCoord 0 0 0]) `shouldBe` Nothing
    -- the same pair over the same ground is refused by a store that does not take them, which stays as it was
    let h = runH yardRun
    must (placeUnplanned h (\w → planReplacement (runEnv yardRun) (hStore h) w (pair emptyChanges))) `shouldReturn` PlacedBy (Refused (Invalid Plan.UnsupportedRecordKind))
  where
    columnOf ∷ Integer → Integer → Column
    columnOf x y = either (error . show) id (mkColumn x y)

-- | The three columns of the widest work: each in a region of its own, holding three slabs above the yard.
threeColumns ∷ [(Integer, Integer)]
threeColumns = [(15, 15), (16, 15), (15, 16)]

-- | A yard that holds a slab at levels 4 to 6 of each of 'threeColumns', and the request that changes the middle one of each: a run split in
-- three and a changed shape at every cell.
threeStacks ∷ IO (Run, [CellReplacement])
threeStacks = do
  run ← foldM (\r (x, y, z) → placed r [entry yardGround (overlayOfRef (runRef r)) (tile x y z) slab]) (openRun yardGround) [(x, y, z) | (x, y) ← threeColumns, z ← [4 .. 6]]
  let changes = overlayOfRef (runRef run)
  pure (run, [entry yardGround changes (tile x y 5) final | ((x, y), final) ← zip threeColumns [mixedCorners 3, mixedCorners 15, Air]])

-- | What staging answers for a request over a run, as private work and as the reference that applies it.
stagedWork ∷ Run → [CellReplacement] → IO (FunctionWork, Retained)
stagedWork run entries = case (stagingWork (runEnv run) (runH run) entries, stageReplacement env (retainedHeader (runRef run)) (retainedProvider (runRef run)) (allowanceOf (envLimits env)) entries) of
  (Right (Right work), Right (PlaceStaged cand)) → do
    applied ← must (either (Left . show) Right (applyCandidate cand (runRef run)))
    pure (work, applied)
  other → fail ("not staged: " <> show other)
  where
    env = runEnv run

-- | What the store makes of a request, through a window filled from the disk.
stagingWork ∷ Env → H → [CellReplacement] → Either String (Either Placed FunctionWork)
stagingWork env h entries = do
  -- the request with every page it needs answers alike whichever way it ends
  (_, win, _) ← fillWith h (\w → case functionWork standardBounds env (hStore h) w entries of Left (PlacedBy p) → p; _ → NoWork)
  Right (functionWork standardBounds env (hStore h) win entries)

-- | A plan of the private work, made through a window filled from the disk.
beginning ∷ Bounds → H → FunctionWork → Either String Planned
beginning bounds h work = (\(p, _, _) → p) <$> fillWith h (planFunctionBegin bounds (hStore h) work)

-- | The plan of the next step of the live build, its switch the last, or the refusal of one the backing has no room for.
taking ∷ Env → Bounds → H → Either String Planned
taking env bounds h = (\(p, _, _) → p) <$> fillWith h (stepOf env bounds h)

stepOf ∷ Env → Bounds → H → Window → Planned
stepOf env bounds h w = case planFunctionStepWith bounds env (hStore h) w of
  BuildBy p → p
  BuildExhausted why _ → Refused (Capacity why)
  BuildEnded → NoWork

-- | A plan that begins the build of a request, as the planner answers.
asking ∷ Env → H → [CellReplacement] → Either String Placed
asking env h entries = placeUnplanned h (\w → planFunction env (hStore h) w entries)

-- | A store that has begun a request, and one that has carried its build to the switch.
begunFor, builtFor ∷ Env → H → [CellReplacement] → Either String H
begunFor env h entries = asking env h entries >>= \case
  PlacedBy planned → committing h (Right planned)
  other → Left ("not begun: " <> show other)
builtFor env h entries = begunFor env h entries >>= stepsOf env >>= \steps → committing (last steps) (taking env standardBounds (last steps))

-- | A planner through the protocol's own driver, its pages read from the disk, to the step it stops at.
driven ∷ H → P.Planner → Either String P.Step
driven h = go (0 ∷ Int) . P.newDriver (hStore h)
  where
    go n d
      | n > 40000 = Left "the driver did not settle"
      | otherwise = case P.advance d of
          (d', P.Continue) → go (n + 1) d'
          (d', P.NeedPages ps) → foldM (give P.supplyPage) d' ps >>= go (n + 1)
          (d', P.NeedProbes ps) → foldM (give P.supplyProbe) d' ps >>= go (n + 1)
          (_, step) → Right step
    give supply d p = either (Left . show) Right (supply p (maybe "" id (diskRead (hDisk h) p)) d)

committing ∷ H → Either String Planned → Either String H
committing h plan = plan >>= \case
  Planned p → commitPlan h p >>= \h' → h' <$ checkH h'
  other → Left ("not planned: " <> take 300 (show other))

-- | Every store of a build, from the one that has begun to the one whose next step is the switch.
stepsOf ∷ Env → H → Either String [H]
stepsOf env h = taking env standardBounds h >>= \case
  Planned p | effTerrain (plEffects p) → Right [h]
  planned → committing h (Right planned) >>= \h' → (h :) <$> stepsOf env h'

-- | The facts a plan first hands on.
firstFacts ∷ H → (Window → Planned) → Either String Facts
firstFacts h f = go (storeWindow (hStore h))
  where
    go w = case f w of
      Checkpoint facts → Right facts
      Plan.Pending p → maybe (Left "missing page") Right (diskRead (hDisk h) p) >>= \bs → either (Left . show) Right (windowInsert (cfgUsablePages (hCfg h)) p bs w) >>= go
      other → Left ("no facts: " <> take 300 (show other))

-- | A work with another control record, which only a forgery has.
recontrolled ∷ (FunctionControl → FunctionControl) → FunctionWork → FunctionWork
recontrolled f work = forgedFunctionWork work (f (functionControl work)) (functionTakes work)

-- | A work with other outputs, its count and checksum made theirs.
checksummed ∷ StoreIdentity → FunctionWork → [FunctionOutput] → FunctionWork
checksummed ident work outputs = forgedFunctionWork work (functionControl work) {functionOutputs = length outputs, functionChecksum = digest} outputs
  where
    digest = functionDigest (maybe [] id (traverse (encodeFunctionOutput (storeCells ident)) outputs))

-- | The entries of a work as the format writes them, whether or not its parts agree.
entriesOfWork ∷ StoreIdentity → FunctionWork → [(ByteString, ByteString)]
entriesOfWork ident work = maybe (error "no form") id ((<>) <$> encodeFunctionControl (siPalette ident) (functionControl work) <*> traverse (encodeFunctionOutput (storeCells ident)) (functionTakes work))

-- | That the driver stops a planner at such a step.
drivenTo ∷ H → P.Planner → (P.Step → Bool) → Expectation
drivenTo h planner ofStep = must (driven h planner) >>= \step → if ofStep step then pure () else expectationFailure ("the driver stopped at " <> named step)
  where
    named = \case
      P.Refuse why _ → "a refusal: " <> show why
      P.NeedMaintenance → "maintenance"
      P.WaitsForReader _ _ → "a reader"
      P.NothingToDo → "nothing to do"
      P.Ready _ → "a plan"
      P.Replan → "a replan"
      _ → "another step"

-- | A store whose work tree is this work and no more, and whose roots keep what they would of it: every checksum of the forgery agrees.
installed ∷ FunctionWork → H → Either String H
installed work h = do
  root ← maybe (Left "no work tree") Right (rWork (storeRoots (hStore h)))
  let palette = siPalette (hIdent h)
      c = functionControl work
  request ← maybe (Left "no request") Right (packFunctionRequest palette (functionRequest c))
  control ← maybe (Left "no control record") Right (encodeFunctionControl palette c)
  let kept = toShort (request <> le32 (functionDigest control))
      keeping r = r {rPrivate = case rPrivate r of Building _ next at → Building kept next at; other → other}
  (\x → x {hStore = modifyRoots keeping (hStore x)}) <$> forgePage h root (Page TreeWork 0 root (Leaf (entriesOfWork (hIdent h) work)))

-- | The design's strike: a block loses a corner, and the cells east and south of it, in two other regions, take the rubble, one of them as a corner
-- partly filled.
theStrike ∷ (Run, [CellReplacement])
theStrike = (openRun stepGround, [entry stepGround emptyChanges (tile x y 4) final | (x, y, final) ← [(15, 15, stoneCorner 14), (16, 15, one FullCorner), (15, 16, one (PartialCorner 1))]])
  where
    one fill = either (error . show) id (mkCornerCell [(NorthEast, either (error . show) id (mkMaterialId "slab"), fill)])

-- | Edits far from the cells of a request until more boundary changes are held than some number, or as many as fit under it.
pressed ∷ (Int → Bool) → H → Either String H
pressed enough = go 0
  where
    go i h
      | i > (40 ∷ Integer) = Left "the held changes never came to the number asked for"
      | enough (rHeld (storeRoots (hStore h))) = Right h
      | otherwise = commitDelta h Plan.Ordinary (deltaFor (hStore h) True False 1 [(runKey (900 + i) (300 + i) (1000 + 7 * i), Just (runRec (1003 + 7 * i)))]) >>= \case
          (h', Committed _) → go (i + 1) h'
          (_, other) → Left ("held: " <> show other)

functionSpec ∷ Spec
functionSpec = describe "certified replacements through the page-resident store: the private build of three cells over function ground, which no request reaches" $ do
  let switchedOr = \case Right (Planned p) | effTerrain (plEffects p) → Nothing; other → Just other
      liveOf h = case rPrivate (storeRoots (hStore h)) of Building {} → True; _ → False
      contradiction = Refused (Integrity (Plan.RecordsContradict TreeWork))
      reclaimed h = must (reclaimAll h) >>= \(h', _) → h' <$ must (checkH h')
      -- the store revision counts the private steps too
      sameHeader ref h = storeHeader (hStore h) `shouldBe` (retainedHeader ref) {hAuthority = (hAuthority (retainedHeader ref)) {authStore = authStore (hAuthority (storeHeader (hStore h)))}}
  it "carries the widest work and the design's strike through the planners to the reference's records, header, marks and knowledge, the committed version and a reader of it unchanged until the switch and the reader after it" $ do
    stacks ← threeStacks
    forM_ [("the widest" ∷ String, yardGround, stacks), ("the strike", stepGround, theStrike)] $ \(what, ground, (run, entries)) → do
      (work, applied) ← stagedWork run entries
      -- the widest there is: three runs and an obligation at every cell, and a mark in each of three regions
      if what == "the widest" then (length [() | OutputRecord _ _ ← functionTakes work], length [() | OutputMark _ ← functionTakes work]) `shouldBe` (placeWritesOf 3, 3) else pure ()
      -- the same request in another order is the same work
      (again, _) ← stagedWork run (reverse entries)
      again `shouldBe` work
      let env = runEnv run
          overlay = overlayOfRef (runRef run)
      held0 ← must (storeRecords (runH run))
      marksBefore ← must (marksH (runH run))
      (tok, store) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
      let h0 = (runH run) {hStore = store}
          old h = [through h tok (\win → readerFloorRun (hStore h) tok win (either (error . show) id (mkColumn x y)) 5) | (x, y) ← threeColumns]
      begun ← must (begunFor env h0 entries)
      steps ← must (stepsOf env begun)
      forM_ steps $ \h → do
        must (compareRecords held0 h)
        storeHeader (hStore h) `shouldBe` (storeHeader store) {hAuthority = (hAuthority (storeHeader store)) {authStore = authStore (hAuthority (storeHeader (hStore h)))}}
        must (marksH h) >>= (`shouldBe` marksBefore)
      let complete = last steps
      old complete `shouldBe` old h0
      switched ← must (committing complete (taking env standardBounds complete))
      -- every read is from an empty window over the disk
      must (compareRecords (retainedRecords applied) switched)
      sameHeader applied switched
      must (storeChanges run {runH = switched}) >>= (`shouldBe` oracle ground overlay entries)
      must (marksH switched) >>= (`shouldBe` (marksBefore <> Set.fromList [(0, 0, 0), (1, 0, 0), (0, 1, 0)]))
      old switched `shouldBe` old h0
      kept ← reclaimed switched
      old kept `shouldBe` old h0
      -- the pages the switch replaced wait for the reader and go with it; the next build takes pages given back
      let released = kept {hStore = snd (releaseReader tok (hStore kept))}
      rPrivate (storeRoots (hStore kept)) `shouldNotBe` NoBuild
      clean ← reclaimed released
      rPrivate (storeRoots (hStore clean)) `shouldBe` NoBuild
      must (compareRecords (retainedRecords applied) clean)
      let next = run {runH = clean, runRef = applied}
          back = [entry ground (overlayOfRef applied) (replaceTile e) (replaceObserved e) | e ← entries]
      (_, undone) ← stagedWork next back
      must (builtFor env clean back) >>= must . compareRecords (retainedRecords undone)
      -- the work the switch left is the reference's, and drains to its knowledge
      pendingObligations (storeHeader (hStore clean)) `shouldSatisfy` (> 0)
      (drained, _) ← must (drain next)
      must (compareKnowledge drained [t' | e ← entries, let t0 = replaceTile e, t' ← [t0, either (error . show) id (translateTile 0 0 1 t0)]])
  it "keeps its last step through a failed write and a cancellation, ends after any step without its candidate, gives back every page it made and lets another build begin" $ do
    (run, entries) ← threeStacks
    (_, applied) ← stagedWork run entries
    let env = runEnv run
    held0 ← must (storeRecords (runH run))
    -- the same store with no build in it, cleaned the same way
    plain ← reclaimed (runH run)
    begun ← must (begunFor env (runH run) entries)
    steps ← must (stepsOf env begun)
    forM_ (take 1 steps <> [steps !! (length steps `div` 2), last steps]) $ \h → do
      -- the claims of a step whose write failed, or that was cancelled, stay until every write has drained, and go with nothing published
      must (taking env standardBounds h) >>= \case
        Planned p | (p1, _) : (p2, _) : _ ← plPages p → forM_ [WriteFailed, WriteDone] $ \outcome → do
          (tid, s1) ← must (either (Left . show) Right (admit p (hStore h)))
          let s2 = snd (dispatchWrite tid p2 (snd (dispatchWrite tid p1 s1)))
              s3 = snd (requestCancel tid (snd (completeWrite tid p1 outcome s2)))
          either Just (const Nothing) (abortTransaction tid s3) `shouldBe` Just (AbortStillInFlight 1)
          s4 ← must (either (Left . show) Right (abortTransaction tid (snd (completeWrite tid p2 outcome s3))))
          (storeRoots s4, usage s4) `shouldBe` (storeRoots (hStore h), usage (hStore h))
        -- the switch writes no page
        Planned p → plPages p `shouldBe` []
        other → expectationFailure (take 300 (show other))
      ended ← must (committing h ((\(p, _, _) → p) <$> fillWith h (planAbandon (hStore h))))
      planFunctionStep env (hStore ended) (storeWindow (hStore ended)) `shouldBe` BuildEnded
      asking env ended entries `shouldBe` Right (PlacedBy (Refused (Capacity MaintenanceDue)))
      clean ← reclaimed ended
      (rPrivate (storeRoots (hStore clean)), rLivePages (storeRoots (hStore clean))) `shouldBe` (NoBuild, rLivePages (storeRoots (hStore plain)))
      must (compareRecords held0 clean)
      must (builtFor env clean entries) >>= must . compareRecords (retainedRecords applied)
  it "ends when another publication overtakes it: an edit wins whole and makes the request stale, and a discovery batch leaves the content, so the request is built over the newer records" $ do
    (run, entries) ← threeStacks
    let env = runEnv run
        observed = replaceTile (head' entries)
        head' = maybe (error "no entry") id . listToMaybe
    begun ← must (begunFor env (runH run) entries)
    part ← (!! 5) <$> must (stepsOf env begun)
    let was = hAuthority (storeHeader (hStore begun))
        over = run {runH = part}
        ended x = planFunctionStep env (hStore x) (storeWindow (hStore x)) `shouldBe` BuildEnded
    -- what the request was answered over the first version, which a window of a later one is given
    told ← must (firstFacts (runH run) (\w → case planFunctionWith standardBounds {bdReadResidue = 0} env (hStore (runH run)) w entries of PlacedBy p → p; _ → NoWork))
    -- an edit of an observed cell
    cut ← must (removeCell over observed)
    ended (runH cut)
    contentSince was (hStore (runH cut)) `shouldBe` ContentChanged
    asking env (runH cut) entries `shouldBe` Right PlacedStale
    let foreign' w = planFunction env (hStore (runH cut)) (if windowSize w == 0 then windowCheckpoint told w else w) entries
    placeUnplanned (runH cut) foreign' `shouldBe` Right PlacedStale
    clean ← reclaimed (runH cut)
    must (compareRecords (retainedRecords (runRef cut)) clean)
    -- an edit elsewhere is a change of content too, which the cells alone do not say
    far ← must (removeCell over (tile 3 3 3))
    contentSince was (hStore (runH far)) `shouldBe` ContentChanged
    -- a discovery batch
    (found, progressed) ← must (batchStep over)
    progressed `shouldBe` True
    ended (runH found)
    contentSince was (hStore (runH found)) `shouldBe` ContentSame
    contentSince was {authArena = ArenaId 99} (hStore (runH found)) `shouldBe` ContentChanged
    again ← reclaimed (runH found)
    (_, applied) ← stagedWork found {runH = again} entries
    built ← must (builtFor env again entries)
    must (compareRecords (retainedRecords applied) built)
    sameHeader applied built
  it "names each chunk it lacks where it begins and where it compares its cells with the ground, goes on in a fresh driver with those named so far, and needs none between" $ do
    -- two holes given back to the ground and a cell of it left as it is, each in a region of its own
    dug ← foldM (\r t' → must (removeCell r t')) (openRun yardGround) [tile 15 15 3, tile 16 15 3]
    let full = runEnv dug
        final = [(tile 15 15 3, stone), (tile 16 15 3, stone), (tile 15 16 3, stone)]
        entries = [entry yardGround (overlayOfRef (runRef dug)) t' cell | (t', cell) ← final]
        three = [RegionCoord 0 0 0, RegionCoord 0 1 0, RegionCoord 1 0 0]
        given held = groundEnv (limitsWith 64) (yardWith [(toInteger x, toInteger y, toInteger z) | RegionCoord x y z ← held])
        -- the chunks a planner names, in turn, and what it comes to with them
        supplied h planner held = driven h (planner (given held)) >>= \case
          P.Stuck (P.ChunkUnsupplied region)
            | region `elem` held → Left "a chunk it was given"
            | otherwise → supplied h planner (region : held)
          P.Ready p → Right (held, p)
          _ → Left "neither a chunk nor a plan"
        whole h planner = driven h (planner full) >>= \case P.Ready p → Right p; _ → Left "no plan"
        begins h env = P.functionPlanner env (hStore h) entries
        steps' h env = P.functionBuildPlanner env (hStore h)
    (_, applied) ← stagedWork dug entries
    (asked, p0) ← must (supplied (runH dug) (begins (runH dug)) [])
    Set.fromList asked `shouldBe` Set.fromList three
    must (whole (runH dug) (begins (runH dug))) >>= (`shouldBe` p0)
    begun ← must (committing (runH dug) (Right (Planned p0)))
    -- no step between reads ground: with none, each is planned until the first that needs a chunk
    let onward x = taking (given []) standardBounds x >>= \case
          ChunkNeeded _ → Right x
          planned → committing x (Right planned) >>= onward
    complete ← must (onward begun)
    (compared, p1) ← must (supplied complete (steps' complete) [])
    Set.fromList compared `shouldBe` Set.fromList three
    switched ← must (committing complete (Right (Planned p1)))
    must (compareRecords (retainedRecords applied) switched)
    -- a page it lacks is asked for and is no chunk and no absence
    [stepOf full standardBounds complete (storeWindow (hStore complete)), stepOf (given []) standardBounds complete (storeWindow (hStore complete))] `shouldSatisfy` all (\case Plan.Pending _ → True; _ → False)
  it "makes work only of three cells staging answers for, as they were observed, and in a store whose cells hold exact corner contents" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    let h = runH run
        ident = hIdent h
        changing f = [if replaceFinal e == mixedCorners 3 then f e else e | e ← entries]
        oneFill = changing (\e → e {replaceFinal = mixedCorners 4})
        begin w = beginning standardBounds h w
        closedRun = newGroundRun smallSpec yardGround 64
        refused = PlacedBy (Refused (Invalid Plan.UnsupportedRecordKind))
    forM_
      [ ("one observed in another material" ∷ String, runEnv run, h, changing (\e → e {replaceObserved = stone}), PlacedStale)
      , ("one observed a fill apart", runEnv run, h, changing (\e → e {replaceObserved = mixedCorners 4}), PlacedStale)
      , ("cells left as they were", runEnv run, h, [e {replaceFinal = replaceObserved e} | e ← entries], PlacedBy NoWork)
      , ("one cell twice", runEnv run, h, take 2 entries <> take 1 entries, PlacedInvalid)
      , ("a request without end", runEnv run, h, cycle entries, PlacedInvalid)
      , ("two cells", runEnv run, h, take 2 entries, PlacedInvalid)
      , ("a store that takes no exact corner contents", runEnv closedRun, runH closedRun, entries, refused)
      ]
      $ \(what, env, x, es, answer) → (what, stagingWork env x es, asking env x es) `shouldBe` (what, Right (Left answer), Right answer)
    -- a work of one store is not begun in another
    let other = newH smallSpec ident {siSource = siSource ident + 1}
    beginning standardBounds other work `shouldBe` Right (Refused (Invalid Plan.ForeignArena))
    -- a forged one is refused where it would begin when it is not of its request, of this store, or within the bounds of its steps
    let takes = functionTakes work
        more n = [OutputRecord (KeyRun (either (error . show) id (mkColumn 15 15)) (100 + i)) Nothing | i ← [0 .. n - 1]]
        widened n es = checksummed ident work (sortOn functionOutputKey (es <> more n))
    begin (checksummed ident work takes) `shouldBe` begin work
    [ what
      | (what, w) ←
          [ ("one fill apart" ∷ String, recontrolled (\c → c {functionRequest = oneFill}) work)
          , ("begun part way", recontrolled (\c → c {functionStage = WritingOutput 0}) work)
          , ("an output short of its count", forgedFunctionWork work (functionControl work) (drop 1 takes))
          , ("outputs without end", forgedFunctionWork work (functionControl work) (cycle takes))
          -- the obligations make room for as many runs in the format, and not in the steps
          , ("a run past the nine", widened 1 (filter (\case OutputRecord (KeyTodo _) _ → False; _ → True) takes))
          , ("an output past the format's", widened 1 takes)
          ]
      , begin w /= Right (Refused (Invalid Plan.UnsupportedRecordKind))
      ]
      `shouldBe` []
  it "refuses a window of another store or version, or past its bounds, whatever the build has come to" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    begun ← must (committing (runH run) (beginning standardBounds (runH run) work))
    complete ← last <$> must (stepsOf (runEnv run) begun)
    -- ended with its candidate, and without it
    switched ← must (committing complete (taking (runEnv run) standardBounds complete))
    discarded ← must (committing begun ((\(p, _, _) → p) <$> fillWith begun (planAbandon (hStore begun))))
    forM_ [("no build" ∷ String, runH run), ("begun", begun), ("complete", complete), ("switched", switched), ("discarded", discarded)] $ \(what, h) → do
      let roots = storeRoots (hStore h)
          take' bounds = stepOf (runEnv run) bounds h
          other = (hIdent h) {siSource = siSource (hIdent h) + 1}
          later = rVersion roots + 1
      (what, take' standardBounds (emptyWindow other (rVersion roots))) `shouldBe` (what, Refused (Stale Plan.ForeignWindow))
      (what, take' standardBounds (emptyWindow (hIdent h) later)) `shouldBe` (what, Refused (Stale (Plan.StaleWindow later (rVersion roots))))
      -- a window that holds a page, planned under none
      page ← maybe (fail "no runs") pure (rRuns roots)
      bytes ← maybe (fail "no page") pure (diskRead (hDisk h) page)
      win ← must (either (Left . show) Right (windowInsert (cfgUsablePages (hCfg h)) page bytes (storeWindow (hStore h))))
      (what, take' standardBounds {Plan.bdWindowPages = 0} win) `shouldBe` (what, Refused (Capacity (Plan.WindowExceeded 1 0)))
  it "makes work of every kind of answer staging gives, and carries each to the reference's records" $ do
    let over = foldM (\r (t, final) → placed r [entry yardGround (overlayOfRef (runRef r)) t final]) (openRun yardGround)
    (stacks, _) ← threeStacks
    flat ← over []
    -- a stack with a gap in it, and a hole in the ground below another column
    gapped ← over [(tile 15 15 4, slab), (tile 15 15 5, slab), (tile 15 15 7, slab), (tile 3 3 3, Air), (tile 3 3 2, Air)]
    (known, _) ← must (drain gapped)
    filled ← over [(tile x y 4, mixedCorners 3) | (x, y) ← threeColumns]
    forM_
      [ ("a whole stack gone", stacks, [(tile 15 15 4, Air), (tile 15 15 5, Air), (tile 15 15 6, Air)])
      , ("three in a column, one as it was", stacks, [(tile 15 15 4, stone), (tile 15 15 5, slab), (tile 15 15 6, mixedCorners 3)])
      , ("a run made longer, one cut below and one above", stacks, [(tile 15 15 7, slab), (tile 16 15 4, Air), (tile 15 16 6, stoneCorner 7)])
      , ("a shaft in the ground", flat, [(tile 3 3 1, Air), (tile 3 3 2, Air), (tile 3 3 3, Air)])
      , ("the ground's own cells shaped", flat, [(tile 3 3 3, stoneCorner 7), (tile 4 3 3, mixedCorners 5), (tile 3 3 4, slab)])
      , ("apart in one column", flat, [(tile 3 3 0, Air), (tile 3 3 3, Air), (tile 3 3 9, slab)])
      , ("a gap filled and a hole given back to the ground", gapped, [(tile 15 15 6, slab), (tile 3 3 2, stone), (tile 3 3 3, stone)])
      , ("the same where the voids are known", known, [(tile 15 15 6, slab), (tile 3 3 2, stone), (tile 3 3 3, stone)])
      , ("only fills", filled, [(tile 15 15 4, mixedCorners 4), (tile 16 15 4, mixedCorners 5), (tile 15 16 4, mixedCorners 6)])
      , ("a known void cut and widened", known, [(tile 3 3 2, mixedCorners 2), (tile 3 3 1, Air), (tile 4 3 3, Air)])
      ]
      $ \(what, run, asked) → do
        let changes = overlayOfRef (runRef run)
            entries = [entry yardGround changes t final | (t, final) ← asked]
        printLine ("THREE CELLS answer: " <> what)
        (_, applied) ← stagedWork run entries
        switched ← must (builtFor (runEnv run) (runH run) entries)
        must (compareRecords (retainedRecords applied) switched)
        sameHeader applied switched
  it "begins only over the version it was made over, with no other build and no more boundary changes held than leave the candidate its room" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    let h = runH run
        holding n = h {hStore = modifyRoots (\r → r {rHeld = n}) (hStore h)}
        begins x = beginning standardBounds x work
        planned = \case Right (Planned _) → True; _ → False
    planned (begins (holding functionHeldCap)) `shouldBe` True
    begins (holding (functionHeldCap + 1)) `shouldBe` Right (Refused (Capacity MaintenanceDue))
    begun ← must (committing h (begins h))
    -- the same work again: the version is another one before the build is looked at, so a work made over it says what it waits for
    begins begun `shouldSatisfy` (\case Right (Refused (Stale _)) → True; _ → False)
    let current = recontrolled (\c → c {functionBase = hAuthority (storeHeader (hStore begun))}) work
    beginning standardBounds begun current `shouldBe` Right (Refused (Capacity BuildActive))
    -- a work no page could hold is that before it is stale
    beginning standardBounds begun (forgedFunctionWork work (functionControl work) [OutputRecord (KeyArea (tile 0 0 0)) Nothing]) `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    -- a second request is answered by its cells first, and only one that needs a build waits for the one there is
    let env = runEnv run
        second f = asking env begun (map f entries)
    [second id, second (\e → e {replaceFinal = replaceObserved e}), second (\e → e {replaceObserved = stone})] `shouldBe` map Right [PlacedBy (Refused (Capacity BuildActive)), PlacedBy NoWork, PlacedStale]
    -- more held than the work begins over and no more than an edit does: other maintenance leaves them, and the request's own folds them
    crowded ← must (pressed (> functionHeldCap) h) >>= reclaimed
    (rHeld (storeRoots (hStore crowded)) > functionHeldCap, upkeepOwed (hStore crowded), functionReady (hStore crowded)) `shouldBe` (True, False, False)
    drivenTo crowded (P.functionPlanner env (hStore crowded) entries) (\case P.NeedMaintenance → True; _ → False)
    let room n x
          | functionReady (hStore x) = Right x
          | n > (40 ∷ Int) = Left "no maintenance made room"
          | otherwise = driven x (P.functionRoomPlanner (hStore x)) >>= \case P.Ready p → committing x (Right (Planned p)) >>= room (n + 1); _ → Left "no maintenance was planned"
    ready ← must (room 0 crowded)
    heldThen ← must (storeRecords crowded)
    must (compareRecords heldThen ready)
    _ ← must (builtFor env ready entries)
    -- a step that would leave too few versions to end the build and give its pages back is not planned, and the end still is
    let late x = x {hStore = modifyRoots (\r → r {rVersion = maxBound - 100}) (hStore x)}
        spent = \case P.Refuse (Invalid Plan.RevisionArithmetic) _ → True; _ → False
    drivenTo (late h) (P.functionPlanner env (hStore (late h)) entries) (spent)
    drivenTo (late begun) (P.functionBuildPlanner env (hStore (late begun))) (spent)
    drivenTo (late begun) (P.abandonPlanner (hStore (late begun))) (\case P.Ready _ → True; _ → False)
  it "refuses stored work that contradicts the roots, the base or itself, and waits for a page of it that is not there" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    heldBefore ← Map.fromList <$> must (storeRecords (runH run))
    h ← must (committing (runH run) (beginning standardBounds (runH run) work))
    root ← maybe (fail "no work tree") pure (rWork (storeRoots (hStore h)))
    let ident = hIdent h
        env = runEnv run
        stored = entriesOfWork ident
        forged es = must (forgePage h root (Page TreeWork 0 root (Leaf es)))
        digested w = checksummed ident w (functionTakes w)
        oneFill body = if body == BodyExact (mixedCorners 3) then BodyExact (mixedCorners 4) else body
        retaken f w = forgedFunctionWork w (functionControl w) (f (functionTakes w))
        refilled = retaken $ \os → [case o of OutputRecord k (Just (RecRunWith hi v)) → OutputRecord k (Just (RecRunWith hi v {rvBody = oneFill (rvBody v)})); _ → o | o ← os]
        reasked = recontrolled $ \x → x {functionRequest = [if replaceFinal e == mixedCorners 3 then e {replaceFinal = mixedCorners 4} else e | e ← functionRequest x]}
        Revision now = authContent (hAuthority (storeHeader (hStore h)))
        -- the run that opens a void at (15, 16, 5), and the work with it changed and every checksum of its own made to agree
        column = either (error . show) id (mkColumn 15 16)
        opens = KeyRun column 5
        opening f = stored (digested (retaken (concatMap (\o → case o of OutputRecord k r | k == opens → f k r; _ → [o])) work))
        plain = stored work
    refilled work `shouldNotBe` work
    lookup opens [(k, r) | OutputRecord k r ← functionTakes work] `shouldBe` Just (Just (RecRunWith 6 (RunValue BodySource (Just (BornNode (Revision (now + 1)) (tile 15 16 5))))))
    -- as it was written, it is taken
    forged plain >>= \x → taking env standardBounds x `shouldSatisfy` (\case Right (Planned _) → True; _ → False)
    forM_
      [ ("a request one fill from the roots' copy", stored (reasked work))
      , ("an output one fill from the request", stored (refilled work))
      , ("the same, its checksum made to agree", stored (digested (refilled work)))
      , ("both, which agree with each other and not with the roots", stored (digested (refilled (reasked work))))
      , ("another base", stored (recontrolled (\x → x {functionBase = (functionBase x) {authContent = Revision 77}}) work))
      , ("another change in retained bytes", stored (recontrolled (\x → x {functionGrown = functionGrown x + 1}) work))
      , ("knowledge it does not change", stored (recontrolled (\x → x {functionKnown = not (functionKnown x)}) work))
      , ("a void that opens and is not named", opening (\k _ → [OutputRecord k (Just (RecRun 6))]))
      , ("a void that opens under an older name", opening (\k _ → [OutputRecord k (Just (RecRunWith 6 (RunValue BodyAir (Just (RunNode column 4)))))]))
      , ("a new name over two levels", opening (\k r → [OutputRecord k ((\case RecRunWith _ v → RecRunWith 7 v {rvBody = BodyAir}; x → x) <$> r)]))
      , ("a run left out", opening (\_ _ → []))
      , ("another obligation sequence", stored (digested (retaken (map (\case OutputRecord (KeyTodo n) r → OutputRecord (KeyTodo (n + 1)) r; o → o)) work)))
      , ("an output short", take (length plain - 1) plain)
      , ("a fragment short", drop 1 plain)
      , ("the last fragment short", take 2 plain <> drop 3 plain)
      , ("no control record", drop 3 plain)
      , ("complete before an output is taken", stored (recontrolled (\x → x {functionStage = FunctionComplete}) work))
      , ("a clear passed over", stored (recontrolled (\x → x {functionStage = ClearingRun 1}) work))
      , ("the outputs begun before the clears", stored (recontrolled (\x → x {functionStage = WritingOutput 0}) work))
      , ("a clear past the runs", stored (recontrolled (\x → x {functionStage = ClearingRun 14}) work))
      ]
      $ \(what, es) → forged es >>= \x → (what, taking env standardBounds x) `shouldBe` (what ∷ String, Right contradiction)
    -- nor is it taken from another place than the last step left it at, once it is part way or whole: behind it, or past an obligation
    steps ← must (stepsOf env h)
    let places = map (\n → recontrolled (\x → x {functionStage = n}) work) [ClearingRun 0, WritingOutput 0, WritingOutput (length (functionTakes work) - 1), FunctionComplete]
    forM_ [(n, steps !! n, w) | n ← [length steps `div` 2, length steps - 1], w ← places] $ \(n, at, w) → do
      top ← maybe (fail "no work tree") pure (rWork (storeRoots (hStore at)))
      moved ← must (forgePage at top (Page TreeWork 0 top (Leaf (stored w))))
      let itsOwn = n == length steps - 1 && functionStage (functionControl w) == FunctionComplete
      (n, functionStage (functionControl w), switchedOr (taking env standardBounds moved)) `shouldBe` (n, functionStage (functionControl w), if itsOwn then Nothing else Just (Right contradiction))
    -- with every checksum in order, the roots' among them, the switch still compares: the work with what
    -- the request makes, nothing left out of it, the outputs with the candidate, the fills with the request, and a cell left to the ground with the ground
    let complete = last steps
        finished = recontrolled (\x → x {functionStage = FunctionComplete})
        -- the finished work without the last output of a kind, which the candidate holds: its counts, its bytes and its checksums are those
        -- of the outputs that are left
        without kind =
          let outputs = functionTakes work
              (at, gone) = maximumBy (\(i, _) (j, _) → compare i j) [(i, o) | (i, o) ← zip [0 ∷ Int ..] outputs, kind o]
              bytes = \case
                OutputRecord key record → maybe 0 (entryBytes key) record - maybe 0 (entryBytes key) (Map.lookup key heldBefore)
                OutputMark _ → 0
           in recontrolled (\x → x {functionGrown = functionGrown x - bytes gone}) (digested (finished (retaken (const [o | (i, o) ← zip [0 ..] outputs, i /= at]) work)))
        moving = retaken (map (\case OutputRecord k@(KeyTodo _) (Just (RecTodo (Todo at _))) → OutputRecord k (Just (RecTodo (Todo at 2))); o → o))
    dug ← foldM (\r t' → must (removeCell r t')) (openRun yardGround) [tile 15 15 3, tile 16 15 3]
    let filling = [entry yardGround (overlayOfRef (runRef dug)) t' stone | t' ← [tile 15 15 3, tile 16 15 3, tile 15 16 3]]
        another = recontrolled (\x → x {functionRequest = [if replaceTile e == tile 15 15 3 then e {replaceFinal = slab} else e | e ← functionRequest x]})
    (restoring, _) ← stagedWork dug filling
    restored ← last <$> must (begunFor (runEnv dug) (runH dug) filling >>= stepsOf (runEnv dug))
    forM_
      [ ("as it is" ∷ String, complete, finished work, Nothing)
      , ("complete before an output is taken", h, finished work, Just (Right contradiction))
      , ("an obligation left out", complete, without (\case OutputRecord (KeyTodo _) _ → True; _ → False), Just (Right contradiction))
      , ("a run left out", complete, without (\case OutputRecord (KeyRun col lo) _ → all (\e → let TileCoord x y z = replaceTile e in (col, lo) /= (Column x y, axisValue z)) entries; _ → False), Just (Right contradiction))
      , ("a region's mark left out", complete, without (\case OutputMark _ → True; _ → False), Just (Right contradiction))
      , ("a change of knowledge the request does not make", complete, recontrolled (\x → x {functionKnown = not (functionKnown x)}) (finished work), Just (Right contradiction))
      , ("another obligation than the candidate's", complete, digested (moving (finished work)), Just (Right contradiction))
      , ("another change in retained bytes", complete, recontrolled (\x → x {functionGrown = functionGrown x + 1}) (finished work), Just (Right contradiction))
      , ("a fill the request does not ask for", complete, digested (refilled (finished work)), Just (Right contradiction))
      , ("given back to the ground, as it is", restored, finished restoring, Nothing)
      , ("another cell than the ground's", restored, another (finished restoring), Just (Right contradiction))
      ]
      $ \(what, at, w, answer) → must (installed w at) >>= \x → (what, switchedOr (taking env standardBounds x)) `shouldBe` (what, answer)
    -- a page of it that is not held is asked for
    stepOf env standardBounds h (storeWindow (hStore h)) `shouldBe` Plan.Pending root
    -- the recipe's steps refuse function ground before they read a record of it
    let recipe w = case planBuildStep (runEnv run) (hStore h) w of BuildBy p → p; other → error (show other)
    (\(p, _, _) → p) <$> fillWith h recipe `shouldBe` Right (Refused (Integrity (Plan.DiscoveryCorrupt RecipeOnly)))
    liveOf h `shouldBe` True
  it "ends at a step the disk has no room for, with a plan that writes no page, and gives back what it made" $ do
    (run, entries) ← threeStacks
    let env = runEnv run
    held0 ← must (storeRecords (runH run))
    begun ← must (begunFor env (runH run) entries)
    part ← (!! 5) <$> must (stepsOf env begun)
    -- the used space passes the reserve by a page, the free extents counted: every page left is the maintenance's
    let more = cfgUsablePages (hCfg part) - reservePages + rFreePages (storeRoots (hStore part)) + 1 - rHw (storeRoots (hStore part))
        using f x = x {hStore = modifyRoots (\r → r {rHw = f (rHw r) more, rLivePages = f (rLivePages r) more}) (hStore x)}
        full = using (+) part
    drivenTo full (P.functionBuildPlanner env (hStore full)) (\case P.Refuse (Capacity (DiskFull {})) _ → True; _ → False)
    (_, win, _) ← must (fillWith full (stepOf env standardBounds full))
    end ← case planFunctionStep env (hStore full) win of
      BuildExhausted (DiskFull {}) (Planned p) → pure p
      other → fail (take 300 (show other))
    plPages end `shouldBe` []
    ended ← must (commitPlan full end)
    must (compareRecords held0 ended)
    -- the pages the forgery used are free again, and the build's own go back
    clean ← reclaimed (using (-) ended)
    rPrivate (storeRoots (hStore clean)) `shouldBe` NoBuild
    must (compareRecords held0 clean)

-- | The overlay a reference's runs make: exact cells and tagged runs together.
overlayOfRef ∷ Retained → Changes
overlayOfRef ref = either (error . show) id (changesFromRuns (ChangeLimits maxBound) (exact <> tagged))
  where
    exact = [(c, z, Exact cell) | (c, z, cell) ← retainedExactRuns ref]
    tagged = [(c, z, Tagged r) | (c, z, r) ← retainedReplacements ref]

-- | The retired pages the committed roots hold.
storeRetired ∷ Run → Word64
storeRetired = rRetiredPages . storeRoots . hStore . runH

-- | The bounds of the joint edit, derived from the one figure every explicit edit counts from, and the ceilings they must rest under.
boundsSpec ∷ Spec
boundsSpec = describe "the joint edit's bounds, counted from the one explicit-edit figure" $ do
  let w = maxEditWrites
      pagesWritten = (17 * w + 70)
      windowNeed = (30 * w + 67) * windowPageBytes + pagesWritten * probeBytes
  it "is ten writes and 199 read facts, every explicit edit and the marks of its regions inside them, and 240 pages and a 1,635,136 B window" $ do
    (worstPlaceWrites, worstPlaceReads) `shouldBe` (8, 196)
    (maxEditWrites, maxEditReads) `shouldBe` (10, 199)
    -- each explicit edit reads, and may write, the mark of each region it changes beside its own records: one for a removal and a
    -- narrowing, two for a replacement (a pair across a region's side)
    (worstEditWrites + 1, worstNarrowWrites + 1, worstPlaceWrites + 2) `shouldBe` (8, 9, 10)
    (worstEditReads + 1, worstNarrowReads + 1, worstPlaceReads + 2) `shouldBe` (198, 199, 198)
    (worstEditWrites <= maxEditWrites, worstNarrowWrites <= maxEditWrites) `shouldBe` (True, True)
    (worstPlaceWrites <= maxEditWrites, worstPlaceReads <= maxEditReads) `shouldBe` (True, True)
    -- one definition of a tree update's pages: the formula's 17 pages a write is its two levels and a root, counted at the tallest tree
    (pagesWritten, w * worstUpdatePages (maxLevel + 1) + 2 + bookkeepingReserve) `shouldBe` (240, 240)
    minimumRemovalPages `shouldBe` pagesWritten
    (windowNeed, pagesWritten <= maxTxnPages) `shouldBe` (1635136, True)
  it "charges the reads it keeps at no less than the largest mix of them an edit can make" $ do
    -- an answer's packed bytes: a floor leaves the run's record (69 bytes at the widest, exact corner contents naming a void) and the
    -- answer itself, which repeats the value after its lower end, and a link, an area and a successor leave one;
    -- the widest successor is a function source's link (68 bytes: a child naming a born parent and a born next)
    let packed question answer = question + answer + readFactOverheadBytes
        chain = (worstNarrowReads - 3) `div` 3
        run = packed 24 69
        floors = run + packed 24 (8 + 69)
        link = packed 52 53
        area = packed 26 (2 + 25 + 57)
        successor = packed (2 + 52) (2 + 52 + 68)
        placement = placeCellReads * floors + 2 * chain * link + 2 * area + 12 * run
        narrowing = 3 * floors + 3 * chain * link
    (recordFactBytes, maximum [link, area, successor, run, packed 24 (8 + 69)]) `shouldBe` (successor, successor)
    (run, floors) `shouldBe` (221, 450)
    (max placement narrowing <= maxEditReads * recordFactBytes) `shouldBe` True
  it "rests under the approved ceilings: the pages, the window bytes and the RAM stay at the values they have and each is the smallest 64 KiB step that holds its account" $ do
    (maxTxnPages, maxWindowBytes, txnRamLimit) `shouldBe` (256, 1638400, 4784128)
    -- the window holds the account, and the step below it fails
    (windowNeed <= maxWindowBytes, maxWindowBytes - 64 * 1024 < windowNeed) `shouldBe` (True, True)
    -- the RAM of the minimum explicit edit, the certificate's buffers among its scratch, holds, and the step below it fails
    (minimumRemovalRam <= txnRamLimit, txnRamLimit - 64 * 1024 < minimumRemovalRam) `shouldBe` (True, True)
  it "holds every part of three cells' private work that cannot be split, at trees of the tallest and sixteen readers, each charge under its own cap" $ do
    let heightMost = maxLevel + 1
        update = worstUpdatePages heightMost
        records = placeWritesOf 3
        outputs = records + 3
        -- a run is cleared before it is written, so a step more for each
        steps = outputs + 9
        -- the pages a step makes in the candidate: an update's and the leaf of held changes; and those of them it replaces
        (made, replaced) = (update + 1, 2 * heightMost)
        spaceOf k v = 2 + k + v
        control = functionFragments * spaceOf 9 64
        -- every output counted at the widest key and value of any kind: a link's key, an exact run's value
        widestWork = control + outputs * spaceOf 54 70
        marks = steps * (made + replaced) * spaceOf 9 4
        leaves = (widestWork + marks) `div` minNodeBytes
        workPages = leaves + 1
        reads' = placeReadsOf 3 + 3
        unit pages writes facts = Plan.worstChargeWith pages writes (facts * recordFactBytes)
        parts c = [Plan.ramIoBuffers c, Plan.ramDecodedCopies c, Plan.ramKeys c, Plan.ramScratch c, Plan.ramPagePins c, Plan.ramRootControl c, Plan.ramContinuation c]
        units =
          [ ("begin", unit bookkeepingReserve (functionFragments + outputs) reads')
          , ("take", unit (made + bookkeepingReserve) (2 + functionFragments + made + replaced) 1)
          , ("switch", unit 0 0 reads')
          , ("abandon", unit 0 0 0)
          , ("reclaim", unit bookkeepingReserve 1 0)
          ]
    forM_ units $ \(what, c) → printLine ("THREE CELLS " <> what <> ": " <> show (ramTotal c) <> " B, by component " <> show (parts c) <> " of " <> show (parts Plan.worstPlanCharge))
    [(what ∷ String, c) | (what, c) ← units, ramTotal c > txnRamLimit || or (zipWith (>) (parts c) (parts Plan.worstPlanCharge))] `shouldBe` []
    -- the whole work in one leaf when it begins, and the tree it grows to with every mark of every step
    (widestWork, widestWork <= pagePayloadBytes, workPages) `shouldBe` (2115, True, 15)
    -- a step's boundaries of leaves: two for each of the work tree's and for the output's own key, and the allocator's
    let bound n = memoBaseBytes + memoListCellBytes + 2 * memoBoundBytes n
    (2 * leaves + 2) * bound 64 + 48 * bound 8 `shouldSatisfy` (<= maxMemoBytes)
    -- what the switch holds at once: the read pages staging may leave in the window, past which it hands its facts on and is planned again; the
    -- work; for each cell its run keys in the candidate, which lie beside one another in a column, so the path to them and three leaves more, and
    -- the run after the cell's; for each cell its obligation and the mark of its region, a path each below the root; and the leaf of held changes
    let below = heightMost - 1
        beside = heightMost + 3 * below
        switchPages = Plan.bdReadResidue standardBounds + workPages + 3 * (beside + below) + 2 * (1 + 3 * below) + 1
    printLine ("THREE CELLS switch at the tallest: " <> show switchPages <> " pages, " <> show (switchPages * windowPageBytes) <> " of " <> show maxWindowBytes <> " B, " <> show (Plan.bdReadResidue standardBounds) <> " of them staging's")
    (switchPages <= maxWindowPages, switchPages * windowPageBytes <= maxWindowBytes) `shouldBe` (True, True)
    -- the changes of the boundaries the records of three cells make, beside the most held when the work begins
    functionHeldCap + 14 * records `shouldSatisfy` (<= maxPendingEntries)
    -- the smallest arena holds the work beside its reserve: every page made until the switch, the work tree and a step's own claim
    cfg ← either (fail . show) pure (mkStoreConfig smallSpec)
    toInteger (steps * made + workPages + made + bookkeepingReserve) `shouldSatisfy` (< toInteger (cfgUsablePages cfg - reservePages))
  it "carries three cells' private work through every step over scattered records, sixteen pinned versions and as many held boundary changes as it may begin over, its beginning, its widest step and its switch each under a RAM bound forced to its own charge and refused one byte below it" $ do
    (run, entries) ← threeStacks
    -- records far from the cells deepen the trees, and the free pages hold old leaves whose owners must be proven gone
    let preload h ks = commitDelta h Plan.Ordinary (deltaFor (hStore h) False False 1 [(runKey x y 10, Just (runRec 20)) | (x, y) ← ks]) >>= \case
          (h', Committed _) → Right h'
          (_, other) → Left ("preload: " <> show other)
        chunks xs = case splitAt 40 xs of ([], _) → []; (now, later) → now : chunks later
    loaded ← must (foldM preload (runH run) (chunks [(x, y) | x ← [500 .. 519], y ← [0 .. 99]]))
    noTail ← must (noTailWithOldLeaves TreeRuns 20 loaded)
    (pinned, _) ← must (withPins (\i → (runKey (toInteger (500 + 3 * i)) (toInteger (7 * i)) 10, runRec 30)) 16 noTail)
    let heldOf = rHeld . storeRoots . hStore
        env = runEnv run
    h ← must (pressed (\n → n <= functionHeldCap && n + 4 > functionHeldCap) pinned)
    here ← must (stagingWork (runEnv run) h entries) >>= either (fail . show) pure
    let plannedOf what = \case
          Planned p → pure p
          other → fail (what <> " was not planned: " <> take 300 (show other))
        charged what plan = do
          p ← must (plan standardBounds) >>= plannedOf what
          let need = ramTotal (mRam (plMeasure p))
          (what, either Left (Right . isPlan) (plan standardBounds {bdRamBytes = need})) `shouldBe` (what, Right True)
          (what, plan standardBounds {bdRamBytes = need - 1}) `shouldBe` (what, Right (Refused (Capacity (TxnRamExceeded need (need - 1)))))
          pure p
        isPlan = \case Planned _ → True; _ → False
        takeAll x acc = must (taking env standardBounds x) >>= \case
          Planned p | effTerrain (plEffects p) → pure (x, acc)
          planned → plannedOf "take" planned >>= \p → must (commitPlan x p) >>= \x' → takeAll x' ((x, plMeasure p) : acc)
    p0 ← charged "begin" (\b → beginning b h here)
    begun ← must (commitPlan h p0)
    (complete, ms) ← takeAll begun []
    p1 ← charged "switch" (\b → taking env b complete)
    switched ← must (committing complete (Right (Planned p1)))
    ended ← must (committing complete ((\(p, _, _) → p) <$> fillWith complete (planAbandon (hStore complete))))
    forM_ [("switched", switched), ("ended", ended)] $ \(what, x) → do
      clean ← must (reclaimAll x) >>= \(x', _) → x' <$ must (checkH x')
      (what ∷ String, either (const 0) length (storeRecords clean) > 2000) `shouldBe` (what, True)
    -- the widest step again through smaller windows: it goes on from checkpoints that carry the facts it has proven, to the same roots, until
    -- what it must hold at once does not fit, which is the typed refusal
    let (wide, widest) = maximumBy (comparing (mWindowPages . snd)) ms
        within n = standardBounds {bdWindowPages = n, bdWindowBytes = n * windowPageBytes}
        through' n = (\(p, _, _, cps) → (p, cps)) <$> fillCounting wide (storeWindow (hStore wide)) (stepOf env (within n) wide)
        beginThrough n = (\(p, _, _, cps) → (p, cps)) <$> fillCounting h (storeWindow (hStore h)) (\win → case planFunctionWith (within n) env (hStore h) win entries of PlacedBy p → p; _ → NoWork)
        -- between a window that does not hold the step and one that does
        narrowed run' no yes
          | yes - no <= 1 = pure (no, yes)
          | otherwise = let n = (no + yes) `div` 2 in must (run' n) >>= \case
              (Planned _, _) → narrowed run' no n
              _ → narrowed run' n yes
    p ← charged "take" (\b → taking env b wide)
    -- a beginning whose window fills while it stages hands on what it read, and plans the same work
    (_, leastBegin) ← narrowed beginThrough 0 (mWindowPages (plMeasure p0))
    (begins, cpsBegin) ← must (beginThrough leastBegin)
    pBegin ← plannedOf "the beginning through the smallest window" begins
    printLine ("THREE CELLS begin window: least " <> show leastBegin <> " of " <> show (mWindowPages (plMeasure p0)) <> " pages, " <> show cpsBegin <> " checkpoints")
    (plNext pBegin == plNext p0, cpsBegin > 0) `shouldBe` (True, True)
    -- the switch stages the request again, and hands on what it read the same way
    let switchThrough n = (\(p', _, _, cps) → (p', cps)) <$> fillCounting complete (storeWindow (hStore complete)) (stepOf env (within n) complete)
    (_, leastSwitch) ← narrowed switchThrough 0 (mWindowPages (plMeasure p1))
    (switches, cpsSwitch) ← must (switchThrough leastSwitch)
    pSwitch ← plannedOf "the switch through the smallest window" switches
    printLine ("THREE CELLS switch window: least " <> show leastSwitch <> " of " <> show (mWindowPages (plMeasure p1)) <> " pages, " <> show cpsSwitch <> " checkpoints")
    (plNext pSwitch == plNext p1, cpsSwitch > 0) `shouldBe` (True, True)
    (tooFew, least) ← narrowed through' 0 (mWindowPages widest)
    (smallest, cps) ← must (through' least)
    p' ← plannedOf "the smallest window" smallest
    printLine ("THREE CELLS window: least " <> show least <> " of " <> show (mWindowPages widest) <> " pages, " <> show cps <> " checkpoints")
    (plNext p' == plNext p, cps > 0) `shouldBe` (True, True)
    (past, _) ← must (through' tooFew)
    past `shouldSatisfy` (\case Refused (Capacity (WindowExceeded _ _)) → True; Refused (Capacity (WindowBytesExceeded _ _)) → True; _ → False)
    let most f = maximum (map (f . snd) ms)
        ofSwitch = plMeasure p1
        chargeOf = mRam ofSwitch
    printLine ("THREE CELLS switch: window " <> show (mWindowPages ofSwitch) <> " pages, facts " <> show (mFactBytes ofSwitch) <> " B, by component " <> show [f chargeOf | f ← [Plan.ramIoBuffers, Plan.ramDecodedCopies, Plan.ramKeys, Plan.ramScratch, Plan.ramPagePins, Plan.ramRootControl, Plan.ramContinuation]])
    printLine ("THREE CELLS real: heights " <> show [heightOf h t | t ← [TreeRuns, TreeLinks, TreeTodo, TreeFree]] <> ", held " <> show (heldOf h) <> ", begin " <> show (mPagesWritten (plMeasure p0), ramTotal (mRam (plMeasure p0))) <> ", most of a take " <> show (most mPagesWritten, most (ramTotal . mRam), most mWindowPages) <> ", switch " <> show (mPagesWritten (plMeasure p1), ramTotal (mRam (plMeasure p1))))
    (mPagesWritten (plMeasure p0) <= bookkeepingReserve, most mPagesWritten <= 18 + bookkeepingReserve, mPagesWritten (plMeasure p1)) `shouldBe` (True, True, 0)
  it "refuses with the typed disk-allowance and retirement-backlog results, each leaving the committed root, the pending work and a pinned reader's answers as they were" $ do
    let first run = let changes = overlayOfRef (runRef run) in [entry yardGround changes (tile 15 2 3) (stoneCorner 7), entry yardGround changes (tile 16 2 4) stone]
        -- a second pair, of two changed cells again, in another place
        second run = let changes = overlayOfRef (runRef run) in [entry yardGround changes (tile 3 3 4) stone, entry yardGround changes (tile 4 3 4) stone]
        column = either (error . show) id (mkColumn 16 2)
        refusedWith expected run entries = do
          -- the reader is pinned in the store the planner plans against, and every answer is read through that one token
          (tok, store) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
          let pinned = (runH run) {hStore = store}
              answer = through pinned tok (\win → readerFloorRun store tok win column 4)
              state = (storeVersion store, storeHeader store)
          answer `shouldSatisfy` (\r → case r of Right (Just (4, 5, RunValue (BodyExact _) _)) → True; _ → False)
          outcome ← must (placeUnplanned pinned (\win → planReplacementWith standardBounds (runEnv run) store win entries))
          outcome `shouldSatisfy` expected
          -- nothing was claimed and nothing changed: the root, the pending work, and what the reader of the version reads through its token
          (through pinned tok (\win → readerFloorRun store tok win column 4), (storeVersion store, storeHeader store)) `shouldBe` (answer, state)
          pendingObligations (storeHeader store) `shouldSatisfy` (> 0)
        isDiskFull = \case PlacedBy (Refused (Capacity (DiskFull {}))) → True; _ → False
        isBacklog = \case PlacedBy (Refused (Capacity (RetirementBacklog {}))) → True; _ → False
    -- an allowance that holds the supported minimum edit and no more: the first pair fits, the claim of the next does not
    let need = toInteger reservePages + toInteger maxClaimPages + 1
        tight = specOf (64 * 1024 * 1024) (Just (64 * 1024 * 1024 - need * 4096))
        r0 = newGroundRun tight yardGround 64
    run1 ← placed r0 (first r0)
    refusedWith isDiskFull run1 (second run1)
    -- a pinned version that holds retired pages past the bound waits for a release and a reclamation: the version is the same, the answers too
    let roomy = specOf (1024 * 1024 * 1024) Nothing
        q0 = newGroundRun roomy yardGround 64
    (_, pinnedStore) ← must (either (Left . show) Right (acquireReader (hStore (runH q0))))
    q1 ← placed q0 {runH = (runH q0) {hStore = pinnedStore}} (first q0)
    q2 ← placed q1 (second q1)
    storeRetired q2 `shouldSatisfy` (> 0)
    let forged = modifyRoots (\r → r {rRetiredPages = fromIntegral maxRetiredPages, rHw = rHw r + (fromIntegral maxRetiredPages - rRetiredPages r)})
        q3 = q2 {runH = (runH q2) {hStore = forged (hStore (runH q2))}}
        third = let changes = overlayOfRef (runRef q3) in [entry yardGround changes (tile 5 3 4) stone, entry yardGround changes (tile 6 3 4) stone]
    refusedWith isBacklog q3 third
  it "completes the pair, of ordinary cells and of exact corner contents, under a RAM bound forced to its own charge and is refused one byte below it, with the store as it was" $ forM_ [(newGroundRun smallSpec yardGround 64, stoneCorner 7, stone), (openRun yardGround, mixedCorners 3, mixedCorners 9)] $ \(run, below, above) → do
    let source = yardGround
        entries = [entry source emptyChanges (tile 15 2 3) below, entry source emptyChanges (tile 16 2 4) above]
        h = runH run
        env = runEnv run
        plan bounds = placeUnplanned h (\win → planReplacementWith bounds env (hStore h) win entries)
    first ← must (plan standardBounds)
    ceiling' ← case first of
      PlacedBy (Planned p) → pure (ramTotal (mRam (plMeasure p)))
      other → expectationFailure ("not planned: " <> show other) >> fail "not planned"
    must (plan standardBounds {bdRamBytes = ceiling'}) >>= \case
      PlacedBy (Planned _) → pure ()
      other → expectationFailure ("not planned at the ceiling: " <> show other)
    must (plan standardBounds {bdRamBytes = ceiling' - 1}) `shouldReturn` PlacedBy (Refused (Capacity (TxnRamExceeded ceiling' (ceiling' - 1))))

-- | What the pages answer when a record or a boundary between leaves breaks the rules of the history that holds it: an integrity result at the read
-- that meets it, never a cell, a void or the pristine source.
integritySpec ∷ Spec
integritySpec = describe "records that break the rules of their history" $ do
  let overGround = groundIdent yardGround
      col = either (error . show) id (mkColumn 3 3)
      stoneRun hi = RecRunWith hi (RunValue (BodyExact stone) Nothing)
      born n = BornNode (Revision n) (tile 1 2 3)
      commitWith replaced h writes = do
        let hdr = storeHeader (hStore h)
            Authority a (Revision c) k (Revision st) = hAuthority hdr
            next = hdr {hAuthority = Authority a (Revision (c + 1)) k (Revision (st + 1)), hReplaced = replaced}
            delta = Delta (hAuthority hdr) next True False 1 writes
        must (commitDelta h Plan.Ordinary delta >>= \case (h', Committed _) → Right h'; (_, other) → Left ("not committed: " <> show other))
      readTree h f = do
        (tok, s) ← must (either (Left . show) Right (acquireReader (hStore h)))
        let h' = h {hStore = s}
        pure (through h' tok (f s tok))
      -- refused as a contradiction of the records, never as a fault of a page the records do not name
      refusedRead r = either (isInfixOf "RecordsContradict") (const False) r
      -- the planner writes no record its reads would refuse: a test puts one in place by forging the header it holds after a valid commit
      forgedHeader f h = h {hStore = modifyRoots (\r → r {rHeader = f (rHeader r)}) (hStore h)}
  it "applies the header's rule to touching air runs of one leaf: joined by every ordinary edit, two voids after a replacement" $ do
    let airs = [(KeyRun col 0, Just (RecRun 1)), (KeyRun col 1, Just (RecRun 2))]
    -- before any replacement the two are one run left unjoined, however the read reaches the second
    h ← commitWith False (newH smallSpec overGround) airs
    readTree h (\s tok w → readerFloorRun s tok w col 1) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerLookup s tok w (KeyRun col 1)) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col 1)) 1) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col 1)) 4) >>= (`shouldSatisfy` refusedRead)
    -- after one, they name two voids, which is valid
    h2 ← commitWith True (newH smallSpec overGround) airs
    readTree h2 (\s tok w → readerFloorRun s tok w col 1) >>= (`shouldSatisfy` either (const False) (const True))
    readTree h2 (\s tok w → readerLookup s tok w (KeyRun col 1)) >>= (`shouldBe` Right (Just (RecRun 2)))
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col 1)) 1) >>= (`shouldSatisfy` either (const False) (const True))
  it "reads no replacement-only record before the header records a replacement" $ do
    -- the run is committed after a replacement, and the header the test holds then says there was none
    h ← forgedHeader (\hdr → hdr {hReplaced = False}) <$> commitWith True (newH smallSpec overGround) [(KeyRun col 5, Just (stoneRun 6))]
    readTree h (\s tok w → readerFloorRun s tok w col 5) >>= (`shouldSatisfy` refusedRead)
    h2 ← commitWith True (newH smallSpec overGround) [(KeyRun col 5, Just (stoneRun 6))]
    readTree h2 (\s tok w → readerFloorRun s tok w col 5) >>= (`shouldSatisfy` either (const False) (const True))
  it "reads no void born after the version that holds it: in a run's origin, a link's key or a child's value" $ do
    -- the second version holds content revision 2, and the header the test holds then says 1: a void born at 2 is born later than it
    let future = born 2
        past = born 1
        withBorn v = RecRunWith 6 (RunValue (BodyExact stone) (Just v))
        atFirst hdr = let Authority a _ k st = hAuthority hdr in hdr {hAuthority = Authority a (Revision 1) k st}
    forM_ [(KeyRun col 5, Just (withBorn future)), (KeyLink future, Just (RecRoot (Root 1 True))), (KeyLink (RunNode col 0), Just (RecChild future))] $ \(k, r) → do
      h1 ← commitWith True (newH smallSpec overGround) []
      h ← forgedHeader atFirst <$> commitWith True h1 [(k, r)]
      readTree h (\s tok w → readerRange s tok w (treeOfKeyFor k) (Plan.RangeFrom k) 4) >>= (`shouldSatisfy` refusedRead)
      readTree h (\s tok w → readerLookup s tok w k) >>= (`shouldSatisfy` refusedRead)
    -- a void born in the version's own revision or before it is read
    forM_ [(KeyRun col 5, Just (withBorn past)), (KeyLink past, Just (RecRoot (Root 1 True)))] $ \(k, r) → do
      h ← commitWith True (newH smallSpec overGround) [(k, r)]
      readTree h (\s tok w → readerLookup s tok w k) >>= (`shouldSatisfy` either (const False) (const True))
  it "follows a child to a stored root only: a child whose parent has no record is an integrity result at the read, not an unknown void" $ do
    let env = groundEnv (limitsWith 64) yardGround
        parent = born 1
        child = RunNode col 0
    -- the parent is born in the version's own revision, so the node is allowed, and it has no root record
    h ← commitWith True (newH smallSpec overGround) [(KeyLink child, Just (RecChild parent))]
    knowledgeThrough h (\prov → queryNodeClass env prov child) `shouldSatisfy` either (isInfixOf "MalformedRecord") (const False)
    -- a node with no record at all is the implicit root of its own class, and a stored root is found: a known one, since every record of
    -- a hidden class names the next of its ring
    knowledgeThrough h (\prov → queryNodeClass env prov (RunNode col 9)) `shouldBe` Right (RunNode col 9)
    h2 ← commitWith True h [(KeyLink parent, Just (RecRoot (Root 2 True)))]
    knowledgeThrough h2 (\prov → queryNodeClass env prov child) `shouldBe` Right parent
  it "refuses runs that overlap, or are one run left unjoined, across a boundary between two leaves, at the floor read and the range read that meet them" $ do
    -- two hundred plain runs in one column fill two leaves; the last run of the first leaf then reaches past the first run of the second
    let runLo i = 10 * i ∷ Integer
        fillers = [(KeyRun col (fromInteger (runLo i)), Just (RecRun (fromInteger (runLo i) + 5))) | i ← [0 .. 199]]
        chunks xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunks later
    h1 ← foldM (commitWith True) (newH smallSpec (openIdent yardGround)) (chunks fillers)
    root ← maybe (fail "no runs tree") (\(PageNo p) → pure p) (committedRoot (hStore h1) TreeRuns)
    page ← maybe (fail "no root page") pure (diskRead (hDisk h1) (PageNo root)) >>= \bs → must (parsePage 1 (siSource (hIdent h1)) bs)
    sepLo ← case rpBody page of
      RefInner ((_, _, _) : (k, _, _) : _) → case decodeKey TreeRuns k of
        Just (KeyRun _ lo) → pure lo
        _ → fail "the separator is not a run key"
      _ → fail "the runs tree has no second leaf"
    -- a sound tree reads sound: the floor read at the start of the second leaf and the range across the boundary
    readTree h1 (\s tok w → readerFloorRun s tok w col sepLo) >>= (`shouldSatisfy` either (const False) (const True))
    readTree h1 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col (sepLo - 1))) 4) >>= (`shouldSatisfy` either (const False) (const True))
    -- the run before the boundary is rewritten to reach past the first runs after it: the floor read of a LATER run of the second leaf, whose
    -- immediate neighbour is sound, and the range from it, still meet the overlap at the boundary
    h2 ← commitWith True h1 [(KeyRun col (sepLo - 10), Just (stoneRun (sepLo + 100)))]
    -- from the left: the overlapping run itself, the last of the first leaf, is refused by every read that would hand it on
    readTree h2 (\s tok w → readerFloorRun s tok w col (sepLo - 10)) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerLookup s tok w (KeyRun col (sepLo - 10))) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col (sepLo - 10))) 1) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col (sepLo - 30))) 3) >>= (`shouldSatisfy` refusedRead)
    forM_ [sepLo + 1, sepLo + 25] $ \z → do
      readTree h2 (\s tok w → readerFloorRun s tok w col z) >>= (`shouldSatisfy` refusedRead)
      readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col z)) 4) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col sepLo)) 4) >>= (`shouldSatisfy` refusedRead)
    -- two touching runs of exact corner contents on either side of the boundary: a difference in one fill keeps them two, each read whole, and
    -- the same contents are one run left unjoined
    let filled n = RunValue (BodyExact (mixedCorners n)) Nothing
        across n = commitWith True h1 [(KeyRun col (sepLo - 10), Just (RecRunWith sepLo (filled 3))), (KeyRun col sepLo, Just (RecRunWith (sepLo + 5) (filled n)))]
        floorAt h z = readTree h (\s tok w → readerFloorRun s tok w col z)
    apart ← across 4
    floorAt apart (sepLo - 1) >>= (`shouldBe` Right (Just (sepLo - 10, sepLo, filled 3)))
    floorAt apart sepLo >>= (`shouldBe` Right (Just (sepLo, sepLo + 5, filled 4)))
    unjoined ← across 3
    floorAt unjoined (sepLo - 1) >>= (`shouldSatisfy` refusedRead)
    floorAt unjoined sepLo >>= (`shouldSatisfy` refusedRead)
  where
    treeOfKeyFor = \case KeyRun _ _ → TreeRuns; KeyLink _ → TreeLinks; KeyTodo _ → TreeTodo; KeyArea _ → error "no tree holds an area"; KeyProcessed _ → error "no tree holds a processed chunk"; KeyWanted _ → error "no tree holds a want"
