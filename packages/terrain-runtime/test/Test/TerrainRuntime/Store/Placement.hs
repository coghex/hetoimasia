-- | Certified replacements through the page-resident store: a pair of observed cells replaced by their exact final cells in one
-- transaction, each step planned by the production planner against pages read back from the disk and compared with the pure model's
-- reference ('Retained') that applies the very candidate the model produced.
--
-- After every committed step the store's records, read back from its pages, and its header equal the reference's, origins included.
-- The cells the stored runs give with the immutable source are compared with the pure overlay ('replaceCells', 'removeCell',
-- 'narrowCell') that the model's own run values are checked against, tile by tile over a window that holds the region boundary.
module Test.TerrainRuntime.Store.Placement (spec) where

import Control.Monad (foldM, forM_)
import Data.List (isInfixOf)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, CornerFill (..), mkColumn, mkCornerCell, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), ChangeRun (..), Changes, ReplaceOutcome (..), changesFromRuns, emptyChanges, narrowedCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Runtime.Backed.Gather (startGather)
import Hetoimasia.Terrain.Runtime.Backed.Query (startQuery)
import Hetoimasia.Terrain.Runtime.Backed.Regional (startBuild)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo (..), TreeId (..), StoreIdentity (..), maxLevel, maxTxnPages, probeBytes, worstUpdatePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Bounds (..), CapacityWhy (..), Measure (..), PlanRefusal (..), Plan (..), Planned (..), ramTotal, standardBounds)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Roots (..), bookkeepingReserve, cfgUsablePages, maxClaimPages, maxEditReads, maxEditWrites, maxRetiredPages, maxWindowBytes, reservePages, txnRamLimit, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, readFactOverheadBytes, recordFactBytes, windowInsert, windowSize)
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import qualified Data.Set as Set
import Test.Hspec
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
