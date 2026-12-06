-- | Examples for the corner-shape catalog: the checked mask, the 15 occupied
-- keys, the exact quarter-turn rotation and the view-facing selection.
--
-- The expected rotation is stated independently of the library, as the move of
-- each set bit @i@ (north-west 0, north-east 1, south-east 2, south-west 3) to
-- bit @(i + t) mod 4@ under @t@ positive turns.
module Test.Terrain.Shape (spec) where

import Control.Monad (forM_)
import Data.Bits (shiftL, shiftR, testBit, (.&.), (.|.))
import Data.List (nub)
import Data.Maybe (mapMaybe)
import Hetoimasia.Terrain.Shape
import Test.Hspec
import Test.QuickCheck hiding ((.&.))

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

key ∷ Int → ShapeKey
key bits = case resolveCorner (mask bits) of
  Just k → k
  Nothing → error "mask zero is air"

value ∷ ShapeKey → Int
value = cornerMaskValue . keyCorner

-- | The mask after @count@ positive quarter turns, bit by bit.
turnedMask ∷ Int → Int → Int
turnedMask count m = sum [2 ^ ((bitNumber + count) `mod` 4) | bitNumber ← [0 .. 3], testBit m bitNumber]

spec ∷ Spec
spec = describe "Shapes" $ do
  catalogSpec
  rotationSpec
  facingSpec

catalogSpec ∷ Spec
catalogSpec = describe "the catalog" $ do
  it "supports exactly the masks 0 to 15" $
    map (fmap cornerMaskValue . mkCornerMask) [0 .. 15] `shouldBe` map Right [0 .. 15]
  it "refuses an unsupported mask instead of normalizing it to air" $ do
    mkCornerMask 16 `shouldBe` Left (UnsupportedCornerMask 16)
    mkCornerMask (-1) `shouldBe` Left (UnsupportedCornerMask (-1))
    mkCornerMask 255 `shouldBe` Left (UnsupportedCornerMask 255)
    mkCornerMask minBound `shouldBe` Left (UnsupportedCornerMask minBound)
    mkCornerMask maxBound `shouldBe` Left (UnsupportedCornerMask maxBound)
  it "gives mask zero no key: it is air" $
    resolveCorner (mask 0) `shouldBe` Nothing
  it "gives every other mask its own key, and takes the key back to the mask" $
    forM_ [1 .. 15] $ \m → fmap keyCorner (resolveCorner (mask m)) `shouldBe` Just (mask m)
  it "lists the fifteen occupied keys once each, in mask order" $ do
    map value allShapeKeys `shouldBe` [1 .. 15]
    length (nub (map value allShapeKeys)) `shouldBe` 15
    mapMaybe (resolveCorner . mask) [1 .. 15] `shouldBe` allShapeKeys
  it "orders the wall directions North, East, South, West" $
    allSides `shouldBe` [North, East, South, West]

rotationSpec ∷ Spec
rotationSpec = describe "quarter turns" $ do
  it "turns North to East to South to West to North" $ do
    map (rotateSide (turns 1)) allSides `shouldBe` [East, South, West, North]
    map (rotateSide (turns 2)) allSides `shouldBe` [South, West, North, East]
    map (rotateSide (turns 3)) allSides `shouldBe` [West, North, East, South]
  it "matches the independent bit table for every key and every turn" $
    forM_ allShapeKeys $ \k →
      map (\count → value (rotateKey (turns count) k)) [0 .. 3] `shouldBe` map (\count → turnedMask count (value k)) [0 .. 3]
  it "turns the single corners north-west, north-east, south-east and south-west in that order" $
    map (\count → value (rotateKey (turns count) (key 1))) [0 .. 3] `shouldBe` [1, 2, 4, 8]
  it "restores the starting key after four turns" $
    forM_ allShapeKeys $ \k → iterate (rotateKey (turns 1)) k !! 4 `shouldBe` k
  it "leaves the full block fixed and exchanges the two diagonal pairs" $ do
    forM_ [0 .. 3] $ \count → rotateKey (turns count) (key 15) `shouldBe` key 15
    rotateKey (turns 1) (key 5) `shouldBe` key 10
    rotateKey (turns 1) (key 10) `shouldBe` key 5
    rotateKey (turns 2) (key 5) `shouldBe` key 5
  it "normalizes turn counts, including negative ones" $ do
    turns 5 `shouldBe` turns 1
    turns (-1) `shouldBe` turns 3
    turns 4 `shouldBe` turns 0
    turnCount (turns (-7)) `shouldBe` 1
    turnCount (addTurns (turns 3) (turns 2)) `shouldBe` 1
    inverseTurns (turns 1) `shouldBe` turns 3
  it "composes: turning by a then b is turning by their sum" $
    property $ forAll ((,,) <$> choose (1, 15) <*> choose (-9, 9) <*> choose (-9, 9)) $ \(m, p, q) →
      rotateKey (turns q) (rotateKey (turns p) (key m)) === rotateKey (addTurns (turns p) (turns q)) (key m)
  it "preserves the number of set corners" $
    forM_ allShapeKeys $ \k →
      forM_ [0 .. 3] $ \count →
        popCount' (value (rotateKey (turns count) k)) `shouldBe` popCount' (value k)
  where
    popCount' m = length (filter (testBit m) [0 .. 3])

facingSpec ∷ Spec
facingSpec = describe "view facings" $ do
  it "turns South 0, West 3, North 2 and East 1 positive quarter turns" $
    map (turnCount . facingTurns) allViewFacings `shouldBe` [0, 3, 2, 1]
  it "selects, for every mask, the mask the reference's view mapping selects" $
    forM_ (zip allViewFacings [0, 1, 2, 3]) $ \(facing, t) →
      forM_ allShapeKeys $ \k →
        -- ((bits >> t) | (bits << (4 - t))) & 15, the reference's viewSlopeId
        value (rotateKey (facingTurns facing) k) `shouldBe` ((value k `shiftR` t) .|. (value k `shiftL` (4 - t))) .&. 15
  it "turns an East-north corner into the north-west corner at the West facing, and onward at the others" $ do
    -- the north-east corner (mask 2) is the north-west corner (1) at the West
    -- facing, the south-west (8) at the North facing and the south-east (4) at the East facing
    value (rotateKey (facingTurns FaceWest) (key 2)) `shouldBe` 1
    value (rotateKey (facingTurns FaceNorth) (key 2)) `shouldBe` 8
    value (rotateKey (facingTurns FaceEast) (key 2)) `shouldBe` 4
  it "keeps the world key: the view selection is undone exactly" $
    forM_ allViewFacings $ \facing →
      forM_ allShapeKeys $ \k → rotateKey (inverseTurns (facingTurns facing)) (rotateKey (facingTurns facing) k) `shouldBe` k
  it "selects the full block at every facing, so its key survives a view change" $
    forM_ allViewFacings $ \facing → rotateKey (facingTurns facing) (key 15) `shouldBe` key 15
