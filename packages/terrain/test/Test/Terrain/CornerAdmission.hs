-- | Corner cells through reads and discovery.
--
-- A read cell's key and the highest occupied cell over function ground are the
-- keys the ground states, and masks of one material never coalesce in a column
-- read. The three authorities that decide where empty space passes (the opening
-- geometry, the connectivity compiler and discovery) agree on every corner shape
-- beside air, with the worked lower-block case and both sealed valleys checked
-- against literals; those examples still stand on a recipe until WGS-19 of #841
-- moves discovery.
module Test.Terrain.CornerAdmission (spec) where

import Control.Monad (forM_)
import Data.Maybe (fromMaybe, isJust)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (emptyChanges)
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Opening (airOpenings, connectCells, connectionArea, keyOpenings)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Shape
import Hetoimasia.Terrain.Source
import Test.Hspec
import Test.Terrain.ConnectivityFixtures (compiled, keyAt)
import qualified Test.Terrain.GeneratedFixtures as F
import Test.Terrain.GeneratedFixtures (Mat (..), cellGen, onHeld)
import Test.Terrain.Model

-- | The source cell spec that authors a key: its corner mask.
keySpec ∷ String → ShapeKey → CellSpec
keySpec material key = SpecCorner material (cornerMaskValue (keyCorner key))

mustMask ∷ Int → CornerMask
mustMask = either (error . show) id . mkCornerMask

cornerKey ∷ Int → ShapeKey
cornerKey = fromMaybe (error "corner zero") . resolveCorner . mustMask

-- | Ground of one column shape everywhere: the stated corner masks of stone from level 0 up, the sky level just above
-- them, and stone below level 0.
stack ∷ String → [Maybe Int] → F.Gen
stack name cells = cellGen name 0 64 (\_ _ → toInteger (length cells)) (\_ _ z → fmap (\m → (Stone, m)) (cells !! fromInteger z))

spec ∷ Spec
spec = describe "Corner cells through source and reads" $ do
  taggedReads
  distinctFamilies
  agreement

taggedReads ∷ Spec
taggedReads = describe "a stored cell's key" $
  it "is what the highest occupied cell reports with its material" $
    forM_ allShapeKeys $ \key →
      onHeld (stack "air, one key and air" [Nothing, Just (cornerMaskValue (keyCorner key)), Nothing]) [(0, 0, 0)] $ \h →
        fmap (fmap (\o → (toInteger (axisValue (occupiedLevel o)), materialIdString (occupiedMaterial o), occupiedShape o))) (highestOccupied h emptyChanges (mustColumn 0 0))
          `shouldBe` Right (Just (1, "stone", key))

distinctFamilies ∷ Spec
distinctFamilies = describe "corner keys of one material" $
  it "never coalesce into one run: differing masks stay apart in a column read" $
    onHeld (stack "masks 15, 15, 15, 12, 15 and 15" (map Just [15, 15, 15, 12, 15, 15])) [(0, 0, 0)] $ \h →
      fmap (fmap F.runsOf) (columnRuns defaultQueryLimits h emptyChanges (mustColumn 0 0) (mustRange 0 6))
        `shouldBe` Right
          ( Right
              [ (0, 3, cellOf "stone" 15)
              , (3, 4, cellOf "stone" 12)
              , (4, 6, cellOf "stone" 15)
              ]
          )

-- | Stone below level 2, with the cell at level 1 of the origin column a corner
-- bank, a block (or air) under it at level 0, and air above the ground.
bankWorld ∷ Int → CellSpec → SourceSpec
bankWorld mask below =
  SourceSpec
    ["stone"]
    [CornerLayerSpec Nothing (Just 2) "stone" 15]
    [PatchSpec 0 0 0 1 below, PatchSpec 0 0 1 2 (SpecCorner "stone" mask)]

discoveryOf ∷ SourceSpec → (TileCoordLike → Observed CellKnowledge)
discoveryOf world = \tile → queryCell env (retainedProvider (newRetained (ArenaId 1))) (mustTile' tile)
  where
    source = mustSource world
    env = mkEnv defaultDiscoveryLimits source (compiled world)
    mustTile' (x, y, z) = mustTile x y z

type TileCoordLike = (Integer, Integer, Integer)

knownOf ∷ (TileCoordLike → Observed CellKnowledge) → TileCoordLike → (SolidKnowledge, VoidKnowledge)
knownOf at tile = case observedValue (at tile) of
  Right k → (cellSolid k, cellVoid k)
  Left e → error (show e)

agreement ∷ Spec
agreement = describe "the opening geometry, the compiler and discovery" $ do
  it "expose the lower solid under a NW-high bank over x+y>1 and discover it known" $
    forM_ [SpecCorner "stone" 15] $ \block → do
      let at = discoveryOf (bankWorld 1 block)
      snd (knownOf at (0, 0, 1)) `shouldBe` VoidKnown
      fst (knownOf at (0, 0, 0)) `shouldBe` SolidKnown
  it "connect the voids when air replaces that block, and report the shared opening as area one half" $ do
    let world = bankWorld 1 SpecAir
        c = compiled world
        at = discoveryOf world
    (isJust (keyAt c (0, 0, 0)), keyAt c (0, 0, 0) == keyAt c (0, 0, 1)) `shouldBe` (True, True)
    snd (knownOf at (0, 0, 0)) `shouldBe` VoidKnown
    sum (map connectionArea (connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings (cornerKey 1)))) `shouldBe` (1 / 2)
  it "open no route and expose no solid through either low-diagonal valley's base" $
    forM_ [5, 10] $ \mask → do
      let sealedBelow = discoveryOf (bankWorld mask (SpecCorner "stone" 15))
          airBelow = bankWorld mask SpecAir
          c = compiled airBelow
      snd (knownOf sealedBelow (0, 0, 1)) `shouldBe` VoidKnown
      fst (knownOf sealedBelow (0, 0, 0)) `shouldBe` SolidUnknown
      (keyAt c (0, 0, 0), keyAt c (0, 0, 1)) `shouldSatisfy` (\(a, b) → isJust a && isJust b && a /= b)
      snd (knownOf (discoveryOf airBelow) (0, 0, 0)) `shouldBe` VoidUnknown
      connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings (cornerKey mask)) `shouldBe` []
  it "agree for every key beside air: a connection exists, the compiler joins the voids and discovery knows the lower void" $
    forM_ allShapeKeys $ \key → do
      let world =
            SourceSpec
              ["stone"]
              [CornerLayerSpec Nothing (Just 2) "stone" 15]
              [PatchSpec 0 0 0 1 SpecAir, PatchSpec 0 0 1 2 (keySpec "stone" key)]
          joined = not (null (connectCells (mustTile 0 0 0) airOpenings (mustTile 0 0 1) (keyOpenings key)))
          c = compiled world
          lowerKnown = snd (knownOf (discoveryOf world) (0, 0, 0)) == VoidKnown
          -- a key with no void at all (a full block) has no component to join
          topHasVoid = isJust (keyAt c (0, 0, 1))
      (topHasVoid && keyAt c (0, 0, 0) == keyAt c (0, 0, 1)) `shouldBe` joined
      lowerKnown `shouldBe` joined
