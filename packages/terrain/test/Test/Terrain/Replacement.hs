-- | Examples for exact replacement cells: the conditional exchange of one or two
-- observed cells for exact final cells, including a solid in a long source-air
-- span, a material or family the source lacks, restoration to the source cell,
-- and the cell, column, surface and resident reads agreeing on every level.
module Test.Terrain.Replacement (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, axisMaxValue, axisMinValue, axisValue)
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.QuickCheck
import Test.Terrain.Model

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material value = CornerSolid (mustMaterial material) (mask value)

-- | Corner 15 of @a@ on levels 0 to 3, corner 15 of @b@ at level 40. Levels 4 to
-- 39 are a long source-air span and every level above 40 is air. @c@ is declared
-- and never placed, and @z@ is not declared.
fixture ∷ Source
fixture =
  mustSource
    ( SourceSpec
        ["a", "b", "c"]
        [layer 0 4 "a" 15, layer 40 41 "b" 15]
        []
    )

-- | What the source holds at a level of column (0, 0).
base ∷ Integer → Cell
base z
  | z >= 0 && z <= 3 = corner "a" 15
  | z == 40 = corner "b" 15
  | otherwise = Air

levels ∷ [Integer]
levels = [lowLevel .. highLevel - 1]

-- | The levels read, from @lowLevel@ up to, not including, @highLevel@: high
-- enough to hold a solid above the source's own top.
lowLevel, highLevel ∷ Integer
lowLevel = -2
highLevel = 120

tile ∷ Integer → TileCoord
tile = mustTile 0 0

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

entry ∷ Integer → Cell → Cell → CellReplacement
entry z = CellReplacement (tile z)

-- | Replace one observed cell and keep the result.
replaceAt ∷ Changes → Integer → Cell → Cell → Changes
replaceAt changes z observed final = replaceResult (must (replaceCells limitless fixture [entry z observed final] changes))

-- | Replace each level of a list in turn, observing what the overlay holds.
placeAll ∷ Changes → [(Integer, Cell)] → Changes
placeAll = foldl (\changes (z, final) → replaceAt changes z (cellAt fixture changes (tile z)) final)

cellsAt ∷ Changes → [Cell]
cellsAt changes = [cellAt fixture changes (tile z) | z ← levels]

-- | Every read of column (0, 0) over 'levels' answers the source cells with the
-- given levels replaced: the cell query, the column runs, the highest occupied
-- cell and the resident detail, the last also when the levels were resident
-- before the edit.
readsAgree ∷ Changes → [(Integer, Cell)] → Expectation
readsAgree changes edits = do
  cellsAt changes `shouldBe` expected
  runCells `shouldBe` expected
  and (zipWith (/=) (map runCell runs) (drop 1 (map runCell runs))) `shouldBe` True
  highestRead `shouldBe` lastOccupied
  residentAfter `shouldBe` map Just expected
  where
    expected = [fromMaybe (base z) (lookup z edits) | z ← levels]
    runs = must (columnRuns defaultQueryLimits fixture changes (mustColumn 0 0) (mustRange lowLevel highLevel))
    runCells = concat [replicate (fromInteger (toInteger (zRangeHi (runRange r)) - toInteger (zRangeLo (runRange r)))) (runCell r) | r ← runs]
    highestRead = fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupiedMaterial o, occupiedShape o)) (highestOccupied fixture changes (mustColumn 0 0))
    lastOccupied = case [(z, m, k) | (z, c) ← zip levels expected, Just (m, k) ← [cellOccupant c]] of
      [] → Nothing
      found → Just (last found)
    palette = must (internSourceMaterials fixture emptyPalette)
    range = mustRange lowLevel highLevel
    resident0 = must (materialize 8192 fixture emptyChanges palette emptyResident (mustColumn 0 0) range)
    residentAfter =
      let (pal, res) = must (uncurry (\p r → materialize 8192 fixture changes p r (mustColumn 0 0) range) resident0)
       in [must (residentCell pal res (tile z)) | z ← levels]

exactOf ∷ Changes → [(Integer, Integer, Cell)]
exactOf changes = [(toInteger (zRangeLo r), toInteger (zRangeHi r), c) | (r, c) ← exactRuns changes (mustColumn 0 0)]

