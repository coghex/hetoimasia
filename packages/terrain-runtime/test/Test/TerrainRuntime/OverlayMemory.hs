-- | What a reader's overlay really holds: the packed form against the fixed cost of its runs and columns, and each
-- reader's answer at its own boundary against what admission reserves for it.
--
-- A value held to its own cost is walked on the heap ("Test.TerrainRuntime.Heap"): its own bytes, exact.
-- No example takes a live-heap reading: a live reading is a process-wide figure with no margin against unrelated heap activity.
module Test.TerrainRuntime.OverlayMemory (spec) where

import Control.Concurrent.STM (atomically, readTMVar)
import Control.Exception (evaluate)
import Control.Monad (foldM, forM, forM_)
import Control.Monad.ST (stToIO)
import qualified Data.ByteString.Short as SBS
import Data.Int (Int64)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import GHC.Conc (getAllocationCounter)
import Hetoimasia.Terrain.Cell (Cell (..), Column, CornerContents, CornerFill (..), MaterialId, cellOccupant, mkColumn, mkCornerCell, mkMaterialId, mkZRange, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, composeTile, mkLocalCoord, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (Below (..), GeneratedSource, GeneratorSpec (..), GroundFailure, HeldGround, heldGround, holding, noChunks, withGenerated)
import Hetoimasia.Terrain.Palette (Palette, PaletteError (ExactCornersNotPacked), emptyPalette, internMaterial)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Resident (patchResidentCell, ResidentError (ResidentHoldsExact, ResidentPalette), emptyResident, materializeReusing, residentCell, residentSegments)
import Hetoimasia.Terrain.Segment (segmentEnd, segmentStart)
import Hetoimasia.Terrain.Runtime
  ( Answer (..)
  , CellAnswer (cellValue)
  , Settlement (..)
  , columnAnswerRuns
  , defaultConfig
  , inspectBacked
  , inspectEditBankSTM
  , inspectRequestSTM
  )
import Hetoimasia.Terrain.Runtime.Settlement (TakeOutcome (..), arrivalEndpoint, columnWith, takeSTM)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Residency (ArenaId (..), Cost (..), Revision (..), commandRecordBytes, coverageBox, coverageUnion, exactRemovalStagingBytes, exactReserveCost, removalStagingBytes)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.LoadJob (chargeEdit, checkPieces, columnsSegmentStats, realPieces, runGeneratedJob)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, columnRunsGathered, columnRunsGatheredDescending)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Admission (readerPinnedCacheBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), StoreIdentity (..))
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (fourCorners)
import Test.TerrainRuntime.ExactRegional (commitRecords)
import qualified Test.TerrainRuntime.Fixtures as F
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedEach, walkOf)
import Test.TerrainRuntime.Isolation (assertSequential)
import Test.TerrainRuntime.RevealChain (restIdle)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), newH, smallSpec)
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

material ∷ MaterialId
material = either (error . show) id (mkMaterialId "stone")

-- | The contents of a cell that must be exact.
contentsOf ∷ Cell → CornerContents
contentsOf = \case
  CornerExact contents → contents
  other → error ("not exact contents: " <> show other)

palette ∷ Palette
palette = either (error . show) snd (internMaterial material emptyPalette)

-- | Stone below level 8,192 in every column and air from it, stated by a function. Its lowest and highest stated levels are that one
-- level, so no read of it needs a chunk.
flatStone ∷ GeneratorSpec ()
flatStone =
  GeneratorSpec
    { genMaterialName = const "stone"
    , genBelow = BelowBlock ()
    , genLowest = 8192
    , genHighest = 8192
    , genSkyLevel = const 8192
    , genChunk = \_ _ _ → []
    }

-- | Something made from the function's source, its brand hidden.
overStone ∷ (∀ s. GeneratedSource s → r) → r
overStone = withGenerated flatStone (error . show)

-- | The ground the queries read, held with no chunk.
ground ∷ HeldGround
ground = overStone (`heldGround` noChunks)

-- | A read's answer over the ground, which lacks none of it.
overGround ∷ Either GroundFailure a → IO a
overGround = either (fail . show) pure

column ∷ Int → Int → Column
column x y = either (error . show) id (mkColumn (toInteger x) (toInteger y))

