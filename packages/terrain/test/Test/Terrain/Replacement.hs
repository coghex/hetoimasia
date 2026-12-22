-- | Examples for exact replacement cells: the conditional exchange of one to three
-- observed cells for exact final cells, including a solid in a long source-air
-- span, a material the source lacks, restoration to the source cell, the runs,
-- charges and limits of exact cells, the refusal to merge one, the cell,
-- column, surface and resident reads agreeing on every level, and exact corner
-- contents exchanged, restored and removed whole.
--
-- Every example that reads or edits terrain stands on a function source built
-- from ground stated as data ("Test.Terrain.StatedSource"), held with every
-- chunk its reads and edits need; a read or an edit that answers 'Left' for the
-- ground fails the example, but for those about ground that is not held. Expected values are literals, this module's own
-- statement of column (0, 0), level by level, or, for the list form of the
-- highest occupied read, the overlay form's answer.
module Test.Terrain.Replacement (spec) where

import Control.Monad (forM_)
import Data.List (permutations)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue)
import Hetoimasia.Terrain.Generated (GroundFailure (..), HeldSource)
import Hetoimasia.Terrain.Palette
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Resident
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Test.Hspec
import Test.QuickCheck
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

-- | The answer of a run-list read over held ground, which neither fails nor refuses.
answered ∷ Either GroundFailure (Either QueryError a) → a
answered = either (\e → error ("a run-list read refused: " <> show e)) id . held

-- ---------------------------------------------------------------------------
-- The grounds, each stated once. In each, material a is named from the lowest
-- supported level, so nothing is below it, and every level below 0 is air.

-- | A long gap: material a, a full block, at levels 0 to 3; air at levels 4 to
-- 39; material b, a full block, at level 40; the sky at level 41. Material c is
-- declared and no cell holds it, and @z@ is not declared.
longGap ∷ StatedGround
longGap = StatedGround ["a", "b", "c"] 41 [(lowest, "a", 15), (0, "a", 0), (4, "a", 15), (40, "a", 0), (41, "b", 15)] []

-- | A long gap without c: the same cells and sky, with materials a and b only.
longGapWithoutC ∷ StatedGround
longGapWithoutC = StatedGround ["a", "b"] 41 [(lowest, "a", 15), (0, "a", 0), (4, "a", 15), (40, "a", 0), (41, "b", 15)] []

-- | Two materials stacked: material a, a full block, at levels 0 and 1 and
-- material b, a full block, at levels 2 and 3, so a run across level 2 reads
-- each level with its own; the sky at level 4. Material c is declared and no
-- cell holds it.
twoMaterialsStacked ∷ StatedGround
twoMaterialsStacked = StatedGround ["a", "b", "c"] 4 [(lowest, "a", 15), (0, "a", 0), (2, "a", 15), (4, "b", 15)] []

-- | A ground held with the three chunks of column region (0, 0) that the levels
-- read and edited below the sky lie in: levels −32 to 63.
onHeld ∷ StatedGround → (∀ s. HeldSource s → r) → r
onHeld ground = withStatedHeld ground [(0, 0, -1), (0, 0, 0), (0, 0, 1)]

-- | A step of granite: granite at every level below 1, and one full granite block standing on it at (15, 15, 1); the sky at
-- level 2. Gravel is declared and no cell holds it.
granite ∷ StatedGround
granite = StatedGround ["granite", "gravel"] 2 [(1, "granite", 15), (2, "granite", 0)] [((15, 15, 1), Just ("granite", 15))]

-- | The strike of the design: the block loses one corner, and the cells east and south of it take the rubble, one of them
-- as a corner partly filled. The three cells lie in three regions.
strike ∷ [CellReplacement]
strike =
  [ CellReplacement (mustTile 15 15 1) (corner "granite" 15) (corner "granite" 14)
  , CellReplacement (mustTile 16 15 1) Air (corner "gravel" 8)
  , CellReplacement (mustTile 15 16 1) Air (contents [(NorthEast, "gravel", PartialCorner 1)])
  ]

-- | What a long gap holds at a level of column (0, 0).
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

-- | The exchange, over held ground.
exchange ∷ HeldSource s → [CellReplacement] → Changes → Either ReplaceError ReplaceOutcome
exchange ground request changes = held (replaceCells limitless ground request changes)

narrowAt ∷ HeldSource s → Changes → Integer → Cell → Int → Either NarrowError Changes
narrowAt ground changes z expected target = held (narrowCell limitless ground (tile z) expected (mask target) changes)

