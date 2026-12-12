-- | Examples for the material identifier, 'mkMaterialId', which every source's
-- material names pass through: its bound of 64 UTF-8 bytes, counted in bytes
-- and not characters, and its refusal of a control character and a surrogate
-- code point. They build no ground.
module Test.Terrain.Material (spec) where

import Hetoimasia.Terrain.Cell
import Test.Hspec

spec ∷ Spec
spec = describe "Material identifiers" $ do
  it "refuses a control character and a surrogate code point" $ do
    mkMaterialId "a\nb" `shouldBe` Left (InvalidMaterialChar '\n')
    mkMaterialId "a\0" `shouldBe` Left (InvalidMaterialChar '\0')
    mkMaterialId "a\xD800" `shouldBe` Left (InvalidMaterialChar '\xD800')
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
