-- | The byte form of every record the store keeps: #661's logical records, the
-- free extents of the allocator and the retirement entries.
--
-- Keys are encoded so that the lexicographic order of the bytes is exactly the
-- order of the logical key, which lets one generic tree index every category:
-- a signed 64-bit number is written big-endian with its sign bit flipped, an
-- unsigned one big-endian, and a constructor or an optional field is a leading tag
-- byte that sorts as the constructor or @Nothing < Just@ does.
--
-- @
-- TreeRuns    key  x(8) y(8) lo(8)                       24   -- Column x y, lower end
--             val  hi(8) 0                                9    -- RecRun: an air run
--                  hi(8) 1 mask(1)                       10   -- RecMaskRun: each level limited to a corner mask 1 .. 15
--                  hi(8) tag payload node?             9..64  -- RecRunWith: any other run, below
-- TreeLinks   key  0 tile(24) 3 * (present(1) coord(8))  52   -- SrcNode
--                  1 x(8) y(8) lo(8) zeros(27)            52   -- RunNode
--                  2 x(8) y(8) lo(8) zeros(27)            52   -- CellNode
--                  3 revision(8) tile(24) zeros(19)       52   -- BornNode; every link key is 52 bytes, so one length for the tree
--             val  0 size(8) known(1)                    10   -- RecRoot
--                  1 node-key                            53   -- RecChild
-- TreeTodo    key  sequence(8)                            8
--             val  tile(24) done(1)                      25   -- done in 1 .. 6
-- TreeFree    key  start page(8)                          8
--             val  length(8)                              8   -- at least 1
-- TreeRetire  key  0x00 version(8)                         9   -- an entry: the version that replaced the pages
--                  0xFF page(8)                            9   -- a retired-page index record (the value is its entry's version)
--             val  list page(8) count(2) done(2)         12   -- 1 <= count <= 505, done < count
-- @
--
-- A run value is its upper end, a tag that names what the run does to its levels, the tag's payload and, when the run names
-- the void its levels keep, that void's node key (the length that is left says whether there is one):
--
-- @
-- tag 0  air                          no payload
-- tag 1  a corner mask                mask(1), 1 .. 15
-- tag 2  one exact solid cell         packed cell(3): the arena palette's index and the side or corner value of the cell
-- tag 3  the source's own cell        no payload; the run only names the void
-- @
--
-- The widest value is 8 + 1 + 3 + 52 = 64 bytes, an exact cell that names a source component: 'maxValueBytes' exactly, so a
-- run value has no spare byte. A tag 0 or 1 value that names no node is the 'RecRun' or 'RecMaskRun' the first two lines
-- describe, so equal runs have one form.
--
-- A value that decodes is also checked: a tile and a column are in the supported
-- range, an interval has @lo < hi@ inside the level limits, a run's tag is one of the four, a mask is in @1 .. 15@ (a zero or
-- larger mask is malformed), a packed cell is canonical, is a solid and names an index the arena's palette assigns, a node key
-- decodes, a class size is at least 1, a flag is 0 or 1, an absent optional coordinate is written as zero
-- bytes, and no byte is left over. Everything is bounded by the format's
-- 'maxKeyBytes' and 'maxValueBytes'.
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.Records
  ( treeOfKey
  , encodeKey
  , encodeValue
  , storableRecord
  , decodeKey
  , decodeValue
  , validateEntry
  , encodeFree
  , decodeFree
  , encodeRetire
  , decodeRetire
  , Retire (..)
  , retiredKey
  , versionKey
  , isRetireEntryKey
  , decodeRetiredPage
  , be64
  , getBe64
  , le16
  , le32
  , le64
  , getLe16
  , getLe32
  , getLe64
  , levelMin
  , levelMaxExclusive
  ) where

