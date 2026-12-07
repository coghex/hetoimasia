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
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), ChangeRun (..), Changes, ReplaceOutcome (..), changesFromRuns, emptyChanges, narrowedCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), TreeId (..), StoreIdentity (..), maxLevel, maxTxnPages, probeBytes, worstUpdatePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Bounds (..), CapacityWhy (..), Measure (..), PlanRefusal (..), Plan (..), Planned (..), ramTotal, standardBounds)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Roots (..), bookkeepingReserve, cfgUsablePages, maxClaimPages, maxEditReads, maxEditWrites, maxRetiredPages, maxWindowBytes, reservePages, txnRamLimit, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, readFactOverheadBytes, recordFactBytes, windowInsert)
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Source (Source, defaultSourceLimits, mkSource)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Delta (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (RefBody (..), RefPage (..), diskRead, parsePage)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

sourceOf ∷ Scene → Source
sourceOf scene = either (error . show) id (mkSource defaultSourceLimits (sceneSpec scene))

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

-- | An entry observing the cell the pure overlay holds at the tile.
entry ∷ Source → Changes → TileCoord → Cell → CellReplacement
entry source changes t = CellReplacement t (cellAt source changes t)

-- | The runs of the store's committed records, as the overlay a reader builds from them.
storeChanges ∷ Run → Either String Changes
storeChanges run = do
  rs ← allRecords (runH run)
  runs ← sequence [(\z → (c, z, kept)) <$> either (Left . show) Right (mkZRange (toInteger lo) (toInteger hi)) | (KeyRun c lo, r) ← rs, Just (hi, v) ← [recordRun r], Just kept ← [runRetained v]]
  either (Left . show) Right (changesFromRuns (ChangeLimits maxBound) runs)

-- | The cell every tile of a window holds, from the source and an overlay.
cellsIn ∷ Source → Changes → [TileCoord] → [Cell]
cellsIn source changes = map (cellAt source changes)

-- | A window over the region boundary at x 15 and 16, around the levels the specs edit.
window ∷ [TileCoord]
window = [tile x y z | x ← [14 .. 17], y ← [1 .. 3], z ← [2 .. 9]]

-- | The pure overlay of a request, by 'replaceCells'.
oracle ∷ Source → Changes → [CellReplacement] → Changes
oracle source changes entries = case replaceCells (ChangeLimits maxBound) source entries changes of
  Right outcome → replaceResult outcome
  Left failure → error ("the pure overlay did not replace: " <> show failure)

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
  let yardRun = newRun smallSpec yard 64
      yardSource = sourceOf yard
      pile = tile 16 2 4
      columnAt' x y = either (error . show) id (mkColumn x y)
      exactRunsAt ref c = [r | (c', r, _) ← retainedExactRuns ref, c' == c]
      support = tile 15 2 3
      request changes = [entry yardSource changes support (stoneCorner 7), entry yardSource changes pile stone]
  it "stores a pile that reaches one full cell across a region boundary, and the stored cells equal the pure overlay's" $ do
    run ← placed yardRun (request emptyChanges)
    changes ← must (storeChanges run)
    changes `shouldBe` oracle yardSource emptyChanges (request emptyChanges)
    cellsIn yardSource changes window `shouldBe` cellsIn yardSource (oracle yardSource emptyChanges (request emptyChanges)) window
    cellAt yardSource changes pile `shouldBe` stone
    cellAt yardSource changes support `shouldBe` stoneCorner 7
  it "reloads the same cells, origins, knowledge and pending work after eviction, and replays one more ordinary edit of each kind" $ do
    run1 ← placed yardRun (request emptyChanges)
    pendingAfterPair ← pure (pendingObligations (retainedHeader (runRef run1)))
    pendingAfterPair `shouldSatisfy` (> 0)
    -- eviction: every read below starts from an empty window over the disk
    must (compareRecords (retainedRecords (runRef run1)) (runH run1))
    must (checkH (runH run1))
    -- one narrowing of a source cell in a column that holds the pile's exact run
    changes1 ← must (storeChanges run1)
    cellAt yardSource changes1 pile `shouldBe` stone
    exactRunsAt (runRef run1) (columnAt' 16 2) `shouldSatisfy` (not . null)
    run2 ← must (narrowCell run1 (tile 16 2 3) (mask 12))
    must (compareRecords (retainedRecords (runRef run2)) (runH run2))
    must (checkH (runH run2))
    changes2 ← must (storeChanges run2)
    Just narrowed ← pure (narrowedCell (cellAt yardSource changes1 (tile 16 2 3)) (mask 12))
    cellAt yardSource changes2 (tile 16 2 3) `shouldBe` narrowed
    cellAt yardSource changes2 pile `shouldBe` stone
    -- then the removal that reopens the filled cell
    run3 ← must (removeCell run2 pile)
    must (compareRecords (retainedRecords (runRef run3)) (runH run3))
    must (checkH (runH run3))
    changes3 ← must (storeChanges run3)
    cellAt yardSource changes3 pile `shouldBe` Air
    cellAt yardSource changes3 (tile 16 2 3) `shouldBe` narrowed
    -- the pending discovery drains to the model's own knowledge
    (run4, _) ← must (drain run3)
    must (compareKnowledge run4 [pile, support, tile 15 2 4, tile 16 2 5, tile 16 2 3])
  it "commits a staged pair across a region's side through the public planEdit, and each region's count is the one cell the pair puts there" $ do
    let env = runEnv yardRun
        stagedFor entries = stageReplacement env (retainedHeader (runRef yardRun)) (retainedProvider (runRef yardRun)) (allowanceOf (envLimits env)) entries
    cand ← case stagedFor (request emptyChanges) of
      Right (PlaceStaged c) → pure c
      other → expectationFailure ("the pair was not staged: " <> show other) >> fail "not staged"
    (planned, _, _) ← must (fillWith (runH yardRun) (\w → planEdit (hStore (runH yardRun)) w cand))
    plan ← case planned of
      Planned p → pure p
      other → expectationFailure ("the pair was not planned: " <> take 200 (show other)) >> fail "not planned"
    h' ← must (commitPlan (runH yardRun) plan >>= foldHeld)
    must (checkH h')
    (tok, s1) ← must (either (Left . show) Right (acquireReader (hStore h')))
    -- the support is in x = 15, the pile in x = 16: one cell in each of two regions, and none beside them
    must (mapM (regionCountAt h' {hStore = s1} tok) [RegionCoord 0 0 0, RegionCoord 1 0 0, RegionCoord 2 0 0]) `shouldReturn` [Just 1, Just 1, Nothing]
  it "leaves no count for a solid placed in the source's air and narrowed away to air again" $ do
    run1 ← placed yardRun [entry yardSource emptyChanges (tile 3 3 4) stone]
    (tok1, s1) ← must (either (Left . show) Right (acquireReader (hStore (runH run1))))
    must (regionCountAt (runH run1) {hStore = s1} tok1 (RegionCoord 0 0 0)) `shouldReturn` Just 1
    run2 ← must (narrowCell run1 (tile 3 3 4) (either (error . show) id (mkCornerMask 0)))
    changes ← must (storeChanges run2)
    cellAt yardSource changes (tile 3 3 4) `shouldBe` Air
    must (checkH (runH run2))
    (tok2, s2) ← must (either (Left . show) Right (acquireReader (hStore (runH run2))))
    must (regionCountAt (runH run2) {hStore = s2} tok2 (RegionCoord 0 0 0)) `shouldReturn` Nothing
  it "stores alternating exact payloads at every level of a column, one placement after another" $ do
    let levels = [4 .. 9]
        cellAtLevel z = if even z then stone else slab
        step run z = do
          changes ← must (storeChanges run)
          placed run [entry yardSource changes (tile 16 2 z) (cellAtLevel z)]
    run ← foldM step yardRun levels
    changes ← must (storeChanges run)
    forM_ levels $ \z → cellAt yardSource changes (tile 16 2 z) `shouldBe` cellAtLevel z
    -- one run for every level that differs from its neighbour: nothing coalesced that carries another cell
    length [() | (KeyRun c _, r) ← either (const []) id (allRecords (runH run)), c == columnOf 16 2, Just _ ← [recordRun r]] `shouldSatisfy` (>= 6)
  it "keeps two adjacent partial fills of one known void as two runs, and reloads them" $ do
    -- each retains the void it fills, so each covers one level: the model keeps them apart and so must the pages, with pending discovery
    run1 ← placed yardRun [entry yardSource emptyChanges (tile 3 3 4) (stoneCorner 7)]
    changes1 ← must (storeChanges run1)
    run2 ← placed run1 [entry yardSource changes1 (tile 3 3 5) (stoneCorner 7)]
    changes2 ← must (storeChanges run2)
    cellsIn yardSource changes2 [tile 3 3 4, tile 3 3 5] `shouldBe` [stoneCorner 7, stoneCorner 7]
    pendingObligations (retainedHeader (runRef run2)) `shouldSatisfy` (> 0)
    must (compareRecords (retainedRecords (runRef run2)) (runH run2))
    must (checkH (runH run2))
    (run3, _) ← must (drain run2)
    must (compareKnowledge run3 [tile 3 3 4, tile 3 3 5, tile 3 3 6])
  it "refuses the same exchange at the sole doorway with both cells, the root and the pending work as they were" $ do
    let roomsScene = rooms [3]
        roomsSource = sourceOf roomsScene
        roomsRun = newRun smallSpec roomsScene 64
        open = tile 2 6 1
        door = tile 5 3 2
        refused = [entry roomsSource emptyChanges open (stoneCorner 7), entry roomsSource emptyChanges door stone]
    -- pending work first: a removal whose faces are not inspected yet
    run1 ← must (removeCell roomsRun (tile 3 3 1))
    versionBefore ← pure (storeVersion (hStore (runH run1)))
    headerBefore ← pure (storeHeader (hStore (runH run1)))
    must (placeCells run1 refused) >>= \case
      MaySealed → pure ()
      other → expectationFailure ("not refused as may seal: " <> show other)
    -- the store is exactly as it was, and so is the pending work: draining it gives the reference's answer
    storeVersion (hStore (runH run1)) `shouldBe` versionBefore
    storeHeader (hStore (runH run1)) `shouldBe` headerBefore
    pendingObligations headerBefore `shouldSatisfy` (> 0)
    (drained, _) ← must (drain run1)
    must (compareKnowledge drained [door, open, tile 3 3 1])
    -- both cells still read as observed
    changes ← must (storeChanges run1)
    cellAt roomsSource changes door `shouldBe` cellAt roomsSource emptyChanges door
    cellAt roomsSource changes open `shouldBe` cellAt roomsSource emptyChanges open
    -- and the source edit alone, which adds only void, passes
    placed run1 [entry roomsSource changes open (stoneCorner 7)] >>= \r → storeVersion (hStore (runH r)) `shouldSatisfy` (> versionBefore)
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
  it "is ten writes and 199 read facts, every explicit edit and its region records inside them, and 240 pages and a 1,635,136 B window" $ do
    (worstPlaceWrites, worstPlaceReads) `shouldBe` (8, 196)
    (maxEditWrites, maxEditReads) `shouldBe` (10, 199)
    -- each explicit edit writes the count of each region it changes beside its own records, one for a removal and a narrowing and two for a replacement
    -- (a pair across a region's side), and reads each first
    (worstEditWrites + 1, worstNarrowWrites + 1, worstPlaceWrites + 2) `shouldBe` (8, 9, 10)
    (worstEditReads + 1, worstNarrowReads + 1, worstPlaceReads + 2) `shouldBe` (198, 199, 198)
    (maximum [worstEditWrites + 1, worstNarrowWrites + 1, worstPlaceWrites + 2] <= maxEditWrites, maximum [worstEditReads + 1, worstNarrowReads + 1, worstPlaceReads + 2] == maxEditReads) `shouldBe` (True, True)
    (worstEditWrites <= maxEditWrites, worstNarrowWrites <= maxEditWrites) `shouldBe` (True, True)
    (worstPlaceWrites <= maxEditWrites, worstPlaceReads <= maxEditReads) `shouldBe` (True, True)
    -- one definition of a tree update's pages: the formula's 17 pages a write is its two levels and a root, counted at the tallest tree
    (pagesWritten, w * worstUpdatePages (maxLevel + 1) + 2 + bookkeepingReserve) `shouldBe` (240, 240)
    minimumRemovalPages `shouldBe` pagesWritten
    (windowNeed, pagesWritten <= maxTxnPages) `shouldBe` (1635136, True)
  it "charges the reads it keeps at no less than the largest mix of them an edit can make" $ do
    -- an answer's packed bytes: a floor leaves the run's record and the answer itself, and a link, an area and a successor leave one
    let packed question answer = question + answer + readFactOverheadBytes
        chain = (worstNarrowReads - 3) `div` 3
        floors = packed 24 64 + packed 24 (8 + 64)
        link = packed 52 53
        area = packed 26 (2 + 25 + 57)
        successor = packed (2 + 52) (2 + 52 + 53)
        placement = placeCellReads * floors + 2 * chain * link + 2 * area + 12 * packed 24 64
        narrowing = 3 * floors + 3 * chain * link
    (recordFactBytes, maximum [link, area, successor, packed 24 64]) `shouldBe` (successor, successor)
    (max placement narrowing <= maxEditReads * recordFactBytes) `shouldBe` True
  it "rests under the approved ceilings: the pages, the window bytes and the RAM stay at the values they have and each is the smallest 64 KiB step that holds its account" $ do
    (maxTxnPages, maxWindowBytes, txnRamLimit) `shouldBe` (256, 1638400, 4784128)
    -- the window holds the account, and the step below it fails
    (windowNeed <= maxWindowBytes, maxWindowBytes - 64 * 1024 < windowNeed) `shouldBe` (True, True)
    -- the RAM of the minimum explicit edit, the certificate's buffers among its scratch, holds, and the step below it fails
    (minimumRemovalRam <= txnRamLimit, txnRamLimit - 64 * 1024 < minimumRemovalRam) `shouldBe` (True, True)
  it "refuses with the typed disk-allowance and retirement-backlog results, each leaving the committed root, the pending work and a pinned reader's answers as they were" $ do
    let first run = let changes = overlayOfRef (runRef run) in [entry (sourceOf yard) changes (tile 15 2 3) (stoneCorner 7), entry (sourceOf yard) changes (tile 16 2 4) stone]
        -- a second pair, of two changed cells again, in another place
        second run = let changes = overlayOfRef (runRef run) in [entry (sourceOf yard) changes (tile 3 3 4) stone, entry (sourceOf yard) changes (tile 4 3 4) stone]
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
        r0 = newRun tight yard 64
    run1 ← placed r0 (first r0)
    refusedWith isDiskFull run1 (second run1)
    -- a pinned version that holds retired pages past the bound waits for a release and a reclamation: the version is the same, the answers too
    let roomy = specOf (1024 * 1024 * 1024) Nothing
        q0 = newRun roomy yard 64
    (_, pinnedStore) ← must (either (Left . show) Right (acquireReader (hStore (runH q0))))
    q1 ← placed q0 {runH = (runH q0) {hStore = pinnedStore}} (first q0)
    q2 ← placed q1 (second q1)
    storeRetired q2 `shouldSatisfy` (> 0)
    let forged = modifyRoots (\r → r {rRetiredPages = fromIntegral maxRetiredPages, rHw = rHw r + (fromIntegral maxRetiredPages - rRetiredPages r)})
        q3 = q2 {runH = (runH q2) {hStore = forged (hStore (runH q2))}}
        third = let changes = overlayOfRef (runRef q3) in [entry (sourceOf yard) changes (tile 5 3 4) stone, entry (sourceOf yard) changes (tile 6 3 4) stone]
    refusedWith isBacklog q3 third
  it "completes the pair under a RAM bound forced to its own charge and is refused one byte below it, with the store as it was" $ do
    let run = newRun smallSpec yard 64
        source = sourceOf yard
        entries = [entry source emptyChanges (tile 15 2 3) (stoneCorner 7), entry source emptyChanges (tile 16 2 4) stone]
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
  let ident = identFor yard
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
  it "applies the header's rule to touching air runs of one leaf: joined by every ordinary edit, two voids after a replacement" $ do
    let airs = [(KeyRun col 0, Just (RecRun 1)), (KeyRun col 1, Just (RecRun 2))]
    -- before any replacement the two are one run left unjoined, however the read reaches the second
    h ← commitWith False (newH smallSpec ident) airs
    readTree h (\s tok w → readerFloorRun s tok w col 1) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerLookup s tok w (KeyRun col 1)) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col 1)) 1) >>= (`shouldSatisfy` refusedRead)
    readTree h (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col 1)) 4) >>= (`shouldSatisfy` refusedRead)
    -- after one, they name two voids, which is valid
    h2 ← commitWith True (newH smallSpec ident) airs
    readTree h2 (\s tok w → readerFloorRun s tok w col 1) >>= (`shouldSatisfy` either (const False) (const True))
    readTree h2 (\s tok w → readerLookup s tok w (KeyRun col 1)) >>= (`shouldBe` Right (Just (RecRun 2)))
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col 1)) 1) >>= (`shouldSatisfy` either (const False) (const True))
  it "reads no replacement-only record before the header records a replacement" $ do
    h ← commitWith False (newH smallSpec ident) [(KeyRun col 5, Just (stoneRun 6))]
    readTree h (\s tok w → readerFloorRun s tok w col 5) >>= (`shouldSatisfy` refusedRead)
    h2 ← commitWith True (newH smallSpec ident) [(KeyRun col 5, Just (stoneRun 6))]
    readTree h2 (\s tok w → readerFloorRun s tok w col 5) >>= (`shouldSatisfy` either (const False) (const True))
  it "reads no void born after the version that holds it: in a run's origin, a link's key or a child's value" $ do
    -- the first version holds content revision 1: a void born at 2 is born later than it
    let future = born 2
        past = born 1
        withBorn v = RecRunWith 6 (RunValue (BodyExact stone) (Just v))
    forM_ [(KeyRun col 5, Just (withBorn future)), (KeyLink future, Just (RecRoot (Root 1 True))), (KeyLink (RunNode col 0), Just (RecChild future))] $ \(k, r) → do
      h ← commitWith True (newH smallSpec ident) [(k, r)]
      readTree h (\s tok w → readerRange s tok w (treeOfKeyFor k) (Plan.RangeFrom k) 4) >>= (`shouldSatisfy` refusedRead)
      readTree h (\s tok w → readerLookup s tok w k) >>= (`shouldSatisfy` refusedRead)
    -- a void born in the version's own revision or before it is read
    forM_ [(KeyRun col 5, Just (withBorn past)), (KeyLink past, Just (RecRoot (Root 1 True)))] $ \(k, r) → do
      h ← commitWith True (newH smallSpec ident) [(k, r)]
      readTree h (\s tok w → readerLookup s tok w k) >>= (`shouldSatisfy` either (const False) (const True))
  it "follows a child to a stored root only: a child whose parent has no record is an integrity result at the read, not an unknown void" $ do
    let env = envFor (limitsWith 64) yard
        parent = born 1
        child = RunNode col 0
    -- the parent is born in the version's own revision, so the node is allowed, and it has no root record
    h ← commitWith True (newH smallSpec ident) [(KeyLink child, Just (RecChild parent))]
    knowledgeThrough h (\prov → queryNodeClass env prov child) `shouldSatisfy` either (isInfixOf "MalformedRecord") (const False)
    -- a node with no record at all is the implicit root of its own class, and a stored root is found
    knowledgeThrough h (\prov → queryNodeClass env prov (RunNode col 9)) `shouldBe` Right (RunNode col 9)
    h2 ← commitWith True h [(KeyLink parent, Just (RecRoot (Root 2 False)))]
    knowledgeThrough h2 (\prov → queryNodeClass env prov child) `shouldBe` Right parent
  it "refuses runs that overlap across a boundary between two leaves, at the floor read and the range read that meet them" $ do
    -- two hundred plain runs in one column, four to a region, fill two leaves; the last run of the first leaf then reaches past the first run
    -- of the second, inside the one region they share
    let runLo i = 32 * (i `div` 4) + 8 * (i `mod` 4) ∷ Integer
        fillers = [(KeyRun col (fromInteger (runLo i)), Just (RecRun (fromInteger (runLo i) + 5))) | i ← [0 .. 199]]
        chunks xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunks later
    h1 ← foldM (commitWith True) (newH smallSpec ident) (chunks fillers)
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
    -- the run prior the boundary is rewritten to reach past the first runs after it: the floor read of a LATER run of the second leaf, whose
    -- immediate neighbour is sound, and the range from it, still meet the overlap at the boundary
    let prior = sepLo - 8
        regionEnd = 32 * (prior `div` 32 + 1)
    if sepLo `mod` 32 /= 0 && sepLo + 8 < regionEnd then pure () else fail ("the leaves meet where a region starts or ends: " <> show sepLo)
    h2 ← commitWith True h1 [(KeyRun col prior, Just (stoneRun regionEnd))]
    -- from the left: the overlapping run itself, the last of the first leaf, is refused by every read that would hand it on
    readTree h2 (\s tok w → readerFloorRun s tok w col prior) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerLookup s tok w (KeyRun col prior)) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col prior)) 1) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col (sepLo - 30))) 3) >>= (`shouldSatisfy` refusedRead)
    forM_ [sepLo + 1, sepLo + 9] $ \z → do
      readTree h2 (\s tok w → readerFloorRun s tok w col z) >>= (`shouldSatisfy` refusedRead)
      readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col z)) 4) >>= (`shouldSatisfy` refusedRead)
    readTree h2 (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFrom (KeyRun col sepLo)) 4) >>= (`shouldSatisfy` refusedRead)
  it "reads runs that touch where a region starts across a boundary between two leaves as the sound tree they are" $ do
    -- one run for each region of a column, each touching the next: two hundred of them fill two leaves, and they touch at every leaf boundary
    let region i = RecRun (32 * (i + 1))
        fillers = [(KeyRun col (fromInteger (32 * i)), Just (region (fromInteger i))) | i ← [0 .. 199 ∷ Integer]]
        chunks xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunks later
    h ← foldM (commitWith True) (newH smallSpec ident) (chunks fillers)
    root ← maybe (fail "no runs tree") (\(PageNo p) → pure p) (committedRoot (hStore h) TreeRuns)
    page ← maybe (fail "no root page") pure (diskRead (hDisk h) (PageNo root)) >>= \bs → must (parsePage 1 (siSource (hIdent h)) bs)
    sepLo ← case rpBody page of
      RefInner ((_, _, _) : (k, _, _) : _) → case decodeKey TreeRuns k of
        Just (KeyRun _ lo) → pure lo
        _ → fail "the separator is not a run key"
      _ → fail "the runs tree has no second leaf"
    sepLo `mod` 32 `shouldBe` 0
    forM_ [sepLo - 1, sepLo, sepLo + 31] $ \z → readTree h (\s tok w → readerFloorRun s tok w col z) >>= (`shouldSatisfy` either (const False) (const True))
    readTree h (\s tok w → readerRange s tok w TreeRuns (Plan.RangeFloor (KeyRun col (sepLo - 1))) 4) >>= (`shouldSatisfy` either (const False) (const True))
    readTree h (\s tok w → readerLookup s tok w (KeyRun col sepLo)) >>= (`shouldSatisfy` either (const False) (const True))
  where
    treeOfKeyFor = \case KeyRun _ _ → TreeRuns; KeyLink _ → TreeLinks; KeyTodo _ → TreeTodo; KeyArea _ → error "no tree holds an area"
