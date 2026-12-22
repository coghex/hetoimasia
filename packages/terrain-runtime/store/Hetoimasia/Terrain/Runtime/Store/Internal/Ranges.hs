-- | The range of every number the store reads back from a page: what its writer can produce. Every decoder refuses a number outside
-- its row, so a value no writer makes is refused where it is read, and no sum of those that pass can wrap a 64-bit number.
--
-- A number is read here and nowhere else, by naming its row ('storedAt', 'readAt'), and a byte that is a tag can only be compared
-- ('tagAt'): a number without a row does not compile.
--
-- A row's comment names where a number is checked again: against the store's size, its palette, or the other end of the same entry.
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.Ranges
  ( Field (..)
  , fieldRange
  , within

    -- * Numbers as bytes
  , Encoding (..)
  , encodedBytes
  , written
  , readAt
  , storedAt
  , pageAt
  , heldAt
  , Tag
  , tagOf
  , tagAt
  , be64
  , le16
  , le32
  , le64
  , biased
  , maxPendingEntries
  , changeRoom
  ) where

import Data.Bits (shiftL, shiftR, xor, (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int32, Int64)
import Data.Word (Word16, Word32, Word64, Word8)
import Hetoimasia.Terrain.Changes (maxReplacedCells)
import Hetoimasia.Terrain.Discovery (controlRecordBytes, edgeCount, placeWritesOf)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format

-- | A stored number with a constant range.
data Field
  = -- | The page's format, its kind and its tree.
    FormatVersion
  | PageKind
  | TreeCode
  | -- | The level of a leaf or a list, and of an internal page.
    LeafLevel
  | InnerLevel
  | UsedBytes
  | EntryCount
  | KeyBytes
  | ValueBytes
  | -- | The lowest level of a run, or a coordinate of a column, a tile or a name.
    Level
  | -- | A level, or the end past the last. A run ends above its start ('decodeValue', and 'decodeWork' for the run a build is at), an area above its
    -- lower end on each axis ('areaEnds').
    LevelEnd
  | -- | The version of a retirement entry or list: not after the committed one ('planReclaimPinned').
    Version
  | -- | The pages a retirement entry lists.
    ListedPages
  | -- | Those of them that are given back: fewer than it lists ('decodeRetire').
    DonePages
  | -- | The pages of a free extent, which ends within the store's pages ('decodeFree').
    ExtentPages
  | -- | Less than the store's pages ('pageAt').
    PageNumber
  | -- | The content revision in a name an edit or a closure gave: each advances it first. It is not past the header's ('recordAllowed').
    NameRevision
  | -- | Corners a run keeps.
    CornerMask
  | -- | Of a material the palette assigns ('unpackCell', where a run or a request is decoded).
    PackedCell
  | -- | The four corners of exact contents, 16 bits each, north-west the least significant. The least raises that corner alone, partial
    -- (0x1), of the palette's first material (0x001). 'decodeValue' checks each corner.
    CornerLanes
  | -- | A group of the areas' size classes, on one axis.
    AreaGroup
  | -- | A size class of an area, on one axis.
    AreaClass
  | -- | The block of cells an area's entry is in.
    CellBlock
  | -- | The cell in that block. It and the block are those of the area ('decodeAreaCell', 'validateSeparator').
    BlockCell
  | -- | The edges of an obligation that are done.
    DoneEdges
  | -- | The members a root counts for its class.
    ClassMembers
  | -- | The records that name a boundary, or the areas of a group.
    BoundaryCount
  | -- | A change of such a count that is held.
    BoundaryChange
  | -- | The x or y of a region a mark names: each of its 16 columns a supported one ('decodeMarkKey').
    RegionColumn
  | -- | The z of a region a mark names: each of its 32 levels a supported one.
    RegionLevel
  | -- | The link records counted for a class.
    CountedLinks
  | -- | A value of a build's control record.
    ProgressChunk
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
  | -- | Three-cell work over function ground: a value of its control record, the cells of its request, those it changes, its outputs, and the one
    -- it is at, which is one of them ('decodeFunctionControl').
    FunctionFragment
  | FunctionCells
  | FunctionChanged
  | FunctionOutputs
  | FunctionPlace
  | -- | A number any value of which its writer may produce: an obligation's number, an authority's numbers, a digest.
    AnyNumber
  | -- | One that must equal what the store expects: the arena, the source, the page's own number, its checksum and the zero bytes of its header
    -- ('decodePage'), and the checksum a parent keeps of it (when a window takes it).
    Expected
  deriving stock (Eq, Show, Enum, Bounded)

-- | The least and the greatest value a field's writer produces.
fieldRange ∷ Field → (Integer, Integer)
fieldRange = \case
  FormatVersion → (toInteger formatVersion, toInteger formatVersion)
  PageKind → (1, 3)
  TreeCode → (0, toInteger (fromEnum (maxBound ∷ TreeId)))
  LeafLevel → (0, 0)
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
  CornerLanes → (0x1001, greatest)
  AreaGroup → (0, 7)
  AreaClass → (0, 21)
  CellBlock → (negate (2 ^ (53 ∷ Int)), 2 ^ (53 ∷ Int) - 1)
  BlockCell → (0, 511)
  DoneEdges → (0, toInteger edgeCount - 1)
  ClassMembers → (1, maxRecords)
  BoundaryCount → (1, maxRecords)
  BoundaryChange → (negate maxChange, maxChange)
  RegionColumn → (negate (worldEnd `div` 16), worldEnd `div` 16 - 1)
  RegionLevel → (negate (worldEnd `div` 32), worldEnd `div` 32 - 1)
  CountedLinks → (1, maxRecords)
  ProgressChunk → (0, 4)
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
  FunctionFragment → (0, 2)
  FunctionCells → (functionCells, functionCells)
  FunctionChanged → (1, functionCells)
  FunctionOutputs → (1, functionWrites)
  FunctionPlace → (0, functionWrites - 1)
  AnyNumber → (0, greatest)
  Expected → (0, greatest)
  where
    greatest = 2 ^ (64 ∷ Int) - 1
    -- the pages of the greatest file offset there is
    pageSpace = 2 ^ (51 ∷ Int)
    worldEnd = 2 ^ (62 ∷ Int)
    -- the greatest retained limit there is; every record accounts for at least 88 bytes of it
    maxRetained = 2 ^ (40 ∷ Int)
    maxRecords = 2 ^ (34 ∷ Int)
    functionCells = toInteger maxReplacedCells
    -- the records a replacement writes, and the mark of each cell's region
    functionWrites = toInteger (placeWritesOf maxReplacedCells + maxReplacedCells)
{-# INLINE fieldRange #-}

-- | Whether a number is one its field's writer produces.
within ∷ Integral a ⇒ Field → a → Bool
within field n = lo <= toInteger n && toInteger n <= hi
  where
    (lo, hi) = fieldRange field
{-# INLINE within #-}

-- | How a number is written in a page.
data Encoding n where
  Byte ∷ Encoding Word8
  Le16 ∷ Encoding Word16
  Le32 ∷ Encoding Word32
  Le64 ∷ Encoding Word64
  Be64 ∷ Encoding Word64
  -- | Three bytes, most significant first.
  Be24 ∷ Encoding Word32
  -- | Four bytes, least significant first, of a signed number.
  SignedLe32 ∷ Encoding Int32
  -- | Eight bytes that order as the number does.
  Biased ∷ Encoding Int64

encodedBytes ∷ Encoding n → Int
encodedBytes = \case
  Byte → 1
  Le16 → 2
  Be24 → 3
  Le32 → 4
  SignedLe32 → 4
  Le64 → 8
  Be64 → 8
  Biased → 8

written ∷ Encoding n → n → ByteString
written = \case
  Byte → BS.singleton
  Le16 → le16
  Le32 → le32
  Le64 → le64
  Be64 → be64
  Be24 → \w → BS.pack [fromIntegral (w `shiftR` s) | s ← [16, 8, 0]]
  SignedLe32 → le32 . fromIntegral
  Biased → biased

-- | The number at an offset of bytes long enough to hold it, and whether its field's row allows it: 'Left' is the number outside.
readAt ∷ Integral n ⇒ Field → Encoding n → ByteString → Int → Either n n
readAt field encoding bs off = if within field n then Right n else Left n
  where
    n = rawAt encoding bs off
{-# INLINE readAt #-}

-- | The number its row allows.
storedAt ∷ Integral n ⇒ Field → Encoding n → ByteString → Int → Maybe n
storedAt field encoding bs off = either (const Nothing) Just (readAt field encoding bs off)
{-# INLINE storedAt #-}

-- | A page number below the number of pages in the page space.
pageAt ∷ Word64 → Encoding Word64 → ByteString → Int → Either Word64 Word64
pageAt total encoding bs off = readAt PageNumber encoding bs off >>= \n → if n < total then Right n else Left n

-- | A number of bytes a decode accepted, which checked its row, or of bytes no page holds; or one its reader compares ('Expected').
heldAt ∷ Field → Encoding n → ByteString → Int → n
heldAt _ = rawAt
{-# INLINE heldAt #-}

rawAt ∷ Encoding n → ByteString → Int → n
rawAt encoding bs off = case encoding of
  Byte → BS.index bs off
  Le16 → fromIntegral (at 0 .|. at 1 `shiftL` 8)
  Le32 → fromIntegral (little32 bs off)
  SignedLe32 → fromIntegral (fromIntegral (little32 bs off) ∷ Word32)
  Le64 → little32 bs off .|. little32 bs (off + 4) `shiftL` 32
  Be24 → fromIntegral (at 0 `shiftL` 16 .|. at 1 `shiftL` 8 .|. at 2)
  Be64 → big64 bs off
  Biased → fromIntegral (big64 bs off `xor` 0x8000000000000000)
  where
    at i = fromIntegral (BS.index bs (off + i)) ∷ Word64
{-# INLINE rawAt #-}

little32, big32, big64 ∷ ByteString → Int → Word64
little32 bs off = at 0 .|. at 1 `shiftL` 8 .|. at 2 `shiftL` 16 .|. at 3 `shiftL` 24
  where
    at i = fromIntegral (BS.index bs (off + i))
big32 bs off = at 0 `shiftL` 24 .|. at 1 `shiftL` 16 .|. at 2 `shiftL` 8 .|. at 3
  where
    at i = fromIntegral (BS.index bs (off + i))
big64 bs off = big32 bs off `shiftL` 32 .|. big32 bs (off + 4)

-- | A byte that tells what a value is. It can be compared, and is never a number.
newtype Tag = Tag Word8
  deriving newtype (Eq, Num, Show)

tagOf ∷ Word8 → Tag
tagOf = Tag

tagAt ∷ ByteString → Int → Tag
tagAt bs off = Tag (BS.index bs off)

-- | A big-endian unsigned 64-bit number.
be64 ∷ Word64 → ByteString
be64 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [56, 48 .. 0]]

le16 ∷ Word16 → ByteString
le16 w = BS.pack [fromIntegral w, fromIntegral (w `shiftR` 8)]

le32 ∷ Word32 → ByteString
le32 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [0, 8, 16, 24]]

le64 ∷ Word64 → ByteString
le64 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [0, 8 .. 56]]

-- | A signed 64-bit number with its sign bit flipped, so that its bytes order as the number does.
biased ∷ Int64 → ByteString
biased x = be64 (fromIntegral x `xor` 0x8000000000000000)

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