import Data.Bits (shiftL, shiftR, xor, (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.Word (Word16, Word32, Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), mkColumn)
import Hetoimasia.Terrain.Connectivity (Axis (..), keyOrigin, keyParameters, mkComponentKey)
import Hetoimasia.Terrain.Coordinate (AxisCoord, TileCoord (..), axisFromInteger, axisValue, tileCoord)
import Hetoimasia.Terrain.Discovery (Node (..), Record (..), RecordKey (..), Root (..), RunBody (..), RunValue (..), Todo (..), edgeCount, runRecord, validRun)
import Hetoimasia.Terrain.Palette (Palette, mkPackedBits, packCell, packedBits, unpackCell)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Shape (cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format

-- | The lowest supported level, @-2^62@.
levelMin ∷ Integer
levelMin = negate (2 ^ (62 ∷ Int))

-- | One past the highest supported level, @2^62@.
levelMaxExclusive ∷ Integer
levelMaxExclusive = 2 ^ (62 ∷ Int)

-- ---------------------------------------------------------------------------
-- Byte helpers

-- | A big-endian unsigned 64-bit number.
be64 ∷ Word64 → ByteString
be64 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [56, 48 .. 0]]

getBe64 ∷ ByteString → Int → Word64
getBe64 bs off = foldl (\acc i → (acc `shiftL` 8) .|. fromIntegral (BS.index bs (off + i))) 0 [0 .. 7]

le16 ∷ Word16 → ByteString
le16 w = BS.pack [fromIntegral w, fromIntegral (w `shiftR` 8)]

le32 ∷ Word32 → ByteString
le32 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [0, 8, 16, 24]]

le64 ∷ Word64 → ByteString
le64 w = BS.pack [fromIntegral (w `shiftR` s) | s ← [0, 8 .. 56]]

getLe16 ∷ ByteString → Int → Word16
getLe16 bs off = fromIntegral (BS.index bs off) .|. (fromIntegral (BS.index bs (off + 1)) `shiftL` 8)

getLe32 ∷ ByteString → Int → Word32
getLe32 bs off = foldr (\i acc → (acc `shiftL` 8) .|. fromIntegral (BS.index bs (off + i))) 0 [0 .. 3]

getLe64 ∷ ByteString → Int → Word64
getLe64 bs off = foldr (\i acc → (acc `shiftL` 8) .|. fromIntegral (BS.index bs (off + i))) 0 [0 .. 7]

-- | A signed number as order-preserving big-endian bytes.
biased ∷ Int64 → ByteString
biased x = be64 (fromIntegral x `xor` 0x8000000000000000)

getBiased ∷ ByteString → Int → Int64
getBiased bs off = fromIntegral (getBe64 bs off `xor` 0x8000000000000000)

-- ---------------------------------------------------------------------------
-- Logical keys

-- | The tree a logical key belongs to.
treeOfKey ∷ RecordKey → TreeId
treeOfKey (KeyRun _ _) = TreeRuns
treeOfKey (KeyLink _) = TreeLinks
treeOfKey (KeyTodo _) = TreeTodo
-- no tree holds an area: its key bytes are not a key of this one, so a write of it is refused
treeOfKey (KeyArea _) = TreeTodo

tileBytes ∷ TileCoord → ByteString
tileBytes (TileCoord x y z) = BS.concat [biased (axisValue x), biased (axisValue y), biased (axisValue z)]

getTile ∷ ByteString → Int → Maybe TileCoord
getTile bs off =
  either (const Nothing) Just $
    tileCoord (toInteger (getBiased bs off)) (toInteger (getBiased bs (off + 8))) (toInteger (getBiased bs (off + 16)))

columnBytes ∷ Column → ByteString
columnBytes (Column x y) = BS.append (biased (axisValue x)) (biased (axisValue y))

getColumn ∷ ByteString → Int → Maybe Column
getColumn bs off = either (const Nothing) Just (mkColumn (toInteger (getBiased bs off)) (toInteger (getBiased bs (off + 8))))

optionalBytes ∷ Maybe AxisCoord → ByteString
optionalBytes Nothing = BS.replicate 9 0
optionalBytes (Just c) = BS.cons 1 (biased (axisValue c))

nodeBytes ∷ Node → ByteString
nodeBytes (SrcNode key) =
  BS.concat
    [ BS.singleton 0
    , tileBytes (keyOrigin key)
    , BS.concat [optionalBytes (lookup axis params) | axis ← [AxisX, AxisY, AxisZ]]
    ]
  where
    params = keyParameters key
