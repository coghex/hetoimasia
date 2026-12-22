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
import Data.List (isInfixOf, maximumBy, sortOn)
import Data.Ord (comparing)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, CornerFill (..), mkColumn, mkCornerCell, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), ChangeRun (..), Changes, ReplaceOutcome (..), changesFromRuns, emptyChanges, narrowedCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Runtime.Backed.Gather (startGather)
import Hetoimasia.Terrain.Runtime.Backed.Query (startQuery)
import Hetoimasia.Terrain.Runtime.Backed.Regional (startBuild)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo (..), storeCells, TreeId (..), StoreIdentity (..), maxLevel, maxTxnPages, minNodeBytes, pagePayloadBytes, probeBytes, worstUpdatePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Page (..), Body (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Bounds (..), CapacityWhy (..), Measure (..), PlanRefusal (..), Plan (..), Planned (..), ramTotal, standardBounds)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Pins (..), Private (..), Roots (..), bookkeepingReserve, functionHeldCap, maxMemoBytes, maxPendingEntries, mkStoreConfig, cfgUsablePages, maxClaimPages, maxEditReads, maxEditWrites, maxRetiredPages, maxWindowBytes, reservePages, txnRamLimit, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, memoBaseBytes, memoBoundBytes, memoListCellBytes, readFactOverheadBytes, recordFactBytes, windowInsert, windowSize)
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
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
stagedWork run entries = case stageReplacement env base (retainedProvider (runRef run)) (allowanceOf (envLimits env)) entries of
  Right (PlaceStaged cand) → do
    work ← maybe (fail "the staged records have no private form") pure (functionWork (hIdent (runH run)) base (candidateNext cand) entries (candidateWrites cand))
    applied ← must (either (Left . show) Right (applyCandidate cand (runRef run)))
    pure (work, applied)
  other → fail ("not staged: " <> show other)
  where
    env = runEnv run
    base = retainedHeader (runRef run)

-- | A plan of the private work, made through a window filled from the disk.
beginning, taking ∷ Bounds → H → FunctionWork → Either String Planned
beginning bounds h work = (\(p, _, _) → p) <$> fillWith h (planFunctionBegin bounds (hCfg h) (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)) work)
taking bounds h _ = (\(p, _, _) → p) <$> fillWith h (planFunctionTake bounds (hCfg h) (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)))

-- | The switch to the candidate the work has made.
switching ∷ Bounds → H → FunctionWork → Either String Planned
switching bounds h work = case rPrivate (storeRoots (hStore h)) of
  Building _ next _ | Just hdr ← functionHeader (pinHeader next) work →
    (\(p, _, _) → p) <$> fillWith h (Plan.planSwitch bounds (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)) next (functionGrown (functionControl work)) hdr)
  _ → Left "no build is live"

committing ∷ H → Either String Planned → Either String H
committing h plan = plan >>= \case
  Planned p → commitPlan h p >>= \h' → h' <$ checkH h'
  other → Left ("not planned: " <> take 300 (show other))

-- | Every store of the work, from the one that has begun to the one whose work is complete.
stepsOf ∷ H → FunctionWork → Either String [H]
stepsOf h work = taking standardBounds h work >>= \case
  NoWork → Right [h]
  planned → committing h (Right planned) >>= \h' → (h :) <$> stepsOf h' work

-- | A work with other outputs, its count and checksum made theirs.
checksummed ∷ StoreIdentity → FunctionWork → [FunctionOutput] → FunctionWork
checksummed ident work outputs = work {functionTakes = outputs, functionControl = (functionControl work) {functionOutputs = length outputs, functionChecksum = digest}}
  where
    digest = functionDigest (maybe [] id (traverse (encodeFunctionOutput (storeCells ident)) outputs))

