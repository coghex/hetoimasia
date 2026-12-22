{-# LANGUAGE OverloadedStrings #-}

-- | The two Lua forms of a cell's exact corner contents, and the decode of each.
--
-- * The /table/ a script sends and is handed (@corners@, 'terrainCornersSchema'): one record for each raised corner under its name,
--   @nw@, @ne@, @se@ or @sw@ (bits 1, 2, 4 and 8 of the @corner_mask@ beside it), each a material and a fill, @"full"@ or @1..15@.
-- * The /text/ a regional read carries instead (@corner_data@), so that a dense region stays within the VM's element limit: for each
--   raised corner in the order NW, NE, SE, SW, two decimal digits of the material's UTF-8 byte length (@01..64@), the material's bytes and
--   one lowercase hexadecimal digit of the fill, @0@ for full and @1..f@ for a partial code. At most 268 bytes. It holds no palette index.
--
-- Both decodes are strict and total, and neither makes a canonical form: a text or a table whose raised corners are all full of one material
-- decodes to exactly those corners, and the native constructor of the edit that takes them resolves them to the ordinary solid. What a
-- material may be is the native identifier rule, handed in as a function ('tsMaterialValid').
--
-- State, ownership and lifetime: none. Every function is pure.
module Hetoimasia.LuaEngine.Facade.Corners
  ( terrainCornersValue
  , terrainCornersText
  , cornersOfValue
  , cornersOfText
  ) where

import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as ByteString
import qualified Data.ByteString.Char8 as Char8
import Data.Char (intToDigit, isDigit)
import Data.Int (Int64)
import Data.List (elemIndex)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Hetoimasia.LuaEngine.Facade.Types (TerrainCorner (..), TerrainFill (..), terrainMaterialBytesLimit)
import Hetoimasia.Scripting.Lua.Value (Value (..))

-- | The corners' names and bits, in the order of both forms.
cornerNames ∷ [(Text, Int64)]
cornerNames = [("nw", 1), ("ne", 2), ("se", 4), ("sw", 8)]

-- | The table of these raised corners.
terrainCornersValue ∷ [TerrainCorner] → Value
terrainCornersValue corners =
  VRecord
    [ (name, VRecord [("material", VText material), ("fill", fillValue fill)])
    | (name, bit) ← cornerNames
    , TerrainCorner found material fill ← corners
    , found == bit
    ]
  where
    fillValue = \case
      TerrainFull → VText "full"
      TerrainPartial code → VInteger code

-- | The compact text of these raised corners, which are in the order NW, NE, SE, SW and hold valid materials and fills.
terrainCornersText ∷ [TerrainCorner] → Text
terrainCornersText corners = Text.concat (concat [[twoDigits (ByteString.length (Text.encodeUtf8 material)), material, fillDigit fill] | TerrainCorner _ material fill ← corners])
  where
    twoDigits n = Text.pack [intToDigit (n `div` 10), intToDigit (n `mod` 10)]
    fillDigit = \case
      TerrainFull → "0"
      TerrainPartial code → Text.singleton (intToDigit (fromIntegral code))

-- | The raised corners of a copied table beside its mask, or the first reason it is not one. The record is named for the message.
cornersOfValue ∷ (Text → Bool) → Text → Int64 → Value → Either Text [TerrainCorner]
cornersOfValue valid what mask = \case
  VRecord fields → do
    raised ← raisedBy (what <> "'s corner_mask") mask
    concat <$> traverse (corner raised fields) cornerNames
  _ → Left (what <> "'s corners must be a table")
  where
    corner raised fields (name, bit) = case (present name fields, (name, bit) `elem` raised) of
      (Nothing, False) → Right []
      (Nothing, True) → Left (what <> "'s corners lack " <> name <> ", which its corner_mask raises")
      (Just _, False) → Left (what <> "'s corners hold " <> name <> ", which its corner_mask does not raise")
      (Just (VRecord held), True) → do
        material ← case present "material" held of
          Just (VText found) → found <$ validMaterial valid (what <> "'s " <> name <> " material") found
          _ → Left (what <> "'s " <> name <> " corner needs a material")
        fill ← case present "fill" held of
          Just (VText "full") → Right TerrainFull
          Just (VInteger code) | code >= 1 && code <= 15 → Right (TerrainPartial code)
          _ → Left (what <> "'s " <> name <> " fill must be \"full\" or an integer from 1 to 15")
        Right [TerrainCorner bit material fill]
      (Just _, True) → Left (what <> "'s " <> name <> " corner must be a table with a material and a fill")
    present name fields = case lookup name fields of
      Just VNil → Nothing
      other → other

-- | The raised corners a compact text holds for this mask, or the first reason it is not one: exactly the entries of the raised corners and
-- nothing after them.
cornersOfText ∷ (Text → Bool) → Int64 → Text → Either Text [TerrainCorner]
cornersOfText valid mask text = raisedBy "the corner_mask" mask >>= go (Text.encodeUtf8 text)
  where
    go rest = \case
      []
        | ByteString.null rest → Right []
        | otherwise → Left "the corner_data goes on after its last raised corner"
      (name, bit) : more → do
        (material, digit, after) ← entry name rest
        fill ← case Char8.elemIndex digit "0123456789abcdef" of
          Just 0 → Right TerrainFull
          Just code → Right (TerrainPartial (fromIntegral code))
          Nothing → Left ("the corner_data's fill of " <> name <> " is not a digit 0 .. 9 or a .. f")
        (TerrainCorner bit material fill :) <$> go after more
    -- an entry's material, the digit of its fill, and what follows
    entry ∷ Text → ByteString → Either Text (Text, Char, ByteString)
    entry name rest = do
      bytes ← case Char8.unpack (ByteString.take 2 rest) of
        digits@[_, _] | Just [tens, units] ← traverse decimal digits, let n = 10 * tens + units, n >= 1, n <= terrainMaterialBytesLimit → Right n
        _ → Left ("the corner_data's length of " <> name <> " is not two decimal digits from 01 to 64")
      let (held, after) = ByteString.splitAt bytes (ByteString.drop 2 rest)
      (digit, following) ← maybe (Left ("the corner_data ends inside " <> name)) Right (Char8.uncons after)
      -- a length that ends inside a character leaves bytes that are no text
      material ← either (const (Left ("the corner_data's length of " <> name <> " does not end at a character"))) Right (Text.decodeUtf8' held)
      validMaterial valid ("the corner_data's material of " <> name) material
      Right (material, digit, following)
    decimal c
      | isDigit c = elemIndex c ['0' .. '9']
      | otherwise = Nothing

-- | The corners an exact cell's mask raises: at least one.
raisedBy ∷ Text → Int64 → Either Text [(Text, Int64)]
raisedBy what mask
  | mask < 1 || mask > 15 = Left (what <> " must be 1 .. 15")
  | otherwise = Right [found | found@(_, bit) ← cornerNames, mask .&. bit /= 0]

validMaterial ∷ (Text → Bool) → Text → Text → Either Text ()
validMaterial valid what material
  | valid material = Right ()
  | otherwise = Left (what <> " is not a terrain material identifier")
