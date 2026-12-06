-- | The packed cell representation behind "Hetoimasia.Terrain.Palette".
--
-- Private to the package: the constructor of 'PackedCell' is reachable only
-- from inside it, so a client holds a packed value only through a checked path.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Packed
  ( PackedCell (..)
  ) where

import Data.Word (Word32)

-- | A 17-bit value: bit 16 is the family tag (set for every occupied cell), bits
-- 4 to 15 a palette index and bits 0 to 3 the corner mask. A clear tag with a
-- nonzero value is the retired side family and never a checked value. The
-- constructor is private; the bits above 16 are always clear.
newtype PackedCell = PackedCell Word32
  deriving stock (Eq, Ord, Show)
