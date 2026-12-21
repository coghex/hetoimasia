-- | Corner cells admitted through the source, the queries and discovery, all
-- over function ground stated as data, and the exact contents a raised corner
-- can hold.
--
-- A stored cell reads as the key the geometry table lists, in a cell and in
-- the highest occupied cell; a removed corner cell is retained and reads as
-- air; and the two authorities that decide where empty space passes (the
-- opening geometry and discovery) agree on every corner shape beside air, with
-- the worked lower-block case and both opposite-high pairs checked against literals.
-- Exact contents read back corner by corner, resolve to air or a corner solid
-- whenever those can state them, are refused when malformed and at every
-- boundary that does not take them yet, and keep the key of their raised
-- corners on all 15 occupied masks.
-- A read over held ground that answers 'Left' fails the example.
module Test.Terrain.CornerAdmission (spec) where

import Control.Monad (forM_)
import Data.List (nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeError (..), ChangeLimits (..), ChangeRun (..), Changes, NarrowError (..), RemoveOutcome (..), ReplaceError (..), Replacement (ReplaceAir), addChangeRuns, changesFromRuns, emptyChanges, narrowCell, removeCell, replaceCells)
import Hetoimasia.Terrain.Coordinate (axisFromInteger, axisValue)
import Hetoimasia.Terrain.Connectivity (defaultConnectivityLimits, prepareConnectivity)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Discovery.Stored (ClosureProgress (..), Open (..), Phase (Complete, Runs, Seed), Piece (..), WorkRecord (..))
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Opening (airOpenings, connectCells, connectionArea, keyOpenings)
import Hetoimasia.Terrain.Palette (PaletteError (..), emptyPalette, internCell, internMaterial, packCell)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Source (SourceSpec (..), defaultSourceLimits, mkSource)
import Hetoimasia.Terrain.Shape
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Window (..))
import Test.Terrain.DiscoveryHarness (FnRig (..), FnScene (..), fnRigProvider, newFnRig)
import Test.Terrain.Model
import Test.Terrain.StatedSource (withStatedHeld)

-- | The stated cell that holds a key: the material with the key's corner mask.
keyCell ∷ String → ShapeKey → Maybe (String, Int)
keyCell material key = Just (material, cornerMaskValue (keyCorner key))

mustMask ∷ Int → CornerMask
mustMask = either (error . show) id . mkCornerMask

cornerKey ∷ Int → ShapeKey
cornerKey = fromMaybe (error "corner zero") . resolveCorner . mustMask

-- | One column: over the material stone from the lowest supported level, the
-- column (0, 0) holds the listed cells from level 0 up, each air or stone with a
-- corner mask, and every other cell is air; the sky is at the level just above
-- the last listed cell, or at level 0 for an empty list.
oneColumn ∷ [Maybe (String, Int)] → StatedGround
oneColumn cells = StatedGround ["stone"] (toInteger (length cells)) [(lowest, "stone", 15)] [((0, 0, z), c) | (z, c) ← zip [0 ..] cells]

-- | One column held with the chunk its listed cells lie in, if it lists any.
withColumn ∷ [Maybe (String, Int)] → (∀ s. HeldSource s → r) → r
withColumn cells = withStatedHeld (oneColumn cells) [(0, 0, 0) | not (null cells)]

-- | The answer of a read over held ground, or the failure of the example.
held ∷ Either GroundFailure a → a
held = either (\e → error ("a read over held ground failed: " <> show e)) id

readAt ∷ HeldSource s → Integer → Cell
readAt source z = held (cellAt source emptyChanges (mustTile 0 0 z))

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

removeAt ∷ HeldSource s → Changes → Integer → RemoveOutcome
removeAt source changes z = either (error . show) id (held (removeCell limitless source (mustTile 0 0 z) changes))

spec ∷ Spec
spec = describe "Corner cells through source and reads" $ do
  taggedReads
  removals
  agreement
  exactContents

