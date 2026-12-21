-- | Exact corner contents as one word: four lanes of 16 bits, north-west in the lowest, then north-east, south-east and
-- south-west, so a corner's lane is at its mask bit.
--
-- An unraised corner's lane is zero. A raised one has its material's palette index in the low 12 bits and its fill above them,
-- zero for a full corner and the partial code otherwise. An assigned index is never zero, so a word tells every material, fill
-- and raised corner of the contents, and decoding it with the palette it was packed with gives them back.
--
-- Private to the package: a word is meaningful only beside its palette, and only stored detail and the packed overlay hold one.
--
-- State, ownership and lifetime: none. Pure functions over immutable values.
module Hetoimasia.Terrain.Internal.Lanes
  ( laneOf
  , packLanes
  , internLanes
  , unpackLanes
  , lanesBase
  ) where

import Control.Monad (foldM)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Word (Word64)
import Hetoimasia.Terrain.Internal.Cell
import Hetoimasia.Terrain.Internal.Packed (PackedCell (..))
import Hetoimasia.Terrain.Palette (Palette, PaletteError (..), internMaterial, paletteIndex, paletteMaterial)

-- | The lane of a word a corner fills, by its place, @0..3@.
laneOf ∷ Word64 → Int → Word64
laneOf w at = (w `shiftR` (16 * at)) .&. 0xFFFF

-- | The word of contents whose materials the palette holds, or the first material it does not.
packLanes ∷ Palette → CornerContents → Either PaletteError Word64
packLanes palette (CornerContents nw ne se sw) = do
  a ← lane nw
  b ← lane ne
  c ← lane se
  d ← lane sw
  Right $! a .|. (b `shiftL` 16) .|. (c `shiftL` 32) .|. (d `shiftL` 48)
  where
    lane ∷ Lane → Either PaletteError Word64
    lane = \case
      Unraised → Right 0
      Raised material fill → case paletteIndex palette material of
        Just index → Right $! fromIntegral index .|. (code fill `shiftL` 12)
        Nothing → Left (MaterialNotInPalette material)
    code ∷ CornerFill → Word64
    code = \case
      FullCorner → 0
      PartialCorner n → fromIntegral n

-- | 'packLanes', interning the material of every raised corner first, in mask-bit order. A palette that fills at any of them
-- refuses the contents, and the caller's palette is as it was.
internLanes ∷ CornerContents → Palette → Either PaletteError (Word64, Palette)
internLanes contents palette0 = do
  palette ← foldM (\palette (_, material, _) → snd <$> internMaterial material palette) palette0 (contentsCorners contents)
  lanes ← packLanes palette contents
  Right (lanes, palette)

-- | The contents of a word packed with this palette. An index the palette has not assigned, at any corner, is refused.
unpackLanes ∷ Palette → Word64 → Either PaletteError CornerContents
unpackLanes palette w = CornerContents <$> lane 0 <*> lane 1 <*> lane 2 <*> lane 3
  where
    lane at = case laneOf w at of
      0 → Right Unraised
      bits →
        let index = fromIntegral (bits .&. 0xFFF)
            fill = fromIntegral (bits `shiftR` 12)
         in case paletteMaterial palette index of
              Just material → Right (Raised material (if fill == 0 then FullCorner else PartialCorner fill))
              Nothing → Left (UnassignedIndex index)

-- | The ordinary value stored under a word: the raised corners' mask with the first raised corner's index. It has the shape of
-- the contents and not their materials, so no read answers with it.
lanesBase ∷ Word64 → PackedCell
lanesBase w = PackedCell (0x10000 .|. (fromIntegral first `shiftL` 4) .|. sum [1 `shiftL` at | (at, _) ← raised])
  where
    raised = [(at, bits .&. 0xFFF) | at ← [0 .. 3], let bits = laneOf w at, bits /= 0]
    first = case raised of
      (_, index) : _ → index
      [] → 0
