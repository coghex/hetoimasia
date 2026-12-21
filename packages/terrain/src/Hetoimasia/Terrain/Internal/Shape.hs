-- | The shape catalog's representation behind "Hetoimasia.Terrain.Shape".
--
-- Private to the package: the constructors of 'CornerMask' and 'ShapeKey' are
-- reachable only from here and from the geometry that derives a solid from
-- them. A client obtains a 'CornerMask' only through 'mkCornerMask', which
-- refuses every mask outside @0..15@; nothing normalizes an unsupported value
-- to air. The corner family is the only shape family.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Shape
  ( ShapeError (..)
  , CornerMask (..)
  , mkCornerMask
  , cornerMaskValue
  , Corner (..)
  , allCorners
  , cornerWeight
  , cornerRaised
  , ShapeKey (..)
  , keyCorner
  , resolveCorner
  , allShapeKeys
  , rotateKey
  , Side (..)
  , allSides
  , Turns (..)
  , turns
  , turnCount
  , addTurns
  , inverseTurns
  , rotateSide
  ) where

import Data.Bits (bit, shiftL, shiftR, testBit, (.&.), (.|.))
import Data.Word (Word8)

-- | Why a corner mask was refused.
data ShapeError
  = -- | A corner mask outside @0..15@.
    UnsupportedCornerMask Int
  deriving stock (Eq, Show)

-- | A checked corner mask, @0..15@: bit 1 is the north-west corner, 2 the
-- north-east, 4 the south-east and 8 the south-west, and a set bit is a corner
-- that reaches the next level. The constructor is private.
newtype CornerMask = CornerMask Word8
  deriving stock (Eq, Ord, Show)

-- | Check a corner mask against @0..15@.
mkCornerMask ∷ Int → Either ShapeError CornerMask
mkCornerMask value
  | value < 0 || value > 15 = Left (UnsupportedCornerMask value)
  | otherwise = Right (CornerMask (fromIntegral value))

-- | The numeric mask, @0..15@.
cornerMaskValue ∷ CornerMask → Int
cornerMaskValue (CornerMask value) = fromIntegral value

-- | One of the four corners of a cell, in the order of its mask bit.
data Corner = NorthWest | NorthEast | SouthEast | SouthWest
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The four corners in mask-bit order: north-west, north-east, south-east,
-- south-west.
allCorners ∷ [Corner]
allCorners = [minBound .. maxBound]

-- | The weight of a corner's bit in a mask: north-west 1, north-east 2,
-- south-east 4 and south-west 8.
cornerWeight ∷ Corner → Int
cornerWeight = bit . fromEnum

-- | Whether a mask raises a corner.
cornerRaised ∷ CornerMask → Corner → Bool
cornerRaised (CornerMask value) corner = testBit value (fromEnum corner)

-- | The identity of one occupied shape: a nonzero corner mask. The constructor
-- is private, so every key is a mask in @1..15@; mask 15 is the full block.
newtype ShapeKey = CornerKey CornerMask
  deriving stock (Eq, Ord, Show)

-- | The corner mask of a key. It is never mask zero.
keyCorner ∷ ShapeKey → CornerMask
keyCorner (CornerKey mask) = mask

-- | The key of a corner mask: 'Nothing' for mask zero, which is air, and the
-- key of every other mask.
resolveCorner ∷ CornerMask → Maybe ShapeKey
resolveCorner (CornerMask 0) = Nothing
resolveCorner mask = Just (CornerKey mask)

-- | Every occupied key exactly once: the 15 nonzero corner masks, in mask
-- order.
allShapeKeys ∷ [ShapeKey]
allShapeKeys = [CornerKey (CornerMask mask) | mask ← [1 .. 15]]

-- | Rotate a key by quarter turns: each set corner moves one place per turn,
-- north-west to north-east to south-east to south-west, which is the left
-- rotation of the four-bit mask. Four turns restore the key.
rotateKey ∷ Turns → ShapeKey → ShapeKey
rotateKey (Turns count) (CornerKey (CornerMask mask)) =
  CornerKey (CornerMask (((mask `shiftL` count) .|. (mask `shiftR` (4 - count))) .&. 15))

-- | A cardinal side of a cell, naming a wall direction. North is toward
-- negative Y and East toward positive X, so South is positive Y and West
-- negative X.
data Side = North | East | South | West
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The four sides in their canonical order, North, East, South, West: the
-- order of one positive quarter turn.
allSides ∷ [Side]
allSides = [minBound .. maxBound]

-- | A number of quarter turns, always normalized to @0..3@. One positive turn
-- takes North to East to South to West to North, a compass mapping that is
-- never inferred from an angle sign.
newtype Turns = Turns Int
  deriving stock (Eq, Ord, Show)

-- | Normalize any count, including a negative one, to @0..3@.
turns ∷ Int → Turns
turns count = Turns (count `mod` 4)

-- | The normalized count, @0..3@.
turnCount ∷ Turns → Int
turnCount (Turns count) = count

-- | The composition of two rotations.
addTurns ∷ Turns → Turns → Turns
addTurns (Turns a) (Turns b) = turns (a + b)

-- | The rotation that undoes a rotation.
inverseTurns ∷ Turns → Turns
inverseTurns (Turns a) = turns (negate a)

-- | Rotate a side by quarter turns: @rotateSide (turns 1) North == East@.
rotateSide ∷ Turns → Side → Side
rotateSide (Turns count) side = toEnum ((fromEnum side + count) `mod` 4)