nodeBytes (RunNode col lo) = BS.concat [BS.singleton 1, columnBytes col, biased lo, BS.replicate 27 0]
nodeBytes (CellNode col lo) = BS.concat [BS.singleton 2, columnBytes col, biased lo, BS.replicate 27 0]
nodeBytes (BornNode (Revision born) tile) = BS.concat [BS.singleton 3, be64 born, tileBytes tile, BS.replicate 19 0]
-- no page holds a name a closure gave: no reader accepts this byte, so a write of one is refused
nodeBytes RebuiltNode {} = BS.singleton unsupportedTag

getNode ∷ ByteString → Maybe Node
getNode bs = case BS.uncons bs of
  Just (0, _) | BS.length bs == 52 → do
    origin ← getTile bs 1
    ps ← sequence [optionalAt (25 + 9 * i) axis | (i, axis) ← zip [0 ..] [AxisX, AxisY, AxisZ]]
    SrcNode <$> mkComponentKey origin [p | Just p ← ps]
  Just (tag, _) | (tag == 1 || tag == 2) && BS.length bs == 52 && BS.all (== 0) (BS.drop 25 bs) → do
    col ← getColumn bs 1
    let lo = getBiased bs 17
    -- a run's or a cell's level lies in the supported coordinate range, like a run's own
    if toInteger lo >= levelMin && toInteger lo < levelMaxExclusive then Just ((if tag == 1 then RunNode else CellNode) col lo) else Nothing
  Just (3, _) | BS.length bs == 52, BS.all (== 0) (BS.drop 33 bs) → BornNode (Revision (getBe64 bs 1)) <$> getTile bs 9
  _ → Nothing
  where
    optionalAt off axis = case BS.index bs off of
      0 | BS.all (== 0) (BS.take 8 (BS.drop (off + 1) bs)) → Just Nothing
      1 → case axisFromInteger (toInteger (getBiased bs (off + 1))) of
        Right c → Just (Just (axis, c))
        Left _ → Nothing
      _ → Nothing

-- | The ordered key bytes of a logical key.
encodeKey ∷ RecordKey → ByteString
encodeKey (KeyRun col lo) = BS.append (columnBytes col) (biased lo)
encodeKey (KeyLink node) = nodeBytes node
encodeKey (KeyTodo n) = be64 n
encodeKey (KeyArea tile) = tileBytes tile

-- | The logical key a tree's key bytes name, if they are well formed.
decodeKey ∷ TreeId → ByteString → Maybe RecordKey
decodeKey TreeRuns bs
  | BS.length bs == 24 = do
      col ← getColumn bs 0
      let lo = getBiased bs 16
      if toInteger lo >= levelMin && toInteger lo < levelMaxExclusive then Just (KeyRun col lo) else Nothing
decodeKey TreeLinks bs = KeyLink <$> getNode bs
decodeKey TreeTodo bs
  | BS.length bs == 8 = Just (KeyTodo (getBe64 bs 0))
decodeKey _ _ = Nothing

-- | The value bytes of a logical record, the cells of its runs by the arena's palette. A run this palette cannot hold (an
-- exact cell of a material it does not assign, or air) is the one reserved byte no reader accepts, never another run:
-- 'storableRecord' names it, and the planner refuses it before anything is encoded.
encodeValue ∷ Palette → Record → ByteString
encodeValue _ (RecRun hi) = BS.snoc (biased hi) runAirTag
encodeValue _ (RecMaskRun hi mask) = BS.append (BS.snoc (biased hi) runMaskTag) (BS.singleton (fromIntegral (cornerMaskValue mask)))
encodeValue _ (RecRoot (Root size known)) = BS.concat [BS.singleton 0, be64 size, BS.singleton (if known then 1 else 0)]
encodeValue _ (RecChild node) = BS.cons 1 (nodeBytes node)
encodeValue _ (RecTodo (Todo tile done)) = BS.snoc (tileBytes tile) done
encodeValue _ (RecArea _ _) = BS.singleton unsupportedTag
encodeValue palette (RecRunWith hi (RunValue body origin)) = case bodyBytes of
  Just bytes → BS.concat [biased hi, bytes, maybe BS.empty nodeBytes origin]
  Nothing → BS.singleton unsupportedTag
  where
    bodyBytes = case body of
      BodyAir → Just (BS.singleton runAirTag)
      BodyMask mask → Just (BS.pack [runMaskTag, fromIntegral (cornerMaskValue mask)])
      BodyExact cell → BS.cons runExactTag . packed24 <$> exactBits cell
      BodySource → Just (BS.singleton runSourceTag)
    exactBits cell = case (cell, packCell palette cell) of
      (Air, _) → Nothing
      (_, Right p) → Just (packedBits p)
      (_, Left _) → Nothing

