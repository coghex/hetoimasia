-- | Corner cells admitted through the source, the queries and discovery, all
-- over function ground stated as data.
--
-- A stored cell reads as the key the geometry table lists, in a cell and in
-- the highest occupied cell; a removed corner cell is retained and reads as
-- air; and the two authorities that decide where empty space passes (the
-- opening geometry and discovery) agree on every corner shape beside air, with
-- the worked lower-block case and both opposite-high pairs checked against literals.
-- A read over held ground that answers 'Left' fails the example.
module Test.Terrain.CornerAdmission (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (ChangeLimits (..), Changes, RemoveOutcome (..), emptyChanges, removeCell)
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource)
import Hetoimasia.Terrain.Opening (airOpenings, connectCells, connectionArea, keyOpenings)
import Hetoimasia.Terrain.Query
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

taggedReads ∷ Spec
taggedReads = describe "a stored cell's key" $ do
  it "equals the geometry table's key for each of the 15 occupied keys, and air has none" $ do
    length allShapeKeys `shouldBe` 15
    forM_ allShapeKeys $ \key → do
      let cell = withColumn [keyCell "stone" key] (`readAt` 0)
      cellShapeKey cell `shouldBe` Just key
      fmap snd (cellOccupant cell) `shouldBe` Just key
    cellShapeKey Air `shouldBe` Nothing
    cellShapeKey (withColumn [Nothing] (`readAt` 0)) `shouldBe` Nothing
    cellShapeKey (withColumn [] (`readAt` 5)) `shouldBe` Nothing
  it "is what the highest occupied cell reports with its material" $
    forM_ allShapeKeys $ \key →
      withColumn [Nothing, keyCell "stone" key, Nothing] $ \source →
        fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o)) (held (highestOccupied source emptyChanges (mustColumn 0 0)))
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
