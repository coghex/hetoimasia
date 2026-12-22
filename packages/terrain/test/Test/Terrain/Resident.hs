-- | Examples for sparse resident detail over function ground: explicit
-- coverage, separated and joined segments, refusals and accounting,
-- reconstruction from source plus retained removals across discard cycles,
-- independence from demand order, exact corner contents through every rebuild and read with what they cost, the measured cost
-- of ordinary detail, and the comparison with the independent model.
--
-- Every example stands on one function source built from ground stated as data
-- ("Test.Terrain.StatedSource"), held with every chunk its reads and edits
-- need; a read or an edit that answers 'Left' for the ground fails the example.
-- Expected values are literals or the model's reading of the same stated ground
-- ("Test.Terrain.Model"); the orders of demands are compared with each other.
module Test.Terrain.Resident (spec) where

import Control.Exception (evaluate)
import Control.Monad (foldM, forM, forM_)
import Data.List (sort)
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Set as Set
import GHC.Conc (getAllocationCounter)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource, materializeReusing)
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Resident hiding (materializeReusing, materializeReusingOrdinary)
import Hetoimasia.Terrain.Segment
import Hetoimasia.Terrain.Shape (Corner (..), allCorners)
import Hetoimasia.Terrain.Source (SourceSpec (..), defaultSourceLimits, mkSource)
import Test.Hspec
import Test.QuickCheck
import Test.Terrain.Heap (Reach (..), reachBeside)
import Test.Terrain.Model
import Test.Terrain.StatedSource (Region, withStatedHeld)

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

-- | Soil over stone, the ground of every example: stone, the named material, a
-- full block below level −3; soil, a full block, at levels −3 to 0; the sky at
-- level 1.
soilOverStoneGround ∷ StatedGround
soilOverStoneGround = StatedGround ["soil", "stone"] 1 [(-3, "stone", 15), (1, "soil", 15)] []

-- | Soil over stone held with the chunks of column region (0, 0) that its
-- stated levels meet, and any more listed. A level below −3, or at or above the
-- sky, needs no chunk.
withSoilOverStone ∷ [Region] → (∀ s. HeldSource s → r) → r
withSoilOverStone extra = withStatedHeld soilOverStoneGround ([(0, 0, -1), (0, 0, 0)] <> extra)

-- | The answer of a read or an edit over held ground, or the failure of the example.
held ∷ Either GroundFailure a → a
held = either (\e → error ("held ground failed: " <> show e)) id

-- | Materialize one request, failing the example on a refusal.
demand ∷ HeldSource s → Changes → (Palette, Resident) → (Integer, Integer, Integer, Integer) → (Palette, Resident)
demand ground changes (palette, resident) (x, y, lo, hi) =
  either (error . show) id (held (materialize 8192 ground changes palette resident (mustColumn x y) (mustRange lo hi)))

-- | No resident detail, and no material interned: a materialization interns the
-- materials it meets.
start ∷ (Palette, Resident)
start = (emptyPalette, emptyResident)

cellsOf ∷ Palette → Resident → Integer → Integer → [Integer] → [Maybe (Maybe (String, Int))]
cellsOf palette resident x y zs =
  [ either (error . show) (fmap fromCell) (residentCell palette resident (mustTile x y z))
  | z ← zs
  ]

remove ∷ HeldSource s → Changes → (Integer, Integer, Integer) → Changes
remove ground changes (x, y, z) = either (error . show) removeResult (held (removeCell limitless ground (mustTile x y z) changes))

spec ∷ Spec
spec = describe "Resident detail" $ do
  coverageSpec
  reconstructionSpec
  exactSpec
  ordinaryCostSpec
  modelSpec