taggedReads ∷ Spec
taggedReads = describe "a stored cell's key" $ do
  it "equals the geometry table's key for each of the 15 occupied keys, and air has none" $ do
    length allShapeKeys `shouldBe` 15
    forM_ allShapeKeys $ \key → do
      let cell = withColumn [keyCell "stone" key] (`readAt` 0)
      cellShapeKey cell `shouldBe` Just key
      cellOccupant cell `shouldBe` Just (UniformMaterial (mustMaterial "stone"), key)
    cellShapeKey Air `shouldBe` Nothing
    cellShapeKey (withColumn [Nothing] (`readAt` 0)) `shouldBe` Nothing
    cellShapeKey (withColumn [] (`readAt` 5)) `shouldBe` Nothing
  it "is what the highest occupied cell reports with its material" $
    forM_ allShapeKeys $ \key →
      withColumn [Nothing, keyCell "stone" key, Nothing] $ \source →
        fmap (\o → (toInteger (axisValue (occupiedLevel o)), occupantModel (occupiedOccupant o), occupiedShape o)) (held (highestOccupied source emptyChanges (mustColumn 0 0)))
          `shouldBe` Just (1, "stone", key)

removals ∷ Spec
removals = describe "removing a corner cell" $ do
  it "retains the removal, and the cell then reads as air" $
    withColumn [Just ("stone", 6), Just ("stone", 7), Just ("stone", 9)] $ \source → do
      let first = removeAt source emptyChanges 2
      removeChanged first `shouldBe` True
      held (cellAt source (removeResult first) (mustTile 0 0 2)) `shouldBe` Air
      cellShapeKey (held (cellAt source (removeResult first) (mustTile 0 0 1))) `shouldBe` Just (cornerKey 7)
      fmap occupiedShape (held (highestOccupied source (removeResult first) (mustColumn 0 0))) `shouldBe` Just (cornerKey 7)
      removeChanged (removeAt source (removeResult first) 2) `shouldBe` False

-- | Stone below level 2, with the cell at level 1 of the origin column a corner
-- bank, a block (or air) under it at level 0, and air from level 2, over the
-- material @stone@: ground stated for a function source.
bankWorld ∷ Int → Maybe (String, Int) → FnScene
bankWorld mask below =
  FnScene
    { fnSceneName = "a bank of mask " <> show mask
    , fnSceneGround = StatedGround ["stone"] 2 [(2, "stone", 15)] [((0, 0, 0), below), ((0, 0, 1), Just ("stone", mask))]
    , fnSceneWindow = Window (-1, 2) (-1, 2) (-1, 3)
    }

-- | What discovery says of a cell of the world, from the rig's prepared state.
discoveryOf ∷ FnScene → (TileCoordLike → Observed CellKnowledge)
discoveryOf world = \tile → queryCell (fnRigEnv rig) (fnRigProvider rig) (mustTile' tile)
  where
    rig = newFnRig defaultDiscoveryLimits world
    mustTile' (x, y, z) = mustTile x y z

type TileCoordLike = (Integer, Integer, Integer)

knownOf ∷ (TileCoordLike → Observed CellKnowledge) → TileCoordLike → (SolidKnowledge, VoidKnowledge)
knownOf at tile = case observedValue (at tile) of
  Right k → (cellSolid k, cellVoid k)
  Left e → error (show e)

agreement ∷ Spec
agreement = describe "the opening geometry and discovery" $ do
  it "expose the lower solid under a NW-high bank over its open corner and discover it known" $
    forM_ [Just ("stone", 15)] $ \block → do
      let at = discoveryOf (bankWorld 1 block)
      snd (knownOf at (0, 0, 1)) `shouldBe` VoidKnown
      fst (knownOf at (0, 0, 0)) `shouldBe` SolidKnown
  it "connect the voids when air replaces that block, and report the shared opening as area one eighth" $ do
    let at = discoveryOf (bankWorld 1 Nothing)
    snd (knownOf at (0, 0, 0)) `shouldBe` VoidKnown
    sum (map connectionArea (connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings (cornerKey 1)))) `shouldBe` (1 / 8)
  it "open no route and expose no solid through the base of either opposite-high pair" $
    forM_ [5, 10] $ \mask → do
      let sealedBelow = discoveryOf (bankWorld mask (Just ("stone", 15)))
          airBelow = bankWorld mask Nothing
      snd (knownOf sealedBelow (0, 0, 1)) `shouldBe` VoidKnown
      fst (knownOf sealedBelow (0, 0, 0)) `shouldBe` SolidUnknown
      snd (knownOf (discoveryOf airBelow) (0, 0, 0)) `shouldBe` VoidUnknown
      connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings (cornerKey mask)) `shouldBe` []
  it "agree for every key beside air: a connection exists exactly when discovery knows the lower void" $
    forM_ allShapeKeys $ \key → do
      let world = bankWorld (cornerMaskValue (keyCorner key)) Nothing
          joined = not (null (connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings key)))
          lowerKnown = snd (knownOf (discoveryOf world) (0, 0, 0)) == VoidKnown
      lowerKnown `shouldBe` joined

