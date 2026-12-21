-- | Examples for tagged replacements: the conditional narrowing of an observed
-- cell, runs split and coalesced without touching an unaffected level, their
-- charges and limits, merging, and the cell, column, surface and resident reads
-- agreeing on what every level holds.
--
-- Every example that reads or edits terrain stands on a function source built
-- from ground stated as data ("Test.Terrain.StatedSource"), held with every
-- chunk its reads and edits need; a read or an edit that answers 'Left' for the
-- ground fails the example. Expected values are literals or this module's own
-- statement of column (0, 0), level by level. Three examples build no ground.
module Test.Terrain.Narrowing (spec) where

import Control.Monad (foldM_, forM_)
import Data.Bits (complement, (.&.))
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, axisValue)
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, allCorners, cornerMaskValue, mkCornerMask)
import Test.Hspec
import Test.QuickCheck hiding ((.&.))
import Test.Terrain.Model
import Test.Terrain.StatedSource (withStatedHeld)

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material value = CornerSolid (mustMaterial material) (mask value)

-- | The answer of a read or an edit over held ground, or the failure of the example.
held ∷ Either GroundFailure a → a
held = either (\e → error ("held ground failed: " <> show e)) id

-- ---------------------------------------------------------------------------
-- The grounds, each stated once. In each, material a is named from the lowest
-- supported level, so nothing is below it, and every level below 0 is air.

-- | Two materials and a ramp: material a, a full block, at levels 0 to 3 and
-- material b, a full block, at levels 4 and 5 (so a run over levels 3 to 5
-- crosses a material boundary); air at levels 6 to 9; material a with corner
-- mask 12 at level 10; the sky at level 11.
twoMaterialsAndRamp ∷ StatedGround
twoMaterialsAndRamp = StatedGround ["a", "b"] 11 [(lowest, "a", 15), (0, "a", 0), (4, "a", 15), (6, "b", 15), (10, "a", 0), (11, "a", 12)] []

-- | An opened column: material a, a full block, at levels 0 to 3 and material b,
-- a full block, at levels 4 and 5; in column (0, 0), air at levels 3, 4 and 5;
-- the sky at level 6.
openedColumn ∷ StatedGround
openedColumn = StatedGround ["a", "b"] 6 [(lowest, "a", 15), (0, "a", 0), (4, "a", 15), (6, "b", 15)] [((0, 0, z), Nothing) | z ← [3, 4, 5]]

-- | Eight levels, the ground of the random comparison: material a, a full block,
-- at levels 0 to 3 and material b, a full block, at levels 4 to 7; the sky at
-- level 8.
eightLevels ∷ StatedGround
eightLevels = StatedGround ["a", "b"] 8 [(lowest, "a", 15), (0, "a", 0), (4, "a", 15), (8, "b", 15)] []

-- | A ground held with the two chunks of column region (0, 0) that the levels
-- read and edited lie in: levels −32 to 31.
onHeld ∷ StatedGround → (∀ s. HeldSource s → r) → r
onHeld ground = withStatedHeld ground [(0, 0, -1), (0, 0, 0)]

-- | What two materials and a ramp hold at a level of column (0, 0).
base ∷ Integer → Cell
base z
  | 0 <= z && z <= 3 = corner "a" 15
  | z == 4 || z == 5 = corner "b" 15
  | z == 10 = corner "a" 12
  | otherwise = Air

levels ∷ [Integer]
levels = [lowLevel .. highLevel - 1]

-- | The levels read: from @lowLevel@ up to, not including, @highLevel@.
lowLevel, highLevel ∷ Integer
lowLevel = -1
highLevel = 12

tile ∷ Integer → TileCoord
tile = mustTile 0 0

narrowAt ∷ HeldSource s → Changes → Integer → Cell → Int → Either NarrowError Changes
narrowAt = narrowLimited limitless

narrowLimited ∷ ChangeLimits → HeldSource s → Changes → Integer → Cell → Int → Either NarrowError Changes
narrowLimited limits ground changes z expected target = held (narrowCell limits ground (tile z) expected (mask target) changes)

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

-- | The union of two overlays that hold no exact cell.
merge ∷ Changes → Changes → Changes
merge a b = must (mergeChanges a b)

