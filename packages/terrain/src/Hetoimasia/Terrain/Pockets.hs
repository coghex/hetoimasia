-- | The pockets of covered air of one packed chunk of a function source ("Hetoimasia.Terrain.Generated"): which cells are open
-- sky, which covered cells touch their empty space as a pocket, and where each pocket reaches open sky and the chunk's six faces.
--
-- == Classes of cells
--
-- The stated levels and the sky-level function alone class every cell of a function source, with no chunk. A cell at or above its
-- column's sky level is __open sky__ (air); a cell below the lowest level is what the source states there, the __named full
-- block__ or air of the __space below__ ('InSpaceBelow'); every other cell is __covered__, and the chunk function decides what
-- it holds. The bounds apply first: a cell at or above the highest level is open sky, and a column whose sky level is outside
-- the stated levels is covered between them, for this analysis alone.
--
-- == Pockets
--
-- A covered cell's empty space is what "Hetoimasia.Terrain.Opening" gives its content: all of an air cell, the part above the
-- surface of a slope cell, none of a full block. A slope cell's empty space is covered air exactly as an air cell's is. Two
-- covered cells' empty spaces are in the same __pocket__ exactly when a chain of face-neighbouring covered cells of the chunk joins
-- them, each consecutive pair's portals overlapping over positive area as that module defines; contact along an edge or at a
-- point never connects, and nothing is decided here for a shape. Spaces that connect only through open sky, only through
-- another chunk, or only through the space below the lowest level, are separate pockets.
--
-- == What the answer gives
--
-- 'chunkPockets' answers for a source and one of its packed chunks: each pocket's cells as runs of levels by column ('pocketRuns',
-- a pocket's consecutive levels in one column being one run however many), the class of every cell ('cellClass'), and for
-- each pocket its identity, whether it touches open sky and its openings on the chunk's faces. Positions are offsets within the
-- chunk: local x and y 0 to 15 as in 'Hetoimasia.Terrain.Generated.Stretch', and levels 0 to 31.
--
-- == Identity
--
-- A pocket's 'PocketId' is its chunk's region and its first cell in ascending order of level, then y, then x. It depends on the
-- source's untouched ground for that chunk alone, so it is the same each time the chunk is packed, whatever else is held,
-- loaded or changed. It is a fixed-size value with equality and an order.
--
-- == Sky contact
--
-- A pocket touches open sky when one of its cells has a portal of positive area on a face whose neighbouring cell is open sky:
-- the cell above, or a cell beside it in a column whose sky level is lower, inside the chunk or across one of its faces. The
-- sky-level function answers for a column across a face, so no neighbouring chunk is needed. A cell at the top of the chunk
-- has open sky above it when its column's sky level is at or below the chunk's top, including at the supported ceiling.
--
-- == Face openings
--
-- A pocket has an opening on a face of the chunk wherever one of its cells has a portal of positive area on that face and the
-- cell across it is covered. For each of the six faces the answer gives the positions as runs ('FaceRun'), each with what the
-- pocket's cell holds there ('FaceContent': air, or which slope). A caller holding the answers of two neighbouring chunks can then
-- decide with the rule of "Hetoimasia.Terrain.Opening", exactly and without either chunk's cells, which of their pockets
-- connect across the shared face. Across a face:
--
-- * an open-sky cell gives sky contact and no opening;
-- * the named full block below the lowest level, and a column outside the supported columns, give neither;
-- * the space below gives an opening on the bottom, at the lowest level, also where that level lies inside the chunk;
-- * a column whose sky level is outside the stated levels counts as covered between the stated levels, so it gives an opening and
--   never sky contact. Its own chunk never packs.
--
-- == Untouched ground, and its cost
--
-- The answer is a pure function of the source and one packed chunk. Stored changes play no part. It calls the sky-level function
-- for the chunk's 256 columns and the 64 columns that border it, never the chunk function, and needs no other chunk. It is total:
-- every packed chunk has an answer, provided the sky-level function returns an integer for each column it is asked about; the
-- kernel catches nothing, and a function that throws surfaces its exception where the answer is forced.
--
-- The analysis works run by run: the covered cells of one run of one column, which hold empty space, are one piece when their
-- kind joins itself upward (air, and every slope whose top and bottom openings overlap), so a run of air is never walked level
-- by level; a run of a slope that does not join itself upward is one piece per level, because its cells are not joined to each
-- other. Its work and the size of its answer are bounded by the chunk's size alone: at most one piece per covered cell, one run
-- of a pocket per piece, and one opening run per piece and face.
--
-- State, ownership and lifetime: none. Every value is immutable and every function pure.
module Hetoimasia.Terrain.Pockets
  ( -- * The answer for one chunk
    ChunkPockets
  , chunkPockets
  , pocketsRegion
  , pocketList
  , CellClass (..)
  , cellClass

    -- * A pocket
  , Pocket (..)
  , PocketId (..)
  , PocketRun (..)
  , FaceRun (..)
  , FaceContent (..)
  ) where

import Hetoimasia.Terrain.Internal.Pockets