coverageSpec ∷ Spec
coverageSpec = describe "explicit coverage" $ do
  it "keeps an unrequested cell unmaterialized, never air" $ withSoilOverStone [] $ \ground → do
    let (palette, resident) = demand ground emptyChanges start (0, 0, 0, 1)
    cellsOf palette resident 0 0 [0] `shouldBe` [Just (Just ("soil", 15))]
    cellsOf palette resident 0 0 [1, -1, 31, -4, lowest, highest] `shouldBe` replicate 6 Nothing
    cellsOf palette resident 1 0 [0] `shouldBe` [Nothing]
  it "creates a one-cell segment at great depth and does not fill the buried cells" $ withSoilOverStone [] $ \ground → do
    let (palette, resident) = demand ground emptyChanges start (0, 0, lowest + 5, lowest + 6)
        stats = residentStats resident
    (statSegments stats, statKnownCells stats, statPayloadBytes stats) `shouldBe` (1, 1, 3)
    cellsOf palette resident 0 0 [lowest + 4, lowest + 5, lowest + 6] `shouldBe` [Nothing, Just (Just ("stone", 15)), Nothing]
  it "does not materialize the gap between widely separated known segments" $ withSoilOverStone [] $ \ground → do
    let steps = [(0, 0, 0, 1), (0, 0, -(2 ^ (50 ∷ Int)), -(2 ^ (50 ∷ Int)) + 1), (0, 0, 2 ^ (60 ∷ Int), 2 ^ (60 ∷ Int) + 3), (0, 0, lowest, lowest + 1)]
        (palette, resident) = foldl (demand ground emptyChanges) start steps
        stats = residentStats resident
    (statSegments stats, statKnownCells stats) `shouldBe` (4, 1 + 1 + 3 + 1)
    cellsOf palette resident 0 0 [-1, -(2 ^ (50 ∷ Int)) + 1, 2 ^ (60 ∷ Int) - 1, 2 ^ (60 ∷ Int) + 3] `shouldBe` replicate 4 Nothing
  it "keeps two known cells of one region as two segments, and joins adjacent ones" $ withSoilOverStone [] $ \ground → do
    let (_, apart) = foldl (demand ground emptyChanges) start [(0, 0, 0, 1), (0, 0, 31, 32)]
        (_, joined) = foldl (demand ground emptyChanges) start [(0, 0, 0, 1), (0, 0, 2, 3), (0, 0, 1, 2)]
    map segmentLength (residentSegments apart (mustColumn 0 0)) `shouldBe` [1, 1]
    map segmentLength (residentSegments joined (mustColumn 0 0)) `shouldBe` [3]
  it "never lets a segment cross a vertical region boundary, on either side of zero" $ withSoilOverStone [] $ \ground → do
    let (palette, resident) = demand ground emptyChanges start (0, 0, -3, 4)
        lengthsOf col = map (\s → (axisValue (segmentStart s), segmentLength s)) (residentSegments resident col)
    lengthsOf (mustColumn 0 0) `shouldBe` [(-3, 3), (0, 4)]
    cellsOf palette resident 0 0 [-3, -1, 0, 3] `shouldBe` [Just (Just ("soil", 15)), Just (Just ("soil", 15)), Just (Just ("soil", 15)), Just Nothing]
    let (_, deep) = demand ground emptyChanges start (0, 0, -33, -31)
    map (\s → (axisValue (segmentStart s), segmentLength s)) (residentSegments deep (mustColumn 0 0)) `shouldBe` [(-33, 1), (-32, 1)]
  it "refuses an oversized request and a full palette, preserving the previous value" $ withSoilOverStone [] $ \ground → do
    let (palette, resident) = demand ground emptyChanges start (0, 0, 0, 1)
    held (materialize 8192 ground emptyChanges palette resident (mustColumn 0 0) (mustRange 0 8193)) `shouldBe` Left (MaterializeTooLarge 8193 8192)
    held (materialize 8192 ground emptyChanges palette resident (mustColumn 0 0) (mustRange 0 8192)) `shouldSatisfy` isRight'
    let full = foldl (\p i → either (error . show) snd (internMaterial (mustMaterial ("x" <> show i)) p)) emptyPalette [1 .. 4095 ∷ Int]
    held (materialize 8192 ground emptyChanges full emptyResident (mustColumn 0 0) (mustRange 0 1)) `shouldBe` Left (ResidentPalette PaletteFull)
    cellsOf palette resident 0 0 [0] `shouldBe` [Just (Just ("soil", 15))]
  it "reports payload, segment metadata and column index separately" $ withSoilOverStone [] $ \ground → do
    let (_, resident) = foldl (demand ground emptyChanges) start [(0, 0, 0, 1), (0, 0, -32, 0), (1, 1, 0, 1)]
        stats = residentStats resident
    (statColumns stats, statSegments stats, statKnownCells stats) `shouldBe` (2, 3, 34)
    statPayloadBytes stats `shouldBe` 3 + 8 + 3
    statMetadataBytes stats `shouldBe` 3 * 32 + 2 * columnIndexBytes
  where
    isRight' = either (const False) (const True)