spec ∷ Spec
spec = describe "Exact replacement cells" $ do
  placementSpec
  restorationSpec
  runSpec
  pairSpec
  refusalSpec
  contractsSpec
  accountingSpec
  modelSpec

placementSpec ∷ Spec
placementSpec = describe "placement" $ do
  it "places a differently materialled solid inside a long source-air span, below and above the source's top" $ do
    let inGap = replaceAt emptyChanges 20 Air (corner "c" 13)
        above = replaceAt emptyChanges 100 Air (corner "b" 6)
    readsAgree inGap [(20, corner "c" 13)]
    readsAgree above [(100, corner "b" 6)]
    exactOf inGap `shouldBe` [(20, 21, corner "c" 13)]
    (changeIntervalCount inGap, hasExactCells inGap) `shouldBe` (1, True)
  it "changes the material and the corner mask of a source solid, and leaves one replaced by its own cell unchanged" $ do
    readsAgree (replaceAt emptyChanges 0 (corner "a" 15) (corner "b" 15)) [(0, corner "b" 15)]
    readsAgree (replaceAt emptyChanges 0 (corner "a" 15) (corner "a" 5)) [(0, corner "a" 5)]
    readsAgree (replaceAt emptyChanges 40 (corner "b" 15) (corner "b" 9)) [(40, corner "b" 9)]
    replaceAt emptyChanges 2 (corner "a" 15) (corner "a" 15) `shouldBe` emptyChanges
    -- the observation names the cell: the replaced cell no longer matches the source's
    let toNarrow = replaceAt emptyChanges 0 (corner "a" 15) (corner "a" 9)
    replaceCells limitless fixture [entry 0 (corner "a" 15) Air] toNarrow `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 0 (corner "a" 9) Air] toNarrow `shouldSatisfy` either (const False) replaceChanged
  it "grows a corner cell by one corner, in the source's own material and in an exact one" $ do
    let narrowed = must (narrowCell limitless fixture (tile 2) (corner "a" 15) (mask 12) emptyChanges)
        grown = replaceAt narrowed 2 (corner "a" 12) (corner "a" 14)
    readsAgree grown [(2, corner "a" 14)]
    let exact = replaceAt emptyChanges 20 Air (corner "b" 3)
    readsAgree (replaceAt exact 20 (corner "b" 3) (corner "b" 7)) [(20, corner "b" 7)]
  it "removes a solid and fills the level again" $ do
    let removed = replaceAt emptyChanges 1 (corner "a" 15) Air
    readsAgree removed [(1, Air)]
    readsAgree (replaceAt removed 1 Air (corner "b" 9)) [(1, corner "b" 9)]

restorationSpec ∷ Spec
restorationSpec = describe "restoration" $ do
  it "leaves no run at a level restored to its source cell, whatever it held in between" $ do
    forM_ [(20, Air, corner "c" 13), (0, corner "a" 15, corner "b" 15), (2, corner "a" 15, corner "a" 9), (40, corner "b" 15, Air)] $ \(z, source, edited) → do
      let changed = replaceAt emptyChanges z source edited
      replaceAt changed z edited source `shouldBe` emptyChanges
  it "restores one level of a run without changing the answers at the levels beside it" $ do
    let run = placeAll emptyChanges [(z, corner "c" 13) | z ← [18 .. 22]]
        restored = replaceAt run 20 (corner "c" 13) Air
    exactOf run `shouldBe` [(18, 23, corner "c" 13)]
    exactOf restored `shouldBe` [(18, 20, corner "c" 13), (21, 23, corner "c" 13)]
    readsAgree restored [(z, corner "c" 13) | z ← [18, 19, 21, 22]]
  it "restores a source solid that a neighbouring exact run surrounds" $ do
    let surrounded = placeAll emptyChanges [(39, corner "c" 13), (40, corner "c" 13), (41, corner "c" 13)]
    readsAgree surrounded [(39, corner "c" 13), (40, corner "c" 13), (41, corner "c" 13)]
    let restored = replaceAt surrounded 40 (corner "c" 13) (corner "b" 15)
    readsAgree restored [(39, corner "c" 13), (41, corner "c" 13)]
    exactOf restored `shouldBe` [(39, 40, corner "c" 13), (41, 42, corner "c" 13)]

runSpec ∷ Spec
runSpec = describe "runs" $ do
  it "keeps disjoint runs apart and coalesces a run across a source boundary, in whatever order its levels are placed" $ do
    let crossing = [(z, corner "c" 13) | z ← [38 .. 41]]
        forward = placeAll emptyChanges crossing
        backward = placeAll emptyChanges (reverse crossing)
    exactOf forward `shouldBe` [(38, 42, corner "c" 13)]
    forward `shouldBe` backward
    readsAgree forward crossing
    let disjoint = placeAll forward [(10, corner "c" 1), (30, corner "c" 1)]
    exactOf disjoint `shouldBe` [(10, 11, corner "c" 1), (30, 31, corner "c" 1), (38, 42, corner "c" 13)]
    readsAgree disjoint (crossing ++ [(10, corner "c" 1), (30, corner "c" 1)])
  it "splits a run at an edit inside it and joins two runs when the gap between them is filled" $ do
    let run = placeAll emptyChanges [(z, corner "c" 13) | z ← [20 .. 24]]
        split = replaceAt run 22 (corner "c" 13) (corner "c" 3)
    exactOf split `shouldBe` [(20, 22, corner "c" 13), (22, 23, corner "c" 3), (23, 25, corner "c" 13)]
    readsAgree split ([(z, corner "c" 13) | z ← [20, 21, 23, 24]] ++ [(22, corner "c" 3)])
    exactOf (replaceAt split 22 (corner "c" 3) (corner "c" 13)) `shouldBe` [(20, 25, corner "c" 13)]
  it "reads a mask run and an exact run side by side in one column" $ do
    let mixed = placeAll emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (4, corner "c" 13), (5, corner "c" 13)]
    replacementRuns mixed (mustColumn 0 0) `shouldBe` [(mustRange 2 4, ReplaceMask (mask 12))]
    exactOf mixed `shouldBe` [(4, 6, corner "c" 13)]
    readsAgree mixed [(2, corner "a" 12), (3, corner "a" 12), (4, corner "c" 13), (5, corner "c" 13)]

pairSpec ∷ Spec
pairSpec = describe "a pair of cells" $ do
  let one = entry 20 Air (corner "c" 13)
      two = entry 0 (corner "a" 15) (corner "b" 6)
      far = CellReplacement (mustTile 5 5 7) Air (corner "b" 2)
  it "applies both cells together, whatever the order of the entries" $ do
    let forward = replaceCells limitless fixture [one, two] emptyChanges
        backward = replaceCells limitless fixture [two, one] emptyChanges
    forward `shouldBe` backward
    let result = replaceResult (must forward)
    replaceChanged (must forward) `shouldBe` True
    readsAgree result [(20, corner "c" 13), (0, corner "b" 6)]
    result `shouldBe` replaceAt (replaceAt emptyChanges 20 Air (corner "c" 13)) 0 (corner "a" 15) (corner "b" 6)
    let apart = replaceCells limitless fixture [one, far] emptyChanges
    apart `shouldBe` replaceCells limitless fixture [far, one] emptyChanges
    cellAt fixture (replaceResult (must apart)) (mustTile 5 5 7) `shouldBe` corner "b" 2
  it "changes neither cell when one observation is stale, in either order" $ do
    let stale = entry 0 (corner "a" 7) Air
        held = placeAll emptyChanges [(30, corner "c" 1)]
    replaceCells limitless fixture [one, stale] held `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [stale, one] held `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 20 (corner "c" 13) Air, two] held `shouldBe` Left StaleReplacement
  it "treats an observed material the source does not declare as stale, not invalid" $
    replaceCells limitless fixture [entry 20 (corner "z" 15) (corner "c" 13)] emptyChanges `shouldBe` Left StaleReplacement
  it "reports no change, and returns the very value, when every final cell is its observed cell" $ do
    let held = placeAll emptyChanges [(30, corner "c" 1)]
    replaceCells limitless fixture [entry 20 Air Air, entry 0 (corner "a" 15) (corner "a" 15)] held `shouldBe` Right (ReplaceOutcome False held)
    replaceChanged (must (replaceCells limitless fixture [entry 20 Air Air, one {replaceTile = tile 21}] held)) `shouldBe` True
  it "bounds an unchanged success by the limit like any other result" $ do
    let held = placeAll emptyChanges [(30, corner "c" 1)]
        noOp = [entry 20 Air Air]
    replaceCells (ChangeLimits 1) fixture noOp held `shouldBe` Right (ReplaceOutcome False held)
    replaceCells (ChangeLimits 0) fixture noOp held `shouldBe` Left (ReplaceTooManyRuns 0)
  it "reports a change when only one of the two cells differs, applying that one" $ do
    let result = must (replaceCells limitless fixture [entry 20 Air Air, two] emptyChanges)
    replaceChanged result `shouldBe` True
    result `shouldBe` ReplaceOutcome True (replaceAt emptyChanges 0 (corner "a" 15) (corner "b" 6))

refusalSpec ∷ Spec
refusalSpec = describe "refusals" $ do
  let one = entry 20 Air (corner "c" 13)
      held = placeAll emptyChanges [(30, corner "c" 1)]
      refused request = replaceCells limitless fixture request held
  it "refuses an empty request, three entries and a repeated position as invalid, however the cells compare" $ do
    refused [] `shouldBe` Left InvalidReplacement
    refused [one, entry 21 Air Air, entry 22 Air Air] `shouldBe` Left InvalidReplacement
    refused [one, entry 20 Air (corner "c" 4)] `shouldBe` Left InvalidReplacement
    refused [entry 20 (corner "a" 7) (corner "c" 13), entry 20 (corner "a" 9) (corner "c" 4)] `shouldBe` Left InvalidReplacement
  it "refuses a request of three or more entries without traversing it" $ do
    let three = [one, entry 21 Air Air, entry 22 Air Air]
    replaceCells limitless fixture (take 3 three ++ error "the tail is never read") held `shouldBe` Left InvalidReplacement
    replaceCells limitless fixture (cycle three) held `shouldBe` Left InvalidReplacement
  it "treats an observed material the overlay holds but the source does not declare as stale" $ do
    let withoutC = mustSource (SourceSpec ["a", "b"] [layer 0 4 "a" 15, layer 40 41 "b" 15] [])
        placed = placeAll emptyChanges [(20, corner "c" 13)]
    cellAt withoutC placed (tile 20) `shouldBe` corner "c" 13
    replaceCells limitless withoutC [entry 20 (corner "c" 13) Air] placed `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 20 (corner "c" 13) Air] placed `shouldSatisfy` either (const False) replaceChanged
  it "refuses a corner solid with mask 0 as an observed or a final cell, and an undeclared final material" $ do
    refused [entry 20 (corner "a" 0) (corner "c" 13)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (corner "a" 0)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (corner "z" 13)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (corner "z" 3)] `shouldBe` Left InvalidReplacement
  it "decides an invalid request from the request alone, before a stale observation" $ do
    let staleAndInvalid = [entry 0 (corner "a" 9) Air, entry 20 Air (corner "z" 13)]
    refused staleAndInvalid `shouldBe` Left InvalidReplacement
    refused (reverse staleAndInvalid) `shouldBe` Left InvalidReplacement
    refused [entry 0 (corner "a" 9) Air] `shouldBe` Left StaleReplacement
  it "refuses a result over the limit, applying neither cell, and accepts it at the limit" $ do
    let two = [one, entry 0 (corner "a" 15) (corner "b" 15)]
    replaceCells (ChangeLimits 2) fixture two held `shouldBe` Left (ReplaceTooManyRuns 2)
    replaceCells (ChangeLimits 3) fixture two held `shouldSatisfy` either (const False) ((== 3) . changeIntervalCount . replaceResult)
    replaceCells (ChangeLimits 2) fixture two held `shouldBe` replaceCells (ChangeLimits 2) fixture (reverse two) held
    changeIntervalCount held `shouldBe` 1

