-- | The examples of "Queries and removals" that still stand on the recipe (layers and patches). They are the recipe's edit path, and
-- they assert something of retained changes or of reads over them that no example over function ground asserts
-- identically, so they stay exactly as they were until WGS-20 of #841 moves the edit path. "Test.Terrain.Query" runs
-- them inside its own group.
module Test.Terrain.Query.Left (left) where

import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

remove ∷ Source → Changes → (Integer, Integer, Integer) → RemoveOutcome
remove source changes (x, y, z) = either (error . show) id (removeCell limitless source (mustTile x y z) changes)

removeAll ∷ Source → [(Integer, Integer, Integer)] → Changes
removeAll source = foldl (\acc t → removeResult (remove source acc t)) emptyChanges

runsOf ∷ Source → Changes → Integer → Integer → Integer → Integer → [(Integer, Integer, Maybe (String, Int))]
runsOf source changes x y lo hi =
  case columnRuns defaultQueryLimits source changes (mustColumn x y) (mustRange lo hi) of
    Left e → error (show e)
    Right runs → [(zRangeLo (runRange r), zRangeHi (runRange r), fromCell (runCell r)) | r ← runs]

-- | The examples left on the recipe until WGS-20 of #841 moves the edit path, exactly as they were; the parent module
-- runs them inside its own group.
left ∷ Spec
left = do
  removalSpec

removalSpec ∷ Spec
removalSpec = describe "removals" $ do
  it "removes across the soil/stone boundary as one interval" $ do
    let source = mustSource soilOverStone
        changes = removeAll source [(0, 0, -4), (0, 0, -3)]
    removedIntervals changes (mustColumn 0 0) `shouldBe` [mustRange (-4) (-2)]
    runsOf source changes 0 0 (-6) 2
      `shouldBe` [(-6, -4, Just ("stone", 15)), (-4, -2, Nothing), (-2, 1, Just ("soil", 15)), (1, 2, Nothing)]