reconstructionSpec ∷ Spec
reconstructionSpec = describe "reconstruction from source plus retained removals" $ do
  it "keeps every change when resident detail is discarded, then reconstructs the same answer" $ withSoilOverStone [] $ \ground → do
    let changes0 = remove ground emptyChanges (0, 0, 0)
        first = demand ground changes0 start (0, 0, -3, 2)
        dropped = (fst first, discardRange (mustColumn 0 0) (mustRange (-3) 2) (snd first))
        changes1 = remove ground changes0 (0, 0, -1)
        second = demand ground changes1 dropped (0, 0, -3, 2)
    residentColumns (snd dropped) `shouldBe` []
    cellsOf (fst second) (snd second) 0 0 [-3 .. 1]
      `shouldBe` [Just (Just ("soil", 15)), Just (Just ("soil", 15)), Just Nothing, Just Nothing, Just Nothing]
  it "survives repeated materialize / remove / discard / reconstruct cycles without resurrecting terrain" $ withSoilOverStone [] $ \ground → do
    let cycleStep (palette, resident, changes) z =
          let removed = remove ground changes (0, 0, z)
              (grown, loaded) = demand ground removed (palette, resident) (0, 0, -6, 2)
              dropped = discardRegion (RegionCoord 0 0 (-1)) (discardRegion (RegionCoord 0 0 0) loaded)
           in (grown, dropped, removed)
        (palette1, resident1, final) = foldl cycleStep (fst start, snd start, emptyChanges) [0, -1, -2, -1]
        (palette2, resident2) = demand ground final (palette1, resident1) (0, 0, -6, 2)
    residentColumns resident1 `shouldBe` []
    cellsOf palette2 resident2 0 0 [-6 .. 1]
      `shouldBe` [Just (Just ("stone", 15)), Just (Just ("stone", 15)), Just (Just ("stone", 15)), Just (Just ("soil", 15)), Just Nothing, Just Nothing, Just Nothing, Just Nothing]
  it "discards a region's detail and nothing else" $ withSoilOverStone [(1, 0, 0)] $ \ground → do
    let (palette, resident) = foldl (demand ground emptyChanges) start [(0, 0, 0, 1), (15, 15, -1, 0), (16, 0, 0, 1), (0, 0, 40, 41)]
        trimmed = discardRegion (RegionCoord 0 0 0) resident
    cellsOf palette trimmed 0 0 [0, 40] `shouldBe` [Nothing, Just Nothing]
    cellsOf palette trimmed 15 15 [-1] `shouldBe` [Just (Just ("soil", 15))]
    cellsOf palette trimmed 16 0 [0] `shouldBe` [Just (Just ("soil", 15))]
    discardRegion (RegionCoord maxBound maxBound maxBound) resident `shouldBe` resident
  it "trims a segment that straddles a discarded interval" $ withSoilOverStone [] $ \ground → do
    let (palette, resident) = demand ground emptyChanges start (0, 0, -3, 5)
        trimmed = discardRange (mustColumn 0 0) (mustRange 0 2) resident
    cellsOf palette trimmed 0 0 [-3, -1, 0, 1, 2, 4] `shouldBe` [Just (Just ("soil", 15)), Just (Just ("soil", 15)), Nothing, Nothing, Just Nothing, Just Nothing]
    map (\s → (axisValue (segmentStart s), segmentLength s)) (residentSegments trimmed (mustColumn 0 0)) `shouldBe` [(-3, 3), (2, 3)]
    discardColumn (mustColumn 0 0) trimmed `shouldBe` emptyResident
  it "yields the same known values whatever order the demands arrive in" $ withSoilOverStone [] $ \ground → do
    let changes = foldl (remove ground) emptyChanges [(0, 0, 0), (0, 0, -2), (1, 0, -1)]
        demands = [(0, 0, -4, 2), (0, 0, 40, 45), (1, 0, -3, 1), (0, 0, 0, 3), (1, 0, 0, 5), (0, 1, 7, 8)]
        outcome order =
          let (p, r) = foldl (demand ground changes) start order
           in ( [ (col, [(axisValue (segmentStart s), segmentLength s) | s ← residentSegments r col])
                | col ← residentColumns r
                ]
              , [cellsOf p r x y [-6 .. 50] | (x, y) ← [(0, 0), (1, 0), (0, 1)]]
              )
    forM_ [reverse demands, drop 2 demands <> take 2 demands, sort demands] $ \order →
      outcome order `shouldBe` outcome demands

