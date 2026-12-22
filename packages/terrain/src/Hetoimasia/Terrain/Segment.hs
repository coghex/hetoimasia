-- | One known column segment: at most 32 consecutive levels of packed cells in
-- the smallest of three encodings.
--
-- A segment covers @[start, start + length)@ with @1 <= length <= 32@, entirely
-- inside one vertical region (a 32-level, 32-aligned stretch of Z). It stores
-- only those cells; what lies above or below is not in it. A packed cell is 17
-- bits (see "Hetoimasia.Terrain.Palette"): a 16-bit word and a family tag that
-- every occupied cell sets, so air is the only value without it. For
-- @N@ cells, @R@ runs of equal adjacent values (the tag is part of the value)
-- and @D@ the dense payload
-- ('segmentPayloadBytes' of the dense form: @2 * N@ bytes, and @ceil (N / 8)@
-- more for the tag bits when some cell is a corner), the value encoding is
-- chosen once, when the segment is built, by exactly this rule:
--
-- * @R = 1@: 'Uniform', one value for the whole interval (2 bytes, or 3 when it
--   is a corner);
-- * otherwise @4 * R < D@: 'Runs', one 32-bit word per run holding the run's
--   exclusive end offset (@1 .. 32@) from bit 17 up and its 17-bit value in the
--   low 17 bits, ascending and with adjacent equal values coalesced (@4 * R@
--   bytes);
-- * otherwise 'Dense', the 16-bit words of the @N@ cells and, only when some cell
--   is a corner, one tag bit per cell (@D@ bytes), so a tie goes to direct
--   indexing.
--
-- A level that holds exact corner contents ('Hetoimasia.Terrain.Cell.CornerExact') has no packed value. A segment with @k@ such
-- levels stores, beside one of the encodings above, a 32-bit map of those levels and eight bytes for each: @4 + 8 * k@ more
-- payload bytes ('exactDetailBytes'), so at most 'maxExactSegmentPayloadBytes'. Those bytes are the segment's own and go with
-- it; nothing is shared and no table outlives it. The encoded values then hold only the shape of such a level, and no read
-- answers with that: a packed read says that the level needs its detail ('PackedNeedsDetail', 'DetailNeeded'), and 'segmentCell',
-- 'segmentWholeCells' and 'segmentWholeSlice' decode whole cells with the palette the segment was built with. A segment with no
-- such level is ordinary, in the form, bytes and reads it has always had, whatever it was rebuilt from.
--
-- A segment holding no corner is charged and encoded exactly as it was when a
-- packed cell was 16 bits. The largest payload an ordinary segment can have is
-- 'maxSegmentPayloadBytes', that of a dense 32-cell segment with a corner.
--
-- Uniform and dense lookups index directly; a runs lookup is a binary search,
-- and a nonuniform 32-cell segment that selects runs has at most 16 of them.
-- The payload bytes ('segmentPayloadBytes') count the values only. The start,
-- length and encoding tag are metadata, accounted separately by
-- 'segmentMetadataBytes', and the Haskell heap costs of the representation are
-- neither of those: measure them, do not read them from here.
--
-- Updating a segment ('updateSegment') decodes at most 32 values into scratch,
-- applies the changes and builds a fresh segment, choosing its encoding once.
-- With exact corner contents it also decodes the lanes of at most 32 levels.
-- The result shares no mutable buffer with its predecessor, and the
-- predecessor stays valid and unchanged.
--
-- State, ownership and lifetime: none. Every segment is immutable and every
-- function pure.
module Hetoimasia.Terrain.Segment
  ( Segment
  , Encoding (..)
  , SegmentError (..)
  , maxSegmentLevels
  , maxSegmentPayloadBytes
  , exactDetailBytes
  , maxExactSegmentPayloadBytes
  , decodedCellBytes
  , buildSegment
  , updateSegment
  , segmentStart
  , segmentLength
  , segmentEnd
  , segmentEncoding
  , segmentPayloadBytes
  , segmentMetadataBytes
  , segmentRunCount
  , segmentExactLevels

    -- * Packed reads
  , PackedRead (..)
  , DetailNeeded (..)
  , segmentRunWords
  , segmentLookup
  , segmentCells
  , segmentSlice

    -- * Whole reads
  , segmentCell
  , segmentWholeCells
  , segmentWholeSlice
  ) where

import Hetoimasia.Terrain.Internal.Segment