removeLimited ∷ ChangeLimits → HeldSource s → Changes → Integer → Either ChangeError RemoveOutcome
removeLimited limits ground changes z = held (removeCell limits ground (tile z) changes)

removeAt ∷ HeldSource s → Changes → Integer → Changes
removeAt ground changes z = removeResult (must (removeLimited limitless ground changes z))

cellsAt ∷ HeldSource s → Changes → [Cell]
cellsAt ground changes = [held (cellAt ground changes (tile z)) | z ← levels]

-- | Every read of column (0, 0) over 'levels' answers @expected@, the source
-- cells with the given levels replaced: the cell query, the column runs, the
-- highest occupied cell and the resident detail, the last also when the
-- levels were resident before the edit. The resident detail starts from the
-- empty palette, which grows by the materials a materialization meets.
readsAgree ∷ HeldSource s → Changes → [(Integer, Cell)] → Expectation
readsAgree ground changes edits = do
  cellsAt ground changes `shouldBe` expected
  runCells `shouldBe` expected
  and (zipWith (/=) (map runCell runs) (drop 1 (map runCell runs))) `shouldBe` True
  highestRead `shouldBe` lastOccupied
  residentAfter `shouldBe` map Just expected
  where
    expected = [fromMaybe (base z) (lookup z edits) | z ← levels]
    runs = must (held (columnRuns defaultQueryLimits ground changes (mustColumn 0 0) (mustRange lowLevel highLevel)))
    runCells = concat [replicate (fromInteger (toInteger (zRangeHi (runRange r)) - toInteger (zRangeLo (runRange r)))) (runCell r) | r ← runs]
    highestRead = fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupiedOccupant o, occupiedShape o)) (held (highestOccupied ground changes (mustColumn 0 0)))
    lastOccupied = case [(z, m, k) | (z, c) ← zip levels expected, Just (m, k) ← [cellOccupant c]] of
      [] → Nothing
      found → Just (last found)
    range = mustRange lowLevel highLevel
    resident0 = must (held (materialize 8192 ground emptyChanges emptyPalette emptyResident (mustColumn 0 0) range))
    residentAfter =
      let (pal, res) = must (held (uncurry (\p r → materialize 8192 ground changes p r (mustColumn 0 0) range) resident0))
       in [must (residentCell pal res (tile z)) | z ← levels]

runsOfTag ∷ Changes → [(Integer, Integer, Replacement)]
runsOfTag changes = [(toInteger (zRangeLo r), toInteger (zRangeHi r), p) | (r, p) ← replacementRuns changes (mustColumn 0 0)]

spec ∷ Spec
spec = describe "Tagged replacements" $ do
  narrowingSpec
  residentPatchSpec
  runSpec
  accountingSpec
  mergeSpec
  modelSpec

