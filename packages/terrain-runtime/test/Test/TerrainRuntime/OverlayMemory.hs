-- | What a reader's overlay really holds: the live heap of the packed form against the fixed cost of its runs and columns,
-- and of each reader's answer at its own boundary against what admission reserves for it.
--
-- A value held to its own cost, within a few hundred bytes, is walked on the heap ("Test.TerrainRuntime.Heap"): its own bytes,
-- exact. Everything else is the growth of the live heap a major collection leaves while the structures are held, as
-- "Test.TerrainRuntime.Store.Memory" measures, so it runs alone on one capability; such a reading can carry about a kilobyte of
-- unrelated heap. Inputs are made inside what is measured and depend on the instance's number, so nothing is shared between
-- instances or kept from before the first reading.
module Test.TerrainRuntime.OverlayMemory (spec) where

import Control.Concurrent.STM (atomically, check, readTMVar)
import Control.Exception (evaluate)
import Control.Monad (foldM, forM, forM_, unless)
import Control.Monad.ST (stToIO)
import qualified Data.ByteString.Short as SBS
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Foldable (toList)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import System.IO.Unsafe (unsafePerformIO)
import GHC.Conc (getAllocationCounter)
import GHC.Exts.Heap (Box, asBox)
import GHC.Exts.Stack (decodeStack)
import GHC.Stack.CloneStack (cloneThreadStack)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Hetoimasia.Terrain.Cell (Cell (..), Column, MaterialId, mkColumn, mkMaterialId, mkZRange, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue, composeTile, mkLocalCoord, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Resident (emptyResident, materializeColumns, residentSegments)
import Hetoimasia.Terrain.Segment (segmentEnd, segmentStart)
import Hetoimasia.Terrain.Runtime
  ( Answer (..)
  , CellAnswer (cellValue)
  , Settlement (..)
  , backedQuiescentSTM
  , columnAnswerRuns
  , defaultConfig
  , inspectBacked
  , inspectEditBankSTM
  , inspectRequestSTM
  )
import Hetoimasia.Terrain.Runtime.Settlement (TakeOutcome (..), arrivalEndpoint, columnWith, takeSTM)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Residency (ArenaId (..), Cost (..), Revision (..), coverageBox, coverageUnion, scratchBytes)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.LoadJob (checkPieces, columnsSegmentStats, realPieces, runJob, runJobWatching)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, columnRunsGathered, surfaceHighest)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (serviceHeld)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Admission (readerPinnedCacheBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Source (LayerSpec (..), Source, SourceSpec (..), defaultSourceLimits, mkSource)
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.ExactRegional (commitRecords)
import qualified Test.TerrainRuntime.Fixtures as F
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedInTurn)
import Test.TerrainRuntime.Isolation (assertSequential)
import Test.TerrainRuntime.Output (printLine)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), newH, smallSpec)
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

live ∷ IO Word64
live = assertSequential "a live-heap reading" >> performMajorGC >> performMajorGC >> (gcdetails_live_bytes . gc <$> getRTSStats)

-- | The live heap one of @n@ instances retains, less what holding an instance costs the harness itself: the growth the
-- same number of empty instances leaves. The first growth read in a process is discarded, for what reading allocates once.
retained ∷ Int → (Int → IO a) → IO Double
retained n build = do
  _ ← grown n (\_ → pure ())
  empty ← grown n (\_ → pure ())
  full ← grown n build
  pure (full - empty)

