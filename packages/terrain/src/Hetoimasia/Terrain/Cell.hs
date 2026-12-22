-- | Authored materials, cell values and Z intervals.
--
-- A cell holds 'Air', a 'CornerSolid' material with a corner mask
-- ('cornerCell' resolves mask zero to air), or 'CornerExact' contents.
-- 'cellShapeKey' gives the key a stored cell reads as. Empty space
-- is a value; it is never a material that needs an allocation, and it is not
-- the same as an unmaterialized cell (see "Hetoimasia.Terrain.Resident").
--
-- Contents and shape are separate. Each raised corner holds one material and
-- a 'CornerFill': full, or a partial code from 1 to 15 that the game
-- interprets. The raised corners alone decide the mask, and so the shape key,
-- the geometry, the openings and everything else derived from the shape: two
-- cells that raise the same corners have the same shape whatever they hold.
-- 'cornerAt' reads any corner of any cell. 'mkCornerCell' checks a set of
-- assignments and gives the one form of their cell: air for none, a
-- 'CornerSolid' for one material full at every raised corner, and otherwise
-- 'CornerExact', whose 'CornerContents' cannot be built any other way.
-- 'cellOccupant' says which of the two solid forms a cell holds and never picks
-- one material to stand for several.
--
-- The pure edits, the retained changes and the reads of "Hetoimasia.Terrain.Changes"
-- and "Hetoimasia.Terrain.Query", and discovery, take exact contents over a function
-- source. A recipe takes none: its edits, supplied runs and discovery records refuse
-- them. Resident detail ("Hetoimasia.Terrain.Resident") stores them whole over a function
-- source and refuses them over a recipe. The live service and Lua take them for a
-- function arena opened to accept them. Every other arena, sources, generation and the
-- 17-bit packed cell accept only air and 'CornerSolid', and refuse 'CornerExact'
-- explicitly rather than reducing it.
--
-- A 'MaterialId' is an authored identifier: nonempty validated text of at most
-- 'maxMaterialIdBytes' UTF-8 bytes with no control character and no surrogate
-- code point. 'mkMaterialId' is the only way to make one.
--
-- A 'ZRange' is a half-open interval @[lo, hi)@ of cell levels. The lower end is
-- a supported level (@-2^62 .. 2^62 - 1@); the exclusive upper end may be one
-- past the highest supported level, @2^62@, so the last supported cell is
-- reachable. An empty or inverted interval, a lower end outside the range and
-- an upper end beyond @2^62@ are each refused, never clamped.
--
-- State, ownership and lifetime: none. Every value is immutable and every
-- function pure.
module Hetoimasia.Terrain.Cell
  ( -- * Materials
    MaterialId
  , MaterialIdError (..)
  , maxMaterialIdBytes
  , maxAuthoredMaterials
  , mkMaterialId
  , materialIdString
  , materialIdBytes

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
  , CornerContents
  , CornerError (..)
  , mkCornerCell
  , mkCornerCellWithMask
  , cornerAt
  , cellCorners
  , contentsCorners
  , contentsMask

    -- * Z intervals
  , ZRange
  , IntervalError (..)
  , mkZRange
  , zRangeLo
  , zRangeHi
  , zRangeLevels

    -- * Columns
  , Column (..)
  , mkColumn
  ) where

import Hetoimasia.Terrain.Internal.Cell