contractsSpec ∷ Spec
contractsSpec = describe "removal, narrowing and merging over exact cells" $ do
  let inGap = replaceAt emptyChanges 20 Air (corner "b" 15)
      overSolid = replaceAt emptyChanges 0 (corner "a" 15) (corner "b" 15)
  it "narrows an exact cell keeping its own material, in a source-air gap or over a source of another material" $ do
    let gapNarrowed = must (narrowCell limitless fixture (tile 20) (corner "b" 15) (mask 7) inGap)
        overNarrowed = must (narrowCell limitless fixture (tile 0) (corner "b" 15) (mask 12) overSolid)
    readsAgree gapNarrowed [(20, corner "b" 7)]
    readsAgree overNarrowed [(0, corner "b" 12)]
    readsAgree (must (narrowCell limitless fixture (tile 20) (corner "b" 7) (mask 0) gapNarrowed)) []
    narrowCell limitless fixture (tile 20) (corner "b" 15) (mask 7) gapNarrowed `shouldBe` Left StaleObservation
  it "removes an exact cell: it reads air, reports a change, and leaves no run over source air" $ do
    let removed = must (removeCell limitless fixture (tile 20) inGap)
    removeChanged removed `shouldBe` True
    removeResult removed `shouldBe` emptyChanges
    let overRemoved = must (removeCell limitless fixture (tile 0) overSolid)
    removeChanged overRemoved `shouldBe` True
    readsAgree (removeResult overRemoved) [(0, Air)]
    replacementRuns (removeResult overRemoved) (mustColumn 0 0) `shouldBe` [(mustRange 0 1, ReplaceAir)]
  it "lists as removed only the levels that read air, never a level that reads solid" $ do
    let mixed = placeAll emptyChanges [(0, Air), (1, corner "c" 13), (20, corner "c" 13)]
    removedIntervals mixed (mustColumn 0 0) `shouldBe` [mustRange 0 1]
    removedColumns mixed `shouldBe` [mustColumn 0 0]
    removedIntervals inGap (mustColumn 0 0) `shouldBe` []
    removedColumns inGap `shouldBe` []
    replacedColumns inGap `shouldBe` [mustColumn 0 0]
  it "refuses to merge an overlay that holds an exact cell, and merges the others as before" $ do
    let tagged = must (narrowCell limitless fixture (tile 2) (corner "a" 15) (mask 12) emptyChanges)
    mergeChanges inGap tagged `shouldBe` Left MergeHoldsExactCells
    mergeChanges tagged inGap `shouldBe` Left MergeHoldsExactCells
    mergeChanges inGap inGap `shouldBe` Left MergeHoldsExactCells
    mergeChanges inGap emptyChanges `shouldBe` Left MergeHoldsExactCells
    mergeChanges tagged tagged `shouldBe` Right tagged
    mergeChanges emptyChanges tagged `shouldBe` Right tagged