-- | A solid of these corners, each with its material and fill.
corners ∷ [(Corner, String, CornerFill)] → Cell
corners assigned = either (error . show) id (mkCornerCell [(corner, mustMaterial name, fill) | (corner, name, fill) ← assigned])

-- | The retained cells of the exact examples, by level of column (0, 0) over soil over stone, whose sky is level 1: mixed
-- materials in the stone's top, a partial fill in the soil, and in the source's air a pair of equal cells, an ordinary solid
-- beside them and a cell at the last level of the region.
exactCells ∷ [(Integer, Cell)]
exactCells =
  [ (-4, corners [(NorthWest, "stone", FullCorner), (SouthEast, "gravel", FullCorner)])
  , (0, corners [(NorthEast, "soil", PartialCorner 15)])
  , (5, pile)
  , (6, pile)
  , (7, cellOf "gravel" 15)
  , (31, corners [(NorthWest, "soil", FullCorner), (NorthEast, "stone", PartialCorner 1), (SouthEast, "gravel", PartialCorner 8), (SouthWest, "clay", FullCorner)])
  ]
  where
    pile = corners [(corner, "gravel", PartialCorner 4) | corner ← allCorners]

exactChanges ∷ Changes
exactChanges = either (error . show) id (changesFromRuns limitless [(mustColumn 0 0, mustRange z (z + 1), Exact cell) | (z, cell) ← exactCells])

-- | The whole cell of a level of column (0, 0) under 'exactChanges'.
wholeAt ∷ Integer → Cell
wholeAt z = fromMaybe source (lookup z exactCells)
  where
    source
      | z >= 1 = Air
      | z >= -3 = cellOf "soil" 15
      | otherwise = cellOf "stone" 15

