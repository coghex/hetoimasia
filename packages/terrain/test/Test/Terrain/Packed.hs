-- | The packed form of an overlay answers every question as the map form of the same runs does.
--
-- The examples that read ground read a function source built from ground stated
-- as data ("Test.Terrain.StatedSource"), held with the chunk of every column
-- they read; a read that answers 'Left' fails the example. The rest build no
-- ground.
module Test.Terrain.Packed (spec) where

import Control.Monad (forM_)
import Control.Monad.ST (runST)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial, maxPaletteEntries)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, allCorners, mkCornerMask)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck
import Test.Terrain.Model (StatedGround (..))
import Test.Terrain.StatedSource (withStatedHeld)

material ∷ String → MaterialId
material = either (error . show) id . mkMaterialId

stone, soil, strange ∷ MaterialId
stone = material "stone"
soil = material "soil"
strange = material "strange"

palette ∷ Palette
palette = either (error . show) id (internMaterial stone emptyPalette >>= internMaterial soil . snd >>= Right . snd)

-- | The ground the readers read: stone, the named material, a full block below
-- level 6; air at levels 6 to 8; soil with corner mask 3 at levels 9 to 11; the
-- sky at level 12.
packedGround ∷ StatedGround
packedGround = StatedGround ["stone", "soil"] 12 [(6, "stone", 15), (9, "stone", 0), (12, "soil", 3)] []

-- | That ground held with the chunk of every column of 'places' that its
-- stated levels meet: levels 0 to 31 of their column regions.
withSource ∷ (∀ s. HeldSource s → r) → r
withSource = withStatedHeld packedGround [(x `div` 16, y `div` 16, 0) | (x, y) ← [(-3, 2), (0, 0), (5, -4)]]

-- | The answer of a read over held ground, or the failure of the example.
held ∷ Either GroundFailure a → a
held = either (\e → error ("a read over held ground failed: " <> show e)) id

column ∷ Integer → Integer → Column
column x y = either (error . show) id (mkColumn x y)

places ∷ [(Integer, Integer)]
places = [(-3, 2), (0, 0), (0, 1), (5, -4)]

columns ∷ [Column]
columns = map (uncurry column) places

mask ∷ Int → CornerMask
mask n = either (error . show) id (mkCornerMask n)

-- | A column's run from a generated choice, including the two that hold air under another name.
values ∷ [ChangeRun]
values =
  [ Tagged ReplaceAir
  , Tagged (ReplaceMask (mask 0))
  , Tagged (ReplaceMask (mask 5))
  , Tagged (ReplaceMask (mask 15))
  , Exact Air
  , Exact (CornerSolid soil (mask 0))
  , Exact (CornerSolid soil (mask 9))
  , Exact (CornerSolid stone (mask 15))
  , Exact (CornerSolid soil (mask 12))
  , Exact (contents [(NorthWest, stone, FullCorner), (SouthWest, soil, PartialCorner 15)])
  , Exact (contents [(NorthWest, stone, FullCorner), (SouthWest, soil, PartialCorner 14)])
  , Exact (contents [(NorthEast, soil, PartialCorner 1)])
  , Exact (contents [(corner, m, FullCorner) | (corner, m) ← zip allCorners [soil, soil, stone, soil]])
  ]

-- | The cell of a set of corner assignments that must be accepted.
contents ∷ [(Corner, MaterialId, CornerFill)] → Cell
contents = either (error . show) id . mkCornerCell

range ∷ Integer → Integer → ZRange
range lo hi = either (error . show) id (mkZRange lo hi)

-- | Some columns, in any order, each with ascending disjoint runs, as a store holds them.
genRuns ∷ Gen [(Column, ZRange, ChangeRun)]
genRuns = do
  chosen ← shuffle columns >>= sublistOf
  concat <$> traverse (\c → go c (-2) <$> listOf ((,,) <$> choose (0, 2) <*> choose (1, 3) <*> elements values)) chosen
  where
    go _ _ [] = []
    go c z ((gap, width, run) : rest) = let lo = z + gap in (c, range lo (lo + width), run) : go c (lo + width) rest