narrowingSpec ∷ Spec
narrowingSpec = describe "conditional narrowing" $ do
  it "takes each full cell through 14, 12, 8 and air, keeping its material and every neighbour" $
    onHeld twoMaterialsAndRamp $ \ground → do
      forM_ [(0, corner "a" 15, "a"), (1, corner "a" 15, "a"), (4, corner "b" 15, "b")] $ \(z, full, material) → do
        let go (changes, observed) target = do
              let resulting = if target == 0 then Air else corner material target
                  next = must (narrowAt ground changes z observed target)
              readsAgree ground next [(z, resulting)]
              narrowAt ground next z observed target `shouldBe` Left StaleObservation
              pure (next, resulting)
        foldM_ go (emptyChanges, full) [14, 12, 8, 0]
      -- a stale observation is refused though the target is still a valid narrowing of the cell there
      let firstEdit = must (narrowAt ground emptyChanges 1 (corner "a" 15) 14)
      narrowAt ground firstEdit 1 (corner "a" 15) 12 `shouldBe` Left StaleObservation
      -- several corners at once from a narrowed cell
      readsAgree ground (must (narrowAt ground firstEdit 1 (corner "a" 14) 2)) [(1, corner "a" 2)]
  it "refuses an invalid pair as invalid, whatever the cell holds" $
    onHeld twoMaterialsAndRamp $ \ground → do
      narrowAt ground emptyChanges 7 Air 0 `shouldBe` Left InvalidNarrowing
      narrowAt ground emptyChanges 1 (corner "a" 0) 0 `shouldBe` Left InvalidNarrowing
      narrowAt ground emptyChanges 1 (corner "a" 15) 15 `shouldBe` Left InvalidNarrowing
      narrowAt ground emptyChanges 1 (corner "a" 12) 13 `shouldBe` Left InvalidNarrowing
      narrowAt ground emptyChanges 1 (corner "a" 12) 3 `shouldBe` Left InvalidNarrowing
      narrowAt ground emptyChanges 4 (corner "a" 12) 12 `shouldBe` Left InvalidNarrowing
      forM_ [(a, b) | a ← [1 .. 15], b ← [0 .. 15 ∷ Int]] $ \(a, b) →
        (narrowedCell (corner "a" a) (mask b) /= Nothing) `shouldBe` (b /= a && b .&. complement a == 0)
  it "names the cell a valid narrowing leaves" $ do
    narrowedCell (corner "a" 15) (mask 14) `shouldBe` Just (corner "a" 14)
    narrowedCell (corner "b" 15) (mask 0) `shouldBe` Just Air
  it "keeps the material and fill of every corner it leaves of exact contents, and retains a mask only where one states the cell" $
    onHeld twoMaterialsAndRamp $ \ground → do
      let lanes = [(NorthWest, "a", FullCorner), (NorthEast, "a", FullCorner), (SouthEast, "b", PartialCorner 3), (SouthWest, "b", FullCorner)]
          contents kept = must (mkCornerCell [(at, mustMaterial material, fill) | (at, material, fill) ← lanes, at `elem` kept])
          whole = contents allCorners
          -- over the source's full block of a at level 1, and over the air at level 7
          placed = foldl (\changes (z, now) → replaceResult (must (held (replaceCells limitless ground [CellReplacement (tile z) now whole] changes)))) emptyChanges [(1, corner "a" 15), (7, Air)]
          at' z target = must (narrowAt ground placed z whole target)
          exactAt changes = [(toInteger (zRangeLo r), c) | (r, c) ← exactRuns changes (mustColumn 0 0)]
      forM_ [([NorthWest, SouthEast], 5), ([SouthEast], 4), ([NorthEast, SouthEast, SouthWest], 14)] $ \(kept, target) →
        forM_ [1, 7] $ \z → do
          held (cellAt ground (at' z target) (tile z)) `shouldBe` contents kept
          lookup z (exactAt (at' z target)) `shouldBe` Just (contents kept)
      -- the two corners left are full and of the source's own material: a mask over the source, an exact cell over air
      runsOfTag (at' 1 3) `shouldBe` [(1, 2, ReplaceMask (mask 3))]
      lookup 7 (exactAt (at' 7 3)) `shouldBe` Just (corner "a" 3)
      map (\z → held (cellAt ground (at' z 3) (tile z))) [1, 7] `shouldBe` replicate 2 (corner "a" 3)
      -- the last corner cleared leaves air: nothing over the source's air, a removal over its solid
      map fst (exactAt (at' 7 0)) `shouldBe` [1]
      removedIntervals (at' 7 0) (mustColumn 0 0) `shouldBe` []
      removedIntervals (at' 1 0) (mustColumn 0 0) `shouldBe` [mustRange 1 2]
      narrowAt ground placed 1 whole 15 `shouldBe` Left InvalidNarrowing
      narrowAt ground (at' 1 5) 1 (contents [NorthWest, SouthEast]) 10 `shouldBe` Left InvalidNarrowing
      narrowAt ground (at' 1 5) 1 whole 1 `shouldBe` Left StaleObservation

-- | Levels 2, 3 and 4 (material @a@, @a@, @b@) of two materials and a ramp
-- narrowed to corners 12: one run.
crossRun ∷ Changes
crossRun = onHeld twoMaterialsAndRamp $ \ground → foldl (\changes (z, m) → must (narrowAt ground changes z (corner m 15) 12)) emptyChanges [(2, "a"), (3, "a"), (4, "b")]

residentPatchSpec ∷ Spec
residentPatchSpec = describe "the resident patch of an edited cell" $
  it "sets the one resident cell to a corner solid or air, leaves every other level as it was, and ignores a level no segment holds" $
    onHeld twoMaterialsAndRamp $ \ground → do
      let column' = mustColumn 0 0
          (palette, resident0) = must (held (materialize 8192 ground emptyChanges emptyPalette emptyResident column' (mustRange 0 6)))
          read' res z = must (residentCell palette res (tile z))
          patched cell z res = case internCell cell palette of
            Right (packed, _) → must (replaceResidentCell res column' (fromInteger z) packed)
            Left failure → error (show failure)
          narrowedOnce = patched (corner "a" 14) 2 resident0
          gone = patched Air 2 narrowedOnce
      [read' narrowedOnce z | z ← [0 .. 5]] `shouldBe` [Just (base z) | z ← [0, 1]] <> [Just (corner "a" 14)] <> [Just (base z) | z ← [3 .. 5]]
      read' gone 2 `shouldBe` Just Air
      [read' gone z | z ← [0, 1, 3, 4, 5]] `shouldBe` [Just (base z) | z ← [0, 1, 3, 4, 5]]
      -- a level no segment holds stays unmaterialized, not air
      read' (patched Air 9 resident0) 9 `shouldBe` Nothing

runSpec ∷ Spec
runSpec = describe "runs" $ do
  it "reads one mask run across a source material boundary with each level's own material" $
    onHeld twoMaterialsAndRamp $ \ground → do
      runsOfTag crossRun `shouldBe` [(2, 5, ReplaceMask (mask 12))]
      readsAgree ground crossRun [(2, corner "a" 12), (3, corner "a" 12), (4, corner "b" 12)]
  it "splits a run at an edit inside it and leaves every other level" $
    onHeld twoMaterialsAndRamp $ \ground → do
      let split = must (narrowAt ground crossRun 3 (corner "a" 12) 8)
      runsOfTag split `shouldBe` [(2, 3, ReplaceMask (mask 12)), (3, 4, ReplaceMask (mask 8)), (4, 5, ReplaceMask (mask 12))]
      readsAgree ground split [(2, corner "a" 12), (3, corner "a" 8), (4, corner "b" 12)]
  it "splits at an end of a run too, and coalesces equal neighbours in either order" $
    onHeld twoMaterialsAndRamp $ \ground → do
      let edited order = foldl (\changes (z, m) → must (narrowAt ground changes z (corner m 12) 8)) crossRun order
      runsOfTag (edited [(2, "a")]) `shouldBe` [(2, 3, ReplaceMask (mask 8)), (3, 5, ReplaceMask (mask 12))]
      runsOfTag (edited [(4, "b")]) `shouldBe` [(2, 4, ReplaceMask (mask 12)), (4, 5, ReplaceMask (mask 8))]
      edited [(2, "a"), (3, "a"), (4, "b")] `shouldBe` edited [(4, "b"), (3, "a"), (2, "a")]
      runsOfTag (edited [(2, "a"), (3, "a"), (4, "b")]) `shouldBe` [(2, 5, ReplaceMask (mask 8))]
      readsAgree ground (edited [(2, "a"), (4, "b")]) [(2, corner "a" 8), (3, corner "a" 12), (4, corner "b" 8)]
  it "removes a narrowed cell inside a run: its neighbours keep their mask and air coalesces from either operation" $
    onHeld twoMaterialsAndRamp $ \ground → do
      let removed = removeAt ground crossRun 3
      removeChanged (must (removeLimited limitless ground crossRun 3)) `shouldBe` True
      runsOfTag removed `shouldBe` [(2, 3, ReplaceMask (mask 12)), (3, 4, ReplaceAir), (4, 5, ReplaceMask (mask 12))]
      readsAgree ground removed [(2, corner "a" 12), (3, Air), (4, corner "b" 12)]
      let joined = must (narrowAt ground removed 4 (corner "b" 12) 0)
      runsOfTag joined `shouldBe` [(2, 3, ReplaceMask (mask 12)), (3, 5, ReplaceAir)]
      removedIntervals joined (mustColumn 0 0) `shouldBe` [mustRange 3 5]
      removeChanged (must (removeLimited limitless ground joined 3)) `shouldBe` False
  it "rebuilds changes from replacement runs with a mask of zero as air, coalescing it with air beside it" $ do
    let col0 = mustColumn 0 0
        built runs = must (either (Left . show) Right (changesFromReplacements limitless [(col0, mustRange lo hi, tag) | (lo, hi, tag) ← runs]))
        tags changes = [(zRangeLo r, zRangeHi r, t) | (r, t) ← replacementRuns changes col0]
    tags (built [(0, 5, ReplaceAir), (5, 8, ReplaceMask (mask 0))]) `shouldBe` [(0, 8, ReplaceAir)]
    tags (built [(5, 8, ReplaceMask (mask 0))]) `shouldBe` [(5, 8, ReplaceAir)]
    removedIntervals (built [(5, 8, ReplaceMask (mask 0))]) col0 `shouldBe` [mustRange 5 8]
    tags (built [(0, 3, ReplaceMask (mask 12)), (3, 6, ReplaceMask (mask 0))]) `shouldBe` [(0, 3, ReplaceMask (mask 12)), (3, 6, ReplaceAir)]
  it "gives a replacement no material of its own: a level whose source cell is air reads as air" $
    onHeld openedColumn $ \openedAbove → do
      map (\z → held (cellAt openedAbove crossRun (tile z))) [2, 3, 4, 5] `shouldBe` [corner "a" 12, Air, Air, Air]
      case held (highestOccupied openedAbove crossRun (mustColumn 0 0)) of
        Just o →
          (toInteger (axisValue (occupiedLevel o)), occupiedOccupant o, Just (occupiedShape o))
            `shouldBe` (2, UniformMaterial (mustMaterial "a"), cellShapeKey (corner "a" 12))
        Nothing → expectationFailure "the column holds a solid below the opened levels"

accountingSpec ∷ Spec
accountingSpec = describe "accounting" $ do
  it "counts and charges every retained run and refuses exactly past the limit, keeping the previous value" $
    onHeld twoMaterialsAndRamp $ \ground → do
      (changeIntervalCount crossRun, changeColumnCount crossRun) `shouldBe` (1, 1)
      changesBytes crossRun `shouldBe` changeColumnBytes + replacementRunBytes
      let split = must (narrowAt ground crossRun 3 (corner "a" 12) 8)
      changeIntervalCount split `shouldBe` 3
      changesBytes split `shouldBe` changeColumnBytes + 3 * replacementRunBytes
      narrowLimited (ChangeLimits 3) ground crossRun 3 (corner "a" 12) 8 `shouldBe` Right split
      narrowLimited (ChangeLimits 2) ground crossRun 3 (corner "a" 12) 8 `shouldBe` Left (NarrowTooManyRuns 2)
      removeLimited (ChangeLimits 2) ground crossRun 3 `shouldBe` Left (TooManyRemovedIntervals 2)
      removeLimited (ChangeLimits 3) ground crossRun 3 `shouldSatisfy` either (const False) removeChanged
      crossRun `shouldBe` crossRun
      changeIntervalCount crossRun `shouldBe` 1
  it "bounds the runs that meet a range of levels, one per level for any tags, and keeps the air-only figures" $ do
    map replacementRunsMeetingLevels [0, 1, 2, 7 ∷ Int] `shouldBe` [0, 1, 2, 7]
    (changeIntervalBytes, changeColumnBytes) `shouldBe` (16, 48)
    map runsMeetingLevels [0, 1, 2, 34 ∷ Int] `shouldBe` [1, 1, 2, 18]
  it "lists only the air runs as removed intervals, and a column of masks alone as not removed" $
    onHeld twoMaterialsAndRamp $ \ground → do
      removedIntervals crossRun (mustColumn 0 0) `shouldBe` []
      removedColumns crossRun `shouldBe` []
      replacedColumns crossRun `shouldBe` [mustColumn 0 0]
      let withAir = removeAt ground crossRun 3
      removedIntervals withAir (mustColumn 0 0) `shouldBe` [mustRange 3 4]
      removedColumns withAir `shouldBe` [mustColumn 0 0]
      changesFromIntervals limitless [(mustColumn 0 0, mustRange 3 4)] `shouldBe` Right (removeAt ground emptyChanges 3)

mergeSpec ∷ Spec
mergeSpec = describe "merging" $ do
  let a = onHeld twoMaterialsAndRamp $ \ground → must (narrowAt ground emptyChanges 1 (corner "a" 15) 12)
      b = onHeld twoMaterialsAndRamp $ \ground → must (narrowAt ground emptyChanges 1 (corner "a" 15) 10)
      c = onHeld twoMaterialsAndRamp $ \ground → removeAt ground emptyChanges 1
      d = onHeld twoMaterialsAndRamp $ \ground → must (narrowAt ground (must (narrowAt ground emptyChanges 2 (corner "a" 15) 14)) 3 (corner "a" 15) 3)
  it "keeps the corners both overlays leave set, air winning, so two removal sets unite" $
    onHeld twoMaterialsAndRamp $ \ground → do
      runsOfTag (merge a b) `shouldBe` [(1, 2, ReplaceMask (mask 8))]
      runsOfTag (merge a (must (narrowAt ground emptyChanges 1 (corner "a" 15) 3))) `shouldBe` [(1, 2, ReplaceAir)]
      runsOfTag (merge a c) `shouldBe` [(1, 2, ReplaceAir)]
      runsOfTag (merge a d) `shouldBe` [(1, 2, ReplaceMask (mask 12)), (2, 3, ReplaceMask (mask 14)), (3, 4, ReplaceMask (mask 3))]
      merge (removeAt ground emptyChanges 4) (removeAt ground emptyChanges 5) `shouldBe` removeAt ground (removeAt ground emptyChanges 4) 5
  it "is symmetric, associative, idempotent and has the empty value as identity" $ do
    forM_ [(x, y, z) | x ← [a, b, c, d], y ← [a, b, c, d], z ← [a, b, c, d]] $ \(x, y, z) → do
      merge x y `shouldBe` merge y x
      merge (merge x y) z `shouldBe` merge x (merge y z)
    forM_ [a, b, c, d] $ \x → do
      merge x x `shouldBe` x
      merge emptyChanges x `shouldBe` x
      merge x emptyChanges `shouldBe` x

-- | One edit of a bounded column: remove a level, or narrow it to a mask.
data Edit = RemoveLevel Integer | NarrowLevel Integer Int
  deriving stock (Show)

instance Arbitrary Edit where
  arbitrary =
    oneof
      [ RemoveLevel <$> choose (0, 7)
      , NarrowLevel <$> choose (0, 7) <*> choose (0, 15)
      ]

-- | What eight levels hold at a level of column (0, 0).
propertyBase ∷ Integer → Cell
propertyBase z = corner (if z < 4 then "a" else "b") 15

-- | Apply edits to the overlay and to a per-level model together. A narrowing
-- observes the cell the model holds, as a client would, so a target that is no
-- strict subset of it is refused and changes nothing.
applyEdits ∷ HeldSource s → [Edit] → (Changes, [Cell])
applyEdits ground = foldl apply (emptyChanges, map propertyBase [0 .. 7])
  where
    apply (changes, cells) edit = case edit of
      RemoveLevel z →
        ( removeAt ground changes z
        , replaceAt z Air cells
        )
      NarrowLevel z target →
        let observed = cells !! fromInteger z
         in case narrowedCell observed (mask target) of
              Nothing → (changes, cells)
              Just resulting → (must (narrowAt ground changes z observed target), replaceAt z resulting cells)
    replaceAt z cell cells = [if toInteger i == z then cell else c | (i, c) ← zip [0 ∷ Int ..] cells]

modelSpec ∷ Spec
modelSpec = describe "against a per-level model" $
  it "keeps canonical runs and agrees with the model after random removals and narrowings, and after merging" $
    onHeld eightLevels $ \ground →
      property $ \(edits ∷ [Edit]) (others ∷ [Edit]) →
        let (changes, cells) = applyEdits ground edits
            (changes', cells') = applyEdits ground others
            read' c = [held (cellAt ground c (mustTile 0 0 z)) | z ← [0 .. 7]]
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
