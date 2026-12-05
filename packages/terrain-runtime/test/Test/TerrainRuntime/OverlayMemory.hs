-- | What a reader's overlay really holds: the live heap of the packed form against the fixed cost of its runs and columns,
-- and of each reader's answer at its own boundary against what admission reserves for it.
--
-- Each figure is the growth of the live heap a major collection leaves while the structures are held, as "Test.TerrainRuntime.Store.Memory"
-- measures, so it runs alone on one capability. Inputs are made inside what is measured and depend on the instance's number, so nothing
-- is shared between instances or kept from before the first reading.
module Test.TerrainRuntime.OverlayMemory (spec) where

import Control.Concurrent.STM (atomically)
import Control.Exception (evaluate)
import Control.Monad (foldM, forM, forM_)
import Control.Monad.ST (stToIO)
import qualified Data.ByteString.Short as SBS
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import System.IO.Unsafe (unsafePerformIO)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Hetoimasia.Terrain.Cell (Cell (..), Column, MaterialId, mkColumn, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, composeTile, mkLocalCoord, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Resident (emptyResident, materialize)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, columnRunsGathered, surfaceHighest)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Admission (readerPinnedCacheBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity (..))
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Source (LayerSpec (..), Source, SourceSpec (..), defaultSourceLimits, mkSource)
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.ExactRegional (commitRecords)
import Test.TerrainRuntime.Isolation (assertSequential)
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
-- levels, the run a fold decodes and 1,024 returned runs.
columnCharge ∷ Double
columnCharge = fromIntegral (8192 * 24 + 48 + gatheredOverheadBytes 8192 1 - gatheredStepBytes + gatheredFoldBytes + 1024 * toInteger Q.returnedRunBytes)

credit ∷ Double
credit = fromIntegral readerPinnedCacheBytes

-- | One shape of overlay: its air runs, other runs and columns, and its runs for an instance.
data Shape = Shape String Int Int Int (Int → [(Column, Int, ChangeRun)])

shapes ∷ [(Shape, Int)]
shapes =
  [ (Shape "one air run" 1 0 1 (\i → [(column i 0, 0, air 0)]), 2000)
  , (Shape "one mask run" 0 1 1 (\i → [(column i 0, 0, masked 0)]), 2000)
  , (Shape "one exact run" 0 1 1 (\i → [(column i 0, 0, exact 0)]), 2000)
  , (Shape "256 columns of one run each" 128 128 256 (\i → [(column (i * 256 + x) 0, 0, if even x then air x else exact x) | x ← [0 .. 255]]), 40)
  , (Shape "a column of one chunk, 64 runs" 32 32 1 (\i → alternating air masked (column i 0) 64), 400)
  , (Shape "a column one run past a chunk, 65 runs" 33 32 1 (\i → alternating air masked (column i 0) 65), 400)
  , (Shape "8,192 mask and exact runs" 0 8192 1 (\i → alternating masked exact (column i 0) 8192), 8)
  , (Shape "8,192 air and mask runs" 4096 4096 1 (\i → alternating air masked (column i 0) 8192), 8)
  , (Shape "256 touching runs of air under two names" 1 0 1 (\i → [(column i 0, z, if even z then air 0 else Exact Air) | z ← [0 .. 255]]), 400)
  ]

