-- | The function source: untouched ground made by a pure function the caller supplies, read through the same interface as a recipe.
--
-- A caller makes a 'GeneratedSource' with 'withGenerated' from its own material type, a lowest and a highest level, a sky-level
-- function and a chunk function. A chunk is the kernel's region: 16 × 16 columns and 32 levels. The chunk function gives one of
-- a chunk's columns as 'Stretch'es from the chunk's bottom up, each a thickness and either air or a material with a
-- 'GeneratedShape'; air above the last stretch is implied. The return form cannot express disorder, overlap or a negative
-- thickness, and it may put air anywhere: under an arch, in a buried pocket, around floating rock.
--
-- == What the compiler fixes
--
-- 'withGenerated' hands the continuation a source under a brand @s@ it cannot name, so a chunk packed by one source cannot be
-- given to another's reads.
--
-- A stretch names its material by a value of the caller's own type @m@, and its shape by a value of 'GeneratedShape', which
-- holds exactly the 15 occupied shapes. A generator that names a constructor its material type lacks, or a shape 'GeneratedShape'
-- lacks, does not compile. 'withGenerated' declares every value of @m@ ('Bounded', 'Enum') as a material, through the caller's one
-- total mapping to identifiers, so the declared list never depends on what a chunk happens to hold.
--
-- == What is refused or checked, and when
--
-- * 'withGenerated' refuses, with a 'GeneratedError': more than 'Hetoimasia.Terrain.Cell.maxAuthoredMaterials' materials, an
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
-- * The kernel catches nothing. 'packChunk' forces every value of the function's answer it visits, each material to normal form
--   ('NFData'), so an exception among them surfaces when the result of 'packChunk' is evaluated, and never later, out of a
--   packed chunk. It visits the columns in order up to the first that fails, and a column's stretches up to the first that
--   fails; what follows a failure is never evaluated. Turning an exception into a typed error belongs to the service that calls
--   the function.
--
-- == Size
--
-- A packed chunk is unboxed bytes: no heap object for a run or a cell, and nothing of the function. 'packedChunkBytes' is what it
-- is accounted at, read from its length alone, and no chunk 'packChunk' accepts is charged more than 'maxPackedChunkBytes'.
-- The source's declared materials, which every chunk's reads share, are not part of a chunk's charge.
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
-- == A service's reads
--
-- A service that answers reads for callers and holds their chunks reads with what it was told rather than calling the functions
-- again: 'readsSky' says whether a read of a column's levels can depend on the column's sky level, 'askedChunks' which chunks
-- the read asks for given that level, and 'withSkyLevel' reads a held source with the level supplied, never calling the sky-level
-- function; 'chunkGround' reads every column from its held chunk and the stated levels alone, with no sky level of the caller's.
-- 'materializeReusing' materializes over such a source and keeps the detail already resident as it is, reading the
-- source only for the levels no segment holds, so a load needs no chunk its own levels do not; 'materializeReusingOrdinary' is
-- the same for a service whose reservations cover ordinary cells only, and refuses exact corner contents. 'dropChunk' stops holding one
-- chunk. None of them changes an answer the reads above give.
--
-- == Ground held outside the source's continuation
--
-- 'HeldGround' is a source with the chunks its caller holds and no type parameter, for a value that cannot name the source's brand.
-- 'heldGround' makes one; it is read as any ground is, and each read answers what it answers over 'chunkGround' of the same source
-- and chunks. 'statedSky' reads it with a sky level the caller states, as 'withSkyLevel' does, and 'heldGroundLevels' gives its
-- stated levels. No read through it calls the sky-level function or the chunk function. It keeps its source and its chunks alive
-- for as long as it is held.
--
-- State, ownership and lifetime: none. Every value is immutable and every function pure; the caller owns the 'Chunks' it holds,
-- and a chunk is held only by the source that packed it: every source, packed chunk, set of held chunks and held source carries
-- the type parameter @s@ that 'withGenerated' makes fresh for each source, so a chunk of one source does not type-check against
-- another. A source lives as long as something holds it: a caller that keeps one past the continuation hides its brand in an
-- existential, and the chunks it keeps with it carry the same brand.
module Hetoimasia.Terrain.Generated
  ( -- * What a generator names
    GeneratedShape (..)
  , generatedShapeKey
  , Stretch (..)

    -- * Making a source
  , GeneratorSpec (..)
  , GeneratedError (..)
  , GeneratedSource
  , withGenerated
  , generatedMaterials
  , generatedLowest
  , generatedHighest

    -- * Packing a chunk
  , PackedChunk
  , packedRegion
  , packedChunkBytes
  , maxPackedChunkBytes
  , ChunkFailure (..)
  , packChunk

    -- * Reading from held chunks
  , Chunks
  , noChunks
  , holdChunk
  , dropChunk
  , heldChunk
  , heldRegions
  , HeldSource
  , holding
  , GroundFailure (..)

    -- * Ground with no type parameter
  , HeldGround
  , heldGround
  , statedSky
  , heldGroundLevels

    -- * A service's reads
  , readsSky
  , askedChunks
  , withSkyLevel
  , chunkGround
  , materializeReusing
  , materializeReusingOrdinary
  ) where

import Hetoimasia.Terrain.Cell (MaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Internal.Generated
import Hetoimasia.Terrain.Resident (materializeReusing, materializeReusingOrdinary)

-- | The declared materials: every value of the caller's type, in the type's order, as the identifiers its mapping gives.
generatedMaterials ∷ GeneratedSource s → [MaterialId]
generatedMaterials = generatedMaterialList

-- | The region a packed chunk is for.
packedRegion ∷ PackedChunk s → RegionCoord
packedRegion = chunkRegion

-- | A function source together with the chunks its caller holds, to be read.
holding ∷ GeneratedSource s → Chunks s → HeldSource s
holding = HeldSource