removeAt ∷ HeldSource s → Changes → Integer → Either ChangeError RemoveOutcome
removeAt ground changes z = held (removeCell limitless ground (tile z) changes)

-- | Replace one observed cell and keep the result.
replaceAt ∷ HeldSource s → Changes → Integer → Cell → Cell → Changes
replaceAt ground changes z observed final = replaceResult (must (exchange ground [entry z observed final] changes))

-- | Replace each level of a list in turn, observing what the overlay holds.
placeAll ∷ HeldSource s → Changes → [(Integer, Cell)] → Changes
placeAll ground = foldl (\changes (z, final) → replaceAt ground changes z (held (cellAt ground changes (tile z))) final)

cellsAt ∷ HeldSource s → Changes → [Cell]
cellsAt ground changes = [held (cellAt ground changes (tile z)) | z ← levels]

-- | Every read of column (0, 0) over 'levels' answers the source cells with the
-- given levels replaced: the cell query, the column runs, the highest occupied
-- cell and the resident detail, the last also when the levels were resident
-- before the edit. The resident detail starts from the empty palette, which
-- grows by the materials a materialization meets.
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

exactOf ∷ Changes → [(Integer, Integer, Cell)]
exactOf changes = [(toInteger (zRangeLo r), toInteger (zRangeHi r), c) | (r, c) ← exactRuns changes (mustColumn 0 0)]

spec ∷ Spec
spec = describe "Exact replacement cells" $ do
  placementSpec
  restorationSpec
  runSpec
  pairSpec
  contentsSpec
  refusalSpec
  contractsSpec
  accountingSpec
  modelSpec

placementSpec ∷ Spec
placementSpec = describe "placement" $ do
  it "places a differently materialled solid inside a long source-air span, below and above the source's top" $
    onHeld longGap $ \ground → do
      let inGap = replaceAt ground emptyChanges 20 Air (corner "c" 13)
          above = replaceAt ground emptyChanges 100 Air (corner "b" 6)
      readsAgree ground inGap [(20, corner "c" 13)]
      readsAgree ground above [(100, corner "b" 6)]
      exactOf inGap `shouldBe` [(20, 21, corner "c" 13)]
      (changeIntervalCount inGap, hasExactCells inGap) `shouldBe` (1, True)
  it "changes the material and the corner mask of a source solid, and leaves one replaced by its own cell unchanged" $
    onHeld longGap $ \ground → do
      readsAgree ground (replaceAt ground emptyChanges 0 (corner "a" 15) (corner "b" 15)) [(0, corner "b" 15)]
      readsAgree ground (replaceAt ground emptyChanges 0 (corner "a" 15) (corner "a" 5)) [(0, corner "a" 5)]
      readsAgree ground (replaceAt ground emptyChanges 40 (corner "b" 15) (corner "b" 9)) [(40, corner "b" 9)]
      replaceAt ground emptyChanges 2 (corner "a" 15) (corner "a" 15) `shouldBe` emptyChanges
      -- the observation names the cell: the replaced cell no longer matches the source's
      let toNarrow = replaceAt ground emptyChanges 0 (corner "a" 15) (corner "a" 9)
      exchange ground [entry 0 (corner "a" 15) Air] toNarrow `shouldBe` Left StaleReplacement
      exchange ground [entry 0 (corner "a" 9) Air] toNarrow `shouldSatisfy` either (const False) replaceChanged
  it "grows a corner cell by one corner, in the source's own material and in an exact one" $
    onHeld longGap $ \ground → do
      let narrowed = must (narrowAt ground emptyChanges 2 (corner "a" 15) 12)
          grown = replaceAt ground narrowed 2 (corner "a" 12) (corner "a" 14)
      readsAgree ground grown [(2, corner "a" 14)]
      let exact = replaceAt ground emptyChanges 20 Air (corner "b" 3)
      readsAgree ground (replaceAt ground exact 20 (corner "b" 3) (corner "b" 7)) [(20, corner "b" 7)]
  it "removes a solid and fills the level again" $
    onHeld longGap $ \ground → do
      let removed = replaceAt ground emptyChanges 1 (corner "a" 15) Air
      readsAgree ground removed [(1, Air)]
      readsAgree ground (replaceAt ground removed 1 Air (corner "b" 9)) [(1, corner "b" 9)]

