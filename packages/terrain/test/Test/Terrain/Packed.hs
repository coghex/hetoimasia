-- | The packed form of an overlay answers every question as the map form of the same runs does.
module Test.Terrain.Packed (spec) where

import Control.Monad (forM_)
import Control.Monad.ST (runST)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (mkCornerMask, mkShapeId)
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

material ∷ String → MaterialId
material = either (error . show) id . mkMaterialId

stone, soil, strange ∷ MaterialId
stone = material "stone"
soil = material "soil"
strange = material "strange"

palette ∷ Palette
palette = either (error . show) id (internMaterial stone emptyPalette >>= internMaterial soil . snd >>= Right . snd)

source ∷ Source
source =
  either (error . show) id $
    mkSource defaultSourceLimits (SourceSpec ["stone", "soil"] [LayerSpec Nothing (Just 6) "stone" 0, LayerSpec (Just 9) (Just 12) "soil" 3] [])

column ∷ Integer → Integer → Column
column x y = either (error . show) id (mkColumn x y)

places ∷ [(Integer, Integer)]
places = [(-3, 2), (0, 0), (0, 1), (5, -4)]

columns ∷ [Column]
columns = map (uncurry column) places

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
  , Exact (Solid stone (shape 0))
  , Exact (Solid soil (shape 15))
  ]
  where
    mask n = either (error . show) id (mkCornerMask n)
    shape n = either (error . show) id (mkShapeId n)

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
answers ∷ Changes → ([Cell], [Either QueryError [Run]], [Maybe Occupied], [(Column, [(ZRange, Replacement)], [(ZRange, Cell)], [ZRange])], [Int], [Column], [Column])
answers changes =
  ( [cellAt source changes (tile place z) | place ← places, z ← [-4 .. 40]]
  , [columnRuns limits source changes c (range (-4) 40) | c ← columns, limits ← [defaultQueryLimits, QueryLimits 2 8192]]
  , [highestOccupied source changes c | c ← columns]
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
         in answers packed === answers map' .&&. packed === map'
  it "is rewritten by an edit as the map form is" $ do
    let runs = [(c, range lo (lo + 2), run) | c ← columns, (lo, run) ← zip [0, 2, 4, 10] (cycle values)]
        map' = either (error . show) id (changesFromRuns limit runs)
        packed = either (error . show) id (packChanges palette runs)
        removed changes = map (\z → removeResult <$> removeCell limit source (tile (0, 0) z) changes) [0, 3, 5, 11]
    removed packed `shouldBe` removed map'
  it "refuses runs a store could not hold, more than a builder was sized for, and a material the palette lacks" $ do
    let c = column 0 0
        air = Tagged ReplaceAir
    packChanges palette [(c, range 4 6, air), (c, range 5 7, air)] `shouldBe` Left PackUnordered
    packChanges palette [(c, range 0 1, air), (column 1 1, range 0 1, air), (c, range 4 5, air)] `shouldBe` Left PackUnordered
    packChanges palette [(c, range 0 1, Exact (Solid strange (either (error . show) id (mkShapeId 0))))] `shouldBe` Left PackUnpackable
    forM_ [(0, 1, 0), (1, 0, 0), (maxBound, 1, 0), (1, maxBound, 0), (1, 0, maxBound)] $ \(columnCap, airCap, otherCap) →
      runST
        ( newChangesBuilder palette columnCap airCap otherCap >>= \case
            Left why → pure (Left why)
            Right builder → appendChangeRun builder c (range 0 1) air
        )
        `shouldBe` Left PackOverCapacity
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
