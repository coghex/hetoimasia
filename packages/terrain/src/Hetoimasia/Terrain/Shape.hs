-- | The corner-shape catalog: checked corner masks, shape keys and exact
-- quarter turns.
--
-- Corner shapes are the only shapes. A 'CornerMask' is a four-bit set of the
-- corners of a cell that reach the next level: bit 1 is the north-west corner,
-- 2 the north-east, 4 the south-east and 8 the south-west, with North toward
-- negative Y and East toward positive X. Mask 0 has no solid, so
-- 'resolveCorner' gives air for it; mask 15 is the full block; the 14 others
-- are slopes. Every nonzero mask has its own 'ShapeKey', and 'allShapeKeys'
-- lists the 15 occupied keys. A mask outside @0..15@ is refused by
-- 'mkCornerMask'; it is never normalized to air. 'keyCorner' takes a key back
-- to its mask. 'Corner' names one corner; 'cornerWeight' gives its bit and
-- 'cornerRaised' says whether a mask raises it.
--
-- Rotation permutes the four bits. A positive quarter turn takes North to East
-- to South to West, and moves each set corner north-west to north-east to
-- south-east to south-west ('rotateKey'); four turns restore the starting
-- shape. The world key never changes when a view turns: only the key a view
-- selects does ('facingTurns'), which reproduces the reference's facing order.
-- 'Side' names a wall direction of a cell; it is not a shape.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Shape
  ( -- * Corner masks and shape keys
    ShapeError (..)
  , CornerMask
  , mkCornerMask
  , cornerMaskValue
  , Corner (..)
  , allCorners
  , cornerWeight
  , cornerRaised
  , ShapeKey
  , keyCorner
  , resolveCorner
  , allShapeKeys
  , rotateKey

    -- * Wall directions
  , Side (..)
  , allSides

    -- * Quarter turns
  , Turns
  , turns
  , turnCount
  , addTurns
  , inverseTurns
  , rotateSide

    -- * View facings
  , ViewFacing (..)
  , allViewFacings
  , facingTurns
  ) where

import Hetoimasia.Terrain.Internal.Shape

-- | The reference's camera facings, in the reference's order. The world's
-- stored shape is expressed as seen from 'FaceSouth'.
data ViewFacing = FaceSouth | FaceWest | FaceNorth | FaceEast
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | Every facing, in the reference's order.
allViewFacings ∷ [ViewFacing]
allViewFacings = [minBound .. maxBound]

-- | The positive quarter turns that take the stored key to the key a view at
-- that facing selects: South 0, West 3, North 2, East 1. Checked against the
-- reference's view mapping, in which an East corner becomes North at the West
-- facing, West at the North facing and South at the East facing. The world key
-- is unchanged; only this selection depends on the view.
facingTurns ∷ ViewFacing → Turns
facingTurns FaceSouth = turns 0
facingTurns FaceWest = turns 3
facingTurns FaceNorth = turns 2
facingTurns FaceEast = turns 1
