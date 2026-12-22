{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE ViewPatterns #-}

-- | The cell value, material identity and Z-interval representations behind
-- "Hetoimasia.Terrain.Cell".
--
-- Private to the package: the constructors of 'MaterialId' and 'ZRange' are
-- reachable only from inside it, so a client can obtain either value only
-- through a checking constructor.
--
-- State, ownership and lifetime: none. Every value is immutable and every
-- function pure; nothing here allocates a terrain volume.
module Hetoimasia.Terrain.Internal.Cell
  ( -- * Materials
    MaterialId (..)
  , MaterialIdError (..)
  , maxMaterialIdBytes
  , maxAuthoredMaterials
  , mkMaterialId
  , materialIdString
  , materialIdBytes
  , utf8LengthCapped

    -- * Cells
  , Cell (..)
  , cornerCell
  , cellShapeKey
  , Occupant (..)
  , cellOccupant

    -- * Exact corner contents
  , CornerFill (..)
  , minPartialFill
  , maxPartialFill
  , CornerContents (CornerContents)
  , Lane (..)
  , CornerError (..)
  , mkCornerCell
  , mkCornerCellWithMask
  , cornerAt
  , cellCorners
  , contentsCorners
  , contentsMask
  , maskedCell
  , exactCorners
  , contentsNaming

    -- * Z intervals
  , ZRange (..)
  , IntervalError (..)
  , bottomLevel
  , topExclusive
  , mkZRange
  , zRangeLo
  , zRangeHi
  , zRangeLevels

    -- * Columns
  , Column (..)
  , mkColumn
  ) where

import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Char (isControl)
import Data.Int (Int64)
import Data.Word (Word32)
import Hetoimasia.Terrain.Internal.Coordinate
import Hetoimasia.Terrain.Internal.Shape (Corner (..), CornerMask (..), ShapeKey, allCorners, cornerRaised, cornerWeight, resolveCorner)

-- | A validated authored material identifier: nonempty text of at most
-- 'maxMaterialIdBytes' UTF-8 bytes with no control character and no surrogate
-- code point. The constructor is private.
newtype MaterialId = MaterialId String
  deriving stock (Eq, Ord, Show)

-- | Why an authored material identifier was refused.
data MaterialIdError
  = EmptyMaterialId
  | -- | Longer than this many UTF-8 bytes.
    MaterialIdTooLong !Int
  | -- | A control character or a surrogate code point, which is not valid
    -- UTF-8 text.
    InvalidMaterialChar !Char
  deriving stock (Eq, Show)

-- | The longest accepted material identifier, in UTF-8 bytes.
maxMaterialIdBytes ∷ Int
maxMaterialIdBytes = 64

-- | The most materials a source may declare: the non-air palette indices
-- @1..4095@ of a 12-bit index.
maxAuthoredMaterials ∷ Int
maxAuthoredMaterials = 4095

-- | Check an authored identifier. The scan stops at the first refusal and
-- never reads past 'maxMaterialIdBytes' bytes of a longer input.
mkMaterialId ∷ String → Either MaterialIdError MaterialId
mkMaterialId [] = Left EmptyMaterialId
mkMaterialId text = go 0 text
  where
    go ∷ Int → String → Either MaterialIdError MaterialId
    go _ [] = Right (MaterialId text)
    go used (c : cs)
      | invalidChar c = Left (InvalidMaterialChar c)
      | used + charBytes c > maxMaterialIdBytes = Left (MaterialIdTooLong maxMaterialIdBytes)
      | otherwise = go (used + charBytes c) cs
    invalidChar c = isControl c || (fromEnum c >= 0xD800 && fromEnum c <= 0xDFFF)

-- | The text of a validated identifier.
materialIdString ∷ MaterialId → String
materialIdString (MaterialId text) = text

-- | The UTF-8 byte length of a validated identifier.
materialIdBytes ∷ MaterialId → Int
materialIdBytes (MaterialId text) = sum (map charBytes text)

charBytes ∷ Char → Int
charBytes c
  | n < 0x80 = 1
  | n < 0x800 = 2
  | n < 0x10000 = 3
  | otherwise = 4
  where
    n = fromEnum c

-- | The UTF-8 length of unvalidated text, counted no further than @cap@: the
-- result is at most @cap@, so scanning an oversized identifier is bounded.
utf8LengthCapped ∷ Int → String → Int
utf8LengthCapped cap = go 0
  where
    go used [] = used
    go used (c : cs)
      | used >= cap = cap
      | otherwise = go (used + charBytes c) cs

-- | What one cell holds: empty space, a material with a corner mask, or the
-- exact contents of each raised corner. Air is a value, never a material that
-- needs an allocation, and corner mask zero is air: no source, query or
-- snapshot produces a @'CornerSolid' _ 0@, which 'cornerCell' resolves to
-- 'Air'. Mask 15 is the full block.
--
-- 'CornerExact' holds contents that no 'CornerSolid' can state: two or more
-- materials, or a partial fill at some raised corner. Only 'mkCornerCell' and
-- 'mkCornerCellWithMask' make one, and they resolve every other set of
-- assignments to 'Air' or 'CornerSolid', so each value has one form. Equal
-- cells have equal contents at every corner: a changed material or fill is a
-- different cell even when the mask, and so the shape, is the same.
data Cell
  = Air
  | CornerSolid !MaterialId !CornerMask
  | CornerExact {-# UNPACK #-} !CornerContents
  deriving stock (Eq, Ord, Show)

-- | The cell of a material and a corner mask. Mask zero has no solid, so it is
-- 'Air' whatever the material.
cornerCell ∷ MaterialId → CornerMask → Cell
cornerCell material mask = case resolveCorner mask of
  Nothing → Air
  Just _ → CornerSolid material mask

-- | The shape key of a stored cell, the key 'allShapeKeys' lists for its
-- shape; air has none. It depends only on which corners are raised, never on
-- their materials or fills.
cellShapeKey ∷ Cell → Maybe ShapeKey
cellShapeKey Air = Nothing
cellShapeKey (CornerSolid _ mask) = resolveCorner mask
cellShapeKey (CornerExact contents) = resolveCorner (contentsMask contents)

-- | What fills a solid cell: one material full at every raised corner, or
-- exact contents that one material cannot state (mixed materials or a partial
-- fill). Neither names a representative material for the other: a caller that
-- needs one material decides what to do with 'PerCornerMaterials' itself.
data Occupant
  = UniformMaterial !MaterialId
  | PerCornerMaterials !CornerContents
  deriving stock (Eq, Ord, Show)

-- | The occupant and shape key of a solid cell, and 'Nothing' for air.
cellOccupant ∷ Cell → Maybe (Occupant, ShapeKey)
cellOccupant cell = case cell of
  Air → Nothing
  CornerSolid material _ → (,) (UniformMaterial material) <$> cellShapeKey cell
  CornerExact contents → (,) (PerCornerMaterials contents) <$> cellShapeKey cell

-- | How much of a raised corner its material fills: all of it, or a partial
-- code from 'minPartialFill' to 'maxPartialFill'. The game decides what a code
-- means; terrain stores and compares it exactly and never converts it.
-- 'mkCornerCell' refuses a code outside the range, so a read returns only
-- accepted codes.
data CornerFill = FullCorner | PartialCorner !Int
  deriving stock (Eq, Ord, Show)

-- | The smallest partial code, 1.
minPartialFill ∷ Int
minPartialFill = 1

-- | The largest partial code, 15.
maxPartialFill ∷ Int
maxPartialFill = 15

-- | One corner of exact contents: unraised, or raised with one material and
-- its fill.
data Lane = Unraised | Raised !MaterialId !CornerFill
  deriving stock (Eq, Ord, Show)

-- | The contents of the four corners, north-west, north-east, south-east and
-- south-west. Private to the package: every value 'mkCornerCell' returns
-- raises at least one corner and is not one material full at every raised
-- corner.
--
-- HELD COMPACTLY, because an answer of the live service holds one for each exact
-- cell: the four materials, shared with the palette or source that names them,
-- and one word of four bytes, north-west in the lowest, each zero for an unraised
-- corner, 1 for a full one and one more than the code of a partial one. An
-- unraised corner's material is 'noMaterial', so equal contents have equal fields.
-- 'CornerContents' the pattern reads and makes them by 'Lane'.
data CornerContents = Held !MaterialId !MaterialId !MaterialId !MaterialId {-# UNPACK #-} !Word32
  deriving stock (Eq)

{-# COMPLETE CornerContents #-}

-- | The four lanes, north-west, north-east, south-east and south-west.
pattern CornerContents ∷ Lane → Lane → Lane → Lane → CornerContents
pattern CornerContents nw ne se sw ← (contentsLanes → (nw, ne, se, sw))
  where
    CornerContents nw ne se sw = Held (material nw) (material ne) (material se) (material sw) (fills nw ne se sw)
      where
        material = \case
          Unraised → noMaterial
          Raised m _ → m
        fills a b c d = code a .|. (code b `shiftL` 8) .|. (code c `shiftL` 16) .|. (code d `shiftL` 24)
        code = \case
          Unraised → 0
          Raised _ FullCorner → 1
          Raised _ (PartialCorner n) → fromIntegral n + 1

-- | What stands for the material of an unraised corner: no identifier 'mkMaterialId' accepts.
noMaterial ∷ MaterialId
noMaterial = MaterialId []

contentsLanes ∷ CornerContents → (Lane, Lane, Lane, Lane)
contentsLanes (Held nw ne se sw fills) = (lane 0 nw, lane 8 ne, lane 16 se, lane 24 sw)
  where
    lane at material = case (fills `shiftR` at) .&. 0xFF of
      0 → Unraised
      1 → Raised material FullCorner
      n → Raised material (PartialCorner (fromIntegral n - 1))

-- | By the lanes, corner by corner, an unraised corner first.
instance Ord CornerContents where
  compare a b = compare (contentsLanes a) (contentsLanes b)

instance Show CornerContents where
  showsPrec d (CornerContents nw ne se sw) =
    showParen (d > 10) $
      showString "CornerContents " . showsPrec 11 nw . showChar ' ' . showsPrec 11 ne . showChar ' ' . showsPrec 11 se . showChar ' ' . showsPrec 11 sw

-- | Why a set of corner assignments was refused.
data CornerError
  = -- | The corner was assigned more than once.
    DuplicateCorner !Corner
  | -- | The corner's partial code is outside 'minPartialFill' to 'maxPartialFill'.
    InvalidFill !Corner !Int
  | -- | The supplied mask, then the mask of the assigned corners.
    InconsistentMask !CornerMask !CornerMask
  deriving stock (Eq, Show)

-- | The cell of a set of corner assignments, each a corner, its material and
-- its fill. An unassigned corner is unraised. No assignments give 'Air'; one
-- material full at every assigned corner gives that material's 'CornerSolid',
-- whatever the mask, a single raised corner included; anything else is
-- 'CornerExact'. Refuses the first corner, in the order given, that is
-- assigned twice or has an invalid partial code.
mkCornerCell ∷ [(Corner, MaterialId, CornerFill)] → Either CornerError Cell
mkCornerCell assignments = do
  mapM_ check (zip [0 ∷ Int ..] assignments)
  pure (canonical (lanesBy (\corner → maybe Unraised (uncurry Raised) (lookup corner [(c, (m, f)) | (c, m, f) ← assignments]))))
  where
    check (i, (corner, _, fill))
      | corner `elem` [c | (c, _, _) ← take i assignments] = Left (DuplicateCorner corner)
      | PartialCorner code ← fill, code < minPartialFill || code > maxPartialFill = Left (InvalidFill corner code)
      | otherwise = Right ()

-- | 'mkCornerCell', also refusing a supplied mask that does not raise exactly
-- the assigned corners.
mkCornerCellWithMask ∷ CornerMask → [(Corner, MaterialId, CornerFill)] → Either CornerError Cell
mkCornerCellWithMask supplied assignments = do
  cell ← mkCornerCell assignments
  let assigned = maskOf [c | (c, _, _) ← assignments]
  if assigned == supplied then Right cell else Left (InconsistentMask supplied assigned)

-- | The four lanes of a lane for each corner.
lanesBy ∷ (Corner → Lane) → CornerContents
lanesBy lane = CornerContents (lane NorthWest) (lane NorthEast) (lane SouthEast) (lane SouthWest)

-- | The one form of four lanes: air when none is raised, the corner solid when
-- one material is full at every raised corner, and exact contents otherwise.
canonical ∷ CornerContents → Cell
canonical contents = case [(m, f) | (_, m, f) ← contentsCorners contents] of
  [] → Air
  raised@((material, _) : _)
    | all (== (material, FullCorner)) raised → CornerSolid material (contentsMask contents)
  _ → CornerExact contents

-- | The mask that raises exactly these distinct corners.
maskOf ∷ [Corner] → CornerMask
maskOf corners = CornerMask (fromIntegral (sum (map cornerWeight corners)))

-- | The material and fill of one corner of a cell, or 'Nothing' when the
-- corner is not raised. Every raised corner of a 'CornerSolid' is full.
cornerAt ∷ Cell → Corner → Maybe (MaterialId, CornerFill)
cornerAt cell corner = case cell of
  Air → Nothing
  CornerSolid material mask
    | cornerRaised mask corner → Just (material, FullCorner)
    | otherwise → Nothing
  CornerExact contents → case contentsLane contents corner of
    Raised material fill → Just (material, fill)
    Unraised → Nothing

-- | The raised corners of a cell in mask-bit order, as the assignments
-- 'mkCornerCell' takes back to the same cell.
cellCorners ∷ Cell → [(Corner, MaterialId, CornerFill)]
cellCorners cell = [(corner, m, f) | corner ← allCorners, Just (m, f) ← [cornerAt cell corner]]

-- | The raised corners of exact contents in mask-bit order.
contentsCorners ∷ CornerContents → [(Corner, MaterialId, CornerFill)]
contentsCorners = cellCorners . CornerExact

-- | The mask of the raised corners of exact contents. It is never zero for a
-- value 'mkCornerCell' returns.
contentsMask ∷ CornerContents → CornerMask
contentsMask contents = maskOf [c | (c, _, _) ← contentsCorners contents]

-- | What a cell reads as under a retained mask tag. Air stays air, since a tag
-- never creates material; a corner solid takes the mask with its own material.
-- Exact contents keep every material and fill at the corners the mask raises, in
-- their one form, and nothing is named for a corner they do not hold: it is what
-- a narrowing leaves of them. No source holds exact contents, so no retained tag
-- lies over them.
maskedCell ∷ CornerMask → Cell → Cell
maskedCell mask = \case
  Air → Air
  CornerSolid material _ → cornerCell material mask
  CornerExact contents →
    canonical (lanesBy (\corner → if cornerRaised mask corner then contentsLane contents corner else Unraised))

-- | Whether a cell holds exact corner contents.
exactCorners ∷ Cell → Bool
exactCorners = \case
  CornerExact _ → True
  _ → False

-- | The contents with each raised corner's material as the function gives it, or 'Nothing' where it gives none. The function
-- answers an equal identifier or none, so the contents keep their one form.
contentsNaming ∷ (MaterialId → Maybe MaterialId) → CornerContents → Maybe CornerContents
contentsNaming name (CornerContents nw ne se sw) = CornerContents <$> lane nw <*> lane ne <*> lane se <*> lane sw
  where
    lane = \case
      Unraised → Just Unraised
      Raised material fill → (`Raised` fill) <$> name material

contentsLane ∷ CornerContents → Corner → Lane
contentsLane (CornerContents nw ne se sw) corner = case corner of
  NorthWest → nw
  NorthEast → ne
  SouthEast → se
  SouthWest → sw

-- | A half-open Z interval @[lo, hi)@ of cell levels inside the supported
-- range. The lower endpoint is a supported level; the exclusive upper endpoint
-- may be one past the highest supported level, so the last supported cell is
-- reachable. The constructor is private.
data ZRange = ZRange !Int64 !Int64
  deriving stock (Eq, Ord, Show)

-- | Why a Z interval was refused.
data IntervalError
  = -- | A lower endpoint outside @[-2^62, 2^62 - 1]@.
    LowerOutOfRange !Integer
  | -- | An exclusive upper endpoint above @2^62@, one past the highest level.
    UpperOutOfRange !Integer
  | -- | The interval is empty or inverted: @lo >= hi@.
    EmptyInterval !Integer !Integer
  deriving stock (Eq, Show)

-- | The lowest supported level.
bottomLevel ∷ Int64
bottomLevel = negate (2 ^ (62 ∷ Int))

-- | One past the highest supported level: the largest exclusive endpoint.
topExclusive ∷ Int64
topExclusive = 2 ^ (62 ∷ Int)

-- | Check a half-open interval. The lower endpoint must be a supported level,
-- the exclusive end at most one past the highest, and the interval nonempty.
mkZRange ∷ Integer → Integer → Either IntervalError ZRange
mkZRange lo hi
  | lo < axisMinValue || lo > axisMaxValue = Left (LowerOutOfRange lo)
  | hi > axisMaxValue + 1 = Left (UpperOutOfRange hi)
  | hi <= lo = Left (EmptyInterval lo hi)
  | otherwise = Right (ZRange (fromInteger lo) (fromInteger hi))

-- | The inclusive lower endpoint.
zRangeLo ∷ ZRange → Integer
zRangeLo (ZRange lo _) = toInteger lo

-- | The exclusive upper endpoint, at most one past the highest level.
zRangeHi ∷ ZRange → Integer
zRangeHi (ZRange _ hi) = toInteger hi

-- | The number of levels, exactly.
zRangeLevels ∷ ZRange → Integer
zRangeLevels (ZRange lo hi) = toInteger hi - toInteger lo

-- | One horizontal column of cells.
data Column = Column
  { columnX ∷ !AxisCoord
  , columnY ∷ !AxisCoord
  }
  deriving stock (Eq, Ord, Show)

-- | Check two integer axis values.
mkColumn ∷ Integer → Integer → Either CoordinateError Column
mkColumn x y = Column <$> axisFromInteger x <*> axisFromInteger y
