-- | The packed form of an overlay answers every question as the map form of the same runs does, over function ground.
module Test.Terrain.Packed (spec) where

import Control.Monad (forM_)
import Control.Monad.ST (runST)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck
import qualified Test.Terrain.GeneratedFixtures as F
import Test.Terrain.GeneratedFixtures (Mat (..), cellGen, onHeld)

material ∷ String → MaterialId
material = either (error . show) id . mkMaterialId

stone, soil, strange ∷ MaterialId
stone = material "stone"
soil = material "soil"
strange = material "strange"

palette ∷ Palette
palette = either (error . show) id (internMaterial stone emptyPalette >>= internMaterial soil . snd >>= Right . snd)

-- | The recipe's two layers: corner 15 of stone from the lowest supported level up to level 6, the full block below the
-- function's lowest level, 6, and corner 3 of dirt on levels 9 to 11, one record, in every column; air on levels 6 to 8 and
-- from the sky at level 12 up.
ground ∷ F.Gen
ground = cellGen "stone, air and a corner of dirt" 6 64 (\_ _ → 12) (\_ _ z → if z < 9 then Nothing else Just (Dirt, 3))

-- | The chunks the examples' columns read, from level -32 to level 63.
held ∷ ∀ r. (∀ s. HeldSource s → r) → r
held = onHeld ground [(rx, ry, rz) | (x, y) ← places, let (rx, ry, _) = F.regionOf x y 0, rz ← [-1, 0, 1]]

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
  ]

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
-- | The answer of a read the held chunks settle; a ground failure fails the example rather than comparing equal to
-- another.
grounded ∷ Either GroundFailure a → a
grounded = either (\e → error ("a read needed ground the fixture does not hold: " <> show e)) id

answers ∷ HeldSource s → Changes → ([Cell], [Either QueryError [Run]], [Maybe Occupied], [(Column, [(ZRange, Replacement)], [(ZRange, Cell)], [ZRange])], [Int], [Column], [Column])
answers source changes =
  ( [grounded (cellAt source changes (tile place z)) | place ← places, z ← [-4 .. 40]]
  , [grounded (columnRuns limits source changes c (range (-4) 40)) | c ← columns, limits ← [defaultQueryLimits, QueryLimits 2 8192]]
  , [grounded (highestOccupied source changes c) | c ← columns]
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
      forAll genRuns $ \runs →
        let map' = either (error . show) id (changesFromRuns limit runs)
            packed = either (error . show) id (packChanges palette runs)
         in held (\h → answers h packed === answers h map') .&&. packed === map' .&&. map' === packed .&&. packed === packed
              .&&. show packed === show map' .&&. (null runs .||. packChanges palette (drop 1 runs) =/= Right map')
  modifyMaxSuccess (const 100) $
    prop "answers a column from its runs given as a list as it does from their overlay, refusals included" $
      forAll genRuns $ \runs →
        let overlay = either (error . show) id (changesFromRuns limit runs)
            asked = [(c, over, limits) | c ← columns, over ← [range (-4) 40, range 3 7], limits ← [defaultQueryLimits, QueryLimits 2 8192, QueryLimits 8 3]]
         in held $ \h →
              [grounded (columnRunsOf limits h c over [(r, run) | (c', r, run) ← runs, c' == c]) | (c, over, limits) ← asked]
                === [grounded (columnRuns limits h overlay c over) | (c, over, limits) ← asked]
  it "limits the joined runs of a column given as a list, across a material boundary and a gathered boundary that reads the same" $ do
    let c = column 0 0
        corner m = either (error . show) id (mkCornerMask m)
        dirtCorner = CornerSolid (material "dirt") (corner 5)
        -- two retained runs that read alike over stone, then a mask spanning stone, the air above it and dirt
        runs =
          [ (range 0 2, Exact (CornerSolid stone (corner 5)))
          , (range 2 4, Tagged (ReplaceMask (corner 5)))
          , (range 4 11, Tagged (ReplaceMask (corner 5)))
          ]
        overlay = either (error . show) id (changesFromRuns limit [(c, r, run) | (r, run) ← runs])
    held $ \source → do
      let asked bound = columnRunsOf (QueryLimits bound 8192) source c (range 1 11) runs
          found = either (error . show) id (either (error . show) id (asked 3))
      map (\r → (runRange r, runCell r)) found
        `shouldBe` [(range 1 6, CornerSolid stone (corner 5)), (range 6 9, Air), (range 9 11, dirtCorner)]
      asked 3 `shouldBe` columnRuns (QueryLimits 3 8192) source overlay c (range 1 11)
      asked 2 `shouldBe` Right (Left (TooManyRuns 2))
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