mask ∷ Int → CornerMask
mask n = either (error . show) id (mkCornerMask (fromIntegral n))

-- | The kinds a run can be, by a number.
air, masked, exact ∷ Int → ChangeRun
air _ = Tagged ReplaceAir
masked i = Tagged (ReplaceMask (mask (1 + i `mod` 14)))
exact i = Exact (CornerSolid material (mask (1 + i `mod` 14)))

-- | @n@ runs of one level each, up one column, alternating between two values so that no two join.
alternating ∷ (Int → ChangeRun) → (Int → ChangeRun) → Column → Int → [(Column, Int, ChangeRun)]
alternating a b c n = [(c, z, if even z then a 0 else b 1) | z ← [0 .. n - 1]]

packed ∷ [(Column, Int, ChangeRun)] → IO Changes
packed runs = evaluate (either (error . show) id (packChanges palette [(c, range z (z + 1), run) | (c, z, run) ← runs]))
  where
    range lo hi = either (error . show) id (mkZRange (toInteger lo) (toInteger hi))

body ∷ ChangeRun → D.RunBody
body = \case
  Tagged ReplaceAir → D.BodyAir
  Tagged (ReplaceMask m) → D.BodyMask m
  Exact cell → D.BodyExact cell

-- | Runs as a gather keeps them.
gathered ∷ [(Column, Int, ChangeRun)] → IO PackedRuns
gathered runs =
  evaluate (maybe (error "a run has no packed form") id (packedRunsOf palette [(c, fromIntegral z, fromIntegral z + 1, body run) | (c, z, run) ← runs]))

changesOf ∷ PackedRuns → IO Changes
changesOf = evaluate . either (error . show) id . changesOfGathered

-- | The column a read of the 8,192 levels answers, folded from its gathered runs as the service answers it, with every
-- run of the answer evaluated.
answered ∷ PackedRuns → Column → IO (Either Q.QueryError [Q.Run])
answered kept c = do
  answer ← overGround (Q.columnRunsOf Q.defaultQueryLimits ground c (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered kept))
  _ ← evaluate (either (const 0) length answer)
  pure answer

-- | What construction charges a column read at the default limits through its delivery: the gathered runs of 8,192
-- levels, what their fold holds and 1,024 returned runs.
columnCharge ∷ Double
columnCharge = fromIntegral (8192 * 24 + 48 + gatheredOverheadBytes 8192 1 - gatheredStepBytes + gatheredColumnFoldBytes + 1024 * toInteger Q.returnedRunBytes)

credit ∷ Double
credit = fromIntegral readerPinnedCacheBytes

-- | One shape of overlay: its air runs, other runs and columns, and its runs for an instance.
data Shape = Shape String Int Int Int (Int → [(Column, Int, ChangeRun)])

shapes ∷ [Shape]
shapes =
  [ Shape "one air run" 1 0 1 (\i → [(column i 0, 0, air 0)])
  , Shape "one mask run" 0 1 1 (\i → [(column i 0, 0, masked 0)])
  , Shape "one exact run" 0 1 1 (\i → [(column i 0, 0, exact 0)])
  , Shape "256 columns of one run each" 128 128 256 (\i → [(column (i * 256 + x) 0, 0, if even x then air x else exact x) | x ← [0 .. 255]])
  , Shape "a column of one chunk, 64 runs" 32 32 1 (\i → alternating air masked (column i 0) 64)
  , Shape "a column one run past a chunk, 65 runs" 33 32 1 (\i → alternating air masked (column i 0) 65)
  , Shape "8,192 mask and exact runs" 0 8192 1 (\i → alternating masked exact (column i 0) 8192)
  , Shape "8,192 air and mask runs" 4096 4096 1 (\i → alternating air masked (column i 0) 8192)
  , Shape "256 touching runs of air under two names" 1 0 1 (\i → [(column i 0, z, if even z then air 0 else Exact Air) | z ← [0 .. 255]])
  ]