-- | A packed cell (17 bits) as three big-endian bytes.
packed24 ∷ Word32 → ByteString
packed24 w = BS.pack [fromIntegral (w `shiftR` 16), fromIntegral (w `shiftR` 8), fromIntegral w]

-- | The tag of a value this format cannot hold.
unsupportedTag ∷ Word8
unsupportedTag = 0xFF

-- | Whether this format, with this palette, can hold a record: an exact cell is a solid of a material the palette assigns.
storableRecord ∷ Palette → Record → Bool
storableRecord palette r = encodeValue palette r /= BS.singleton unsupportedTag

-- | The record a value names under a key, if the value is well formed and of the kind the key requires, and, for a run, if
-- every cell it names is a solid of a material the palette assigns.
decodeValue ∷ Palette → RecordKey → ByteString → Maybe Record
decodeValue palette (KeyRun _ lo) bs
  | BS.length bs >= 9
  , let hi = getBiased bs 0
  , toInteger hi <= levelMaxExclusive && lo < hi = do
      (body, rest) ← case BS.index bs 8 of
        tag
          | tag == runAirTag → Just (BodyAir, BS.drop 9 bs)
          | tag == runMaskTag, BS.length bs >= 10, Right mask ← mkCornerMask (fromIntegral (BS.index bs 9)), cornerMaskValue mask /= 0 → Just (BodyMask mask, BS.drop 10 bs)
          | tag == runExactTag, BS.length bs >= 12 → do
              packed ← either (const Nothing) Just (mkPackedBits (getBe24 bs 9))
              cell ← either (const Nothing) Just (unpackCell palette packed)
              if cell == Air then Nothing else Just (BodyExact cell, BS.drop 12 bs)
          | tag == runSourceTag → Just (BodySource, BS.drop 9 bs)
        _ → Nothing
      origin ← if BS.null rest then Just Nothing else Just <$> getNode rest
      -- a run a record can hold: a mask is nonzero, an exact cell a solid; a run that names a node covers one level unless it is air, and a run that
      -- only names a node does name one
      if validRun lo hi (RunValue body origin) then Just (runRecord hi (RunValue body origin)) else Nothing
decodeValue _ (KeyLink node) bs = case BS.uncons bs of
  Just (0, rest)
    | BS.length rest == 9
    , let size = getBe64 rest 0
    , size >= 1 → case BS.index rest 8 of
        0 → Just (RecRoot (Root size False))
        1 → Just (RecRoot (Root size True))
        _ → Nothing
  Just (1, rest) → do
    parent ← getNode rest
    if parent /= node then Just (RecChild parent) else Nothing
  _ → Nothing
decodeValue _ (KeyTodo _) bs
  | BS.length bs == 25 = do
      tile ← getTile bs 0
      let done = BS.index bs 24
      if done >= 1 && done < edgeCount then Just (RecTodo (Todo tile done)) else Nothing
decodeValue _ _ _ = Nothing

-- | Three big-endian bytes.
getBe24 ∷ ByteString → Int → Word32
getBe24 bs off = (fromIntegral (BS.index bs off) `shiftL` 16) .|. (fromIntegral (BS.index bs (off + 1)) `shiftL` 8) .|. fromIntegral (BS.index bs (off + 2))

-- | The tag of an air run's value, after its upper end.
runAirTag ∷ Word8
runAirTag = 0

-- | The tag of a mask run's value, after its upper end and before its mask.
runMaskTag ∷ Word8
runMaskTag = 1

-- | The tag of an exact run's value, before its packed cell.
runExactTag ∷ Word8
runExactTag = 2