restorationSpec ∷ Spec
restorationSpec = describe "restoration" $ do
  it "restores one level of a run without changing the answers at the levels beside it" $
    onHeld longGap $ \ground → do
      let run = placeAll ground emptyChanges [(z, corner "c" 13) | z ← [18 .. 22]]
          restored = replaceAt ground run 20 (corner "c" 13) Air
      exactOf run `shouldBe` [(18, 23, corner "c" 13)]
      exactOf restored `shouldBe` [(18, 20, corner "c" 13), (21, 23, corner "c" 13)]
      readsAgree ground restored [(z, corner "c" 13) | z ← [18, 19, 21, 22]]
  it "restores a source solid that a neighbouring exact run surrounds" $
    onHeld longGap $ \ground → do
      let surrounded = placeAll ground emptyChanges [(39, corner "c" 13), (40, corner "c" 13), (41, corner "c" 13)]
      readsAgree ground surrounded [(39, corner "c" 13), (40, corner "c" 13), (41, corner "c" 13)]
      let restored = replaceAt ground surrounded 40 (corner "c" 13) (corner "b" 15)
      readsAgree ground restored [(39, corner "c" 13), (41, corner "c" 13)]
      exactOf restored `shouldBe` [(39, 40, corner "c" 13), (41, 42, corner "c" 13)]

runSpec ∷ Spec
runSpec = describe "runs" $ do
  it "keeps disjoint runs apart and coalesces a run across a source boundary, in whatever order its levels are placed" $
    onHeld longGap $ \ground → do
      let crossing = [(z, corner "c" 13) | z ← [38 .. 41]]
          forward = placeAll ground emptyChanges crossing
          backward = placeAll ground emptyChanges (reverse crossing)
      exactOf forward `shouldBe` [(38, 42, corner "c" 13)]
      forward `shouldBe` backward
      readsAgree ground forward crossing
      let disjoint = placeAll ground forward [(10, corner "c" 1), (30, corner "c" 1)]
      exactOf disjoint `shouldBe` [(10, 11, corner "c" 1), (30, 31, corner "c" 1), (38, 42, corner "c" 13)]
      readsAgree ground disjoint (crossing ++ [(10, corner "c" 1), (30, corner "c" 1)])
  it "splits a run at an edit inside it and joins two runs when the gap between them is filled" $
    onHeld longGap $ \ground → do
      let run = placeAll ground emptyChanges [(z, corner "c" 13) | z ← [20 .. 24]]
          split = replaceAt ground run 22 (corner "c" 13) (corner "c" 3)
      exactOf split `shouldBe` [(20, 22, corner "c" 13), (22, 23, corner "c" 3), (23, 25, corner "c" 13)]
      readsAgree ground split ([(z, corner "c" 13) | z ← [20, 21, 23, 24]] ++ [(22, corner "c" 3)])
      exactOf (replaceAt ground split 22 (corner "c" 3) (corner "c" 13)) `shouldBe` [(20, 25, corner "c" 13)]
  it "reads a mask run and an exact run side by side in one column" $
    onHeld longGap $ \ground → do
      let mixed = placeAll ground emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (4, corner "c" 13), (5, corner "c" 13)]
      replacementRuns mixed (mustColumn 0 0) `shouldBe` [(mustRange 2 4, ReplaceMask (mask 12))]
      exactOf mixed `shouldBe` [(4, 6, corner "c" 13)]
      readsAgree ground mixed [(2, corner "a" 12), (3, corner "a" 12), (4, corner "c" 13), (5, corner "c" 13)]

