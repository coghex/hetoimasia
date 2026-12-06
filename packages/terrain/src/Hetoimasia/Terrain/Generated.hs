-- | The function source: untouched ground made by a pure function the caller supplies, read through the same interface as a recipe.
--
-- A caller makes a 'GeneratedSource' with 'mkGenerated' from its own material type, a lowest and a highest level, a sky-level
-- function and a chunk function. A chunk is the kernel's region: 16 × 16 columns and 32 levels. The chunk function gives one of
-- a chunk's columns as 'Stretch'es from the chunk's bottom up, each a thickness and either air or a material with a
-- 'GeneratedShape'; air above the last stretch is implied. The return form cannot express disorder, overlap or a negative
-- thickness, and it may put air anywhere: under an arch, in a buried pocket, around floating rock.
--
-- == What the compiler fixes
--
-- A stretch names its material by a value of the caller's own type @m@, and its shape by a value of 'GeneratedShape', which
-- holds exactly the 15 occupied shapes. A generator that names a constructor its material type lacks, or a shape 'GeneratedShape'
-- lacks, does not compile. 'mkGenerated' declares every value of @m@ ('Bounded', 'Enum') as a material, through the caller's one
-- total mapping to identifiers, so the declared list never depends on what a chunk happens to hold.
--
-- == What is refused or checked, and when
--
-- * 'mkGenerated' refuses, with a 'GeneratedError': more than 'Hetoimasia.Terrain.Cell.maxAuthoredMaterials' materials, an
--   invalid or duplicate identifier (the identifier rules of a recipe's materials), a lowest level above the highest, a
--   lowest level that is not a supported level, and a highest level beyond one past the highest supported level (the highest is an
--   exclusive endpoint). Making a source calls neither the sky-level function nor the chunk function.
--
-- * 'packChunk', the one step that calls the chunk function, checks each column as it reads it, with no separate pass, and
--   returns a 'ChunkFailure' naming the column when: its sky level is below the lowest level or above the highest; its stretches
--   pass the top of the chunk; it holds anything but the named material as a full block below the lowest level (the air above
--   its last stretch included) or a solid at or above the highest; or it holds a solid at or above its sky level. A chunk that
--   fails yields no cells; none of it reads as air.
--
-- * The kernel catches nothing. 'packChunk' forces the function's whole answer for the chunk, so an exception it throws surfaces
--   when the result of 'packChunk' is evaluated, and never later, out of a packed chunk. Turning it into a typed error belongs to
--   the service that calls the function.
--
-- == Reading
--
-- A read over a function source takes the packed chunks its caller holds: @'holding' source chunks@ is read by
-- 'Hetoimasia.Terrain.Query.cellAt', 'Hetoimasia.Terrain.Query.columnRuns', 'Hetoimasia.Terrain.Query.highestOccupied' and
-- 'Hetoimasia.Terrain.Resident.materialize', with the stored changes on top as over a recipe. Where a read needs a chunk the
-- caller does not hold, its answer is @'Left' ('ChunkNeeded' region)@; no read calls the chunk function. The stated levels
-- limit untouched ground only: a change above the highest level or the sky level, and a removal below the lowest level, read
-- back as changed. See "Hetoimasia.Terrain.Query" for what each read asks for.
--
-- State, ownership and lifetime: none. Every value is immutable and every function pure; the caller owns the 'Chunks' it holds,
-- and a chunk is meaningful only against the source that packed it. A read checks a held chunk against its source's declaration:
-- the declared materials, the named material and the stated levels. A chunk another source with a different declaration packed is not
-- read; the function itself is not compared, so two sources declared alike and generating different ground must not share chunks.
module Hetoimasia.Terrain.Generated
  ( -- * What a generator names
    GeneratedShape (..)
  , generatedShapeKey
  , Stretch (..)

    -- * Making a source
  , GeneratorSpec (..)
  , GeneratedError (..)
  , GeneratedSource
  , mkGenerated
  , generatedMaterials
  , generatedLowest
  , generatedHighest

    -- * Packing a chunk
  , PackedChunk
  , packedRegion
  , ChunkFailure (..)
  , packChunk

    -- * Reading from held chunks
  , Chunks
  , noChunks
  , holdChunk
  , heldRegions
  , HeldSource
  , holding
  , GroundFailure (..)
  ) where

import Hetoimasia.Terrain.Cell (MaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Internal.Generated

-- | The declared materials: every value of the caller's type, in the type's order, as the identifiers its mapping gives.
generatedMaterials ∷ GeneratedSource → [MaterialId]
generatedMaterials = generatedMaterialList

-- | The region a packed chunk is for.
packedRegion ∷ PackedChunk → RegionCoord
packedRegion = chunkRegion

-- | A function source together with the chunks its caller holds, to be read.
holding ∷ GeneratedSource → Chunks → HeldSource
holding = HeldSource