spec ∷ Spec
spec = describe "what a reader's overlay holds" $ do
  it "takes at most its fixed cost for each run and column and one fixed overhead, whatever its shape" $ do
    -- each value walked on the heap, exact to the byte on every platform: its record and its two arrays with their
    -- headers, the shared palette skipped
    made ← forM shapes $ \(Shape name airs others columns runs) → do
      let cost = airs * changeIntervalBytes + others * replacementRunBytes + columns * changeColumnBytes
      one ← packed (runs 0)
      (name, changeIntervalCount one, changeColumnCount one, changesBytes one) `shouldBe` (name, airs + others, columns, cost)
      pure (name, airs, others, cost, one)
    walked ← retainedEach [walkOf ["Palette"] [] one | (_, _, _, _, one) ← made]
    found ← forM (zip made walked) $ \((name, airs, others, cost, _), retained') → do
      let held = retBytes retained'
      putStrLn (name <> ": " <> show held <> " B held, at most " <> show (cost + packedOverlayBytes))
      pure (name, held, airs * changeIntervalBytes + others * replacementRunBytes, cost + packedOverlayBytes)
    -- every shape that is over its bound, or reads less than its runs alone, named at once
    [shape | shape@(_, held, ofRuns, bound) ← found, held > bound || held < ofRuns] `shouldBe` []

  it "holds a column read that gathers 8,192 runs and answers 1,024, the answer included, within what construction charges" $ do
    -- eight records of one value at a time: the store holds them apart, and the answer joins them
    let gather' i = gathered [(column i 2, z, if even (z `div` 8) then masked 0 else exact 1) | z ← [0 .. 8191]]
        read' i = do
          let c = column i 2
          kept ← gather' i
          answer ← answered kept c
          pure (kept, answer)
    (kept, answer) ← read' 0
    (packedRunCount kept, length <$> answer) `shouldBe` (8192, Right 1024)
    columnCharge `shouldSatisfy` (<= credit)
    -- the answer alone, walked: 96 bytes a run and no more, the material names it shares with the ground and palette skipped
    alone ← retBytes <$> retainedBy ["Text"] [] answer
    alone `shouldSatisfy` (<= 1024 * Q.returnedRunBytes + 1024)
    alone `shouldSatisfy` (>= 1024 * 88)
    -- the largest returned-run limit construction accepts, with an answer of exactly that many runs
    let bound = Q.QueryLimits 2868 8192
        early i = gathered [(column i 4, z, if z < 2867 && even z then masked 0 else exact 1) | z ← [0 .. 8191]]
    widest ← early 0 >>= \runs → overGround (Q.columnRunsOf bound ground (column 0 4) (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered runs))
    length <$> widest `shouldBe` Right 2868
    -- where cells may hold exact corner contents: as many gathered runs in the same bytes, an answer of 1,024 runs whose cells share
    -- nothing, walked at 120 bytes a run, and the most runs construction accepts for them. Each fits the credit beside its runs
    let wide = foldl' (\p name → either (error . show) snd (internMaterial (either (error . show) id (mkMaterialId name)) p)) emptyPalette ["ash", "clay", "slate", "chalk"]
        mixedColumn joined = evaluate (maybe (error "a run has no packed form") id (packedRunsOf wide [(column 0 5, z, z + 1, D.BodyExact (fourCorners (1 + fromIntegral (joined z)))) | z ← [0 .. 8191]]))
        read'' limit runs = overGround (Q.columnRunsOf (Q.QueryLimits limit 8192) ground (column 0 5) (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered runs))
        beside = columnCharge - 1024 * fromIntegral Q.returnedRunBytes
    forM_ [(1024, \z → (z `div` 8) `mod` 2), (2294, \z → if z < 2293 then z `mod` 2 else 1)] $ \(limit, joined) → do
      mixed ← mixedColumn joined
      packedRunCount mixed `shouldBe` 8192
      returned ← read'' limit mixed
      _ ← evaluate (either (const 0) length returned)
      length <$> returned `shouldBe` Right limit
      bytes ← retBytes <$> retainedBy ["Text"] [] returned
      putStrLn ("a column of " <> show limit <> " runs of four materials each: answer " <> show bytes <> " B, beside " <> show beside <> " B of its runs and fold")
      bytes `shouldSatisfy` (<= limit * Q.returnedExactRunBytes + 1024)
      beside + fromIntegral (limit * Q.returnedExactRunBytes) `shouldSatisfy` (<= credit)

  it "delivers a cell, and a surface from a gather that keeps 8,193 runs" $ do
    changes ← gathered [(column 0 3, 0, exact 0)] >>= changesOf
    overGround (Q.cellAt ground changes (either (error . show) id (tileCoord 0 3 0))) >>= (`shouldBe` CornerSolid material (mask 1))
    -- the nearest run below the window of 8,192 levels, and a run for each of its levels
    kept ← gathered ((column 0 4, -2, air 0) : alternating masked exact (column 0 4) 8192)
    packedRunCount kept `shouldBe` 8193
    -- the highest of those levels holds an exact cell, so it answers
    top ← overGround (Q.highestOccupiedOf ground (column 0 4) (Just 8192) (columnRunsGatheredDescending kept)) >>= either (fail . show) pure
    fmap (\found → (axisValue (Q.occupiedLevel found), Just (Q.occupiedOccupant found, Q.occupiedShape found))) top `shouldBe` Just (8191, cellOccupant (CornerSolid material (mask 2)))

  it "settles a native column read holding nothing of what it gathered, in its answer or its record, before it is taken" $
    F.withService defaultConfig $ \svc → do
      (_, lease) ← F.openGround svc "main"
      mapM_ (\z → F.removeCell' svc lease (F.tile 3 3 z)) [0, 2, 4, 6]
      -- the read is then the service's only work, so what the bank holds pinned after it is what it held before
      restIdle svc lease
      pinned ← A.lgCachePinned <$> atomically (inspectEditBankSTM svc)
      (endpoint, box) ← arrivalEndpoint
      request ← F.okOf (columnWith svc endpoint lease (F.column 3 3) (F.range 0 8))
      -- settled and not taken: the settlement, the bank and the request's record read in one transaction
      (settlement, held, found) ← F.waitDrain $ do
        settled ← readTMVar box
        bank ← inspectEditBankSTM svc
        record ← inspectRequestSTM svc request
        pure (settled, A.lgCachePinned bank, record)
      held `shouldBe` pinned
      inspectBacked svc >>= (`shouldBe` [])
      record ← maybe (fail "the untaken request has no record") (evaluate . snd) found
      answer ← case settlement of
        Succeeded (AColumn answer) → pure answer
        other → fail ("the column read settled as " <> show other)
      -- a gather's own constructors, which the walk does find in a gather
      let gatherNames = ["PackedRuns", "Chunk", "NoChunk"]
      control ← gathered [(column 3 3, 0, air 0)]
      -- BOTH WALKS BEFORE ANYTHING LOOKS INTO THE ANSWER. The whole record, its host's endpoint included, and the answer as
      -- the box holds it reach no gather
      [ofControl, ofWhole, ofAnswer] ← retainedEach [walkOf [] gatherNames control, walkOf [] gatherNames record, walkOf [] gatherNames answer]
      retConstructors ofControl `shouldSatisfy` (not . Map.null)
      let runs = columnAnswerRuns answer
      putStrLn ("untaken column read: record whole " <> show (retBytes ofWhole) <> " B; answer " <> show (retBytes ofAnswer) <> " B in " <> show (length runs) <> " runs")
      (retConstructors ofWhole, retConstructors ofAnswer) `shouldBe` (Map.empty, Map.empty)
      length runs `shouldSatisfy` (>= 8)
      retThunks ofAnswer `shouldBe` 0
      retBytes ofAnswer `shouldSatisfy` (<= length runs * Q.returnedRunBytes + 1024)
      atomically (takeSTM svc request) >>= (`shouldBe` Taken)
      cells ← forM [0 .. 7] $ \z → cellValue <$> F.readCell svc lease (F.tile 3 3 z)
      [Q.runCell run | z ← [0 .. 7 ∷ Integer], run ← runs, z >= zRangeLo (Q.runRange run), z < zRangeHi (Q.runRange run)] `shouldBe` cells

  it "gathers a load of 16 x 16 x 1 to an overlay of 256 intervals in 256 columns, its scratch reserving 18,432 bytes of runs" $
    H.withEnv $ \env → do
      let ident = Scenes.groundIdent Scenes.yardGround
          columns = [column x y | x ← [0 .. 15], y ← [0 .. 15]]
          record n c = (D.KeyRun c 0, Just (D.runRecord 1 (D.RunValue (if even n then D.BodyAir else D.BodyMask (mask 3)) Nothing)))
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
          ranges = [(c, 0, 1) | c ← columns] ∷ [(Column, Int64, Int64)]
          -- what a load's scratch reserves for its runs: a run for the one level and an entry, for each column
          reserved = 256 * (replacementRunBytes + changeColumnBytes)
      reserved `shouldBe` 18432
      backing ← H.openBacking env ident (hCfg (newH smallSpec ident))
      let io = Io (H.envSvc env) backing ExplicitWork
      (_, store) ← foldM (commitRecords env backing) (newH smallSpec ident, hStore (newH smallSpec ident)) (chunked (zipWith record [0 ∷ Int ..] columns))
      let load = do
            (pinned, g0) ← either (fail . show) pure (startGatherChanges store ranges)
            let loop g = do
                  (g', p) ← stepGather io OwnerRunning pinned g
                  case p of
                    GMore → loop g'
                    GBlocked wait → atomically wait >> loop g'
                    GChanges changes _ → pure changes
                    _ → fail "the load's gather did not end with its overlay"
            loop g0
      overlay ← load
      (changeIntervalCount overlay, changeColumnCount overlay) `shouldBe` (256, 256)

  it "reads for a load each column its sparse coverage touches, over the loadable extent, as it reads them given one by one, and delivers only the covered intervals" $
    H.withEnv $ \env → do
      let ident = Scenes.groundIdent Scenes.yardGround
          region = RegionCoord 1 (-1) 1
          -- a column in each of the demand's four words, at both ends of two of them
          named = [(0, 0), (3, 15), (4, 0), (7, 9), (8, 1), (11, 15), (12, 0), (15, 15)] ∷ [(Int, Int)]
          twice = (7, 9)
          at (lx, ly) = column (16 + lx) (ly - 16)
          box (lx, ly) z0 z1 = either (error . show) id (coverageBox lx (lx + 1) ly (ly + 1) z0 z1)
          -- the lowest level of every named column, and in one of them a second interval apart from it
          cover = foldr coverageUnion (box twice 3 4) [box c 0 1 | c ← named]
          -- records in every named column and in a column beside each, which a load must not read: below the region's
          -- floor, in the configured eight levels from it (both beside the covered intervals), and above them
          recorded = sort [(at (lx, ly'), level) | (lx, ly) ← named, ly' ← [ly, if ly < 15 then ly + 1 else ly - 1], level ← [2, 33, 39, 45]]
          record n (c, level) = (D.KeyRun c level, Just (D.runRecord (level + 1) (D.RunValue (if even n then D.BodyAir else D.BodyMask (mask 3)) Nothing)))
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
      backing ← H.openBacking env ident (hCfg (newH smallSpec ident))
      let io = Io (H.envSvc env) backing ExplicitWork
      (_, store) ← foldM (commitRecords env backing) (newH smallSpec ident, hStore (newH smallSpec ident)) (chunked (zipWith record [0 ∷ Int ..] recorded))
      let gatheredBy started = do
            (pinned, g0) ← either (fail . show) pure started
            let loop g = do
                  (g', p) ← stepGather io OwnerRunning pinned g
                  case p of
                    GMore → loop g'
                    GBlocked wait → atomically wait >> loop g'
                    GChanges changes count → pure (changes, count)
                    _ → fail "the load's gather did not end with its overlay"
            loop g0
      listed ← gatheredBy (startGatherChanges store [(c, 32, 40) | c ← sort (map at named)])
      marked ← gatheredBy (startGatherLoad 8 region cover store)
      -- two runs of each of the eight columns: each column read once
      (snd marked, changeColumnCount (fst marked)) `shouldBe` (16, 8)
      marked `shouldBe` listed
      (_, delivered, _, _) ← either fail pure (overStone (\source → runGeneratedJob RefuseExactCorners 0 (holding source noChunks) (fst marked) (siPalette ident) emptyResident region cover))
      let segmentsOf c = [(toInteger (axisValue (segmentStart s)), segmentEnd s) | s ← residentSegments delivered c]
      [segmentsOf (at c) | c ← named] `shouldBe` [if c == twice then [(32, 33), (35, 36)] else [(32, 33)] | c ← named]

  it "does a load job's work a column at a time, with the palette, resident detail and cost of its pieces done together" $ do
    let region = RegionCoord 0 0 0
        box x z0 z1 = either (error . show) id (coverageBox x (x + 1) 0 1 z0 z1)
        levels z0 z1 = either (error . show) id (mkZRange z0 z1)
        -- the first column's piece joins its two resident segments into one, the second gains a segment, and the third,
        -- with two intervals apart, gains two
        cover = box 0 2 4 `coverageUnion` box 1 2 4 `coverageUnion` box 2 0 3 `coverageUnion` box 2 5 9
        touched = [column x 0 | x ← [0, 1, 2]]
    changes ← packed [(column x 0, z, masked z) | x ← [0 .. 2], z ← [1, 2, 7]]
    pieces ← either fail pure (realPieces region cover)
    let together from kept asked = overStone (\source → materializeReusing 32 (holding source noChunks) changes from kept asked)
    (palette0, resident0) ← overGround (together palette emptyResident [(column 0 0, levels 0 2), (column 0 0, levels 4 6), (column 9 0, levels 2 6)]) >>= either (fail . show) pure
    (palette1, resident1) ← overGround (together palette0 resident0 pieces) >>= either (fail . show) pure
    [(length (residentSegments resident0 c), length (residentSegments resident1 c)) | c ← touched] `shouldBe` [(2, 1), (0, 1), (0, 2)]
    let (_, payload, _) = columnsSegmentStats resident0 touched
        (_, payload', _) = columnsSegmentStats resident1 touched
    -- the segments are what the region gained over all its columns, two, not the three its gaining columns gained
    overStone (\source → runGeneratedJob RefuseExactCorners 0 (holding source noChunks) changes palette0 resident0 region cover) `shouldBe` Right (palette1, resident1, Cost 3 2 (payload' - payload), 0)
    -- exact corner contents, which the detail itself could hold, refuse the whole load before any detail of them is built, with
    -- nothing of the columns before them: at every level of a segment, or in a resident segment a piece joins. A load that
    -- does not reach them is as it was
    let contents = either (error . show) id (mkCornerCell [(NorthWest, material, PartialCorner 3)])
        ordinaryRuns = [(column x 0, z, masked z) | x ← [0, 1], z ← [1, 2, 7]]
        load over from kept asked = overStone (\source → runGeneratedJob RefuseExactCorners 0 (holding source noChunks) over from kept region asked)
        whole = box 0 2 4 `coverageUnion` box 2 0 32
    filled ← packed (ordinaryRuns <> [(column 2 0, z, Exact contents) | z ← [0 .. 31]])
    either Left (const (Right ())) (load filled palette0 resident0 whole) `shouldBe` Left (show (ResidentPalette (ExactCornersNotPacked (contentsOf contents))))
    (palette2, resident2) ← overGround (overStone (\source → materializeReusing 32 (holding source noChunks) filled palette0 resident0 [(column 2 0, levels 4 5)])) >>= either (fail . show) pure
    plain ← packed ordinaryRuns
    either Left (const (Right ())) (load plain palette2 resident2 whole) `shouldBe` Left (show ResidentHoldsExact)
    load filled palette0 resident0 (box 0 2 4) `shouldSatisfy` either (const False) (const True)
    -- an arena that may hold them loads the same coverage, its new and its joined segments, every cell as the overlay has it, at a cost no more
    -- than what such a load reserves
    (palette3, resident3, cost, _) ← either fail pure (overStone (\source → runGeneratedJob AcceptExactCorners 0 (holding source noChunks) filled palette2 resident2 region whole))
    [residentCell palette3 resident3 (F.tile 2 0 z) | z ← [0 .. 31]] `shouldBe` replicate 32 (Right (Just (contents)))
    [residentCell palette3 resident3 (F.tile 0 0 z) | z ← [2, 3]] `shouldBe` [residentCell palette1 resident1 (F.tile 0 0 z) | z ← [2, 3]]
    let Cost columns' _ bytes = cost
        Cost reservedColumns _ reservedBytes = exactReserveCost 32 whole
    (columns' <= reservedColumns, bytes <= reservedBytes) `shouldBe` (True, True)
    -- an ordinary removal inside that full segment rebuilds it with 31 levels of contents: the decoded levels and lanes, the copy, the
    -- staged overlay and the result are within what such an arena's edit reserves, and beyond an ordinary arena's
    (_, thinned) ← either (fail . show) pure (patchResidentCell palette3 resident3 (column 2 0) 5 Air)
    let (_, rebuilt, rebuiltMetadata) = columnsSegmentStats thinned [column 2 0]
        needed = 4 * 32 + 80 * 32 + (rebuilt + rebuiltMetadata - 32) + fromIntegral (2 * changeColumnBytes + 5 * replacementRunBytes) + commandRecordBytes 1
    (needed <= exactRemovalStagingBytes, needed <= removalStagingBytes) `shouldBe` (True, False)
    -- in an extent three levels high, contents loaded at the lowest and highest level apart, then the cell between them, which joins
    -- them into less than the two were charged, then that cell removed, which grows the segment again: what joining gave back pays for
    -- it, and the column is never charged more than it can hold
    apart ← packed [(column 0 0, 0, Exact contents), (column 0 0, 1, Exact (CornerSolid material (mask 1))), (column 0 0, 2, Exact contents)]
    let one (from, kept, room) z = do
          (p, r, Cost _ _ charged, room') ← either fail pure (overStone (\source → runGeneratedJob AcceptExactCorners room (holding source noChunks) apart from kept region (box 0 z (z + 1))))
          pure ((p, r, room'), charged)
        held r = let (_, stored, metadata) = columnsSegmentStats r [column 0 0] in stored + metadata
        Cost _ _ most = exactReserveCost 3 (box 0 0 3)
    (low, first) ← one (palette, emptyResident, 0) 0
    (high, second) ← one low 2
    ((p, joined, room), third) ← one high 1
    (_, removed) ← either (fail . show) pure (patchResidentCell p joined (column 0 0) 1 Air)
    (first + second, third, room) `shouldBe` (most, 0, most - held joined)
    held removed `shouldSatisfy` (> held joined)
    chargeEdit room (held joined) (held removed) `shouldBe` (0, most - held removed)

  it "refuses for a load the coverages whose pieces cannot be made, as making them all refuses" $ do
    let cover = either (error . show) id (coverageBox 0 2 0 2 0 1)
        -- a region whose columns are columns, and one whose are past the last coordinate
        regions = [RegionCoord 0 0 0, RegionCoord maxBound 0 0]
    [checkPieces region cover | region ← regions] `shouldBe` [() <$ realPieces region cover | region ← regions]
    [either (const False) (const True) (checkPieces region cover) | region ← regions] `shouldBe` [True, False]

  it "answers every cell of a full region of exact, masked and air cells from its packed runs, within the cost of its runs and columns" $ do
    let region = RegionCoord 0 0 0
        kinds n = case n `mod` 3 of
          0 → air n
          1 → masked n
          _ → exact n
        runs = [(column x y, z, kinds (x + 2 * y + z)) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31]]
        asRuns = [(c, fromIntegral z, fromIntegral z + 1, body run) | (c, z, run) ← runs]
        terrain = maybe (error "the region does not pack") id (packTerrain palette region asRuns)
        snapshot = overStone (\source → GeneratedSnapshot (ArenaId 0) (Revision 1) (Revision 1) 1 source noChunks palette) (Map.singleton region (RegionCopy (Just terrain) Nothing (RegionWork 0 0 0 0 0 0)))
        -- x fastest, then y, then z
        tiles = [either (error . show) id (mkLocalCoord x y z >>= composeTile region) | z ← [0 .. 31], y ← [0 .. 15], x ← [0 .. 15]] ∷ [TileCoord]
        model = either (error . show) id (changesFromRuns (ChangeLimits maxBound) [(c, either (error . show) id (mkZRange (toInteger z) (toInteger z + 1)), run) | (c, z, run) ← runs])
    expected ← overGround (traverse (Q.cellAt ground model) tiles)
    changes ← case regionChanges snapshot region of
      PartReady found → pure found
      _ → fail "the region's terrain is not ready"
    overGround (traverse (Q.cellAt ground changes) tiles) >>= (`shouldBe` expected)
    -- a cell read unpacks the region each time, so it is asked of every 31st cell: every x, y, level and kind
    let sampled = [0, 31 .. length tiles - 1]
    map (regionCell snapshot . (tiles !!)) sampled `shouldBe` map (PartReady . (expected !!)) sampled
    changeIntervalCount changes `shouldBe` 8192
    -- the converted value walked, the shared palette skipped
    held ← retBytes <$> retainedBy ["Palette"] [] changes
    held `shouldSatisfy` (<= 8192 * replacementRunBytes + 256 * 32 + packedOverlayBytes)

  it "converts a region's bytes, as it walks them, to its 8,192 intervals" $ do
    let region = RegionCoord 0 0 0
        kind n = if even n then Tagged ReplaceAir else Tagged (ReplaceMask (mask 3))
    terrain ←
      evaluate . maybe (error "the region does not pack") id $
        packTerrain palette region [(column x y, fromIntegral z, fromIntegral z + 1, body (kind z)) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
    builder ← stToIO (newChangesBuilder palette 256 4096 4096) >>= either (fail . show) pure
    walked ← walkTerrain palette region (const True) (\c range run → (== Right ()) <$> stToIO (appendChangeRun builder c range run)) terrain
    walked `shouldBe` True
    made ← stToIO (finishChanges builder)
    (changeIntervalCount <$> made) `shouldBe` Right 8192
    SBS.length terrain `shouldSatisfy` (> 0)

  it "sizes a region's conversion by the runs it writes, records that touch under one value joined" $ do
    -- 32 touching mask records in each of 256 columns, as the store keeps them apart, make one run a column
    let region = RegionCoord 0 0 0
        records = [(column x y, fromIntegral z, fromIntegral z + 1, body (masked 5)) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
        part = maybe (error "the region does not pack") id (packTerrain palette region records)
        snapshot = overStone (\source → GeneratedSnapshot (ArenaId 0) (Revision 1) (Revision 1) 1 source noChunks palette) (Map.singleton region (RegionCopy (Just part) Nothing (RegionWork 0 0 0 0 0 0)))
    -- what the conversion asks its builder for: sized by the 8,192 records it would be 8,192 runs
    terrainCapacities palette region (const True) part `shouldBe` Just (256, 0, 256)
    case regionChanges snapshot region of
      PartReady changes → (changeIntervalCount changes, changeColumnCount changes) `shouldBe` (256, 256)
      _ → fail "not ready"

  it "finishes a large builder left nearly empty to its one interval, which walks within the cost of its run and column" $ do
    -- 192 KiB of run capacity, one run written, and only the finished changes kept
    builder ← stToIO (newChangesBuilder palette 1 0 8192) >>= either (fail . show) pure
    _ ← stToIO (appendChangeRun builder (column 0 7) (either (error . show) id (mkZRange 0 1)) (masked 3)) >>= either (fail . show) pure
    one ← stToIO (finishChanges builder) >>= either (fail . show) evaluate
    changeIntervalCount one `shouldBe` 1
    -- its own bytes, walked with the shared palette skipped: a walk reads an array's length, not what a shortened large
    -- array keeps
    held ← retBytes <$> retainedBy ["Palette"] [] one
    held `shouldSatisfy` (<= changesBytes one + packedOverlayBytes)

  it "finishes a builder of 256 columns holding nothing beside its arrays that grows with them" $ do
    assertSequential "an allocation reading"
    let columns = [column x y | y ← [0 .. 15], x ← [0 .. 15]]
        level = either (error . show) id (mkZRange 0 1)
    builder ← stToIO (newChangesBuilder palette 256 0 256) >>= either (fail . show) pure
    forM_ columns $ \c → stToIO (appendChangeRun builder c level (masked 0)) >>= either (fail . show) pure
    -- everything the load's finishing allocates is the most it can hold beside the arrays, which its 18,432 bytes also cover
    start ← getAllocationCounter
    made ← stToIO (finishChangesAtCapacity builder)
    end ← getAllocationCounter
    (changeIntervalCount <$> made) `shouldBe` Right 256
    start - end `shouldSatisfy` (<= 1024)
