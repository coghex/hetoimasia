-- | The bounded shared catalog of baked maps and its rotated lookup (TRA-14).
--
-- The catalog is the fifteen ordinary corner-mask maps (masks @1..15@) plus two
-- complementary mixed-knowledge parts, known solid and cover, for each of the
-- fourteen masks that leave a void (@1..14@): 43 authored maps, never a map per
-- world cell. Mask 15 is the full block, so its ordinary map is the generic
-- full-cell fog and the full-block coverage reference; it has no mixed pair.
-- Mask 0 is air and has no entry. Every authored identity is kept even when two
-- maps happen to share their bytes, so a lookup never depends on deduplication.
--
-- World corner masks never change when the view turns; only the catalog entry a
-- view selects does. A view at a facing selects the entry of the mask turned by
-- 'facingTurns' (South 0, West 3, North 2, East 1 positive quarter turns, each
-- set corner moving north-west to north-east to south-east to south-west),
-- which is 'Hetoimasia.Terrain.Shape.rotateKey' by those turns: each facing is
-- a permutation of the fifteen masks, four turns restore the starting mask, and
-- no independent shape is baked per camera.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.MapBake.Catalog
  ( -- * Maps
    MapRole (..)
  , MapKey (..)
  , catalogKeys
  , catalogBound
  , maskName
  , viewMask
  , mapIdentifier
  , mapFileName
  , mapBytes
  , roleName

    -- * Rotated lookup
  , Lookup (..)
  , lookupFor
  , allLookups
  , facingName
  ) where

import Data.Bits (testBit)
import Data.List (intercalate)
import Hetoimasia.Terrain.MapBake.Bake (RgbaBytes, fogBytes, fullBlockMask, knownBytes, maskKey, occupiedMasks, ordinaryBytes)
import Hetoimasia.Terrain.Shape
  ( CornerMask
  , ViewFacing (..)
  , allViewFacings
  , cornerMaskValue
  , facingTurns
  , keyCorner
  , rotateKey
  )

-- | What a catalog map shows.
data MapRole
  = -- | A whole shape's frontmost surface.
    Ordinary
  | -- | The visible known solid of a cell whose empty component is undiscovered.
    KnownPart
  | -- | The visible cover over such a cell's undiscovered empty component.
    FogPart
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | A catalog map: its role and the corner mask it belongs to.
data MapKey = MapKey
  { mapRole ∷ !MapRole
  , mapMask ∷ !CornerMask
  }
  deriving stock (Eq, Ord, Show)

-- | The most maps the catalog may hold before any deduplication.
catalogBound ∷ Int
catalogBound = 15 + 2 * 14

-- | Every authored map in catalog order: the fifteen ordinary maps, then each
-- partial mask's known and cover parts.
catalogKeys ∷ [MapKey]
catalogKeys =
  [MapKey Ordinary mask | mask ← occupiedMasks]
    <> concat [[MapKey KnownPart mask, MapKey FogPart mask] | mask ← occupiedMasks, mask /= fullBlockMask]

-- | The corners a mask sets, north-west first, as a lowercase name such as
-- @nw_se@; mask 15 is @nw_ne_se_sw@.
maskName ∷ CornerMask → String
maskName mask = intercalate "_" [name | (bit, name) ← zip [0 ∷ Int ..] ["nw", "ne", "se", "sw"], testBit (cornerMaskValue mask) bit]

-- | The mask a view at a facing selects for a world mask: the world mask turned.
viewMask ∷ ViewFacing → CornerMask → CornerMask
viewMask facing mask = case maskKey mask >>= keyCorner . rotateKey (facingTurns facing) of
  Just turned → turned
  Nothing → mask

-- | The role as the manifest spells it.
roleName ∷ MapRole → String
roleName Ordinary = "ordinary"
roleName KnownPart = "mixed-known"
roleName FogPart = "mixed-fog"

two ∷ Int → String
two n = (if n < 10 then "0" else "") <> show n

-- | The stable identifier of a map, e.g. @corner.15@ or @corner.03.fog@.
mapIdentifier ∷ MapKey → String
mapIdentifier (MapKey role mask) = case role of
  Ordinary → "corner." <> two (cornerMaskValue mask)
  KnownPart → "corner." <> two (cornerMaskValue mask) <> ".known"
  FogPart → "corner." <> two (cornerMaskValue mask) <> ".fog"

-- | The map's file name, e.g. @corner_15_nw_ne_se_sw.png@ or
-- @corner_03_nw_ne_fog.png@.
mapFileName ∷ MapKey → FilePath
mapFileName (MapKey role mask) =
  "corner_" <> two (cornerMaskValue mask) <> "_" <> maskName mask <> suffix <> ".png"
  where
    suffix = case role of
      Ordinary → ""
      KnownPart → "_known"
      FogPart → "_fog"

-- | The baked RGBA8 canvas of a map, or 'Nothing' for a key the catalog does not
-- hold (the air mask, or a mixed part of the full block).
mapBytes ∷ MapKey → Maybe RgbaBytes
mapBytes (MapKey role mask) = case role of
  Ordinary → ordinaryBytes mask
  KnownPart → knownBytes mask
  FogPart → fogBytes mask

-- | The catalog entries a world shape selects at one view facing.
data Lookup = Lookup
  { lookupFacing ∷ !ViewFacing
  , lookupWorld ∷ !CornerMask
  , lookupView ∷ !CornerMask
  -- ^ The catalog mask the facing selects: the world mask turned.
  , lookupOrdinary ∷ !MapKey
  , lookupMixed ∷ !(Maybe (MapKey, MapKey))
  -- ^ The known and cover parts; 'Nothing' for mask 15, which has no void.
  , lookupFullFog ∷ !MapKey
  -- ^ Generic full-cell fog: mask 15's ordinary map for every mask.
  }
  deriving stock (Eq, Show)

-- | The entries a world mask selects at a facing, or 'Nothing' for the air mask,
-- which the catalog does not hold.
lookupFor ∷ ViewFacing → CornerMask → Maybe Lookup
lookupFor facing world
  | world `notElem` occupiedMasks = Nothing
  | otherwise =
      Just
        Lookup
          { lookupFacing = facing
          , lookupWorld = world
          , lookupView = view
          , lookupOrdinary = MapKey Ordinary view
          , lookupMixed
          , lookupFullFog = MapKey Ordinary fullBlockMask
          }
  where
    view = viewMask facing world
    lookupMixed
      | view == fullBlockMask = Nothing
      | otherwise = Just (MapKey KnownPart view, MapKey FogPart view)

-- | Every world mask at every facing, facing-major: 60 lookups.
allLookups ∷ [Lookup]
allLookups = [entry | facing ← allViewFacings, world ← occupiedMasks, Just entry ← [lookupFor facing world]]

-- | The facing as the manifest spells it.
facingName ∷ ViewFacing → String
facingName FaceSouth = "south"
facingName FaceWest = "west"
facingName FaceNorth = "north"
facingName FaceEast = "east"