accountingSpec ∷ Spec
accountingSpec = describe "accounting" $ do
  it "counts and charges an exact run as a payload run, like a mask run" $ do
    let gap = replaceAt emptyChanges 20 Air (corner "c" 13)
        masked = must (narrowCell limitless fixture (tile 2) (corner "a" 15) (mask 12) emptyChanges)
        removed = removeResult (must (removeCell limitless fixture (tile 0) emptyChanges))
    changesBytes gap `shouldBe` changeColumnBytes + replacementRunBytes
    changesBytes gap `shouldBe` changesBytes masked
    let all3 = placeAll (placeAll gap [(2, corner "a" 12)]) [(0, Air)]
    (changeIntervalCount all3, changeColumnCount all3) `shouldBe` (3, 1)
    changesBytes all3 `shouldBe` changeColumnBytes + changeIntervalBytes + 2 * replacementRunBytes
    changesBytes removed `shouldBe` changeColumnBytes + changeIntervalBytes
    hasExactCells removed `shouldBe` False
    (replacementRunBytes, replacementRunsMeetingLevels (7 ∷ Int)) `shouldBe` (24, 7)
  it "rebuilds the same overlay from the runs it reports, tagged and exact together, in any order, and refuses more runs than a limit allows" $ do
    let built = placeAll (placeAll emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (0, Air)]) [(z, if even z then corner "c" 13 else corner "c" 3) | z ← [10 .. 17]]
        column = mustColumn 0 0
        runsOf changes = [(column, range, Tagged tag) | (range, tag) ← replacementRuns changes column] <> [(column, range, Exact cell) | (range, cell) ← exactRuns changes column]
        limitFor n = ChangeLimits n
    changesFromRuns limitless (runsOf built) `shouldBe` Right built
    changesFromRuns limitless (reverse (runsOf built)) `shouldBe` Right built
    -- a mask of zero is air, touching runs of one value coalesce, a later run replaces an earlier one at the same levels
    fmap (\c → replacementRuns c column) (changesFromRuns limitless [(column, mustRange 4 6, Tagged (ReplaceMask (mask 0)))]) `shouldBe` Right [(mustRange 4 6, ReplaceAir)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 22, Exact (corner "c" 13)), (column, mustRange 22 24, Exact (corner "c" 13))]) `shouldBe` Right [(mustRange 20 24, corner "c" 13)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 24, Exact (corner "c" 13)), (column, mustRange 22 23, Exact (corner "c" 3))])
      `shouldBe` Right [(mustRange 20 22, corner "c" 13), (mustRange 22 23, corner "c" 3), (mustRange 23 24, corner "c" 13)]
    changesFromRuns (limitFor (changeIntervalCount built - 1)) (runsOf built) `shouldBe` Left (TooManyRemovedIntervals (changeIntervalCount built - 1))
    fmap changeIntervalCount (changesFromRuns (limitFor (changeIntervalCount built)) (runsOf built)) `shouldBe` Right (changeIntervalCount built)
  it "retains an exact air cell and an exact corner solid of mask zero as air, so no run holds a cell the public contract excludes, and an overlay of them merges" $ do
    let column = mustColumn 0 0
        zero = CornerSolid (mustMaterial "c") (mask 0)
        airOnly = changesFromRuns limitless [(column, mustRange 4 6, Exact Air), (column, mustRange 8 9, Exact zero)]
    fmap (\c → (replacementRuns c column, exactRuns c column, hasExactCells c)) airOnly `shouldBe` Right ([(mustRange 4 6, ReplaceAir), (mustRange 8 9, ReplaceAir)], [], False)
    fmap (\c → cellAt fixture c (tile 8)) airOnly `shouldBe` Right Air
    either (const False) (\c → either (const False) (const True) (mergeChanges c emptyChanges)) airOnly `shouldBe` True
  it "answers the highest solid cell from a list of runs, highest first, exactly as from the overlay those runs make, over the source and under a ceiling of known air" $
    property $ forAll runSet $ \runs → forAll (chooseInteger (-3, 45)) $ \top →
      let column = mustColumn 0 0
          overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
          listed = reverse [(r, run) | (_, r, run) ← runs]
          -- under a ceiling, the levels at or above it that no run covers are air: the overlay says so with air runs added first
          airAbove = [(column, mustRange top 60, Tagged ReplaceAir)]
       in (highestOccupiedOf fixture column Nothing listed, highestOccupiedOf fixture column (Just (fromInteger top)) listed)
            === (highestOccupied fixture (overlayOf runs) column, highestOccupied fixture (overlayOf (airAbove <> runs)) column)
  it "answers a highest-occupied read at the run that settles it, forcing the list no further" $ do
    let column = mustColumn 0 0
        beyond = error "the list was forced past the run that settles the answer"
    -- the highest run is an exact solid; nothing after it is looked at
    fmap (axisValue . occupiedLevel) (highestOccupiedOf fixture column (Just 30) [(mustRange 20 22, Exact (corner "c" 13)), beyond]) `shouldBe` Just 21
    -- the ground in a gap above a run is the answer, and the run under the gap is the last the list is forced to
    fmap (axisValue . occupiedLevel) (highestOccupiedOf fixture column (Just 30) [(mustRange 20 22, Tagged ReplaceAir), (mustRange 0 1, Tagged ReplaceAir), beyond]) `shouldBe` Just 3
  it "answers an empty column at a removal that reaches the bottom level, forcing the list no further" $ do
    let column = mustColumn 0 0
        beyond = error "the list was forced past the run that settles the answer"
        everything = (mustRange axisMinValue (axisMaxValue + 1), Tagged ReplaceAir)
    highestOccupiedOf fixture column Nothing [everything, beyond] `shouldBe` Nothing
    -- under a low ceiling a retained placement above it still counts, and the removal still ends the read
    fmap (axisValue . occupiedLevel) (highestOccupiedOf fixture column (Just 3) [(mustRange 20 22, Exact (corner "c" 13)), everything, beyond]) `shouldBe` Just 21
    highestOccupiedOf fixture column (Just 3) [everything, beyond] `shouldBe` Nothing
  it "answers the same material and shape from a run list as from its overlay for a mask across two source materials, and over alternating runs at every level" $ do
    let column = mustColumn 0 0
        -- two source materials meeting at level 2, so a run across the boundary reads each level with its own
        stacked = mustSource (SourceSpec ["a", "b", "c"] [layer 0 2 "a" 15, layer 2 4 "b" 15] [])
        overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
        agree source runs = (highestOccupiedOf source column Nothing (reverse [(r, run) | (_, r, run) ← runs]), highestOccupied source (overlayOf runs) column)
        across top = [(column, mustRange 1 top, Tagged (ReplaceMask (mask 5)))]
        alternating = [(column, mustRange z (z + 1), if even z then Exact (corner "c" 13) else Tagged (ReplaceMask (mask 9))) | z ← [-2 .. 7]]
        both source runs = let (fromList, fromOverlay) = agree source runs in (fromList, fromList == fromOverlay)
    -- the mask's highest level is in "b" when it reaches level 3 and in "b" or "a" below it: the whole answer, not only the height
    forM_ [2 .. 6] $ \top → snd (both stacked (across top)) `shouldBe` True
    fmap occupiedMaterial (fst (both stacked [(column, mustRange 1 4, Tagged (ReplaceMask (mask 5))), (column, mustRange 4 6, Tagged ReplaceAir)])) `shouldBe` Just (mustMaterial "b")
    fmap occupiedMaterial (fst (both stacked [(column, mustRange 0 2, Tagged (ReplaceMask (mask 5))), (column, mustRange 2 6, Tagged ReplaceAir)])) `shouldBe` Just (mustMaterial "a")
    -- every level of a window holds its own run, ending on each kind in turn
    forM_ [1 .. length alternating] $ \n → do
      snd (both stacked (take n alternating)) `shouldBe` True
      snd (both fixture (take n alternating)) `shouldBe` True
  it "bounds the runs of an overlay of alternating exact cells by one per level" $ do
    let alternating = placeAll emptyChanges [(z, if even z then corner "c" 13 else corner "c" 3) | z ← [10 .. 17]]
    changeIntervalCount alternating `shouldBe` 8
    changeIntervalCount alternating `shouldSatisfy` (<= replacementRunsMeetingLevels (8 ∷ Int))
    changesBytes alternating `shouldBe` changeColumnBytes + 8 * replacementRunBytes