-- | The tag of a run that only names the void of its levels, which read the source.
runSourceTag ∷ Word8
runSourceTag = 3

-- ---------------------------------------------------------------------------
-- Bookkeeping records

-- | A free extent's bytes: key start, value length.
encodeFree ∷ Word64 → Word64 → (ByteString, ByteString)
encodeFree start len = (be64 start, be64 len)

-- | A free extent from its bytes, with the page space it must lie in.
decodeFree ∷ Word64 → ByteString → ByteString → Maybe (Word64, Word64)
decodeFree total k v
  | BS.length k == 8 && BS.length v == 8
  , let start = getBe64 k 0
  , let len = getBe64 v 0
  , len >= 1
  , toInteger start + toInteger len <= toInteger total =
      Just (start, len)
decodeFree _ _ _ = Nothing

-- | A retirement entry: the retirement list page, how many pages it holds and how
-- many have been reclaimed.
data Retire = Retire
  { retList ∷ !PageNo
  , retCount ∷ !Word16
  , retDone ∷ !Word16
  }
  deriving stock (Eq, Show)

encodeRetire ∷ Word64 → Retire → (ByteString, ByteString)
encodeRetire version (Retire (PageNo p) c d) = (versionKey version, BS.concat [be64 p, le16 c, le16 d])

decodeRetire ∷ Word64 → ByteString → ByteString → Maybe (Word64, Retire)
decodeRetire total k v
  | isRetireEntryKey k && BS.length v == retireEntryValueBytes
  , let version = getBe64 k 1
  , version >= 1
  , let p = getBe64 v 0
  , p < total
  , let c = getLe16 v 8
  , let d = getLe16 v 10
  , c >= 1 && fromIntegral c <= maxListPages
  , d < c =
      Just (version, Retire (PageNo p) c d)
decodeRetire _ _ _ = Nothing

-- | The key under which the retirement tree records that a page is retired and not yet
-- reclaimed: a marker byte past every version key, then the page number. The value is the
-- version of the entry that owns the page. A page is looked up here to learn, in one
-- bounded descent, whether a retirement obligation still owns it.
retiredKey ∷ PageNo → ByteString
retiredKey (PageNo p) = BS.cons retirePageTag (be64 p)

-- | The key of a retirement entry: its namespace tag and the version it records. The ONE encoder: every lookup, insertion and
-- deletion of an entry builds its key here.
versionKey ∷ Word64 → ByteString
versionKey v = BS.cons retireEntryTag (be64 v)

-- | Whether a key of the retirement tree is an entry's (and not a retired page's).
isRetireEntryKey ∷ ByteString → Bool
isRetireEntryKey k = BS.length k == retireKeyBytes && BS.index k 0 == retireEntryTag

-- | A retired-page record: the page and the version of its entry.
decodeRetiredPage ∷ Word64 → ByteString → ByteString → Maybe (Word64, Word64)
decodeRetiredPage total k v
  | BS.length k == retireKeyBytes && BS.index k 0 == retirePageTag && BS.length v == 8
  , let p = getBe64 k 1
  , p < total
  , let version = getBe64 v 0
  , version >= 1 =
      Just (p, version)
decodeRetiredPage _ _ _ = Nothing

-- ---------------------------------------------------------------------------
-- Entry validation

-- | Whether a leaf entry of a tree is well formed, with the page space the store
-- has (for the bookkeeping trees' page references).
validateEntry ∷ Palette → TreeId → Word64 → ByteString → ByteString → Either PageError ()
validateEntry palette tree total k v = case tree of
  TreeFree → maybe (Left MalformedValue) (const (Right ())) (decodeFree total k v)
  TreeRetire
    | BS.length k == retireKeyBytes && BS.index k 0 == retirePageTag → maybe (Left MalformedValue) (const (Right ())) (decodeRetiredPage total k v)
    | otherwise → maybe (Left MalformedValue) (const (Right ())) (decodeRetire total k v)
  _ → do
    key ← maybe (Left MalformedKey) Right (decodeKey tree k)
    _ ← maybe (Left MalformedValue) Right (decodeValue palette key v)
    Right ()
