-- | Examples for the declarative source: validation, the half-open limits and
-- the byte and count bounds.
--
-- Every expected value is a literal or comes from the independent model in
-- "Test.Terrain.Model".
module Test.Terrain.Source (spec) where

import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (emptyChanges)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Source
import Control.Exception (evaluate)
import System.Mem.StableName (StableName, makeStableName)
import Test.Hspec
import Test.Terrain.Model

refusal ∷ SourceSpec → Maybe SourceError
refusal = either Just (const Nothing) . mkSource defaultSourceLimits

base ∷ SourceSpec
base = SourceSpec ["a", "b"] [] []

withLayers ∷ [LayerSpec] → SourceSpec
withLayers ls = base {specLayers = ls}

spec ∷ Spec
spec = describe "Source definition" $ do
  acceptanceSpec
  materialSpec
  layerSpec

acceptanceSpec ∷ Spec
acceptanceSpec = describe "accepting a definition" $ do
  it "does not instantiate columns: a source answers any column from the same records" $ do
    let source = mustSource soilOverStone
    sourceLayerCount source `shouldBe` 2
    fromCell (cellAt source emptyChanges (mustTile highest lowest 0)) `shouldBe` Just ("soil", 15)

-- | A copy of a string, allocated apart for each use: the tag, which it uses, keeps the compiler from making two uses one.
apart ∷ Int → String → String
apart tag text = copy (drop tag (replicate tag ' ' <> text))
  where
    copy = \case
      [] → []
      x : xs → x : copy xs
{-# NOINLINE apart #-}

-- | Which heap object a string is, once evaluated: two equal strings allocated apart are two.
identity ∷ String → IO (StableName String)
identity text = evaluate text >>= makeStableName

materialSpec ∷ Spec
materialSpec = describe "materials" $ do
  it "refuses a control character and a surrogate code point" $ do
    refusal (base {specMaterials = ["a\nb"]}) `shouldBe` Just (InvalidMaterialId 0 (InvalidMaterialChar '\n'))
    refusal (base {specMaterials = ["a\0"]}) `shouldBe` Just (InvalidMaterialId 0 (InvalidMaterialChar '\0'))
    refusal (base {specMaterials = ["a\xD800"]}) `shouldBe` Just (InvalidMaterialId 0 (InvalidMaterialChar '\xD800'))
  it "resolves a layer's and a patch's material to the declared identifier itself, however its name was allocated" $ do
    let stone = apart 1 "stone"
        stoneLayer = apart 2 "stone"
        named =
          SourceSpec
            [apart 0 "soil", stone]
            [CornerLayerSpec Nothing (Just 0) stoneLayer 15, CornerLayerSpec (Just 0) (Just 4) (apart 3 "soil") 15]
            [PatchSpec 0 0 2 3 (SpecCorner (apart 4 "stone") 15)]
        source = mustSource named
    -- the names really are allocated apart: equal, and two objects
    (==) <$> identity stone <*> identity stoneLayer `shouldReturn` False
    declared ← mapM (identity . materialIdString) (sourceMaterials source)
    let found z = case cellAt source emptyChanges (mustTile 0 0 z) of
          CornerSolid material _ → identity (materialIdString material)
          Air → expectationFailure "an air cell" >> fail "unreachable"
    -- the layer's, the layer's and the patch's: each the very name the source declared
    resolved ← mapM found [-1, 1, 2]
    zipWith (==) resolved [declared !! 1, declared !! 0, declared !! 1] `shouldBe` [True, True, True]
  it "accepts an identifier of exactly 64 UTF-8 bytes and refuses 65" $ do
    mkMaterialId (replicate 64 'x') `shouldSatisfy` isRight
    mkMaterialId (replicate 65 'x') `shouldBe` Left (MaterialIdTooLong 64)
  it "counts UTF-8 bytes, not characters" $ do
    mkMaterialId (replicate 32 '\xE9') `shouldSatisfy` isRight
    mkMaterialId (replicate 33 '\xE9') `shouldBe` Left (MaterialIdTooLong 64)
    fmap materialIdBytes (mkMaterialId (replicate 21 '\x20AC')) `shouldBe` Right 63
    mkMaterialId (replicate 22 '\x20AC') `shouldBe` Left (MaterialIdTooLong 64)
    fmap materialIdBytes (mkMaterialId "\x1F600") `shouldBe` Right 4
  where
    isRight = either (const False) (const True)

layerSpec ∷ Spec
layerSpec = describe "layers" $ do
  it "refuses empty and inverted intervals" $ do
    refusal (withLayers [layer 3 3 "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (EmptyInterval 3 3))
    refusal (withLayers [layer 4 3 "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (EmptyInterval 4 3))
  it "tests each endpoint at the exact boundary, one past it and at the lower limit" $ do
    mkSource defaultSourceLimits (withLayers [layer lowest (lowest + 1) "a" 15]) `shouldSatisfy` ok
    mkSource defaultSourceLimits (withLayers [layer highest topEnd "a" 15]) `shouldSatisfy` ok
    refusal (withLayers [layer (lowest - 1) 0 "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (LowerOutOfRange (lowest - 1)))
    refusal (withLayers [layer topEnd (topEnd + 1) "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (LowerOutOfRange topEnd))
    refusal (withLayers [layer 0 (topEnd + 1) "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (UpperOutOfRange (topEnd + 1)))
    refusal (withLayers [layer topEnd topEnd "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (LowerOutOfRange topEnd))
    refusal (withLayers [softLayer (Just highest) (Just highest) "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (EmptyInterval highest highest))
    refusal (withLayers [softLayer (Just (highest + 1)) Nothing "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (LowerOutOfRange topEnd))
    refusal (withLayers [softLayer Nothing (Just lowest) "a" 15]) `shouldBe` Just (InvalidInterval (LayerRecord 0) (EmptyInterval lowest lowest))
  where
    ok = either (const False) (const True)
