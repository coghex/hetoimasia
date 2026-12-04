-- | The range of every number the store reads back from a page: what its writer can produce. Every decoder refuses a number outside
-- its row, so a value no writer makes is refused where it is read, and no sum of those that pass can wrap a 64-bit number.
--
-- A number that the store or the version it is read under bounds more tightly is checked against that too: a page number against the page
-- space, a packed cell against the palette, a version against the root set's, a revision in a name against the header's.
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.Ranges
  ( Field (..)
  , fieldRange
  , within
  , maxPendingEntries
  , changeRoom
  ) where

import Hetoimasia.Terrain.Discovery (controlRecordBytes, edgeCount)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format

-- | A stored number with a constant range.
data Field
  = -- | The level of an internal page.
    InnerLevel
  | UsedBytes
  | EntryCount
  | KeyBytes
  | ValueBytes
  | -- | The lowest level of a run, or a coordinate of a column, a tile or a name.
    Level
  | -- | A level, or the end past the last.
    LevelEnd
  | -- | The version of a retirement entry or list.
    Version
  | -- | The pages a retirement entry lists.
    ListedPages
  | -- | Those of them that are given back: fewer than it lists.
    DonePages
  | -- | The pages of a free extent.
    ExtentPages
  | PageNumber
  | -- | The content revision in a name an edit or a closure gave: each advances it first.
    NameRevision
  | -- | Corners a run keeps.
    CornerMask
  | PackedCell
  | -- | A group of the areas' size classes, on one axis.
    AreaGroup
  | -- | A size class of an area, on one axis.
    AreaClass
  | -- | The block of cells an area's entry is in, and the cell in that block.
    CellBlock
  | BlockCell
  | -- | The edges of an obligation that are done.
    DoneEdges
  | -- | The members a root counts for its class.
    ClassMembers
  | -- | The records that name a boundary, or the areas of a group.
    BoundaryCount
  | -- | A change of such a count that is held.
    BoundaryChange
  | -- | The link records counted for a class.
    CountedLinks
  | -- | A place in a build's queue, or the end of the queue.
    QueuePlace
  | -- | The cells of a request.
    RequestCells
  | -- | The entry of the request a build is at.
    RequestEntry
  | -- | A cell and its six faces.
    CellOrFace
  | BoxFace
  | -- | A member of a component of the source.
    SourceMember
  | -- | The accounted bytes of a build's private records, its control record included.
    PrivateBytes
  | -- | The change in retained bytes a build's outputs make.
    GrownBytes
  | -- | The accounted bytes of a build's outputs.
    OutputBytes
  | Outputs
  | ChangedCells
  | GainedClasses
  | FinishedObligations
  | -- | A number any value of which its writer may produce: an obligation's number, an authority's numbers, a digest.
    AnyNumber
  deriving stock (Eq, Show, Enum, Bounded)

-- | The least and the greatest value a field's writer produces.
fieldRange ∷ Field → (Integer, Integer)
fieldRange = \case
  InnerLevel → (1, toInteger maxLevel)
  UsedBytes → (toInteger pageHeaderBytes, toInteger pageChecksumOffset)
  EntryCount → (1, 65535)
  KeyBytes → (toInteger minKeyBytes, toInteger maxKeyBytes)
  ValueBytes → (0, toInteger maxValueBytes)
  Level → (negate worldEnd, worldEnd - 1)
  LevelEnd → (negate worldEnd, worldEnd)
  Version → (1, greatest)
  ListedPages → (1, toInteger maxListPages)
  DonePages → (0, toInteger maxListPages - 1)
  ExtentPages → (1, pageSpace)
  PageNumber → (0, pageSpace - 1)
  NameRevision → (1, greatest)
  CornerMask → (1, 15)
  PackedCell → (0, 2 ^ (17 ∷ Int) - 1)
  AreaGroup → (0, 7)
  AreaClass → (0, 21)
  CellBlock → (negate (2 ^ (53 ∷ Int)), 2 ^ (53 ∷ Int) - 1)
  BlockCell → (0, 511)
  DoneEdges → (0, toInteger edgeCount - 1)
  ClassMembers → (1, maxRecords)
  BoundaryCount → (1, maxRecords)
  BoundaryChange → (negate maxChange, maxChange)
  CountedLinks → (1, maxRecords)
  QueuePlace → (0, maxRecords)
  RequestCells → (1, 2)
  RequestEntry → (0, 2)
  CellOrFace → (0, 6)
  BoxFace → (0, 5)
  SourceMember → (0, 2 ^ (32 ∷ Int))
  PrivateBytes → (toInteger controlRecordBytes, maxRetained)
  GrownBytes → (negate maxRetained, maxRetained)
  OutputBytes → (0, 2 * maxRetained)
  Outputs → (0, maxRecords)
  ChangedCells → (0, 2)
  GainedClasses → (0, maxRecords)
  FinishedObligations → (0, maxRecords)
  AnyNumber → (0, greatest)
  where
    greatest = 2 ^ (64 ∷ Int) - 1
    -- the pages of the greatest file offset there is
    pageSpace = 2 ^ (51 ∷ Int)
    worldEnd = 2 ^ (62 ∷ Int)
    -- the greatest retained limit there is; every record accounts for at least 88 bytes of it
    maxRetained = 2 ^ (40 ∷ Int)
    maxRecords = 2 ^ (34 ∷ Int)
{-# INLINE fieldRange #-}

-- | Whether a number is one its field's writer produces.
within ∷ Integral a ⇒ Field → a → Bool
within field n = lo <= toInteger n && toInteger n <= hi
  where
    (lo, hi) = fieldRange field
{-# INLINE within #-}

-- | The boundary changes one leaf holds: a length byte for the key and the value, the key's 9 bytes and a 4-byte change. They
-- live in one leaf, so that the edit that makes them writes one more page and no path.
maxPendingEntries ∷ Int
maxPendingEntries = pagePayloadBytes `div` minEntryBytes

-- | No change held is larger: alone, it takes the room of the whole leaf ('changeRoom').
maxChange ∷ Integer
maxChange = changeUnit * toInteger maxPendingEntries - 1

-- | The size of change that takes one more entry's room.
changeUnit ∷ Integer
changeUnit = 2 ^ (30 ∷ Int) `div` toInteger maxPendingEntries

-- | The entries of the leaf a change counts for: one, and more as it grows, so that the leaf is full before a change outgrows its value.
changeRoom ∷ Integer → Int
changeRoom change = 1 + fromInteger (abs change `div` changeUnit)