exactSpec ∷ Spec
exactSpec = describe "exact corner contents" $ do
  it "are the resolved cells after fresh materialization, reuse, patches, an interior discard and reconstruction, while a held old version keeps its own" $
    withSoilOverStone [] $ \ground → do
      let column = mustColumn 0 0
          known (palette, resident) = [(z, cell) | z ← [-8 .. 40], Just cell ← [either (error . show) id (residentCell palette resident (mustTile 0 0 z))]]
          stated levels = [(z, wholeAt z) | z ← levels]
          fresh = demand ground exactChanges start (0, 0, -6, 36)
          grown = foldl (demand ground exactChanges) start [(0, 0, -5, 1), (0, 0, 6, 8), (0, 0, 31, 32)]
          reusing source (palette, resident) lo hi = materializeReusing 64 source exactChanges palette resident [(column, mustRange lo hi)]
          done = either (error . show) id . held
          ordinary = demand ground emptyChanges start (0, 0, -6, 36)
          patch (palette, resident) (z, cell) = either (error . show) id (patchResidentCell palette resident column (fromInteger z) cell)
          patched = foldl patch ordinary exactCells
          (freshPalette, freshDetail) = fresh
          interior = (freshPalette, discardRange column (mustRange 1 6) freshDetail)
      known fresh `shouldBe` stated [-6 .. 35]
      either (error . show) known (held (materializeColumns 64 ground exactChanges emptyPalette emptyResident [(column, mustRange (-6) 3), (column, mustRange 3 36)])) `shouldBe` stated [-6 .. 35]
      known grown `shouldBe` stated ([-5 .. 0] <> [6, 7, 31])
      known (done (reusing ground grown (-6) 36)) `shouldBe` stated [-6 .. 35]
      known patched `shouldBe` stated [-6 .. 35]
      -- the detail of either side of the hole survives it, half of the pair included, and the changes give the rest back
      known interior `shouldBe` stated ([-6 .. 0] <> [6 .. 35])
      known (demand ground exactChanges interior (0, 0, 1, 6)) `shouldBe` stated [-6 .. 35]
      -- the region's own discard takes its detail and no other region's
      known (freshPalette, discardRegion (RegionCoord 0 0 0) freshDetail) `shouldBe` stated ([-6 .. -1] <> [32 .. 35])
      -- a patch outside known coverage makes no detail and assigns no material
      patch start (4, wholeAt 5) `shouldBe` start
      let (_, cleared) = foldl (\version (z, _) → patch version (z, Air)) fresh exactCells
      sum (map segmentExactLevels (residentSegments cleared column)) `shouldBe` 0
      known fresh `shouldBe` stated [-6 .. 35]
      -- known levels are kept without their chunk, which a level not known still needs
      withStatedHeld soilOverStoneGround [(0, 0, 0)] $ \above → do
        known (done (reusing above grown (-5) 36)) `shouldBe` stated [-5 .. 35]
        either (const True) (const False) (materialize 64 above exactChanges (fst grown) (snd grown) column (mustRange (-5) 36)) `shouldBe` True
  it "are told by every packed read from air and from an unknown level, and ordinary levels beside them still answer" $
    withSoilOverStone [] $ \ground → do
      let (palette, resident) = demand ground exactChanges start (0, 0, 0, 32)
          at z = residentPacked resident (mustTile 0 0 z)
          packed z = either (error . show) id (packCell palette (wholeAt z))
          segment = either error id (maybe (Left "no segment") Right (residentSegmentAt resident (mustColumn 0 0) 0))
          level = segmentStart . either (error . show) id . (`buildSegment` [packedAir]) . axisOf
          axisOf z = let TileCoord _ _ axis = mustTile 0 0 z in axis
      [at z | z ← [0, 5, 31]] `shouldBe` replicate 3 PackedNeedsDetail
      [at z | z ← [1, 4, 7, 30]] `shouldBe` map (PackedValue . packed) [1, 4, 7, 30]
      [at z | z ← [-1, 32]] `shouldBe` replicate 2 PackedAbsent
      (segmentLookup segment (level 6), segmentLookup segment (level 8), segmentLookup segment (level 32)) `shouldBe` (PackedNeedsDetail, PackedValue packedAir, PackedAbsent)
      (segmentCells segment, segmentRunWords segment) `shouldBe` (Left DetailNeeded, Left DetailNeeded)
      (segmentSlice segment 1 5, segmentSlice segment 4 6, segmentSlice segment 32 40) `shouldBe` (Right (Just (level 1, replicate 4 packedAir)), Left DetailNeeded, Right Nothing)
      segmentWholeCells palette segment `shouldBe` Right (map wholeAt [0 .. 31])
      segmentWholeSlice palette segment 5 8 `shouldBe` Right (Just (level 5, map wholeAt [5, 6, 7]))
      (segmentWholeSlice palette segment 32 40, segmentCell palette segment (level 31), segmentCell palette segment (level 32)) `shouldBe` (Right Nothing, Right (Just (wholeAt 31)), Right Nothing)
      -- a packed update replaces its own level's contents and keeps the others'
      let updated = either (error . show) id (updateSegment segment [(level 5, packedAir)])
      segmentWholeCells palette updated `shouldBe` Right [if z == 5 then Air else wholeAt z | z ← [0 .. 31]]
      updateSegment segment [(level 5, packedAir), (level 32, packedAir)] `shouldBe` Left (LevelNotInSegment 32)
  it "intern every corner's material up to index 4095, and are refused whole when a later corner's does not fit, or over a recipe" $
    withSoilOverStone [] $ \ground → do
      let column = mustColumn 0 0
          filled n = foldl (\p name → either (error . show) snd (internMaterial (mustMaterial name) p)) emptyPalette (["soil", "stone"] <> ["x" <> show i | i ← [3 .. n ∷ Int]])
          top = wholeAt 31
          load palette = held (materialize 64 ground exactChanges palette emptyResident column (mustRange 31 32))
      -- gravel and clay, the third and fourth corners, take the last two indices
      (palette, resident) ← either (fail . show) pure (load (filled 4093))
      (paletteIndex palette (mustMaterial "stone"), paletteIndex palette (mustMaterial "clay")) `shouldBe` (Just 2, Just 4095)
      residentCell palette resident (mustTile 0 0 31) `shouldBe` Right (Just top)
      -- a palette that lacks only the last corner's material reads none of the cell
      residentCell (filled 4094) resident (mustTile 0 0 31) `shouldBe` Left (UnassignedIndex 4095)
      load (filled 4094) `shouldBe` Left (ResidentPalette PaletteFull)
      let (known, detail) = either (error . show) id (held (materialize 64 ground emptyChanges (filled 4094) emptyResident column (mustRange 30 32)))
      patchResidentCell known detail column 31 top `shouldBe` Left (ResidentPalette PaletteFull)
      let recipe = either (error . show) id (mkSource defaultSourceLimits (SourceSpec ["soil"] [] []))
          recipeLoad lo hi = materialize 64 recipe exactChanges emptyPalette emptyResident column (mustRange lo hi)
          refused = either Just (const Nothing)
          notPacked = case wholeAt 5 of
            CornerExact contents → Just (ResidentPalette (ExactCornersNotPacked contents))
            _ → Nothing
      refused (recipeLoad 1 8) `shouldBe` notPacked
      refused (materializeColumns 64 recipe exactChanges emptyPalette emptyResident [(column, mustRange 1 3), (column, mustRange 3 8)]) `shouldBe` notPacked
      refused (recipeLoad 7 9) `shouldBe` Nothing
  it "cost 4 bytes and 8 a level over the ordinary encoding, at most 328, and leave a segment as an ordinary build once the last is gone" $
    withStatedHeld everyEncodingGround [(0, 0, 0)] $ \ground → do
      let column = mustColumn 0 0
          (palette0, ordinary) = either (error . show) id (held (materialize 32 ground emptyChanges emptyPalette emptyResident column (mustRange 0 32)))
          -- each level keeps its own material and shape, so the ordinary encoding beside the detail stays the dense one
          partial z = corners [(corner, if even z then "clay" else "soil", if corner == SouthWest then PartialCorner 3 else FullCorner) | corner ← allCorners]
          set value levels resident = foldl (\r z → snd (either (error . show) id (patchResidentCell palette0 r column (fromInteger z) (value z)))) resident levels
          block z = cellOf (if even z then "clay" else "soil") 15
          charged resident = let stats = residentStats resident in (statPayloadBytes stats, statMetadataBytes stats)
          segmentOf resident = maybe (error "no segment") id (residentSegmentAt resident column 0)
      charged ordinary `shouldBe` (68, 32 + columnIndexBytes)
      forM_ [1 .. 32] $ \k → do
        let exceptional = set partial (take k [31, 30 ..]) ordinary
        (k, charged exceptional, segmentExactLevels (segmentOf exceptional)) `shouldBe` (k, (68 + 4 + 8 * k, 48 + columnIndexBytes), k)
      let one = set partial [31] ordinary
          full = set partial [0 .. 31] ordinary
          restored = set block [31, 30 .. 0] full
      (exactDetailBytes 32, maxExactSegmentPayloadBytes, segmentPayloadBytes (segmentOf full)) `shouldBe` (260, 328, 328)
      segmentWholeCells palette0 (segmentOf full) `shouldBe` Right (map partial [0 .. 31 ∷ Integer])
      restored `shouldBe` ordinary
      reaches ← forM [("ordinary", ordinary), ("one exceptional level", one), ("32 exceptional levels", full), ("restored", restored)] $ \(name, resident) → do
        reach ← reachBeside palette0 (segmentOf resident)
        putStrLn ("a segment, " <> name <> ": payload " <> show (segmentPayloadBytes (segmentOf resident)) <> " B, metadata " <> show (segmentMetadataBytes (segmentOf resident)) <> " B, retained heap " <> show (reachBytes reach) <> " B")
        pure reach
      map (\r → (reachUnevaluated r, reachFunctions r)) reaches `shouldBe` replicate 4 (0, 0)
      case map reachBytes reaches of
        [plain, single, every, back] → do
          back `shouldBe` plain
          -- a level keeps nothing outside its eight bytes; the array's last index is an object of 16 once it is not a small one
          every - single `shouldSatisfy` (<= 31 * 8 + 16)
        _ → expectationFailure "four segments were measured"