-- * Exact corner contents

granite, gravel ∷ MaterialId
granite = mustMaterial "granite"
gravel = mustMaterial "gravel"

-- | The cell of a set of assignments that must be accepted.
exactCell ∷ [(Corner, MaterialId, CornerFill)] → Cell
exactCell = either (error . show) id . mkCornerCell

-- | The contents of a cell that must be exact.
exactOf ∷ Cell → CornerContents
exactOf = \case
  CornerExact contents → contents
  other → error ("not exact contents: " <> show other)

-- | The corners a mask raises, in mask-bit order.
raisedBy ∷ Int → [Corner]
raisedBy mask = filter (cornerRaised (mustMask mask)) allCorners

-- | Every corner of a cell as 'cornerAt' reads it.
everyCorner ∷ Cell → [Maybe (MaterialId, CornerFill)]
everyCorner cell = map (cornerAt cell) allCorners

-- | Granite at the first raised corner and gravel at the others: mixed
-- materials whenever the mask raises two corners or more.
mixedOn ∷ Int → [(Corner, MaterialId, CornerFill)]
mixedOn mask = [(corner, if i == 0 then granite else gravel, FullCorner) | (i, corner) ← zip [0 ∷ Int ..] (raisedBy mask)]

-- | Granite at every raised corner, the last of them partial with a code.
partialOn ∷ Int → Int → [(Corner, MaterialId, CornerFill)]
partialOn mask code = [(corner, granite, if corner == last (raisedBy mask) then PartialCorner code else FullCorner) | corner ← raisedBy mask]