pairSpec ∷ Spec
pairSpec = describe "cells exchanged together" $ do
  let one = entry 20 Air (corner "c" 13)
      two = entry 0 (corner "a" 15) (corner "b" 6)
      far = CellReplacement (mustTile 5 5 7) Air (corner "b" 2)
  it "applies a pair together, whatever the order of the entries" $
    onHeld longGap $ \ground → do
      let forward = exchange ground [one, two] emptyChanges
          backward = exchange ground [two, one] emptyChanges
      forward `shouldBe` backward
      let result = replaceResult (must forward)
      replaceChanged (must forward) `shouldBe` True
      readsAgree ground result [(20, corner "c" 13), (0, corner "b" 6)]
      result `shouldBe` replaceAt ground (replaceAt ground emptyChanges 20 Air (corner "c" 13)) 0 (corner "a" 15) (corner "b" 6)
      let apart = exchange ground [one, far] emptyChanges
      apart `shouldBe` exchange ground [far, one] emptyChanges
      held (cellAt ground (replaceResult (must apart)) (mustTile 5 5 7)) `shouldBe` corner "b" 2
  it "strikes one cell and fills two others across three regions whatever the order of the entries, and resident detail holds the same cells" $
    withStatedHeld granite [(0, 0, 0), (1, 0, 0), (0, 1, 0)] $ \ground → do
      let finals' = [(replaceTile e, replaceFinal e) | e ← strike]
          columns = [(15, 15), (16, 15), (15, 16)]
          resident changes (x, y) =
            let (palette, detail) = must (held (materialize 8192 ground changes emptyPalette emptyResident (mustColumn x y) (mustRange 0 3)))
             in [must (residentCell palette detail (mustTile x y z)) | z ← [0 .. 2]]
      forM_ (permutations strike) $ \request → do
        let outcome = must (exchange ground request emptyChanges)
            changes = replaceResult outcome
        outcome `shouldBe` must (exchange ground strike emptyChanges)
        replaceChanged outcome `shouldBe` True
        [(t, held (cellAt ground changes t)) | (t, _) ← finals'] `shouldBe` finals'
        map (resident changes) columns `shouldBe` [[Just (corner "granite" 15), Just final, Just Air] | (_, final) ← finals']
      -- a request that repeats what the three cells hold changes nothing
      let struck = replaceResult (must (exchange ground strike emptyChanges))
          repeated = [CellReplacement t final final | (t, final) ← finals']
      exchange ground repeated struck `shouldBe` Right (ReplaceOutcome False struck)
      -- one destination's fill has changed since it was observed: the strike is stale whole, in every order
      let topUp = [CellReplacement (mustTile 15 16 1) (contents [(NorthEast, "gravel", PartialCorner 2)]) (corner "gravel" 2)]
          rest = [CellReplacement (mustTile 15 15 1) (corner "granite" 14) (corner "granite" 12), CellReplacement (mustTile 16 15 1) (corner "gravel" 8) (corner "gravel" 9)]
      forM_ (permutations (topUp <> rest)) $ \request → exchange ground request struck `shouldBe` Left StaleReplacement
  it "keeps every one of three edits of one segment, splitting its run and restoring a source level among them, within the exact number of runs the result holds" $
    onHeld longGap $ \ground → do
      let run = placeAll ground emptyChanges [(z, corner "c" 13) | z ← [18 .. 22]]
          request = [entry 19 (corner "c" 13) (corner "b" 3), entry 20 (corner "c" 13) Air, entry 21 (corner "c" 13) (corner "b" 3)]
          expected = [(18, corner "c" 13), (19, corner "b" 3), (21, corner "b" 3), (22, corner "c" 13)]
      forM_ (permutations request) $ \entries → do
        let changes = replaceResult (must (exchange ground entries run))
        exactOf changes `shouldBe` [(z, z + 1, c) | (z, c) ← expected]
        readsAgree ground changes expected
        held (replaceCells (ChangeLimits 4) ground entries run) `shouldBe` Right (ReplaceOutcome True changes)
        held (replaceCells (ChangeLimits 3) ground entries run) `shouldBe` Left (ReplaceTooManyRuns 3)
      -- two of the three change nothing: the third still does, above the source's top
      let above = replaceResult (must (exchange ground [entry 19 (corner "c" 13) (corner "c" 13), entry 100 Air (corner "b" 6), entry 4 Air Air] run))
      exactOf above `shouldBe` [(18, 23, corner "c" 13), (100, 101, corner "b" 6)]

-- | The cell of a set of corner assignments that must be accepted.
contents ∷ [(Corner, String, CornerFill)] → Cell
contents = must . mkCornerCell . map (\(at, material, fill) → (at, mustMaterial material, fill))

contentsSpec ∷ Spec
contentsSpec = describe "exact corner contents" $ do
  let mixed = contents [(NorthWest, "a", FullCorner), (SouthEast, "c", PartialCorner 15)]
      toppedUp = contents [(NorthWest, "a", FullCorner), (SouthEast, "c", FullCorner)]
      column = mustColumn 0 0
      -- the same runs packed, over a palette of the source's materials
      packed changes =
        must (packChanges (foldl (\palette name → snd (must (internMaterial (mustMaterial name) palette))) emptyPalette ["a", "b", "c"]) [(column, range, Exact cell) | (range, cell) ← exactRuns changes column])
      -- every read of a value whose runs are all exact, from the map form and from the packed form of the same runs
      readsWhole ∷ HeldSource s → Changes → [(Integer, Cell)] → Expectation
      readsWhole ground changes edits = forM_ [changes, packed changes] $ \form → do
        let expected = [fromMaybe (base z) (lookup z edits) | z ← levels]
            runs = must (held (columnRuns defaultQueryLimits ground form column (mustRange lowLevel highLevel)))
        form `shouldBe` changes
        cellsAt ground form `shouldBe` expected
        concat [replicate (fromInteger (zRangeHi (runRange r) - zRangeLo (runRange r))) (runCell r) | r ← runs] `shouldBe` expected
        and (zipWith (\r s → runCell r /= runCell s) runs (drop 1 runs)) `shouldBe` True
        fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupiedCell o)) (held (highestOccupied ground form column))
          `shouldBe` lastOf [(z, c) | (z, c) ← zip levels expected, c /= Air]
      lastOf found = if null found then Nothing else Just (last found)
  it "place a mixed cell and top up one of its corners on the same mask, joined only with an equal neighbour" $
    onHeld longGap $ \ground → do
      let placed = placeAll ground emptyChanges [(41, mixed), (42, mixed)]
          topped = replaceAt ground placed 41 mixed toppedUp
      exactOf placed `shouldBe` [(41, 43, mixed)]
      readsWhole ground placed [(41, mixed), (42, mixed)]
      cellShapeKey toppedUp `shouldBe` cellShapeKey mixed
      exactOf topped `shouldBe` [(41, 42, toppedUp), (42, 43, mixed)]
      readsWhole ground topped [(41, toppedUp), (42, mixed)]
      -- an identical replacement is unchanged, and the run is charged as any exact run
      (replaceChanged (must (exchange ground [entry 41 mixed mixed] placed)), replaceAt ground placed 41 mixed mixed) `shouldBe` (False, placed)
      changesBytes topped `shouldBe` changeColumnBytes + 2 * replacementRunBytes
  it "make a whole pair stale when one corner's fill or material is not the one observed, leaving both cells as they were" $
    onHeld longGap $ \ground → do
      let placed = replaceAt ground emptyChanges 20 Air mixed
          other = entry 0 (corner "a" 15) mixed
      forM_ [contents [(NorthWest, "a", FullCorner), (SouthEast, "c", PartialCorner 14)], contents [(NorthWest, "b", FullCorner), (SouthEast, "c", PartialCorner 15)], corner "a" 5] $ \observed →
        forM_ [[entry 20 observed Air, other], [other, entry 20 observed Air]] $ \request →
          exchange ground request placed `shouldBe` Left StaleReplacement
      exchange ground [other, entry 20 mixed toppedUp] placed `shouldSatisfy` either (const False) replaceChanged
      -- a final cell with one undeclared material is malformed whatever the observations say
      exchange ground [entry 20 Air (contents [(NorthWest, "a", FullCorner), (NorthEast, "z", FullCorner)]), other] placed `shouldBe` Left InvalidReplacement
  it "leave no run once the source's own cell is back, and are cleared whole by a removal" $
    onHeld longGap $ \ground → do
      let placed = placeAll ground emptyChanges [(0, mixed), (20, mixed)]
      placeAll ground placed [(0, corner "a" 15), (20, Air)] `shouldBe` emptyChanges
      let removed = removeResult (must (removeAt ground (removeResult (must (removeAt ground placed 0))) 20))
      readsAgree ground removed [(0, Air)]
      (exactOf removed, removedIntervals removed column) `shouldBe` ([], [mustRange 0 1])

refusalSpec ∷ Spec
refusalSpec = describe "refusals" $ do
  let one = entry 20 Air (corner "c" 13)
      overlay30 = onHeld longGap $ \ground → placeAll ground emptyChanges [(30, corner "c" 1)]
      refused ∷ HeldSource s → [CellReplacement] → Either ReplaceError ReplaceOutcome
      refused ground request = exchange ground request overlay30
  it "refuses an empty request, a fourth entry and a repeated position as invalid, however the cells compare" $
    onHeld longGap $ \ground → do
      refused ground [] `shouldBe` Left InvalidReplacement
      refused ground [one, entry 21 Air Air, entry 22 Air Air, entry 23 Air Air] `shouldBe` Left InvalidReplacement
      forM_ (permutations [one, entry 21 Air Air, entry 20 Air (corner "c" 4)]) $ \request → refused ground request `shouldBe` Left InvalidReplacement
      refused ground [one, entry 20 Air (corner "c" 4)] `shouldBe` Left InvalidReplacement
      refused ground [entry 20 (corner "a" 7) (corner "c" 13), entry 20 (corner "a" 9) (corner "c" 4)] `shouldBe` Left InvalidReplacement
  it "refuses a request over the cap without traversing it, and before it asks for any ground" $ do
    let four = [one, entry 21 Air Air, entry 22 Air Air, entry 23 Air Air]
    withStatedHeld longGap [] $ \ground → do
      exchange ground (four ++ error "the tail is never read") overlay30 `shouldBe` Left InvalidReplacement
      exchange ground (cycle four) overlay30 `shouldBe` Left InvalidReplacement
      exchange ground (repeat one) overlay30 `shouldBe` Left InvalidReplacement
  it "asks for the one chunk of three it does not hold, and changes nothing without it" $
    withStatedHeld granite [(0, 0, 0), (1, 0, 0)] $ \ground →
      forM_ (permutations strike) $ \request →
        replaceCells limitless ground request emptyChanges `shouldBe` Left (ChunkNeeded (RegionCoord 0 1 0))
  it "treats an observed material the overlay holds but the source does not declare as stale" $
    onHeld longGap $ \ground → onHeld longGapWithoutC $ \withoutC → do
      let placed = placeAll ground emptyChanges [(20, corner "c" 13)]
      held (cellAt withoutC placed (tile 20)) `shouldBe` corner "c" 13
      exchange withoutC [entry 20 (corner "c" 13) Air] placed `shouldBe` Left StaleReplacement
      exchange ground [entry 20 (corner "c" 13) Air] placed `shouldSatisfy` either (const False) replaceChanged
  it "refuses a corner solid with mask 0 as an observed or a final cell, and an undeclared final material" $
    onHeld longGap $ \ground → do
      refused ground [entry 20 (corner "a" 0) (corner "c" 13)] `shouldBe` Left InvalidReplacement
      refused ground [entry 20 Air (corner "a" 0)] `shouldBe` Left InvalidReplacement
      refused ground [entry 20 Air (corner "z" 13)] `shouldBe` Left InvalidReplacement
      refused ground [entry 20 Air (corner "z" 3)] `shouldBe` Left InvalidReplacement
  it "decides an invalid request from the request alone, before a stale observation" $
    onHeld longGap $ \ground → do
      let staleAndInvalid = [entry 0 (corner "a" 9) Air, entry 20 Air (corner "z" 13)]
      refused ground staleAndInvalid `shouldBe` Left InvalidReplacement
      refused ground (reverse staleAndInvalid) `shouldBe` Left InvalidReplacement
      refused ground [entry 0 (corner "a" 9) Air] `shouldBe` Left StaleReplacement

contractsSpec ∷ Spec
contractsSpec = describe "removal, narrowing and merging over exact cells" $ do
  let inGap = onHeld longGap $ \ground → replaceAt ground emptyChanges 20 Air (corner "b" 15)
      overSolid = onHeld longGap $ \ground → replaceAt ground emptyChanges 0 (corner "a" 15) (corner "b" 15)
  it "narrows an exact cell keeping its own material, in a source-air gap or over a source of another material" $
    onHeld longGap $ \ground → do
      let gapNarrowed = must (narrowAt ground inGap 20 (corner "b" 15) 7)
          overNarrowed = must (narrowAt ground overSolid 0 (corner "b" 15) 12)
      readsAgree ground gapNarrowed [(20, corner "b" 7)]
      readsAgree ground overNarrowed [(0, corner "b" 12)]
      readsAgree ground (must (narrowAt ground gapNarrowed 20 (corner "b" 7) 0)) []
      narrowAt ground gapNarrowed 20 (corner "b" 15) 7 `shouldBe` Left StaleObservation
  it "removes an exact cell: it reads air, reports a change, and leaves no run over source air" $
    onHeld longGap $ \ground → do
      let removed = must (removeAt ground inGap 20)
      removeChanged removed `shouldBe` True
      removeResult removed `shouldBe` emptyChanges
      let overRemoved = must (removeAt ground overSolid 0)
      removeChanged overRemoved `shouldBe` True
      readsAgree ground (removeResult overRemoved) [(0, Air)]
      replacementRuns (removeResult overRemoved) (mustColumn 0 0) `shouldBe` [(mustRange 0 1, ReplaceAir)]
  it "lists as removed only the levels that read air, never a level that reads solid" $
    onHeld longGap $ \ground → do
      let mixed = placeAll ground emptyChanges [(0, Air), (1, corner "c" 13), (20, corner "c" 13)]
      removedIntervals mixed (mustColumn 0 0) `shouldBe` [mustRange 0 1]
      removedColumns mixed `shouldBe` [mustColumn 0 0]
      removedIntervals inGap (mustColumn 0 0) `shouldBe` []
      removedColumns inGap `shouldBe` []
      replacedColumns inGap `shouldBe` [mustColumn 0 0]
  it "refuses to merge an overlay that holds an exact cell, and merges the others as before" $
    onHeld longGap $ \ground → do
      let tagged = must (narrowAt ground emptyChanges 2 (corner "a" 15) 12)
      mergeChanges inGap tagged `shouldBe` Left MergeHoldsExactCells
      mergeChanges tagged inGap `shouldBe` Left MergeHoldsExactCells
      mergeChanges inGap inGap `shouldBe` Left MergeHoldsExactCells
      mergeChanges inGap emptyChanges `shouldBe` Left MergeHoldsExactCells
      mergeChanges tagged tagged `shouldBe` Right tagged
      mergeChanges emptyChanges tagged `shouldBe` Right tagged

accountingSpec ∷ Spec
accountingSpec = describe "accounting" $ do
  it "counts and charges an exact run as a payload run, like a mask run" $
    onHeld longGap $ \ground → do
      let gap = replaceAt ground emptyChanges 20 Air (corner "c" 13)
          masked = must (narrowAt ground emptyChanges 2 (corner "a" 15) 12)
          removed = removeResult (must (removeAt ground emptyChanges 0))
      changesBytes gap `shouldBe` changeColumnBytes + replacementRunBytes
      changesBytes gap `shouldBe` changesBytes masked
      let all3 = placeAll ground (placeAll ground gap [(2, corner "a" 12)]) [(0, Air)]
      (changeIntervalCount all3, changeColumnCount all3) `shouldBe` (3, 1)
      changesBytes all3 `shouldBe` changeColumnBytes + changeIntervalBytes + 2 * replacementRunBytes
      changesBytes removed `shouldBe` changeColumnBytes + changeIntervalBytes
      hasExactCells removed `shouldBe` False
      (replacementRunBytes, replacementRunsMeetingLevels (7 ∷ Int)) `shouldBe` (24, 7)
  it "rebuilds the same overlay from the runs it reports, tagged and exact together, in any order, and refuses more runs than a limit allows" $
    onHeld longGap $ \ground → do
      let alternatingCells = [(z, if even z then corner "c" 13 else corner "c" 3) | z ← [10 .. 17]]
          built = placeAll ground (placeAll ground emptyChanges [(2, corner "a" 12), (3, corner "a" 12), (0, Air)]) alternatingCells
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
      -- the eight alternating exact cells over no other change: one run per level, within the bound, each charged
      let alternating = placeAll ground emptyChanges alternatingCells
      changeIntervalCount alternating `shouldBe` 8
      changeIntervalCount alternating `shouldSatisfy` (<= replacementRunsMeetingLevels (8 ∷ Int))
      changesBytes alternating `shouldBe` changeColumnBytes + 8 * replacementRunBytes
  it "retains an exact air cell and an exact corner solid of mask zero as air, so no run holds a cell the public contract excludes, and an overlay of them merges" $
    onHeld longGap $ \ground → do
      let column = mustColumn 0 0
          zero = CornerSolid (mustMaterial "c") (mask 0)
          airOnly = changesFromRuns limitless [(column, mustRange 4 6, Exact Air), (column, mustRange 8 9, Exact zero)]
      fmap (\c → (replacementRuns c column, exactRuns c column, hasExactCells c)) airOnly `shouldBe` Right ([(mustRange 4 6, ReplaceAir), (mustRange 8 9, ReplaceAir)], [], False)
      fmap (\c → held (cellAt ground c (tile 8))) airOnly `shouldBe` Right Air
      either (const False) (\c → either (const False) (const True) (mergeChanges c emptyChanges)) airOnly `shouldBe` True
  it "answers the highest solid cell from a list of runs, highest first, exactly as from the overlay those runs make, over the source and under a ceiling of known air" $
    onHeld longGap $ \ground →
      property $ forAll runSet $ \drawn → forAll (chooseInteger (-3, 45)) $ \top →
        let column = mustColumn 0 0
            overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
            -- one fixed run under every drawn one: a removal up to the level the drawn runs begin at, so a read that finds no
            -- solid crosses it in one step and needs no chunk below those held
            runs = (column, mustRange lowest (-4), Tagged ReplaceAir) : drawn
            listed = reverse [(r, run) | (_, r, run) ← runs]
            -- under a ceiling, the levels at or above it that no run covers are air: the overlay says so with air runs added first
            airAbove = [(column, mustRange top 60, Tagged ReplaceAir)]
         in (answered (highestOccupiedOf ground column Nothing listed), answered (highestOccupiedOf ground column (Just (fromInteger top)) listed))
              === (held (highestOccupied ground (overlayOf runs) column), held (highestOccupied ground (overlayOf (airAbove <> runs)) column))
  it "answers the same material and shape from a run list as from its overlay for a mask across two source materials, and over alternating runs at every level" $
    onHeld twoMaterialsStacked $ \stacked → onHeld longGap $ \ground → do
      let column = mustColumn 0 0
          overlayOf rs = either (error . show) id (changesFromRuns limitless rs)
          agree ∷ HeldSource s → [(Column, ZRange, ChangeRun)] → (Maybe Occupied, Maybe Occupied)
          agree source runs = (answered (highestOccupiedOf source column Nothing (reverse [(r, run) | (_, r, run) ← runs])), held (highestOccupied source (overlayOf runs) column))
          across top = [(column, mustRange 1 top, Tagged (ReplaceMask (mask 5)))]
          alternating = [(column, mustRange z (z + 1), if even z then Exact (corner "c" 13) else Tagged (ReplaceMask (mask 9))) | z ← [-2 .. 7]]
          both ∷ HeldSource s → [(Column, ZRange, ChangeRun)] → (Maybe Occupied, Bool)
          both source runs = let (fromList, fromOverlay) = agree source runs in (fromList, fromList == fromOverlay)
      -- the mask's highest level is in "b" when it reaches level 3 and in "b" or "a" below it: the whole answer, not only the height
      forM_ [2 .. 6] $ \top → snd (both stacked (across top)) `shouldBe` True
      fmap occupiedOccupant (fst (both stacked [(column, mustRange 1 4, Tagged (ReplaceMask (mask 5))), (column, mustRange 4 6, Tagged ReplaceAir)])) `shouldBe` Just (UniformMaterial (mustMaterial "b"))
      fmap occupiedOccupant (fst (both stacked [(column, mustRange 0 2, Tagged (ReplaceMask (mask 5))), (column, mustRange 2 6, Tagged ReplaceAir)])) `shouldBe` Just (UniformMaterial (mustMaterial "a"))
      -- every level of a window holds its own run, ending on each kind in turn
      forM_ [1 .. length alternating] $ \n → do
        snd (both stacked (take n alternating)) `shouldBe` True
        snd (both ground (take n alternating)) `shouldBe` True

-- | Ascending, disjoint runs of one column around a long gap's levels: any run a store may hold (air, a corner mask of the source's cell, an exact cell),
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
    onHeld longGap $ \ground →
      property $ \(edits ∷ [Edit]) →
        let apply (soFar, cellsSoFar) (Edit z final) =
              let observed = cellsSoFar !! fromInteger z
                  result = exchange ground [entry z observed final] soFar
               in (replaceResult (must result), [if toInteger i == z then final else c | (i, c) ← zip [0 ∷ Int ..] cellsSoFar])
            start = (emptyChanges, map base [0 .. 7])
            (changes, cells) = foldl apply start edits
            read' c = [held (cellAt ground c (tile z)) | z ← [0 .. 7]]
            -- the same final contents placed level by level in the opposite order
            rebuilt = placeAll ground emptyChanges (reverse (zip [0 .. 7] cells))
            restored = placeAll ground changes (zip [0 .. 7] (map base [0 .. 7]))
         in conjoin
              [ counterexample "reads" (read' changes === cells)
              , counterexample "one form" (rebuilt === changes)
              , counterexample "restored" (restored === emptyChanges)
              , counterexample "count" (changeIntervalCount changes === length (exactOf changes) + length (replacementRuns changes (mustColumn 0 0)))
              ]