-- | Every answer a reader takes from changes, and the counts they are accounted by.
answers ∷ HeldSource s → Changes → ([Cell], [Either QueryError [Run]], [Maybe Occupied], [(Column, [(ZRange, Replacement)], [(ZRange, Cell)], [ZRange])], [Int], [Column], [Column])
answers source changes =
  ( [held (cellAt source changes (tile place z)) | place ← places, z ← [-4 .. 40]]
  , [held (columnRuns limits source changes c (range (-4) 40)) | c ← columns, limits ← [defaultQueryLimits, QueryLimits 2 8192]]
  , [held (highestOccupied source changes c) | c ← columns]
  , [(c, replacementRuns changes c, exactRuns changes c, removedIntervals changes c) | c ← columns]
  , [changeIntervalCount changes, changeColumnCount changes, changesBytes changes, fromEnum (hasExactCells changes)]
  , replacedColumns changes
  , removedColumns changes
  )

tile ∷ (Integer, Integer) → Integer → TileCoord
tile (x, y) z = either (error . show) id (tileCoord x y z)

limit ∷ ChangeLimits
limit = ChangeLimits 100000

spec ∷ Spec
spec = describe "the packed form of an overlay" $ do
  modifyMaxSuccess (const 100) $
    prop "answers every reader question as the map form of the same runs does, and compares equal to it" $
      forAll genRuns $ \runs → withSource $ \source →
        let map' = either (error . show) id (changesFromRuns limit runs)
            packed = either (error . show) id (packChanges palette runs)
         in answers source packed === answers source map' .&&. packed === map' .&&. map' === packed .&&. packed === packed
              .&&. show packed === show map' .&&. (null runs .||. packChanges palette (drop 1 runs) =/= Right map')
  modifyMaxSuccess (const 100) $
    prop "answers a column from its runs given as a list as it does from their overlay, refusals included" $
      forAll genRuns $ \runs → withSource $ \source →
        let overlay = either (error . show) id (changesFromRuns limit runs)
            asked = [(c, over, limits) | c ← columns, over ← [range (-4) 40, range 3 7], limits ← [defaultQueryLimits, QueryLimits 2 8192, QueryLimits 8 3]]
         in [held (columnRunsOf limits source c over [(r, run) | (c', r, run) ← runs, c' == c]) | (c, over, limits) ← asked]
              === [held (columnRuns limits source overlay c over) | (c, over, limits) ← asked]
  it "limits the joined runs of a column given as a list, across a material boundary and a gathered boundary that reads the same" $ withSource $ \source → do
    let c = column 0 0
        corner m = either (error . show) id (mkCornerMask m)
        soilCorner = CornerSolid soil (corner 5)
        -- two retained runs that read alike over stone, then a mask spanning stone, the air above it and soil
        runs =
          [ (range 0 2, Exact (CornerSolid stone (corner 5)))
          , (range 2 4, Tagged (ReplaceMask (corner 5)))
          , (range 4 11, Tagged (ReplaceMask (corner 5)))
          ]
        overlay = either (error . show) id (changesFromRuns limit [(c, r, run) | (r, run) ← runs])
        asked bound = held (columnRunsOf (QueryLimits bound 8192) source c (range 1 11) runs)
        found = either (error . show) id (asked 3)
    map (\r → (runRange r, runCell r)) found
      `shouldBe` [(range 1 6, CornerSolid stone (corner 5)), (range 6 9, Air), (range 9 11, soilCorner)]
    asked 3 `shouldBe` held (columnRuns (QueryLimits 3 8192) source overlay c (range 1 11))
    asked 2 `shouldBe` Left (TooManyRuns 2)
  it "is rewritten by an edit as the map form is" $ withSource $ \source → do
    let runs = [(c, range lo (lo + 2), run) | c ← columns, (lo, run) ← zip [0, 2, 4, 10] (cycle values)]
        map' = either (error . show) id (changesFromRuns limit runs)
        packed = either (error . show) id (packChanges palette runs)
        removed changes = map (\z → removeResult <$> held (removeCell limit source (tile (0, 0) z) changes)) [0, 3, 5, 11]
    removed packed `shouldBe` removed map'
  it "refuses runs a store could not hold, more than a builder was sized for, and a material the palette lacks" $ do
    let c = column 0 0
        air = Tagged ReplaceAir
    packChanges palette [(c, range 4 6, air), (c, range 5 7, air)] `shouldBe` Left PackUnordered
    packChanges palette [(c, range 0 1, air), (column 1 1, range 0 1, air), (c, range 4 5, air)] `shouldBe` Left PackUnordered
    packChanges palette [(c, range 0 1, Exact (CornerSolid strange (mask 15)))] `shouldBe` Left PackUnpackable
    forM_ [(0, 1, 0), (1, 0, 0), (maxBound, 1, 0), (1, maxBound, 0), (1, 0, maxBound)] $ \(columnCap, airCap, otherCap) →
      runST
        ( newChangesBuilder palette columnCap airCap otherCap >>= \case
            Left why → pure (Left why)
            Right builder → appendChangeRun builder c (range 0 1) air
        )
        `shouldBe` Left PackOverCapacity
    -- runs of 2^32 words or more between them, each capacity within its own bound: a section could start past its field
    forM_ [(1, 2 ^ (30 ∷ Int), 2 ^ (30 ∷ Int)), (1, 2 ^ (30 ∷ Int), 715827883)] $ \(columnCap, airCap, otherCap) →
      runST (either Left (const (Right ())) <$> newChangesBuilder palette columnCap airCap otherCap) `shouldBe` Left PackOverCapacity
  it "gives back every palette index and fill at every corner, never as air, a mask or a uniform cell, and refuses contents naming a material the palette lacks" $ do
    let c = column 0 0
        names = [material ("m" <> show n) | n ← [1 .. maxPaletteEntries]]
        full = foldl (\p name → either (error . show) snd (internMaterial name p)) emptyPalette names
        -- every index once, with the fills and corners in turn; then every fill at every corner for the extreme indices
        turns = [(corner, name, n `mod` 16) | (n, name) ← zip [0 ∷ Int ..] names, corner ← [allCorners !! ((n `div` 16) `mod` 4)]]
        extremes = [(corner, name, code) | name ← [names !! 0, names !! 15, names !! 255, last names], corner ← allCorners, code ← [0 .. 15]]
        cell (corner, name, code) =
          contents ((corner, name, if code == 0 then FullCorner else PartialCorner code) : [(NorthEast, names !! 1, PartialCorner 7) | corner /= NorthEast])
        cells = map cell (turns <> extremes)
        -- a mask run between each two, so no two exact runs touch
        runs = concat [[(c, range z (z + 1), Exact exact), (c, range (z + 1) (z + 2), Tagged (ReplaceMask (mask 1)))] | (z, exact) ← zip [0, 2 ..] cells]
        packed = either (error . show) id (packChanges full runs)
    map snd (exactRuns packed c) `shouldBe` cells
    map snd (replacementRuns packed c) `shouldBe` map (const (ReplaceMask (mask 1))) cells
    changesBytes packed `shouldBe` changeColumnBytes + length runs * replacementRunBytes
    packChanges palette [(c, range 0 1, Exact (contents [(NorthWest, stone, FullCorner), (SouthWest, strange, FullCorner)]))] `shouldBe` Left PackUnpackable
  it "ends a builder when it is finished: a later append or finish is refused and the first changes stay as they were" $ do
    let c = column 0 0
        air = Tagged ReplaceAir
        (made1, appended, twice1, kept1) =
          runST
            ( newChangesBuilder palette 2 4 4 >>= \case
                Left why → pure (Left why, Left why, Left why, Left why)
                Right builder → do
                  _ ← appendChangeRun builder c (range 0 1) air
                  made ← finishChanges builder
                  late ← appendChangeRun builder c (range 1 5) air
                  twice ← finishChanges builder
                  pure (made, late, twice, made)
            )
    appended `shouldBe` Left PackFinished
    twice1 `shouldBe` Left PackFinished
    map (`removedIntervals` c) <$> sequence [made1, kept1] `shouldBe` Right [[range 0 1], [range 0 1]]