spec ∷ Spec
spec = describe "what a reader's overlay holds" $ do
  it "takes at most its fixed cost for each run and column and one fixed overhead, whatever its shape" $
    forM_ shapes $ \(Shape name airs others columns runs, n) → do
      let cost = airs * changeIntervalBytes + others * replacementRunBytes + columns * changeColumnBytes
      one ← packed (runs 0)
      (name, changeIntervalCount one, changeColumnCount one, changesBytes one) `shouldBe` (name, airs + others, columns, cost)
      held ← retained n (\i → packed (runs i))
      (name, held) `shouldSatisfy` (\(_, h) → h <= fromIntegral (cost + packedOverlayBytes))
      -- the reading is of the runs themselves
      (name, held) `shouldSatisfy` (\(_, h) → h >= fromIntegral (airs * changeIntervalBytes + others * replacementRunBytes))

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
    -- an answer nobody has traversed, with the runs it was folded from let go: 96 bytes a run and no more
    alone ← retained 1 (\i → read' i >>= \(_, found) → either (fail . show) evaluate found)
    alone `shouldSatisfy` (<= 1024 * fromIntegral Q.returnedRunBytes + 1024)
    alone `shouldSatisfy` (>= 1024 * 88)
    -- the largest returned-run limit construction accepts, with an answer of exactly that many runs
    let atBound i = do
          runs ← gathered [(column i 4, z, if z < 2887 && even z then masked 0 else exact 1) | z ← [0 .. 8191]]
          let found = Q.columnRunsOf (Q.QueryLimits 2888 8192) source (column i 4) (either (error . show) id (mkZRange 0 8192)) (columnRunsGathered runs)
          _ ← evaluate (either (const 0) length found)
          pure (runs, found)
    (_, widest) ← atBound 0
    length <$> widest `shouldBe` Right 2888
    retained 1 atBound >>= (`shouldSatisfy` (<= credit))
    -- the fold at its fullest, read as it takes the last gathered run: the runs, the answer so far and the run in hand
    unbuilt ← live
    kept' ← gather' 3
    peak ← newIORef (0 ∷ Double)
    let watched !n (run : rest)
          | n == (8191 ∷ Int) = unsafePerformIO (live >>= \now → writeIORef peak (fromIntegral now - fromIntegral unbuilt) >> pure (run : rest))
          | otherwise = run : watched (n + 1) rest
        watched _ [] = []
    _ ← evaluate (either (const 0) length (Q.columnRunsOf Q.defaultQueryLimits source (column 3 2) (either (error . show) id (mkZRange 0 8192)) (watched 0 (columnRunsGathered kept'))))
    fullest ← readIORef peak
    packedRunCount kept' `shouldBe` 8192
    fullest `shouldSatisfy` (>= 8192 * 24 + 1000 * 80)
    fullest `shouldSatisfy` (<= columnCharge + 4096)

  it "delivers a cell, and a surface that keeps 8,193 runs, within the reader credit" $ do
    let cell i = do
          let c = column i 3
          kept ← gathered [(c, 0, exact 0)]
          changes ← changesOf kept
          found ← evaluate (Q.cellAt source changes (either (error . show) id (tileCoord (toInteger i) 3 0)))
          pure (kept, changes, found)
        surface i = do
          let c = column i 4
          -- the nearest run below the window of 8,192 levels, and a run for each of its levels
          kept ← gathered ((c, -2, air 0) : alternating masked exact c 8192)
          found ← evaluate (surfaceHighest source c (Just 8192) kept)
          pure (kept, found)
    (_, _, found) ← cell 0
    found `shouldBe` CornerSolid material (mask 1)
    (kept, top) ← surface 0
    (packedRunCount kept, top == Nothing) `shouldBe` (8193, False)
    retained 200 cell >>= (`shouldSatisfy` (<= credit))
    retained 1 surface >>= (`shouldSatisfy` (<= credit))

  it "answers a column with runs that keep nothing of the overlay they were read from" $ do
    let narrow i = do
          let c = column i 5
          changes ← packed (alternating masked exact c 8192)
          -- the answer's list is looked at as an answer's strict field does, and no further, as one nobody has taken is
          either (fail . show) evaluate (Q.columnRuns Q.defaultQueryLimits source changes c (either (error . show) id (mkZRange 0 4)))
    found ← narrow 0
    length found `shouldBe` 4
    held ← retained 8 narrow
    -- four runs, not the 196,608 bytes of the overlay's
    held `shouldSatisfy` (< 1024)

  it "holds a load of 16 x 16 x 1, as its gather writes it, within the 18,432 bytes of runs its scratch reserves" $
    H.withEnv $ \env → do
      let ident = Scenes.identFor Scenes.yard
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
      -- the arrays the gather allocates at its first step and holds while it reads, at the capacities it gives them
      writing ← retained 8 (\_ → stToIO (newChangesBuilder (siPalette ident) 256 0 256))
      -- what the load holds while it gathers and while its overlay is delivered, against the reservations it holds then:
      -- the reader's credit and the job's scratch (its frame, four bytes a decoded cell and the runs)
      let credits = fromIntegral readerPinnedCacheBytes + fromIntegral (256 + 4 * 256 + reserved)
      unstarted ← live
      (pinned, g0) ← either (fail . show) pure (startGatherChanges store ranges)
      state ← newIORef (g0, Nothing)
      let stepping peak = do
            g ← fst <$> readIORef state
            (g', p) ← stepGather io OwnerRunning pinned g
            writeIORef state (g', case p of GChanges changes _ → Just changes; _ → Nothing)
            peak' ← max peak . subtract (fromIntegral unstarted) . fromIntegral <$> (live ∷ IO Word64)
            case p of
              GMore → stepping peak'
              GBlocked wait → atomically wait >> stepping peak'
              GChanges _ _ → pure peak'
              _ → fail "the load's gather did not end with its overlay"
      gathering ← stepping (0 ∷ Double)
      gathering `shouldSatisfy` (<= credits)
      -- delivery: every column of the overlay is read into resident detail while the gather is still held
      delivered ← readIORef state >>= \case
        (_, Just changes) →
          either (fail . show) (evaluate . snd) $
            foldM (\(pal, resident) c → materialize 32 source changes pal resident c (either (error . show) id (mkZRange 0 1))) (siPalette ident, emptyResident) columns
        _ → fail "no overlay was gathered"
      delivering ← subtract (fromIntegral unstarted) . fromIntegral <$> (live ∷ IO Word64)
      _ ← evaluate delivered
      _ ← readIORef state
      delivering `shouldSatisfy` (<= (credits ∷ Double))
      writing `shouldSatisfy` (<= fromIntegral reserved)
      held ← retained 4 (const load)
      held `shouldSatisfy` (<= fromIntegral reserved)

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
    -- a snapshot of its own for each instance, so no conversion is shared between them
    let own i = do
          let shifted = [(column x y, fromIntegral z, fromIntegral z + 1, body (kinds (x + 2 * y + z + i))) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
              part = maybe (error "the region does not pack") id (packTerrain palette region shifted)
          pure (RegionSnapshot (ArenaId 0) (Revision 1) (Revision 1) 1 source palette (Map.singleton region (RegionCopy (Just part) Nothing (RegionWork 0 0 0 0 0 0))))
    snapshots ← newIORef =<< traverse own [1 .. 4]
    inputs ← readIORef snapshots
    held ← retained 4 (\i → case regionChanges (inputs !! (i - 1)) region of PartReady found → evaluate found; _ → fail "not ready")
    held `shouldSatisfy` (<= fromIntegral (8192 * replacementRunBytes + 256 * 32 + packedOverlayBytes))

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