exactContents ∷ Spec
exactContents = describe "exact corner contents" $ do
  it "read every corner exactly: absent, full, mixed and partial" $ do
    everyCorner Air `shouldBe` replicate 4 Nothing
    everyCorner (CornerSolid granite (mustMask 5)) `shouldBe` [Just (granite, FullCorner), Nothing, Just (granite, FullCorner), Nothing]
    let mixed = exactCell [(SouthEast, gravel, FullCorner), (NorthWest, granite, FullCorner)]
        partial = exactCell [(NorthEast, gravel, PartialCorner 1)]
    everyCorner mixed `shouldBe` [Just (granite, FullCorner), Nothing, Just (gravel, FullCorner), Nothing]
    everyCorner partial `shouldBe` [Nothing, Just (gravel, PartialCorner 1), Nothing, Nothing]
    forM_ [Air, CornerSolid granite (mustMask 5), mixed, partial] $ \cell →
      mkCornerCell (cellCorners cell) `shouldBe` Right cell
  it "resolve no corners to air and one material full at every raised corner to its corner solid, a single corner included" $ do
    mkCornerCell [] `shouldBe` Right Air
    forM_ [1 .. 15] $ \mask →
      mkCornerCell [(corner, granite, FullCorner) | corner ← reverse (raisedBy mask)] `shouldBe` Right (CornerSolid granite (mustMask mask))
  it "keep mixed materials and every partial code, and tell a changed material or fill apart on the same shape" $ do
    forM_ [1 .. 15] $ \code →
      cornerAt (exactCell (partialOn 15 code)) SouthWest `shouldBe` Just (granite, PartialCorner code)
    let variants =
          CornerSolid granite (mustMask 3)
            : exactCell (mixedOn 3)
            : exactCell [(NorthWest, gravel, FullCorner), (NorthEast, granite, FullCorner)]
            : [exactCell (partialOn 3 code) | code ← [1 .. 15]]
    length (nub variants) `shouldBe` length variants
    map cellShapeKey variants `shouldBe` map (const (Just (cornerKey 3))) variants
  it "refuse a repeated corner, a partial code outside 1 to 15 and a mask that differs from the corners assigned" $ do
    mkCornerCell [(NorthWest, granite, FullCorner), (NorthWest, gravel, PartialCorner 2)] `shouldBe` Left (DuplicateCorner NorthWest)
    forM_ [0, 16, -1, minBound, maxBound] $ \code →
      mkCornerCell [(SouthEast, granite, PartialCorner code)] `shouldBe` Left (InvalidFill SouthEast code)
    mkCornerCellWithMask (mustMask 3) [(NorthWest, granite, FullCorner)] `shouldBe` Left (InconsistentMask (mustMask 3) (mustMask 1))
    mkCornerCellWithMask (mustMask 0) [(SouthWest, gravel, PartialCorner 4)] `shouldBe` Left (InconsistentMask (mustMask 0) (mustMask 8))
    mkCornerCellWithMask (mustMask 9) (mixedOn 9) `shouldBe` mkCornerCell (mixedOn 9)
    mkCornerCellWithMask (mustMask 0) [] `shouldBe` Right Air
  it "keep the shape key of their raised corners on each of the 15 occupied masks, apart from air and the uniform solid" $
    forM_ [1 .. 15] $ \mask → do
      let key = cornerKey mask
          stored = withColumn [Just ("stone", mask)] (`readAt` 0)
          uniform = CornerSolid granite (mustMask mask)
          exacts = [exactCell (partialOn mask code) | code ← [1, 15]] <> [exactCell (mixedOn mask) | length (raisedBy mask) > 1]
      cellShapeKey stored `shouldBe` Just key
      cellShapeKey uniform `shouldBe` Just key
      -- an occupied answer is made from its cell alone, so its occupant and its shape are the cell's
      let occupiedAs cell = (\o → (occupiedCell o, occupiedOccupant o, occupiedShape o)) <$> mkOccupied (either (error . show) id (axisFromInteger 0)) cell
      occupiedAs uniform `shouldBe` Just (uniform, UniformMaterial granite, key)
      occupiedAs Air `shouldBe` Nothing
      forM_ exacts $ \cell → do
        cellShapeKey cell `shouldBe` Just key
        contentsMask (exactOf cell) `shouldBe` mustMask mask
        cellOccupant cell `shouldBe` Just (PerCornerMaterials (exactOf cell), key)
        occupiedAs cell `shouldBe` Just (cell, PerCornerMaterials (exactOf cell), key)
        cell `shouldNotBe` uniform
        cell `shouldNotBe` Air
  it "are refused whole, never reduced to one material, by packing, by an exchange and by a narrowing" $ do
    -- one declared material, so nothing but the exact contents is refused
    let stone = mustMaterial "stone"
        exact = exactCell [(NorthWest, stone, FullCorner), (NorthEast, stone, PartialCorner 3)]
        palette = either (error . show) snd (internMaterial stone emptyPalette)
    packCell palette exact `shouldBe` Left (ExactCornersNotPacked (exactOf exact))
    internCell exact emptyPalette `shouldBe` Left (ExactCornersNotPacked (exactOf exact))
    withColumn [Just ("stone", 3)] $ \source → do
      let tile = mustTile 0 0 0
          stored = readAt source 0
          replace observed final = held (replaceCells limitless source [CellReplacement tile observed final] emptyChanges)
      either Just (const Nothing) (replace stored exact) `shouldBe` Just InvalidReplacement
      either Just (const Nothing) (replace exact stored) `shouldBe` Just InvalidReplacement
      held (narrowCell limitless source tile exact (mustMask 1) emptyChanges) `shouldBe` Left InvalidNarrowing
  it "are refused whole when supplied as runs, by retained changes and by run-list reads over held and recipe ground, while ordinary exact runs are taken" $ do
    let stone = mustMaterial "stone"
        column = mustColumn 0 0
        exact = exactCell [(NorthWest, stone, FullCorner), (NorthEast, stone, PartialCorner 3)]
        -- ascending: an ordinary exact run, air, then the exact contents on top
        ordinary = [(mustRange 1 3, Exact (CornerSolid stone (mustMask 5))), (mustRange 3 4, Tagged ReplaceAir)]
        withContents = ordinary <> [(mustRange 4 6, Exact exact)]
        retained runs = [(column, range, run) | (range, run) ← runs]
        refusal = either Just (const Nothing)
    refusal (changesFromRuns limitless (retained withContents)) `shouldBe` Just ExactCornersNotRetained
    refusal (addChangeRuns emptyChanges (retained withContents)) `shouldBe` Just ExactCornersNotRetained
    refusal (changesFromRuns limitless (retained ordinary)) `shouldBe` Nothing
    refusal (addChangeRuns emptyChanges (retained ordinary)) `shouldBe` Nothing
    withColumn [Just ("stone", 3)] $ \source → do
      let topOf runs = fmap (\o → (axisValue (occupiedLevel o), occupiedOccupant o)) <$> held (highestOccupiedOf source column Nothing (reverse runs))
      refusal (held (columnRunsOf defaultQueryLimits source column (mustRange 0 8) withContents)) `shouldBe` Just ExactCornersInRuns
      refusal (held (columnRunsOf defaultQueryLimits source column (mustRange 0 8) ordinary)) `shouldBe` Nothing
      topOf withContents `shouldBe` Left ExactCornersInRuns
      topOf ordinary `shouldBe` Right (Just (2, UniformMaterial stone))
    -- recipe ground reads supplied runs through its own walk: an all-air recipe
    let recipe = either (error . show) id (mkSource defaultSourceLimits (SourceSpec ["stone"] [] []))
        recipeTop runs = fmap (\o → (axisValue (occupiedLevel o), occupiedOccupant o)) <$> highestOccupiedOf recipe column Nothing (reverse runs)
    refusal (columnRunsOf defaultQueryLimits recipe column (mustRange 0 8) withContents) `shouldBe` Just ExactCornersInRuns
    refusal (columnRunsOf defaultQueryLimits recipe column (mustRange 0 8) ordinary) `shouldBe` Nothing
    recipeTop withContents `shouldBe` Left ExactCornersInRuns
    recipeTop ordinary `shouldBe` Right (Just (2, UniformMaterial stone))
  it "are refused as malformed when discovery's records hold them, restored, read as a floor or read in order, while an ordinary exact run is taken" $ do
    let stone = mustMaterial "stone"
        column = mustColumn 0 0
        key = KeyRun column 1
        env = fnRigEnv (newFnRig defaultDiscoveryLimits (bankWorld 15 Nothing))
        -- only a replacement makes an exact run, so the history records one
        header record = (retainedHeader (newRetained (ArenaId 1))) {hReplaced = True, hBytes = entryBytes key record}
        recordOf cell = runRecord 2 (RunValue (BodyExact cell) Nothing)
        provided cell = recordProvider (header (recordOf cell)) (Map.singleton key (recordOf cell))
        exact = exactCell [(NorthWest, stone, FullCorner), (NorthEast, stone, PartialCorner 3)]
        ordinary = CornerSolid stone (mustMask 5)
        restored cell = either Just (const Nothing) (retainedFromRecords (header (recordOf cell)) [(key, recordOf cell)])
        resolved cell = observedValue (queryResolvedCell env (provided cell) (mustTile 0 0 1))
        -- a rebuilt history's class query reads every record in order before anything else
        inOrder cell = either Just (const Nothing) (observedValue (queryNodeClass env (provided cell) {providerRebuilt = True} (RunNode column 1)))
    restored exact `shouldBe` Just (MalformedRecord key)
    restored ordinary `shouldBe` Nothing
    resolved exact `shouldBe` Left (Inconsistent (BadFloor column 1))
    resolved ordinary `shouldBe` Right ordinary
    inOrder exact `shouldBe` Just (Inconsistent (MalformedRecord key))
  it "are refused when a resumed preparation's private records hold them, in its control record or its outputs, while ordinary ones are read" $ do
    let stone = mustMaterial "stone"
        column = mustColumn 0 0
        tile = mustTile 0 0 1
        exact = exactCell [(NorthWest, stone, FullCorner), (NorthEast, stone, PartialCorner 3)]
        ordinary = CornerSolid stone (mustMask 5)
        -- a preparation runs over a recipe: an all-air one, compiled
        recipe = either (error . show) id (mkSource defaultSourceLimits (SourceSpec ["stone"] [] []))
        env = mkEnv defaultDiscoveryLimits recipe (either (error . show) fst (prepareConnectivity defaultConnectivityLimits recipe))
        hdr = retainedHeader (newRetained (ArenaId 1))
        progress entries phase =
          ClosureProgress
            { progressBase = hAuthority hdr
            , progressEntries = entries
            , progressPhase = phase
            , progressBytes = 0
            , progressGrown = 0
            , progressDelta = 0
            , progressWrites = 0
            , progressChanged = 0
            , progressGained = 0
            , progressDigest = 0
            , progressGainDigest = 0
            , progressConsumed = 0
            }
        work state outputs = backingProvider (applyWork ((WorkProgress, Just (WorkState state)) : outputs) emptyBacking)
        step state = either Just (const Nothing) (stepClosure env hdr (recordProvider hdr mempty) (work state []) (allowanceOf defaultDiscoveryLimits))
        candidate state = either Just (const Nothing) (closureCandidate hdr (work state []))
        output cell =
          let written = Just (runRecord 2 (RunValue (BodyExact cell) Nothing))
              supplied = work (progress [] Complete) [(WorkOutput (KeyRun column 1), Just (WorkWrites written))]
           in fmap (fmap fst) (closureOpen hdr supplied >>= closureOutput hdr supplied . snd)
        openRun cell = Runs Nothing (Just (Open column 1 2 (PieceRun (RunValue (BodyExact cell) Nothing))))
    -- a unit reads its control record first, and refuses one holding them in an entry or in the run it is building
    step (progress [CellReplacement tile Air exact] (Seed 0 0 0)) `shouldBe` Just (Corrupt BadAccounting)
    step (progress [] (openRun exact)) `shouldBe` Just (Corrupt BadAccounting)
    -- a finished preparation's candidate and outputs refuse them, and read ordinary ones
    candidate (progress [CellReplacement tile Air exact] Complete) `shouldBe` Just ClosureIncomplete
    candidate (progress [CellReplacement tile Air ordinary] Complete) `shouldBe` Nothing
    output exact `shouldBe` Left ClosureIncomplete
    output ordinary `shouldBe` Right (Just (KeyRun column 1, Just (runRecord 2 (RunValue (BodyExact ordinary) Nothing))))
