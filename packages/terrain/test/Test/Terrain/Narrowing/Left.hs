-- | The examples of "Tagged replacements" that still stand on the recipe (layers and patches). They are the recipe's edit path, and
-- they assert something of retained changes or of reads over them that no example over function ground asserts
-- identically, so they stay exactly as they were until WGS-20 of #841 moves the edit path. "Test.Terrain.Narrowing" runs
-- them inside its own group.
module Test.Terrain.Narrowing.Left (left) where

import Data.Bits ((.&.))
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (CornerMask, cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.QuickCheck hiding ((.&.))
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material value = CornerSolid (mustMaterial material) (mask value)

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

-- | The union of two overlays that hold no exact cell.
merge ∷ Changes → Changes → Changes
merge a b = must (mergeChanges a b)

-- | The examples left on the recipe until WGS-20 of #841 moves the edit path, exactly as they were; the parent module
-- runs them inside its own group.
left ∷ Spec
left = do
  modelSpec

-- | One edit of a bounded column: remove a level, or narrow it to a mask.
data Edit = RemoveLevel Integer | NarrowLevel Integer Int
  deriving stock (Show)

instance Arbitrary Edit where
  arbitrary =
    oneof
      [ RemoveLevel <$> choose (0, 7)
      , NarrowLevel <$> choose (0, 7) <*> choose (0, 15)
      ]

-- | The source of the property: corner 15 of @a@ on levels 0 to 3 and of @b@ on
-- 4 to 7.
propertySource ∷ Source
propertySource = mustSource (SourceSpec ["a", "b"] [layer 0 4 "a" 15, layer 4 8 "b" 15] [])

propertyBase ∷ Integer → Cell
propertyBase z = corner (if z < 4 then "a" else "b") 15

-- | Apply edits to the overlay and to a per-level model together. A narrowing
-- observes the cell the model holds, as a client would, so a target that is no
-- strict subset of it is refused and changes nothing.
applyEdits ∷ [Edit] → (Changes, [Cell])
applyEdits = foldl apply (emptyChanges, map propertyBase [0 .. 7])
  where
    apply (changes, cells) edit = case edit of
      RemoveLevel z →
        ( removeResult (must (removeCell limitless propertySource (mustTile 0 0 z) changes))
        , replaceAt z Air cells
        )
      NarrowLevel z target →
        let observed = cells !! fromInteger z
         in case narrowedCell observed (mask target) of
              Nothing → (changes, cells)
              Just resulting → (must (narrowCell limitless propertySource (mustTile 0 0 z) observed (mask target) changes), replaceAt z resulting cells)
    replaceAt z cell cells = [if toInteger i == z then cell else c | (i, c) ← zip [0 ∷ Int ..] cells]

modelSpec ∷ Spec
modelSpec = describe "against a per-level model" $
  it "keeps canonical runs and agrees with the model after random removals and narrowings, and after merging" $
    property $ \(edits ∷ [Edit]) (others ∷ [Edit]) →
      let (changes, cells) = applyEdits edits
          (changes', cells') = applyEdits others
          read' c = [cellAt propertySource c (mustTile 0 0 z) | z ← [0 .. 7]]
          runs c = [(a, b, p) | (r, p) ← replacementRuns c (mustColumn 0 0), let a = toInteger (zRangeLo r), let b = toInteger (zRangeHi r)]
          canonical c =
            and (zipWith (\(_, hi, p) (lo, _, q) → hi < lo || (hi == lo && p /= q)) (runs c) (drop 1 (runs c)))
          masks c = length [() | (_, _, ReplaceMask _) ← runs c]
          merged = merge changes changes'
          bits cell = case cell of
            CornerSolid _ m → cornerMaskValue m
            _ → 0
       in conjoin
            [ counterexample "reads" (read' changes === cells)
            , counterexample "canonical" (canonical changes)
            , counterexample "count" (changeIntervalCount changes === length (runs changes))
            , counterexample "bytes" (changesBytes changes === changeColumnCount changes * changeColumnBytes + (length (runs changes) - masks changes) * changeIntervalBytes + masks changes * replacementRunBytes)
            , counterexample "merged reads" (map bits (read' merged) === zipWith (.&.) (map bits (read' changes)) (map bits (read' changes')))
            , counterexample "merged canonical" (canonical merged)
            , counterexample "merged count" (changeIntervalCount merged === length (runs merged))
            , counterexample "merge symmetric" (merged === merge changes' changes)
            , counterexample "other" (read' changes' === cells')
            ]
