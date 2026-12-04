-- | The range of every number the store reads back from a page: what its writer can produce. Every decoder checks its numbers here, so a
-- value no writer makes is refused where it is read, and no sum of those that pass can wrap a 64-bit number.
--
-- A number that is bounded by the store or the version it is read under, and not by a constant, is checked against that: a page number
-- against the page space, a version against the root set's, a revision in a name against the header's.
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
  | -- | The lowest level of a run, or a coordinate a boundary or a name gives.
    Level
  | -- | A level, or the end past the last.
    LevelEnd
  | -- | The version of a retirement entry or list.
    Version
  | -- | The pages a retirement entry lists.
    ListedPages
  | -- | The pages of a free extent.
    ExtentPages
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
  Version → (1, 2 ^ (64 ∷ Int) - 1)
  ListedPages → (1, toInteger maxListPages)
  ExtentPages → (1, 2 ^ (51 ∷ Int))
  DoneEdges → (0, toInteger edgeCount - 1)
  ClassMembers → (1, maxRecords)
  BoundaryCount → (1, maxRecords)
  BoundaryChange → (negate maxChange, maxChange)
  CountedLinks → (1, maxRecords)
  QueuePlace → (0, maxRecords)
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
  where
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

-- | No change held is larger: the changes held together take the room of their leaf ('changeRoom').
maxChange ∷ Integer
maxChange = 2 ^ (30 ∷ Int)

-- | The entries of the leaf a change counts for: one, and more as it grows, so that the leaf is full before a change outgrows its value.
changeRoom ∷ Integer → Int
changeRoom change = 1 + fromInteger (abs change `div` (maxChange `div` toInteger maxPendingEntries))
