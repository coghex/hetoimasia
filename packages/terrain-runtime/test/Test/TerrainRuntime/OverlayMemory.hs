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
import Data.IORef (newIORef, readIORef)
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Hetoimasia.Terrain.Cell (Cell (..), Column, MaterialId, mkColumn, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, composeTile, mkLocalCoord, tileCoord)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy
import Hetoimasia.Terrain.Runtime.Backed.Surface (changesOfGathered, surfaceHighest)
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

-- | The column a read of the 8,192 levels answers, as the service answers it, with every run of the answer evaluated.
answered ∷ Changes → Column → IO (Either Q.QueryError [Q.Run])
answered changes c = do
  let answer = Q.columnRuns Q.defaultQueryLimits source changes c (either (error . show) id (mkZRange 0 8192))
  _ ← evaluate (either (const 0) length answer)
  pure answer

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

  it "delivers an 8,192-level column of alternating runs within the reader credit, and still refuses it as too many runs" $ do
    let read' i = do
          let c = column i 1
          kept ← gathered (alternating masked exact c 8192)
          changes ← changesOf kept
          answer ← answered changes c
          pure (kept, changes, answer)
    (_, _, refused) ← read' 0
    refused `shouldBe` Left (Q.TooManyRuns 1024)
    retained 1 read' >>= (`shouldSatisfy` (<= credit))

  it "delivers a column that gathers 8,192 runs and answers 1,024 within the reader credit" $ do
    -- eight records of one value at a time: the store holds them apart, and the answer and the overlay join them
    let read' i = do
          let c = column i 2
          kept ← gathered [(c, z, if even (z `div` 8) then air 0 else masked 1) | z ← [0 .. 8191]]
          changes ← changesOf kept
          answer ← answered changes c
          pure (kept, changes, answer)
    (kept, _, answer) ← read' 0
    (packedRunCount kept, length <$> answer) `shouldBe` (8192, Right 1024)
    retained 1 read' >>= (`shouldSatisfy` (<= credit))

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
      writing ← retained 1 (\_ → stToIO (newChangesBuilder (siPalette ident) 256 0 256))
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
    held ← retained 4 (\_ → case regionChanges snapshot region of PartReady found → evaluate found; _ → fail "not ready")
    held `shouldSatisfy` (<= fromIntegral (changesBytes changes + packedOverlayBytes))