-- | Ordinary ground with a segment of each encoding in every column: stone (a uniform solid) in levels −32 to −1, two
-- materials in turn (dense) in 0 to 31, and soil under air (runs) in 32 to 63.
everyEncodingGround ∷ StatedGround
everyEncodingGround =
  StatedGround ["stone", "soil", "clay"] 48 ((0, "stone", 15) : [(z + 1, if even z then "clay" else "soil", 15) | z ← [0 .. 31]] <> [(48, "soil", 15)]) []

ordinaryCostSpec ∷ Spec
ordinaryCostSpec = describe "the cost of ordinary detail" $
  it "is 3, 68 and 8 payload bytes for a column's uniform, dense and runs segments and 32 metadata bytes for each, retained with nothing unevaluated" $
    withStatedHeld everyEncodingGround [(0, 0, -1), (0, 0, 0), (0, 0, 1)] $ \ground → do
      let columns = [mustColumn x y | x ← [0 .. 15], y ← [0 .. 15]]
          over lo hi = [(column, mustRange lo hi) | column ← columns]
          checked answer = either (error . show) id (held answer)
          measured name shared build = do
            began ← getAllocationCounter
            resident ← evaluate (build ())
            ended ← getAllocationCounter
            reach ← reachBeside shared resident
            let stats = residentStats resident
            putStrLn (name <> ": payload " <> show (statPayloadBytes stats) <> " B, metadata " <> show (statMetadataBytes stats) <> " B, retained heap " <> show (reachBytes reach) <> " B, allocated building " <> show (began - ended) <> " B")
            pure (resident, (statPayloadBytes stats, statMetadataBytes stats, reachUnevaluated reach, reachFunctions reach))
      (palette, _) ← evaluate (checked (materialize 96 ground emptyChanges emptyPalette emptyResident (mustColumn 0 0) (mustRange (-32) 64)))
      let ordinary = (256 * (3 + 68 + 8), 256 * (3 * 32 + columnIndexBytes), 0, 0)
      (fresh, freshCost) ← measured "ordinary held build, fresh" palette (\_ → snd (checked (materializeColumns 96 ground emptyChanges palette emptyResident (over (-32) 64))))
      let gapped = foldl (\r column → discardRange column (mustRange (-20) 40) r) fresh columns
      _ ← evaluate gapped
      (reused, reusedCost) ← measured "ordinary held build, reused around a gap" palette (\_ → snd (checked (materializeReusing 96 ground emptyChanges palette gapped (over (-32) 64))))
      let patchAll value r = foldl (\acc column → either (error . show) id (replaceResidentCell acc column 7 value)) r columns
      (patched, _) ← measured "ordinary cells patched" palette (\_ → patchAll packedAir fresh)
      (_, _) ← measured "ordinary detail trimmed" palette (\_ → foldl (\r column → discardRange column (mustRange (-20) 40) r) fresh columns)
      freshCost `shouldBe` ordinary
      reusedCost `shouldBe` ordinary
      reused `shouldBe` fresh
      patched `shouldNotBe` fresh