-- | The entries of a work as the format writes them, whether or not its parts agree.
entriesOfWork ∷ StoreIdentity → FunctionWork → [(ByteString, ByteString)]
entriesOfWork ident work = maybe (error "no form") id ((<>) <$> encodeFunctionControl (siPalette ident) (functionControl work) <*> traverse (encodeFunctionOutput (storeCells ident)) (functionTakes work))

functionSpec ∷ Spec
functionSpec = describe "certified replacements through the page-resident store: the private work of three cells over function ground, which nothing plans yet" $ do
  let liveOf h = case rPrivate (storeRoots (hStore h)) of Building {} → True; _ → False
      contradiction = Refused (Integrity (Plan.RecordsContradict TreeWork))
      reclaimed h = must (reclaimAll h) >>= \(h', _) → h' <$ must (checkH h')
  it "begins, takes the widest work an output at a time and switches to the reference's records and header, the committed version and a reader of it unchanged before and after" $ do
    (run, entries) ← threeStacks
    (work, applied) ← stagedWork run entries
    -- the widest there is: three runs and an obligation at every cell, and a mark in each of three regions
    (length [() | OutputRecord _ _ ← functionTakes work], length [() | OutputMark _ ← functionTakes work]) `shouldBe` (placeWritesOf 3, 3)
    -- the same request in another order is the same work
    (again, _) ← stagedWork run (reverse entries)
    again `shouldBe` work
    held0 ← must (storeRecords (runH run))
    marksBefore ← must (marksH (runH run))
    (tok, store) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    let h0 = (runH run) {hStore = store}
        old h = through h tok (\win → readerFloorRun (hStore h) tok win (either (error . show) id (mkColumn 15 15)) 5)
    begun ← must (committing h0 (beginning standardBounds h0 work))
    steps ← must (stepsOf begun work)
    forM_ steps $ \h → do
      must (compareRecords held0 h)
      (storeHeader (hStore h)) `shouldBe` (storeHeader store) {hAuthority = hAuthority (storeHeader (hStore h))}
      must (marksH h) >>= (`shouldBe` marksBefore)
    let complete = last steps
    old complete `shouldBe` old h0
    switched ← must (committing complete (switching standardBounds complete work))
    must (compareRecords (retainedRecords applied) switched)
    let ours = storeHeader (hStore switched)
        Authority a c k _ = hAuthority (retainedHeader applied)
        Authority _ _ _ st = hAuthority ours
    -- the store revision counts the private steps too
    ours `shouldBe` (retainedHeader applied) {hAuthority = Authority a c k st}
    old switched `shouldBe` old h0
    kept ← reclaimed switched
    old kept `shouldBe` old h0
    let released = kept {hStore = snd (releaseReader tok (hStore kept))}
    clean ← reclaimed released
    rPrivate (storeRoots (hStore clean)) `shouldBe` NoBuild
    must (compareRecords (retainedRecords applied) clean)
  it "ends after any step without its candidate, and gives back every page it made" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    held0 ← must (storeRecords (runH run))
    -- the same store with no build in it, cleaned the same way
    plain ← reclaimed (runH run)
    begun ← must (committing (runH run) (beginning standardBounds (runH run) work))
    steps ← must (stepsOf begun work)
    forM_ (take 1 steps <> [steps !! (length steps `div` 2), last steps]) $ \h → do
      ended ← must (committing h ((\(p, _, _) → p) <$> fillWith h (planAbandon (hStore h))))
      clean ← reclaimed ended
      (rPrivate (storeRoots (hStore clean)), rLivePages (storeRoots (hStore clean))) `shouldBe` (NoBuild, rLivePages (storeRoots (hStore plain)))
      must (compareRecords held0 clean)
  it "makes no work of records, a header or a request that do not agree, down to one fill, or in a store whose cells hold no exact corner contents" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    let base = retainedHeader (runRef run)
        next = maybe (error "no header") id (functionHeader base work)
        ident = hIdent (runH run)
        writes = [(k, r) | OutputRecord k r ← functionTakes work]
        oneFill = [if replaceFinal e == mixedCorners 3 then e {replaceFinal = mixedCorners 4} else e | e ← entries]
        made i asked ws = functionWork i base next asked ws
        swapped = \case a : b : rest → b : a : rest; short → short
        repeated = \case a : _ : rest → a : a : rest; short → short
        -- outputs changed, with the checksum of what they are and the count they have
        retaken f = checksummed ident work (f (functionTakes work))
    made ident entries writes `shouldBe` Just work
    [ what
      | (what, w) ←
          [ ("one fill apart" ∷ String, made ident oneFill writes)
          , ("two cells", made ident (take 2 entries) writes)
          , ("a request without end", made ident (cycle entries) writes)
          , ("records without end", made ident entries (cycle writes))
          , ("one cell twice", made ident (take 2 entries <> take 1 entries) writes)
          , ("one run twice, in place of another", made ident entries (repeated writes))
          , ("a cell's own run left out", made ident entries [w | w@(k, _) ← writes, k /= KeyRun (either (error . show) id (mkColumn 15 15)) 5])
          , ("a run far from every cell that changes", made ident entries [if k == KeyRun (either (error . show) id (mkColumn 15 15)) 4 then (KeyRun (either (error . show) id (mkColumn 15 15)) 40, Nothing) else w | w@(k, _) ← writes])
          , ("two runs that overlap", made ident entries [(k, case r of Just (RecRunWith 5 v) → Just (RecRunWith 6 v); _ → r) | (k, r) ← writes])
          , ("two runs that touch and say the same", made ident entries [(k, case r of Just (RecRunWith 6 v) | rvBody v /= BodySource → Just (RecRunWith 6 (RunValue (BodyExact slab) Nothing)); _ → r) | (k, r) ← writes])
          , ("a void of this change named in another cell", made ident entries [(k, case r of Just (RecRunWith hi v@RunValue {rvOrigin = Just (BornNode at _)}) → Just (RecRunWith hi v {rvOrigin = Just (BornNode at (tile 15 15 4))}); _ → r) | (k, r) ← writes])
          , ("a link, which no replacement writes", made ident entries [case k of KeyRun _ 6 → (KeyLink (BornNode (Revision 1) (tile 15 15 4)), Just (RecRoot (Root 1 True))); _ → w | w@(k, _) ← writes])
          , ("more bytes than its records have", functionWork ident base next {hBytes = hBytes next + 100000} entries writes)
          , ("fewer than they could leave", functionWork ident base {hBytes = 100000} next {hBytes = 1} entries writes)
          , ("an obligation short", made ident entries [w | w@(k, _) ← writes, k /= KeyTodo (hTail base)])
          , ("a store that takes no exact corner contents", made ident {siExactCorners = RefuseExactCorners} entries writes)
          , ("another header", functionWork ident base next {hTail = hTail next + 1} entries writes)
          ]
      , w /= Nothing
      ]
      `shouldBe` []
    -- a finished work one fill apart is refused where it would be begun, as every other that does not agree is
    let c = functionControl work
        begin w = beginning standardBounds (runH run) w
    begin work {functionControl = c {functionRequest = [if replaceFinal e == mixedCorners 3 then e {replaceFinal = mixedCorners 4} else e | e ← functionRequest c]}} `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    begin work {functionControl = c {functionStage = WritingOutput 0}} `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    begin work {functionTakes = drop 1 (functionTakes work)} `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    -- outputs the tree would hold in another order, or once for twice: it would begin what no step can read
    retaken id `shouldBe` work
    begin (retaken swapped) `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    begin (retaken repeated) `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    begin work {functionTakes = cycle (functionTakes work)} `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
  it "makes work of every kind of answer staging gives, and carries each to the reference's records" $ do
    let over = foldM (\r (t, final) → placed r [entry yardGround (overlayOfRef (runRef r)) t final]) (openRun yardGround)
    (stacks, _) ← threeStacks
    flat ← over []
    -- a stack with a gap in it, and a hole in the ground below another column
    gapped ← over [(tile 15 15 4, slab), (tile 15 15 5, slab), (tile 15 15 7, slab), (tile 3 3 3, Air), (tile 3 3 2, Air)]
    (known, _) ← must (drain gapped)
    forM_
      [ ("a whole stack gone", stacks, [(tile 15 15 4, Air), (tile 15 15 5, Air), (tile 15 15 6, Air)])
      , ("three in a column, one as it was", stacks, [(tile 15 15 4, stone), (tile 15 15 5, slab), (tile 15 15 6, mixedCorners 3)])
      , ("a run made longer, one cut below and one above", stacks, [(tile 15 15 7, slab), (tile 16 15 4, Air), (tile 15 16 6, stoneCorner 7)])
      , ("a shaft in the ground", flat, [(tile 3 3 1, Air), (tile 3 3 2, Air), (tile 3 3 3, Air)])
      , ("the ground's own cells shaped", flat, [(tile 3 3 3, stoneCorner 7), (tile 4 3 3, mixedCorners 5), (tile 3 3 4, slab)])
      , ("apart in one column", flat, [(tile 3 3 0, Air), (tile 3 3 3, Air), (tile 3 3 9, slab)])
      , ("a gap filled and a hole given back to the ground", gapped, [(tile 15 15 6, slab), (tile 3 3 2, stone), (tile 3 3 3, stone)])
      , ("the same where the voids are known", known, [(tile 15 15 6, slab), (tile 3 3 2, stone), (tile 3 3 3, stone)])
      , ("a known void cut and widened", known, [(tile 3 3 2, mixedCorners 2), (tile 3 3 1, Air), (tile 4 3 3, Air)])
      ]
      $ \(what, run, asked) → do
        let changes = overlayOfRef (runRef run)
            entries = [entry yardGround changes t final | (t, final) ← asked]
        printLine ("THREE CELLS answer: " <> what)
        (work, applied) ← stagedWork run entries
        -- the header of the run's own store, whose maintenance advances its revision past the reference's
        let here = work {functionControl = (functionControl work) {functionBase = hAuthority (storeHeader (hStore (runH run)))}}
        begun ← must (committing (runH run) (beginning standardBounds (runH run) here))
        complete ← last <$> must (stepsOf begun here)
        switched ← must (committing complete (switching standardBounds complete here))
        must (compareRecords (retainedRecords applied) switched)
  it "holds the runs and the records of a work to what the cells it changes can write, where it is made, where it begins and where it is read" $ do
    (run, entries) ← threeStacks
    -- one cell changes its material and not its shape: three runs, no obligation and one mark, with room in the format for eleven outputs more
    let one = [if replaceFinal e == mixedCorners 3 then e {replaceFinal = stone} else e {replaceFinal = replaceObserved e} | e ← entries]
        h = runH run
        ident = hIdent h
        base = retainedHeader (runRef run)
    (work, _) ← stagedWork run one
    let writes = [(k, r) | OutputRecord k r ← functionTakes work]
        next = maybe (error "no header") id (functionHeader base work)
        col = either (error . show) id (mkColumn 15 15)
        more n = [(KeyRun col (100 + i), Nothing) | i ← [0 .. n - 1]]
        widened n = checksummed ident work (sortOn functionOutputKey (functionTakes work <> map (uncurry OutputRecord) (more n)))
    (length writes, length [() | (KeyRun _ _, _) ← writes]) `shouldBe` (3, 3)
    functionWork ident base next one writes `shouldBe` Just work
    begun ← must (committing h (beginning standardBounds h work))
    root ← maybe (fail "no work tree") pure (rWork (storeRoots (hStore begun)))
    forM_ [1, 9, 11] $ \n → do
      (n, functionWork ident base next one (writes <> more n)) `shouldBe` (n, Nothing)
      (n, beginning standardBounds h (widened n)) `shouldBe` (n, Right (Refused (Invalid Plan.UnsupportedRecordKind)))
      forged ← must (forgePage begun root (Page TreeWork 0 root (Leaf (entriesOfWork ident (widened n)))))
      (n, taking standardBounds forged work) `shouldBe` (n, Right contradiction)
  it "gives the last obligation sequence there is and none past it, where the work is made, where it begins and where it is read" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    let base = retainedHeader (runRef run)
        h = runH run
        ident = hIdent h
        next = maybe (error "no header") id (functionHeader base work)
        -- the same work over a history that has given all sequences but so many
        left n hdr = hdr {hTail = maxBound - n}
        rekeyed n = checksummed ident work [case o of OutputRecord (KeyTodo s) r → OutputRecord (KeyTodo (maxBound - n + (s - hTail base))) r; _ → o | o ← functionTakes work]
        madeWith n = functionWork ident (left n base) next {hTail = maxBound - n + 3} entries [(k, r) | OutputRecord k r ← functionTakes (rekeyed n)]
        over n = h {hStore = modifyRoots (\r → r {rHeader = left n (rHeader r)}) (hStore h)}
    madeWith 3 `shouldBe` Just (rekeyed 3)
    madeWith 2 `shouldBe` Nothing
    beginning standardBounds (over 2) (rekeyed 2) `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
    begun ← must (committing (over 3) (beginning standardBounds (over 3) (rekeyed 3)))
    taking standardBounds begun work `shouldSatisfy` (\case Right (Planned _) → True; _ → False)
    root ← maybe (fail "no work tree") pure (rWork (storeRoots (hStore begun)))
    forged ← must (forgePage begun root (Page TreeWork 0 root (Leaf (entriesOfWork ident (rekeyed 2)))))
    let pinned = forged {hStore = modifyRoots (\r → case rPrivate r of Building asked p t → r {rPrivate = Building asked p {pinHeader = left 2 (pinHeader p)} t}; _ → r) (hStore forged)}
    taking standardBounds pinned work `shouldBe` Right contradiction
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
    let current = work {functionControl = (functionControl work) {functionBase = hAuthority (storeHeader (hStore begun))}}
    beginning standardBounds begun current `shouldBe` Right (Refused (Capacity BuildActive))
    -- a work no page could hold is that before it is stale
    beginning standardBounds begun work {functionTakes = [OutputRecord (KeyArea (tile 0 0 0)) Nothing]} `shouldBe` Right (Refused (Invalid Plan.UnsupportedRecordKind))
  it "refuses stored work that contradicts the roots, the base or itself, and waits for a page of it that is not there" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    h ← must (committing (runH run) (beginning standardBounds (runH run) work))
    root ← maybe (fail "no work tree") pure (rWork (storeRoots (hStore h)))
    let c = functionControl work
        ident = hIdent h
        stored = entriesOfWork ident
        forged es = must (forgePage h root (Page TreeWork 0 root (Leaf es)))
        digested w = checksummed ident w (functionTakes w)
        oneFill body = if body == BodyExact (mixedCorners 3) then BodyExact (mixedCorners 4) else body
        refilled w = w {functionTakes = [case o of OutputRecord k (Just (RecRunWith hi v)) → OutputRecord k (Just (RecRunWith hi v {rvBody = oneFill (rvBody v)})); _ → o | o ← functionTakes w]}
        asking w = w {functionControl = (functionControl w) {functionRequest = [if replaceFinal e == mixedCorners 3 then e {replaceFinal = mixedCorners 4} else e | e ← functionRequest (functionControl w)]}}
        plain = stored work
    refilled work `shouldNotBe` work
    -- as it was written, it is taken
    forged plain >>= \x → taking standardBounds x work `shouldSatisfy` (\case Right (Planned _) → True; _ → False)
    forM_
      [ ("a request one fill from the roots' copy", stored (asking work))
      , ("an output one fill from the request", stored (refilled work))
      , ("the same, its checksum made to agree", stored (digested (refilled work)))
      , ("both, which agree with each other and not with the roots", stored (digested (refilled (asking work))))
      , ("another base", stored work {functionControl = c {functionBase = (functionBase c) {authContent = Revision 77}}})
      , ("an output short", take (length plain - 1) plain)
      , ("a fragment short", drop 1 plain)
      , ("the last fragment short", take 2 plain <> drop 3 plain)
      , ("no control record", drop 3 plain)
      , ("a clear past the runs", stored work {functionControl = c {functionStage = ClearingRun 14}})
      ]
      $ \(what, es) → forged es >>= \x → (what, taking standardBounds x work) `shouldBe` (what ∷ String, Right contradiction)
    -- a page of it that is not held is asked for
    planFunctionTake standardBounds (hCfg h) ident (storeRoots (hStore h)) [] (storeWindow (hStore h)) `shouldBe` Plan.Pending root
    -- the recipe's steps refuse function ground before they read a record of it
    let recipe w = case planBuildStep (runEnv run) (hStore h) w of BuildBy p → p; other → error (show other)
    (\(p, _, _) → p) <$> fillWith h recipe `shouldBe` Right (Refused (Integrity (Plan.DiscoveryCorrupt RecipeOnly)))
    liveOf h `shouldBe` True
  it "refuses a step the disk has no room for with its candidate as it was, and the work can still be ended" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    begun ← must (committing (runH run) (beginning standardBounds (runH run) work))
    -- the used space reaches the reserve: every page past it is the maintenance's
    let full = begun {hStore = modifyRoots (\r → let more = cfgUsablePages (hCfg begun) - reservePages - rHw r in r {rHw = rHw r + more, rRetiredPages = rRetiredPages r, rLivePages = rLivePages r + more}) (hStore begun)}
    taking standardBounds full work `shouldSatisfy` (\case Right (Refused (Capacity (DiskFull {}))) → True; _ → False)
    ended ← must ((\(p, _, _) → p) <$> fillWith full (planAbandon (hStore full)))
    ended `shouldSatisfy` (\case Planned _ → True; _ → False)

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
          , ("switch", unit 0 0 60)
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
    -- the changes of the boundaries the records of three cells make, beside the most held when the work begins
    functionHeldCap + 14 * records `shouldSatisfy` (<= maxPendingEntries)
    -- the smallest arena holds the work beside its reserve: every page made until the switch, the work tree and a step's own claim
    cfg ← either (fail . show) pure (mkStoreConfig smallSpec)
    toInteger (steps * made + workPages + made + bookkeepingReserve) `shouldSatisfy` (< toInteger (cfgUsablePages cfg - reservePages))
  it "carries three cells' private work through every step over scattered records, sixteen pinned versions and as many held boundary changes as it may begin over, its beginning, its widest step and its switch each under a RAM bound forced to its own charge and refused one byte below it" $ do
    (run, entries) ← threeStacks
    (work, _) ← stagedWork run entries
    -- records far from the cells deepen the trees, and the free pages hold old leaves whose owners must be proven gone
    let preload h ks = commitDelta h Plan.Ordinary (deltaFor (hStore h) False False 1 [(runKey x y 10, Just (runRec 20)) | (x, y) ← ks]) >>= \case
          (h', Committed _) → Right h'
          (_, other) → Left ("preload: " <> show other)
        chunks xs = case splitAt 40 xs of ([], _) → []; (now, later) → now : chunks later
    loaded ← must (foldM preload (runH run) (chunks [(x, y) | x ← [500 .. 519], y ← [0 .. 99]]))
    noTail ← must (noTailWithOldLeaves TreeRuns 20 loaded)
    (pinned, _) ← must (withPins (\i → (runKey (toInteger (500 + 3 * i)) (toInteger (7 * i)) 10, runRec 30)) 16 noTail)
    let heldOf = rHeld . storeRoots . hStore
        pressed h i
          | i > (40 ∷ Integer) = Left "the held changes never came near the most the work begins over"
          | heldOf h <= functionHeldCap, heldOf h + 4 > functionHeldCap = Right h
          | otherwise = commitDelta h Plan.Ordinary (deltaFor (hStore h) True False 1 [(runKey (900 + i) (300 + i) (1000 + 7 * i), Just (runRec (1003 + 7 * i)))]) >>= \case
              (h', Committed _) → pressed h' (i + 1)
              (_, other) → Left ("held: " <> show other)
    h ← must (pressed pinned 0)
    -- the work is the same over a later version: only its base says which
    let base = storeHeader (hStore h)
        here = work {functionControl = (functionControl work) {functionBase = hAuthority base}}
        plannedOf what = \case
          Planned p → pure p
          other → fail (what <> " was not planned: " <> take 300 (show other))
        charged what plan = do
          p ← must (plan standardBounds) >>= plannedOf what
          let need = ramTotal (mRam (plMeasure p))
          (what, either Left (Right . isPlan) (plan standardBounds {bdRamBytes = need})) `shouldBe` (what, Right True)
          (what, plan standardBounds {bdRamBytes = need - 1}) `shouldBe` (what, Right (Refused (Capacity (TxnRamExceeded need (need - 1)))))
          pure p
        isPlan = \case Planned _ → True; _ → False
        takeAll x acc = must (taking standardBounds x here) >>= \case
          NoWork → pure (x, acc)
          planned → plannedOf "take" planned >>= \p → must (commitPlan x p) >>= \x' → takeAll x' ((x, plMeasure p) : acc)
    p0 ← charged "begin" (\b → beginning b h here)
    begun ← must (commitPlan h p0)
    (complete, ms) ← takeAll begun []
    p1 ← charged "switch" (\b → switching b complete here)
    switched ← must (committing complete (Right (Planned p1)))
    ended ← must (committing complete ((\(p, _, _) → p) <$> fillWith complete (planAbandon (hStore complete))))
    forM_ [("switched", switched), ("ended", ended)] $ \(what, x) → do
      clean ← must (reclaimAll x) >>= \(x', _) → x' <$ must (checkH x')
      (what ∷ String, either (const 0) length (storeRecords clean) > 2000) `shouldBe` (what, True)
    -- the widest step again through smaller windows: it goes on from checkpoints that carry the facts it has proven, to the same roots, until
    -- what it must hold at once does not fit, which is the typed refusal
    let (wide, widest) = maximumBy (comparing (mWindowPages . snd)) ms
        through' n = (\(p, _, _, cps) → (p, cps)) <$> fillCounting wide (storeWindow (hStore wide)) (planFunctionTake standardBounds {bdWindowPages = n, bdWindowBytes = n * windowPageBytes} (hCfg wide) (hIdent wide) (storeRoots (hStore wide)) (pinnedRoots (hStore wide)))
        -- between a window that does not hold the step and one that does
        narrowed no yes
          | yes - no <= 1 = pure (no, yes)
          | otherwise = let n = (no + yes) `div` 2 in must (through' n) >>= \case
              (Planned _, _) → narrowed no n
              _ → narrowed n yes
    p ← charged "take" (\b → taking b wide here)
    (tooFew, least) ← narrowed 0 (mWindowPages widest)
    (smallest, cps) ← must (through' least)
    p' ← plannedOf "the smallest window" smallest
    printLine ("THREE CELLS window: least " <> show least <> " of " <> show (mWindowPages widest) <> " pages, " <> show cps <> " checkpoints")
    (plNext p' == plNext p, cps > 0) `shouldBe` (True, True)
    (past, _) ← must (through' tooFew)
    past `shouldSatisfy` (\case Refused (Capacity (WindowExceeded _ _)) → True; Refused (Capacity (WindowBytesExceeded _ _)) → True; _ → False)
    let most f = maximum (map (f . snd) ms)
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
