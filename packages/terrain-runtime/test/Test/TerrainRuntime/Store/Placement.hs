-- | Certified replacements through the page-resident store: a pair of observed cells replaced by their exact final cells in one
-- transaction, each step planned by the production planner against pages read back from the disk and compared with the pure model's
-- reference ('Retained') that applies the very candidate the model produced.
--
-- After every committed step the store's records, read back from its pages, and its header equal the reference's, origins included.
-- The cells the stored runs give with the immutable source are compared with the pure overlay ('replaceCells', 'removeCell',
-- 'narrowCell') that the model's own run values are checked against, tile by tile over a window that holds the region boundary.
module Test.TerrainRuntime.Store.Placement (spec) where

import Control.Monad (foldM, forM_)
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeLimits (..), Changes, ReplaceOutcome (..), changesFromRuns, emptyChanges, narrowedCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (maxLevel, maxTxnPages, probeBytes, worstUpdatePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Bounds (..), CapacityWhy (..), Measure (..), PlanRefusal (..), Plan (..), Planned (..), ramTotal, standardBounds)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (bookkeepingReserve, cfgUsablePages, maxEditReads, maxEditWrites, maxWindowBytes, txnRamLimit, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, windowInsert)
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask, mkShapeId)
import Hetoimasia.Terrain.Source (Source, defaultSourceLimits, mkSource)
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

sourceOf ∷ Scene → Source
sourceOf scene = either (error . show) id (mkSource defaultSourceLimits (sceneSpec scene))

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, slab ∷ Cell
stone = Solid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkShapeId 0))
slab = Solid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkShapeId 0))

mask ∷ Int → CornerMask
mask n = either (error . show) id (mkCornerMask n)

stoneCorner ∷ Int → Cell
stoneCorner n = case stone of
  Solid m _ → CornerSolid m (mask n)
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
  boundsSpec

pairSpec ∷ Spec
pairSpec = describe "certified replacements through the page-resident store" $ do
  let yardRun = newRun smallSpec yard 64
      yardSource = sourceOf yard
      pile = tile 16 2 4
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
    -- one removal that reopens the filled cell, then one narrowing in a column that holds an exact run
    run2 ← must (removeCell run1 pile)
    changes2 ← must (storeChanges run2)
    cellAt yardSource changes2 pile `shouldBe` Air
    run3 ← must (narrowCell run2 (tile 16 2 3) (mask 12))
    changes3 ← must (storeChanges run3)
    Just narrowed ← pure (narrowedCell (cellAt yardSource changes2 (tile 16 2 3)) (mask 12))
    cellAt yardSource changes3 (tile 16 2 3) `shouldBe` narrowed
    -- the pending discovery drains to the model's own knowledge
    (run4, _) ← must (drain run3)
    must (compareKnowledge run4 [pile, support, tile 15 2 4, tile 16 2 5])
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

-- | The bounds of the joint edit, derived from the one figure every explicit edit counts from, and the ceilings they must rest under.
boundsSpec ∷ Spec
boundsSpec = describe "the joint edit's bounds, counted from the one explicit-edit figure" $ do
  let w = maxEditWrites
      pagesWritten = (17 * w + 69)
      windowNeed = (30 * w + 65) * windowPageBytes + pagesWritten * probeBytes
  it "is eight writes and 198 read facts for every explicit edit, the certified pair's 196 inside them, and 205 pages and a 1,360,320 B window" $ do
    (worstPlaceWrites, worstPlaceReads) `shouldBe` (8, 196)
    (maxEditWrites, maxEditReads) `shouldBe` (8, 198)
    (worstPlaceWrites <= maxEditWrites, worstPlaceReads <= maxEditReads) `shouldBe` (True, True)
    -- one definition of a tree update's pages: the formula's 17 pages a write is its two levels and a root, counted at the tallest tree
    (pagesWritten, w * worstUpdatePages (maxLevel + 1) + 1 + bookkeepingReserve) `shouldBe` (205, 205)
    minimumRemovalPages `shouldBe` pagesWritten
    (windowNeed, pagesWritten <= maxTxnPages) `shouldBe` (1360320, True)
  it "rests under the approved ceilings: the pages, the window bytes and the RAM stay at the values they have and each is the smallest 64 KiB step that holds its account" $ do
    -- the delivered values, none raised
    (maxTxnPages, maxWindowBytes, txnRamLimit) `shouldBe` (256, 1376256, 4194304)
    (maxTxnPages <= 256, maxWindowBytes <= 1638400, txnRamLimit <= 4784128) `shouldBe` (True, True, True)
    -- the window holds the account, and the step below it fails
    (windowNeed <= maxWindowBytes, maxWindowBytes - 64 * 1024 < windowNeed) `shouldBe` (True, True)
    -- the RAM of the minimum explicit edit, the certificate's buffers among its scratch, holds, and the step below it fails
    (minimumRemovalRam <= txnRamLimit, txnRamLimit - 64 * 1024 < minimumRemovalRam) `shouldBe` (True, True)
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
    must (plan standardBounds {bdRamBytes = ceiling' - 1}) `shouldReturn` PlacedBy (Refused (Capacity (TxnRamExceeded ceiling')))
