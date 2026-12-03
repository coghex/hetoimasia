-- | Examples for exact replacement cells: the conditional exchange of one or two
-- observed cells for exact final cells, including a solid in a long source-air
-- span, a material or family the source lacks, restoration to the source cell,
-- and the cell, column, surface and resident reads agreeing on every level.
module Test.Terrain.Replacement (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (TileCoord, axisValue)
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask, mkShapeId)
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

side ∷ String → Int → Cell
side material value = Solid (mustMaterial material) (either (error . show) id (mkShapeId value))

-- | Side 0 of @a@ on levels 0 and 1, corner 15 of @a@ on levels 2 and 3, side 15
-- of @b@ at level 40. Levels 4 to 39 are a long source-air span and every level
-- above 40 is air. @c@ is declared and never placed, and @z@ is not declared.
fixture ∷ Source
fixture =
  mustSource
    ( SourceSpec
        ["a", "b", "c"]
        [layer 0 2 "a" 0, cornerLayer 2 4 "a" 15, layer 40 41 "b" 15]
        []
    )

-- | What the source holds at a level of column (0, 0).
base ∷ Integer → Cell
base z
  | z == 0 || z == 1 = side "a" 0
  | z == 2 || z == 3 = corner "a" 15
  | z == 40 = side "b" 15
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
    let inGap = replaceAt emptyChanges 20 Air (side "c" 3)
        above = replaceAt emptyChanges 100 Air (corner "b" 6)
    readsAgree inGap [(20, side "c" 3)]
    readsAgree above [(100, corner "b" 6)]
    exactOf inGap `shouldBe` [(20, 21, side "c" 3)]
    (changeIntervalCount inGap, hasExactCells inGap) `shouldBe` (1, True)
  it "changes the material, the side and the family of a source solid, side 0 and corner 15 staying distinct" $ do
    readsAgree (replaceAt emptyChanges 0 (side "a" 0) (side "b" 0)) [(0, side "b" 0)]
    readsAgree (replaceAt emptyChanges 0 (side "a" 0) (side "a" 5)) [(0, side "a" 5)]
    readsAgree (replaceAt emptyChanges 40 (side "b" 15) (corner "b" 15)) [(40, corner "b" 15)]
    readsAgree (replaceAt emptyChanges 2 (corner "a" 15) (side "a" 0)) [(2, side "a" 0)]
    let toCorner = replaceAt emptyChanges 0 (side "a" 0) (corner "a" 15)
    readsAgree toCorner [(0, corner "a" 15)]
    -- the observation names the family: side 0 no longer matches, corner 15 does
    replaceCells limitless fixture [entry 0 (side "a" 0) Air] toCorner `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 0 (corner "a" 15) Air] toCorner `shouldSatisfy` either (const False) replaceChanged
  it "grows a corner cell by one corner, in the source's own material and in an exact one" $ do
    let narrowed = must (narrowCell limitless fixture (tile 2) (corner "a" 15) (mask 12) emptyChanges)
        grown = replaceAt narrowed 2 (corner "a" 12) (corner "a" 14)
    readsAgree grown [(2, corner "a" 14)]
    let exact = replaceAt emptyChanges 20 Air (corner "b" 3)
    readsAgree (replaceAt exact 20 (corner "b" 3) (corner "b" 7)) [(20, corner "b" 7)]
  it "removes a solid and fills the level again" $ do
    let removed = replaceAt emptyChanges 1 (side "a" 0) Air
    readsAgree removed [(1, Air)]
    readsAgree (replaceAt removed 1 Air (side "b" 9)) [(1, side "b" 9)]

restorationSpec ∷ Spec
restorationSpec = describe "restoration" $ do
  it "leaves no run at a level restored to its source cell, whatever it held in between" $ do
    forM_ [(20, Air, side "c" 3), (0, side "a" 0, side "b" 0), (2, corner "a" 15, corner "a" 9), (40, side "b" 15, Air)] $ \(z, source, edited) → do
      let changed = replaceAt emptyChanges z source edited
      replaceAt changed z edited source `shouldBe` emptyChanges
  it "restores one level of a run without changing the answers at the levels beside it" $ do
    let run = placeAll emptyChanges [(z, side "c" 3) | z ← [18 .. 22]]
        restored = replaceAt run 20 (side "c" 3) Air
    exactOf run `shouldBe` [(18, 23, side "c" 3)]
    exactOf restored `shouldBe` [(18, 20, side "c" 3), (21, 23, side "c" 3)]
    readsAgree restored [(z, side "c" 3) | z ← [18, 19, 21, 22]]
  it "restores a source solid that a neighbouring exact run surrounds" $ do
    let surrounded = placeAll emptyChanges [(39, side "c" 3), (40, side "c" 3), (41, side "c" 3)]
    readsAgree surrounded [(39, side "c" 3), (40, side "c" 3), (41, side "c" 3)]
    let restored = replaceAt surrounded 40 (side "c" 3) (side "b" 15)
    readsAgree restored [(39, side "c" 3), (41, side "c" 3)]
    exactOf restored `shouldBe` [(39, 40, side "c" 3), (41, 42, side "c" 3)]

runSpec ∷ Spec
runSpec = describe "runs" $ do
  it "keeps disjoint runs apart and coalesces a run across a source boundary, in whatever order its levels are placed" $ do
    let crossing = [(z, side "b" 3) | z ← [38 .. 41]]
        forward = placeAll emptyChanges crossing
        backward = placeAll emptyChanges (reverse crossing)
    exactOf forward `shouldBe` [(38, 42, side "b" 3)]
    forward `shouldBe` backward
    readsAgree forward crossing
    let disjoint = placeAll forward [(10, side "c" 1), (30, side "c" 1)]
    exactOf disjoint `shouldBe` [(10, 11, side "c" 1), (30, 31, side "c" 1), (38, 42, side "b" 3)]
    readsAgree disjoint (crossing ++ [(10, side "c" 1), (30, side "c" 1)])
  it "splits a run at an edit inside it and joins two runs when the gap between them is filled" $ do
    let run = placeAll emptyChanges [(z, side "c" 3) | z ← [20 .. 24]]
        split = replaceAt run 22 (side "c" 3) (corner "c" 3)
    exactOf split `shouldBe` [(20, 22, side "c" 3), (22, 23, corner "c" 3), (23, 25, side "c" 3)]
    readsAgree split ([(z, side "c" 3) | z ← [20, 21, 23, 24]] ++ [(22, corner "c" 3)])
    exactOf (replaceAt split 22 (corner "c" 3) (side "c" 3)) `shouldBe` [(20, 25, side "c" 3)]
  it "reads a mask run and an exact run side by side in one column" $ do
    let mixed = placeAll emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (4, side "c" 3), (5, side "c" 3)]
    replacementRuns mixed (mustColumn 0 0) `shouldBe` [(mustRange 2 4, ReplaceMask (mask 12))]
    exactOf mixed `shouldBe` [(4, 6, side "c" 3)]
    readsAgree mixed [(2, corner "a" 12), (3, corner "a" 12), (4, side "c" 3), (5, side "c" 3)]

pairSpec ∷ Spec
pairSpec = describe "a pair of cells" $ do
  let one = entry 20 Air (side "c" 3)
      two = entry 0 (side "a" 0) (corner "b" 6)
      far = CellReplacement (mustTile 5 5 7) Air (side "b" 2)
  it "applies both cells together, whatever the order of the entries" $ do
    let forward = replaceCells limitless fixture [one, two] emptyChanges
        backward = replaceCells limitless fixture [two, one] emptyChanges
    forward `shouldBe` backward
    let result = replaceResult (must forward)
    replaceChanged (must forward) `shouldBe` True
    readsAgree result [(20, side "c" 3), (0, corner "b" 6)]
    result `shouldBe` replaceAt (replaceAt emptyChanges 20 Air (side "c" 3)) 0 (side "a" 0) (corner "b" 6)
    let apart = replaceCells limitless fixture [one, far] emptyChanges
    apart `shouldBe` replaceCells limitless fixture [far, one] emptyChanges
    cellAt fixture (replaceResult (must apart)) (mustTile 5 5 7) `shouldBe` side "b" 2
  it "changes neither cell when one observation is stale, in either order" $ do
    let stale = entry 0 (side "a" 7) Air
        held = placeAll emptyChanges [(30, side "c" 1)]
    replaceCells limitless fixture [one, stale] held `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [stale, one] held `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 20 (side "c" 3) Air, two] held `shouldBe` Left StaleReplacement
  it "treats an observed material the source does not declare as stale, not invalid" $
    replaceCells limitless fixture [entry 20 (side "z" 0) (side "c" 3)] emptyChanges `shouldBe` Left StaleReplacement
  it "reports no change, and returns the very value, when every final cell is its observed cell" $ do
    let held = placeAll emptyChanges [(30, side "c" 1)]
    replaceCells limitless fixture [entry 20 Air Air, entry 0 (side "a" 0) (side "a" 0)] held `shouldBe` Right (ReplaceOutcome False held)
    replaceChanged (must (replaceCells limitless fixture [entry 20 Air Air, one {replaceTile = tile 21}] held)) `shouldBe` True
  it "bounds an unchanged success by the limit like any other result" $ do
    let held = placeAll emptyChanges [(30, side "c" 1)]
        noOp = [entry 20 Air Air]
    replaceCells (ChangeLimits 1) fixture noOp held `shouldBe` Right (ReplaceOutcome False held)
    replaceCells (ChangeLimits 0) fixture noOp held `shouldBe` Left (ReplaceTooManyRuns 0)
  it "reports a change when only one of the two cells differs, applying that one" $ do
    let result = must (replaceCells limitless fixture [entry 20 Air Air, two] emptyChanges)
    replaceChanged result `shouldBe` True
    result `shouldBe` ReplaceOutcome True (replaceAt emptyChanges 0 (side "a" 0) (corner "b" 6))

refusalSpec ∷ Spec
refusalSpec = describe "refusals" $ do
  let one = entry 20 Air (side "c" 3)
      held = placeAll emptyChanges [(30, side "c" 1)]
      refused request = replaceCells limitless fixture request held
  it "refuses an empty request, three entries and a repeated position as invalid, however the cells compare" $ do
    refused [] `shouldBe` Left InvalidReplacement
    refused [one, entry 21 Air Air, entry 22 Air Air] `shouldBe` Left InvalidReplacement
    refused [one, entry 20 Air (side "c" 4)] `shouldBe` Left InvalidReplacement
    refused [entry 20 (side "a" 7) (side "c" 3), entry 20 (side "a" 9) (side "c" 4)] `shouldBe` Left InvalidReplacement
  it "refuses a request of three or more entries without traversing it" $ do
    let three = [one, entry 21 Air Air, entry 22 Air Air]
    replaceCells limitless fixture (take 3 three ++ error "the tail is never read") held `shouldBe` Left InvalidReplacement
    replaceCells limitless fixture (cycle three) held `shouldBe` Left InvalidReplacement
  it "treats an observed material the overlay holds but the source does not declare as stale" $ do
    let withoutC = mustSource (SourceSpec ["a", "b"] [layer 0 2 "a" 0, cornerLayer 2 4 "a" 15, layer 40 41 "b" 15] [])
        placed = placeAll emptyChanges [(20, side "c" 3)]
    cellAt withoutC placed (tile 20) `shouldBe` side "c" 3
    replaceCells limitless withoutC [entry 20 (side "c" 3) Air] placed `shouldBe` Left StaleReplacement
    replaceCells limitless fixture [entry 20 (side "c" 3) Air] placed `shouldSatisfy` either (const False) replaceChanged
  it "refuses a corner solid with mask 0 as an observed or a final cell, and an undeclared final material" $ do
    refused [entry 20 (corner "a" 0) (side "c" 3)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (corner "a" 0)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (side "z" 3)] `shouldBe` Left InvalidReplacement
    refused [entry 20 Air (corner "z" 3)] `shouldBe` Left InvalidReplacement
  it "decides an invalid request from the request alone, before a stale observation" $ do
    let staleAndInvalid = [entry 0 (side "a" 9) Air, entry 20 Air (side "z" 3)]
    refused staleAndInvalid `shouldBe` Left InvalidReplacement
    refused (reverse staleAndInvalid) `shouldBe` Left InvalidReplacement
    refused [entry 0 (side "a" 9) Air] `shouldBe` Left StaleReplacement
  it "refuses a result over the limit, applying neither cell, and accepts it at the limit" $ do
    let two = [one, entry 0 (side "a" 0) (side "b" 0)]
    replaceCells (ChangeLimits 2) fixture two held `shouldBe` Left (ReplaceTooManyRuns 2)
    replaceCells (ChangeLimits 3) fixture two held `shouldSatisfy` either (const False) ((== 3) . changeIntervalCount . replaceResult)
    replaceCells (ChangeLimits 2) fixture two held `shouldBe` replaceCells (ChangeLimits 2) fixture (reverse two) held
    changeIntervalCount held `shouldBe` 1

contractsSpec ∷ Spec
contractsSpec = describe "removal, narrowing and merging over exact cells" $ do
  let inGap = replaceAt emptyChanges 20 Air (corner "b" 15)
      overSolid = replaceAt emptyChanges 0 (side "a" 0) (corner "b" 15)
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
    let mixed = placeAll emptyChanges [(0, Air), (1, side "c" 3), (20, side "c" 3)]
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
    let gap = replaceAt emptyChanges 20 Air (side "c" 3)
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
    let built = placeAll (placeAll emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (0, Air)]) [(z, if even z then side "c" 3 else corner "c" 3) | z ← [10 .. 17]]
        column = mustColumn 0 0
        runsOf changes = [(column, range, Tagged tag) | (range, tag) ← replacementRuns changes column] <> [(column, range, Exact cell) | (range, cell) ← exactRuns changes column]
        limitFor n = ChangeLimits n
    changesFromRuns limitless (runsOf built) `shouldBe` Right built
    changesFromRuns limitless (reverse (runsOf built)) `shouldBe` Right built
    -- a mask of zero is air, touching runs of one value coalesce, a later run replaces an earlier one at the same levels
    fmap (\c → replacementRuns c column) (changesFromRuns limitless [(column, mustRange 4 6, Tagged (ReplaceMask (mask 0)))]) `shouldBe` Right [(mustRange 4 6, ReplaceAir)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 22, Exact (side "c" 3)), (column, mustRange 22 24, Exact (side "c" 3))]) `shouldBe` Right [(mustRange 20 24, side "c" 3)]
    fmap (\c → exactRuns c column) (changesFromRuns limitless [(column, mustRange 20 24, Exact (side "c" 3)), (column, mustRange 22 23, Exact (corner "c" 3))])
      `shouldBe` Right [(mustRange 20 22, side "c" 3), (mustRange 22 23, corner "c" 3), (mustRange 23 24, side "c" 3)]
    changesFromRuns (limitFor (changeIntervalCount built - 1)) (runsOf built) `shouldBe` Left (TooManyRemovedIntervals (changeIntervalCount built - 1))
    fmap changeIntervalCount (changesFromRuns (limitFor (changeIntervalCount built)) (runsOf built)) `shouldBe` Right (changeIntervalCount built)
  it "retains an exact air cell and an exact corner solid of mask zero as air, so no run holds a cell the public contract excludes, and an overlay of them merges" $ do
    let column = mustColumn 0 0
        zero = CornerSolid (mustMaterial "c") (mask 0)
        airOnly = changesFromRuns limitless [(column, mustRange 4 6, Exact Air), (column, mustRange 8 9, Exact zero)]
    fmap (\c → (replacementRuns c column, exactRuns c column, hasExactCells c)) airOnly `shouldBe` Right ([(mustRange 4 6, ReplaceAir), (mustRange 8 9, ReplaceAir)], [], False)
    fmap (\c → cellAt fixture c (tile 8)) airOnly `shouldBe` Right Air
    either (const False) (\c → either (const False) (const True) (mergeChanges c emptyChanges)) airOnly `shouldBe` True
  it "answers the highest solid cell from a list of ascending runs exactly as from the overlay those runs make, over the source and under a ceiling of known air" $
    property $ forAll runSet $ \runs → forAll (chooseInteger (-3, 45)) $ \top →
      let column = mustColumn 0 0
          overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
          listed = [(r, run) | (_, r, run) ← runs]
          -- under a ceiling, the levels at or above it that no run covers are air: the overlay says so with air runs added first
          airAbove = [(column, mustRange top 60, Tagged ReplaceAir)]
       in (highestOccupiedOf fixture column Nothing listed, highestOccupiedOf fixture column (Just (fromInteger top)) listed)
            === (highestOccupied fixture (overlayOf runs) column, highestOccupied fixture (overlayOf (airAbove <> runs)) column)
  it "answers the same material and shape from a run list as from its overlay for a mask across two source materials, and over alternating runs at every level" $ do
    let column = mustColumn 0 0
        -- two source materials meeting at level 2, so a run across the boundary reads each level with its own
        stacked = mustSource (SourceSpec ["a", "b", "c"] [layer 0 2 "a" 0, layer 2 4 "b" 0] [])
        overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
        agree source runs = (highestOccupiedOf source column Nothing [(r, run) | (_, r, run) ← runs], highestOccupied source (overlayOf runs) column)
        across top = [(column, mustRange 1 top, Tagged (ReplaceMask (mask 5)))]
        alternating = [(column, mustRange z (z + 1), if even z then Exact (side "c" 3) else Tagged (ReplaceMask (mask 9))) | z ← [-2 .. 7]]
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
    let alternating = placeAll emptyChanges [(z, if even z then side "c" 3 else corner "c" 3) | z ← [10 .. 17]]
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
          run ← elements [Tagged ReplaceAir, Tagged (ReplaceMask (mask 0)), Tagged (ReplaceMask (mask 5)), Tagged (ReplaceMask (mask 15)), Exact (side "c" 3), Exact (corner "c" 9), Exact Air]
          let lo = from + gap
          stop ← frequency [(1, pure True), (6, pure False)]
          if stop then pure [] else ((mustColumn 0 0, mustRange lo (lo + len), run) :) <$> go (lo + len)

-- | One edit of a bounded column: the final cell of a level.
data Edit = Edit Integer Cell
  deriving stock (Show)

instance Arbitrary Edit where
  arbitrary = Edit <$> choose (0, 7) <*> elements finals

finals ∷ [Cell]
finals = Air : [side m s | m ← ["a", "b", "c"], s ← [0, 3, 15]] ++ [corner m k | m ← ["a", "b", "c"], k ← [1, 6, 15]]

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