-- | Ascending, disjoint runs of one column around the fixture's levels: any run a store may hold (air, a corner mask of the source's cell, an exact cell),
-- with gaps between some.
runSet ∷ Gen [(Column, ZRange, ChangeRun)]
runSet = go (-4)
  where
    go from
      | from >= 44 = pure []
      | otherwise = do
          gap ← chooseInteger (0, 7)
          len ← chooseInteger (1, 6)
          run ← elements [Tagged ReplaceAir, Tagged (ReplaceMask (mask 0)), Tagged (ReplaceMask (mask 5)), Tagged (ReplaceMask (mask 15)), Exact (corner "c" 13), Exact (corner "c" 9), Exact Air]
          let lo = from + gap
          stop ← frequency [(1, pure True), (6, pure False)]
          if stop then pure [] else ((mustColumn 0 0, mustRange lo (lo + len), run) :) <$> go (lo + len)

-- | One edit of a bounded column: the final cell of a level.
data Edit = Edit Integer Cell
  deriving stock (Show)

instance Arbitrary Edit where
  arbitrary = Edit <$> choose (0, 7) <*> elements finals

finals ∷ [Cell]
finals = Air : [corner m k | m ← ["a", "b", "c"], k ← [1, 6, 13, 15]]

modelSpec ∷ Spec
modelSpec = describe "against a per-level model" $
  it "agrees with the model after random exchanges, keeps one form per content and restores to the empty value" $
    property $ \(edits ∷ [Edit]) →
      let apply (soFar, held) (Edit z final) =
            let observed = held !! fromInteger z
                result = replaceCells limitless fixture [entry z observed final] soFar
             in (replaceResult (must result), [if toInteger i == z then final else c | (i, c) ← zip [0 ∷ Int ..] held])
          start = (emptyChanges, map base [0 .. 7])
          (changes, cells) = foldl apply start edits
          read' c = [cellAt fixture c (tile z) | z ← [0 .. 7]]
          -- the same final contents placed level by level in the opposite order
          rebuilt = placeAll emptyChanges (reverse (zip [0 .. 7] cells))
          restored = placeAll changes (zip [0 .. 7] (map base [0 .. 7]))
       in conjoin
            [ counterexample "reads" (read' changes === cells)
            , counterexample "one form" (rebuilt === changes)
            , counterexample "restored" (restored === emptyChanges)
            , counterexample "count" (changeIntervalCount changes === length (exactOf changes) + length (replacementRuns changes (mustColumn 0 0)))
            ]