-- | The growth of the live heap per instance, each built and forced after the first reading and held across the second.
grown ∷ Int → (Int → IO a) → IO Double
grown n build = do
  unbuilt ← live
  ref ← newIORef =<< forM [1 .. n] build
  built ← live
  held ← readIORef ref
  _ ← evaluate (length held)
  pure ((fromIntegral built - fromIntegral unbuilt) / fromIntegral n)
{-# NOINLINE grown #-}

material ∷ MaterialId
material = either (error . show) id (mkMaterialId "stone")

palette ∷ Palette
palette = either (error . show) snd (internMaterial material emptyPalette)

source ∷ Source
source = either (error . show) id (mkSource defaultSourceLimits (SourceSpec ["stone"] [LayerSpec Nothing (Just 8192) "stone" 0] []))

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
  let answer = Q.columnRunsOf Q.defaultQueryLimits source c (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered kept)
  _ ← evaluate (either (const 0) length answer)
  pure answer

-- | What construction charges a column read at the default limits through its delivery: the gathered runs of 8,192
-- levels, what their fold holds and 1,024 returned runs.
columnCharge ∷ Double
columnCharge = fromIntegral (8192 * 24 + 48 + gatheredOverheadBytes 8192 1 - gatheredStepBytes + gatheredColumnFoldBytes + 1024 * toInteger Q.returnedRunBytes)

-- | The live heap's growth over a column's gathered runs and the fold of them, read as the fold takes its @at@th run.
foldingAt ∷ Int → Q.QueryLimits → Column → IO PackedRuns → IO Double
foldingAt at limits c gather = do
  unbuilt ← live
  kept ← gather
  peak ← newIORef (0 ∷ Double)
  let watched !n (run : rest)
        | n == at = unsafePerformIO (live >>= \now → writeIORef peak (fromIntegral now - fromIntegral unbuilt) >> pure (run : rest))
        | otherwise = run : watched (n + 1 ∷ Int) rest
      watched _ [] = []
  _ ← evaluate (either (const 0) length (Q.columnRunsOf limits source c (either (error . show) id (mkZRange 0 8192)) (watched 1 (columnRunsGathered kept))))
  found ← readIORef peak
  _ ← evaluate (packedRunCount kept)
  pure found
{-# NOINLINE foldingAt #-}

median ∷ [Double] → Double
median values = sort values !! (length values `div` 2)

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
    found ← forM shapes $ \(Shape name airs others columns runs) → do
      let cost = airs * changeIntervalBytes + others * replacementRunBytes + columns * changeColumnBytes
      one ← packed (runs 0)
      (name, changeIntervalCount one, changeColumnCount one, changesBytes one) `shouldBe` (name, airs + others, columns, cost)
      held ← retBytes <$> retainedBy ["Palette"] [] one
      putStrLn (name <> ": " <> show held <> " B held, at most " <> show (cost + packedOverlayBytes))
      pure (name, held, airs * changeIntervalBytes + others * replacementRunBytes, cost + packedOverlayBytes)
    -- every shape that is over its bound, or reads less than its runs alone, named at once
    [shape | shape@(_, held, ofRuns, bound) ← found, held > bound || held < ofRuns] `shouldBe` []

  it "holds a column read of 8,192 alternating runs within the reader credit, and still refuses it as too many runs" $ do
    let read' i = do
          let c = column i 1
          kept ← gathered (alternating masked exact c 8192)
          answer ← answered kept c
          pure (kept, answer)
    (_, refused) ← read' 0
    refused `shouldBe` Left (Q.TooManyRuns 1024)
    retained 1 read' >>= (`shouldSatisfy` (<= columnCharge))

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
    held ← retained 1 read'
    held `shouldSatisfy` (<= columnCharge)
    -- the reading holds both the runs and the answer
    held `shouldSatisfy` (>= 8192 * 24 + 1024 * 80)
    -- the answer alone, walked: 96 bytes a run and no more, the material names it shares with the source and palette skipped
    alone ← retBytes <$> retainedBy ["Text"] [] answer
    alone `shouldSatisfy` (<= 1024 * Q.returnedRunBytes + 1024)
    alone `shouldSatisfy` (>= 1024 * 88)
    -- the fold at its fullest, read as it takes the last gathered run: the runs, the answer so far and the run in hand
    atEnd ← median <$> forM [3 .. 7] (\i → foldingAt 8192 Q.defaultQueryLimits (column i 2) (gather' i))
    atEnd `shouldSatisfy` (>= 8192 * 24 + 1000 * 80)
    atEnd `shouldSatisfy` (<= columnCharge)
    -- the largest returned-run limit construction accepts, with an answer of exactly that many runs. Nearly all of it
    -- is made by the 2,868th gathered run, with most of the gathered runs still to take
    let bound = Q.QueryLimits 2868 8192
        early i = gathered [(column i 4, z, if z < 2867 && even z then masked 0 else exact 1) | z ← [0 .. 8191]]
    widest ← early 0 >>= \runs → pure (Q.columnRunsOf bound source (column 0 4) (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered runs))
    length <$> widest `shouldBe` Right 2868
    forM_ [2868, 8192] $ \at → do
      peaked ← median <$> forM [1 .. 5] (\i → foldingAt at bound (column i 4) (early i))
      (at, peaked) `shouldSatisfy` ((>= 8192 * 24 + 2780 * 80) . snd)
      (at, peaked) `shouldSatisfy` ((<= credit) . snd)

  it "delivers a cell, and a surface that keeps 8,193 runs, within the reader credit" $ do
    let cell i = do
          let c = column i 3
          kept ← gathered [(c, 0, exact 0)]
          changes ← changesOf kept
          found ← evaluate (Q.cellAt source changes (either (error . show) id (tileCoord (toInteger i) 3 0)))
          pure (kept, changes, found)
        surfaceRuns i =
          -- the nearest run below the window of 8,192 levels, and a run for each of its levels
          gathered ((column i 4, -2, air 0) : alternating masked exact (column i 4) 8192)
        surface i = do
          kept ← surfaceRuns i
          found ← evaluate (surfaceHighest source (column i 4) (Just 8192) kept)
          _ ← evaluate (fields found)
          pure (kept, found)
        fields = maybe 0 (\o → length (show (Q.occupiedLevel o, Q.occupiedMaterial o, Q.occupiedShape o)))
        -- the fold the surface delivery makes of its runs, read as it takes the last of them
        folding i = do
          unbuilt ← live
          kept ← surfaceRuns i
          peak ← newIORef (0 ∷ Double)
          let watched !n (run : rest)
                | n == (8193 ∷ Int) = unsafePerformIO (live >>= \now → writeIORef peak (fromIntegral now - fromIntegral unbuilt) >> pure (run : rest))
                | otherwise = run : watched (n + 1) rest
              watched _ [] = []
          _ ← evaluate (fields (Q.highestOccupiedOf source (column i 4) (Just 8192) (watched 1 (columnRunsGathered kept))))
          found ← readIORef peak
          _ ← evaluate (packedRunCount kept)
          pure found
    (_, _, found) ← cell 0
    found `shouldBe` CornerSolid material (mask 1)
    (kept, top) ← surface 0
    (packedRunCount kept, top == Nothing) `shouldBe` (8193, False)
    retained 200 cell >>= (`shouldSatisfy` (<= credit))
    retained 1 surface >>= (`shouldSatisfy` (<= credit))
    taking ← median <$> forM [10 .. 14] folding
    taking `shouldSatisfy` (>= 8193 * 24)
    taking `shouldSatisfy` (<= credit)

  it "settles a native column read holding nothing of what it gathered, in its answer or its record, before it is taken" $
    F.withService defaultConfig $ \svc → do
      (_, lease) ← F.openMain svc "main"
      mapM_ (\z → F.removeCell' svc lease (F.tile 3 3 z)) [0, 2, 4, 6]
      -- the read is then the service's only work, so what the bank holds pinned after it is what it held before
      F.waitDrain (backedQuiescentSTM svc >>= check)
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
      control ← gathered [(column 3 3, 0, air 0)] >>= retainedBy [] gatherNames
      retConstructors control `shouldSatisfy` (not . Map.null)
      -- BOTH WALKS BEFORE ANYTHING LOOKS INTO THE ANSWER. The whole record, its host's endpoint included, and the answer as
      -- the box holds it reach no gather
      ofWhole ← retainedBy [] gatherNames record
      ofAnswer ← retainedBy [] gatherNames answer
      let runs = columnAnswerRuns answer
      putStrLn ("untaken column read: record whole " <> show (retBytes ofWhole) <> " B; answer " <> show (retBytes ofAnswer) <> " B in " <> show (length runs) <> " runs")
      (retConstructors ofWhole, retConstructors ofAnswer) `shouldBe` (Map.empty, Map.empty)
      length runs `shouldSatisfy` (>= 8)
      retThunks ofAnswer `shouldBe` 0
      retBytes ofAnswer `shouldSatisfy` (<= length runs * Q.returnedRunBytes + 1024)
      atomically (takeSTM svc request) >>= (`shouldBe` Taken)
      cells ← forM [0 .. 7] $ \z → cellValue <$> F.readCell svc lease (F.tile 3 3 z)
      [Q.runCell run | z ← [0 .. 7 ∷ Integer], run ← runs, z >= zRangeLo (Q.runRange run), z < zRangeHi (Q.runRange run)] `shouldBe` cells

  it "holds each phase of a load of 16 x 16 x 1 within its own reservation: the gather's overlay, and the job scratch as it delivers" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
          columns = [column x y | x ← [0 .. 15], y ← [0 .. 15]]
          record n c = (D.KeyRun c 0, Just (D.runRecord 1 (D.RunValue (if even n then D.BodyAir else D.BodyMask (mask 3)) Nothing)))
          chunked xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : chunked later
          -- what a load's scratch reserves for its runs: a run for the one level and an entry, for each column
          reserved = 256 * (replacementRunBytes + changeColumnBytes)
          -- the job's whole scratch, those runs among it: its frame and four bytes a decoded cell beside them
          region = RegionCoord 0 0 0
          cover = either (error . show) id (coverageBox 0 16 0 16 0 1)
          scratch = fromIntegral (scratchBytes 1 cover) ∷ Int
          arrays = 256 * 32 + 256 * 24
      (reserved, scratch) `shouldBe` (18432, 19712)
      fmap (map fst) (realPieces region cover) `shouldBe` Right columns
      backing ← H.openBacking env ident (hCfg (newH smallSpec ident))
      let io = Io (H.envSvc env) backing ExplicitWork
      (_, store) ← foldM (commitRecords env backing) (newH smallSpec ident, hStore (newH smallSpec ident)) (chunked (zipWith record [0 ∷ Int ..] columns))
      -- read back inside each load, so that the gather and its demand are made by that load and cannot be shared with
      -- an earlier one
      job ← newIORef (region, cover)
      let load observe = do
            -- the gather the owner starts for a load job, its demand made from the job's region and coverage
            (at, covered) ← readIORef job
            (pinned, g0) ← either (fail . show) pure (startGatherLoad 1 at covered store)
            let loop g = do
                  (g', p) ← stepGather io OwnerRunning pinned g
                  case p of
                    GMore → loop g'
                    GBlocked wait → atomically wait >> loop g'
                    GChanges changes _ → do
                      -- ended as the owner ends it, before anything is delivered
                      _ ← evaluate (endGather pinned g')
                      pure changes
                    _ → fail "the load's gather did not end with its overlay"
            loop (observingWrites observe g0)
      overlay ← load (\_ → pure ())
      (changeIntervalCount overlay, changeColumnCount overlay) `shouldBe` (256, 256)
      -- the arrays the gather allocates at its first step and holds while it reads, at the capacities it gives them
      writing ← retained 8 (\_ → stToIO (newChangesBuilder (siPalette ident) 256 0 256))
      let skipped = ["[]", "True", "False", "Nothing", "Tip", "BodyAir"]
          inputs = (store, ident, cover, source)
          -- what the storage service and its two workers hold: its state, and every value on a worker's stack
          storageHeld = do
            state ← serviceHeld (H.envSvc env)
            stacks ← H.workerThreads (H.envProbe env) >>= mapM (\worker → cloneThreadStack worker >>= decodeStack)
            let held = concatMap toList stacks ∷ [Box]
            _ ← evaluate (length held)
            pure (state, held)
          -- the harness's record of every native operation is its own, and is emptied before each reading: nothing of it
          -- is in one
          reading = H.clearEvents (H.envProbe env) >> live
      heldBefore ← storageHeld
      -- the baseline's holdings stay live until the last reading made against it, as they were when it was made
      baseline ← newIORef heldBefore
      unstarted ← reading
      let grownSince = subtract (fromIntegral unstarted) . fromIntegral <$> reading >>= evaluate ∷ IO Int
      -- THE GATHER, read in every step with its decoded runs and its overlay both live. Of each reading, the window's
      -- pages and the step in flight are the reader's credit, and so is what the storage workers hold of a read: all
      -- walked at that same sample, once each, and only what is reached is taken off. The workers' holdings are captured
      -- before the reading and held across it, so that a worker cannot drop between the two something the reading
      -- counts; the capture's own cells are in the reading, and are walked and taken off too. What is left is held to
      -- the overlay's reservation, the sample with the most left over kept
      writes ← newIORef (0 ∷ Int, (0, 0, 0, 0, 0) ∷ (Int, Int, Int, Int, Int))
      let left (gross, paged, stepped, stored, captured) = gross - paged - stepped - stored - captured
          observed (WriteHeld window step) = do
            (state, stacked) ← storageHeld
            gross ← grownSince
            earlier ← readIORef baseline
            -- each value the workers hold is walked as itself, then the list that gathered them: all it adds is the
            -- capture's own
            claimed ← retainedInTurn skipped ([asBox (inputs, earlier), asBox window, asBox step, asBox state] <> stacked <> [asBox stacked])
            (paged, stepped, stored, captured) ← case claimed of
              _ : paged : stepped : rest@(_ : _) → (,,,) paged stepped <$> evaluate (sum (init rest)) <*> evaluate (last rest)
              _ → fail "the walk did not answer for each of its values"
            (n, worst) ← readIORef writes
            let sample = (gross, paged, stepped, stored, captured)
            !kept ← evaluate (if n == 0 || left sample > left worst then sample else worst)
            !counted ← evaluate (n + 1)
            writeIORef writes (counted, kept)
      changes ← load observed
      (written, (gross, paged, stepped, stored, captured)) ← readIORef writes
      written `shouldSatisfy` (>= 256)
      -- DELIVERY: the owner's own job over that overlay, read after its 128th column, the overlay and the resident
      -- detail made so far both live. That detail is the job's own, walked there past the inputs. Nothing of the
      -- reader's credit is taken off: the gather has ended
      halfway ← newIORef Nothing
      -- the columns done are counted from the detail itself: the job's list of the rest is made as it is taken, and
      -- looking into it would hold it
      let watching palette' partial remaining
            | length [() | c ← columns, not (null (residentSegments partial c))] == 128 = unsafePerformIO $ do
                now ← grownSince
                made ← retainedInTurn skipped [asBox (source, ident, changes), asBox palette', asBox partial]
                output ← evaluate (sum (drop 1 made))
                writeIORef halfway (Just (now, output, partial))
                pure remaining
            | otherwise = remaining
      (_, delivered, cost) ← either fail pure =<< evaluate (runJobWatching watching source changes (siPalette ident) emptyResident region cover)
      (delivering, resident, partial) ← readIORef halfway >>= maybe (fail "the job never had 128 columns done") pure
      _ ← readIORef baseline >>= evaluate . length . snd
      costColumns cost `shouldBe` 256
      [residentSegments partial c | c ← columns] `shouldBe` [if n < 128 then residentSegments delivered c else [] | (n, c) ← zip [0 ∷ Int ..] columns]
      performMajorGC
      overlayHeld ← retainedBy ["Palette"] [] changes >>= evaluate . retBytes
      -- a walk reads the runs array at the length its 128 air and 128 mask runs shortened it to, not at its capacity
      overlayHeld `shouldSatisfy` (>= 256 * 32 + 128 * 16 + 128 * 24)
      -- each phase against its own reservation, every figure it is made of told, and both told when either fails
      let phase name total deductions bound =
            let rest = total - sum (map snd deductions)
                told = name <> ": gross live growth " <> show total <> " B" <> concat [", less " <> what <> " " <> show n <> " B" | (what, n) ← deductions] <> ", leaves " <> show rest <> " B, to be at least " <> show arrays <> " and at most " <> show bound <> " B"
             in (told, rest >= arrays && rest <= bound)
          phases =
            [ phase "gather, the overlay" gross [("the page window", paged), ("the step in flight", stepped), ("the storage workers' hold of a read", stored), ("the capture of that hold", captured)] reserved
            , phase "delivery, the job scratch" delivering [("the resident output", resident)] scratch
            ]
      mapM_ (printLine . fst) phases
      unless (all snd phases) $ expectationFailure (unlines (map fst phases))
      -- the overlay and the partial resident detail were both in the delivery's reading
      (delivering, overlayHeld, resident) `shouldSatisfy` (\(total, held, made) → made > 0 && total >= held + made)
      writing `shouldSatisfy` (<= fromIntegral reserved)
      gatheredOverlay ← retained 4 (const (load (\_ → pure ())))
      gatheredOverlay `shouldSatisfy` (<= fromIntegral reserved)

  it "reads for a load each column its sparse coverage touches, over the loadable extent, as it reads them given one by one, and delivers only the covered intervals" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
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
      (_, delivered, _) ← either fail pure (runJob source (fst marked) (siPalette ident) emptyResident region cover)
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
    (palette0, resident0) ← either (fail . show) pure (materializeColumns 32 source changes palette emptyResident [(column 0 0, levels 0 2), (column 0 0, levels 4 6), (column 9 0, levels 2 6)])
    (palette1, resident1) ← either (fail . show) pure (materializeColumns 32 source changes palette0 resident0 pieces)
    [(length (residentSegments resident0 c), length (residentSegments resident1 c)) | c ← touched] `shouldBe` [(2, 1), (0, 1), (0, 2)]
    let (_, payload, _) = columnsSegmentStats resident0 touched
        (_, payload', _) = columnsSegmentStats resident1 touched
    -- the segments are what the region gained over all its columns, two, not the three its gaining columns gained
    runJob source changes palette0 resident0 region cover `shouldBe` Right (palette1, resident1, Cost 3 2 (payload' - payload))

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
        snapshot = RegionSnapshot (ArenaId 0) (Revision 1) (Revision 1) 1 source palette (Map.singleton region (RegionCopy (Just terrain) Nothing (RegionWork 0 0 0 0 0 0)))
        -- x fastest, then y, then z
        tiles = [either (error . show) id (mkLocalCoord x y z >>= composeTile region) | z ← [0 .. 31], y ← [0 .. 15], x ← [0 .. 15]] ∷ [TileCoord]
        model = either (error . show) id (changesFromRuns (ChangeLimits maxBound) [(c, either (error . show) id (mkZRange (toInteger z) (toInteger z + 1)), run) | (c, z, run) ← runs])
        expected = map (Q.cellAt source model) tiles
    changes ← case regionChanges snapshot region of
      PartReady found → pure found
      _ → fail "the region's terrain is not ready"
    map (Q.cellAt source changes) tiles `shouldBe` expected
    -- a cell read unpacks the region each time, so it is asked of every 31st cell: every x, y, level and kind
    let sampled = [0, 31 .. length tiles - 1]
    map (regionCell snapshot . (tiles !!)) sampled `shouldBe` map (PartReady . (expected !!)) sampled
    changeIntervalCount changes `shouldBe` 8192
    -- the converted value walked, the shared palette skipped
    held ← retBytes <$> retainedBy ["Palette"] [] changes
    held `shouldSatisfy` (<= 8192 * replacementRunBytes + 256 * 32 + packedOverlayBytes)

  it "converts a region's bytes holding no more than the packed arrays while it walks them" $ do
    -- only the part's bytes are alive on both sides of the readings, so their difference is what the conversion holds
    let region = RegionCoord 0 0 0
        kind n = if even n then Tagged ReplaceAir else Tagged (ReplaceMask (mask 3))
        arrays = 4096 * changeIntervalBytes + 4096 * replacementRunBytes + 256 * 32
    terrain ←
      evaluate . maybe (error "the region does not pack") id $
        packTerrain palette region [(column x y, fromIntegral z, fromIntegral z + 1, body (kind z)) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
    seen ← newIORef (0 ∷ Int)
    peak ← newIORef (0 ∷ Double)
    unwalked ← live
    builder ← stToIO (newChangesBuilder palette 256 4096 4096) >>= either (fail . show) pure
    walked ←
      walkTerrain palette region (const True)
        ( \c range run → do
            written ← stToIO (appendChangeRun builder c range run)
            modifyIORef' seen (+ 1)
            n ← readIORef seen
            -- the last run: the arrays are full and the walk is still on its way
            if n == 8192 then live >>= \now → writeIORef peak (fromIntegral now - fromIntegral unwalked) else pure ()
            pure (written == Right ())
        )
        terrain
    walked `shouldBe` True
    made ← stToIO (finishChanges builder)
    (changeIntervalCount <$> made) `shouldBe` Right 8192
    SBS.length terrain `shouldSatisfy` (> 0)
    fullest ← readIORef peak
    fullest `shouldSatisfy` (<= fromIntegral (arrays + packedOverlayBytes + 4096))
    fullest `shouldSatisfy` (>= fromIntegral (arrays - 4096))

  it "sizes a region's conversion by the runs it writes, records that touch under one value joined" $ do
    -- 32 touching mask records in each of 256 columns, as the store keeps them apart, make one run a column
    let region = RegionCoord 0 0 0
        records = [(column x y, fromIntegral z, fromIntegral z + 1, body (masked 5)) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
        part = maybe (error "the region does not pack") id (packTerrain palette region records)
        snapshot = RegionSnapshot (ArenaId 0) (Revision 1) (Revision 1) 1 source palette (Map.singleton region (RegionCopy (Just part) Nothing (RegionWork 0 0 0 0 0 0)))
    -- what the conversion asks its builder for: sized by the 8,192 records it would be 8,192 runs
    terrainCapacities palette region (const True) part `shouldBe` Just (256, 0, 256)
    case regionChanges snapshot region of
      PartReady changes → (changeIntervalCount changes, changeColumnCount changes) `shouldBe` (256, 256)
      _ → fail "not ready"

  it "holds, for a large builder left nearly empty, its run and column and no spare capacity" $ do
    let -- 192 KiB of run capacity, one run written, and only the finished changes kept
        sparse i = do
          builder ← stToIO (newChangesBuilder palette 1 0 8192) >>= either (fail . show) pure
          _ ← stToIO (appendChangeRun builder (column i 7) (either (error . show) id (mkZRange 0 1)) (masked 3)) >>= either (fail . show) pure
          stToIO (finishChanges builder) >>= either (fail . show) evaluate
    one ← sparse 0
    changeIntervalCount one `shouldBe` 1
    -- its own bytes, walked with the shared palette skipped
    held ← retBytes <$> retainedBy ["Palette"] [] one
    held `shouldSatisfy` (<= changesBytes one + packedOverlayBytes)
    -- a walk reads an array's length, not what a shortened large array keeps, so the live heap shows that: loosely, as the
    -- 192 KiB a value would keep is far past the slack
    retained 8 sparse >>= (`shouldSatisfy` (<= fromIntegral (changesBytes one + packedOverlayBytes + 4096)))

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