-- | The known-set bookkeeping of a random sequence of demands and discards must
-- match the independent model, and every known value must match source plus
-- removals at the moment it was last reconstructed.
modelSpec ∷ Spec
modelSpec = describe "against the independent model" $
  it "tracks exactly the requested cells through random demands, removals and discards" $
    withSoilOverStone [] $ \ground → withNumTests 200 $ property $ forAll (listOf genAction) $ \actions →
      case foldM (apply ground) (fst start, snd start, emptyChanges, Set.empty, []) actions of
        Left message → counterexample message False
        Right _ → property True
  where
    apply ground (palette, resident, changes, known, removals) action = case action of
      RemoveAt cell@(x, y, z) → do
        let changes' = remove ground changes cell
        -- forced, so that an edit that answers 'Left' fails the example even when no demand follows it
        changes' `seq` pure (palette, resident, changes', known, if isJust (statedCell soilOverStoneGround removals (x, y, z)) then (x, y, z, z + 1) : removals else removals)
      DemandAt x y lo hi → do
        let (palette', resident') = demand ground changes (palette, resident) (x, y, lo, hi)
            known' = Set.union known (Set.fromList [(x, y, z) | z ← [lo .. hi - 1]])
        check palette' resident' known' removals (Just (x, y, lo, hi))
        pure (palette', resident', changes, known', removals)
      DiscardAt x y lo hi → do
        let resident' = discardRange (mustColumn x y) (mustRange lo hi) resident
            known' = Set.filter (\(kx, ky, kz) → not (kx == x && ky == y && kz >= lo && kz < hi)) known
        check palette resident' known' removals Nothing
        pure (palette, resident', changes, known', removals)
    check palette resident known removals fresh =
      forM_ [(x, y, z) | x ← [0, 1], y ← [0, 1], z ← [-12 .. 12]] $ \(x, y, z) →
        case (Set.member (x, y, z) known, either (const Nothing) id (residentCell palette resident (mustTile x y z))) of
          (True, Nothing) → Left ("known cell " <> show (x, y, z) <> " is unmaterialized")
          (False, Just _) → Left ("unrequested cell " <> show (x, y, z) <> " is materialized")
          (True, Just value)
            | Just (fx, fy, lo, hi) ← fresh, fx == x, fy == y, lo <= z, z < hi
            , fromCell value /= statedCell soilOverStoneGround removals (x, y, z) →
                Left ("stale cell " <> show (x, y, z))
          _ → Right ()

data Action
  = RemoveAt (Integer, Integer, Integer)
  | DemandAt Integer Integer Integer Integer
  | DiscardAt Integer Integer Integer Integer
  deriving stock (Show)

genAction ∷ Gen Action
genAction =
  oneof
    [ RemoveAt <$> ((,,) <$> choose (0, 1) <*> choose (0, 1) <*> choose (-6, 6))
    , range DemandAt
    , range DiscardAt
    ]
  where
    range ctor = do
      x ← choose (0, 1)
      y ← choose (0, 1)
      lo ← choose (-12, 11)
      width ← choose (1, 14)
      pure (ctor x y lo (lo + width))
