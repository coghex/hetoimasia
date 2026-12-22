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
--                  hi(8) tag payload node?             9..69  -- RecRunWith: any other run, below
-- TreeLinks   key  0 tile(24) 3 * (present(1) coord(8))  52   -- SrcNode
--                  1 x(8) y(8) lo(8) zeros(27)            52   -- RunNode
--                  2 x(8) y(8) lo(8) zeros(27)            52   -- CellNode
--                  3 revision(8) tile(24) zeros(19)       52   -- BornNode
--                  4 revision(8) tile(24) known(1) zeros(18) 52   -- RebuiltNode
--                  5 region(24) level(1) y(1) x(1) zeros(24) 52 -- PocketNode; every link key is 52 bytes, so one length for the tree
--                  6 region(24) zeros(27)                 52   -- KeyProcessed: a function source's chunk recorded as processed
--                  7 region(24) zeros(27)                 52   -- KeyWanted: a function source's chunk asked for
--               0xFF x(8) y(8) z(8) zeros(27)            52   -- a region's mark: the store's own, no 'RecordKey'; the last tag
--             val  0 size(8) known(1)                    10   -- RecRoot
--                  1 node-key                            53   -- RecChild
--                  2 size(8) known(1) ask(1) next?    11..44  -- RecLink of a root: a ring's next, an ask, or both
--                  3 parent ask(1) next?             27..68  -- RecLink of a child
--                  opens(1)                               1   -- RecProcessed: the faces a pocket opens on, below 64
--                  0                                      1   -- RecWanted
--                  (empty)                                0   -- a mark: a region an explicit edit has changed a cell of
-- TreeTodo    key  sequence(8)                            8
--             val  tile(24) done(1)                      25   -- RecTodo: done in 0 .. 6; 0 only after a closure
--                  1 chunk(28)                           29   -- RecChunkTodo
--                  2 tile(24) done(1) first          51..59  -- RecOwed over an edit's own work, done in 1 .. 6
--                  3 chunk(28) first                 54..62  -- RecOwed over a chunk's own work
--                  4 first                           26..34  -- RecOwed whose own work is finished
-- TreeFree    key  start page(8)                          8
--             val  length(8)                              8   -- at least 1
-- TreeRetire  key  0x00 version(8)                         9   -- an entry: the version that replaced the pages
--                  0xFF page(8)                            9   -- a retired-page index record (the value is its entry's version)
--             val  list page(8) count(2) done(2)         12   -- 1 <= count <= 505, done < count
-- TreeOrder   key  kind-and-axis(1) coordinate(8)          9   -- a boundary: 0 .. 5
--             val  count(8)                                8   -- the records that name it, at least 1
--             key  8 group(3)                              4   -- a group of size classes: each side's class over 3
--             val  count(8)                                8   -- the areas of that group, at least 1
--             key  9 group(3) block(24) class(3) cell(6) tile(24) 61 -- a cell an area touches, within its block, and the area's lower end
--             val  upper(24)                              24
--             key  0x10 tile(24)                          25   -- KeyArea
--             val  upper(24) revision(8) tile(24) known(1) 57  -- RecArea: the node is always a RebuiltNode
-- TreePending key  kind-and-axis(1) coordinate(8)          9
--             val  change(4)                               4   -- signed, never 0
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
-- tag 4  exact corner contents        lanes(8): one big-endian word, 16 bits a corner, north-west in the least significant, then
--                                     north-east, south-east and south-west; a lane is the material's index (low 12 bits) and
--                                     its fill (high 4: 0 full, 1 .. 15 partial), and zero for a corner that is not raised
-- @
--
-- Tag 4 has a form only in a store that accepts exact corner contents ('ExactCorners'); in any other, and in every private record of a
-- build, it is no tag. A cell of one material full at each corner it raises is tag 2, never tag 4, so a cell has one form.
--
-- The widest run value is 8 + 1 + 8 + 52 = 69 bytes, exact corner contents that name a void (a node key takes 52 bytes whatever it names). A tag 0 or 1 value that names
-- no node is the 'RecRun' or 'RecMaskRun' the first two lines describe, so equal runs have one form.
--
-- A function source's records name their nodes unpadded ('nameBytes'): the node's tag and as many bytes as that kind of node
-- has, 25 for a run's or a cell's void, 28 for a pocket and 33 for a void born by a replacement, and only those kinds. A link
-- record's ask is the chunks a pocket settled while hidden would have asked for (1 above, 2 below); a link with no next and no
-- ask is the plain 'RecRoot' or 'RecChild', in their bytes. The widest is a child that names a born parent and a born next,
-- 1 + 33 + 1 + 33 = 68 bytes ('widestLinkValueBytes'), within 'maxValueBytes'. A chunk ('chunk' above) is its region(24),
-- the faces it compares and settles (1, never 0), the faces left (1) and its position (2, little-endian). An obligation's own
-- work is distinguished from an edit's plain obligation by its length: only that one is 25 bytes.
--
-- A value that decodes is also checked: a tile and a column are in the supported
-- range, an interval has @lo < hi@ inside the level limits, a run's tag is one of those above, a mask is in @1 .. 15@ (a zero or
-- larger mask is malformed), a packed cell is canonical, is a solid and names an index the arena's palette assigns, corner lanes raise a corner, name an index the palette
-- assigns at each they raise and are no cell tag 2 holds, a node key decodes, a class size is at least 1, a flag is 0 or 1, an absent optional coordinate is written as zero
-- bytes, a name in a function source's record is of a kind that record may name and one 'pocketNameValid' accepts when it is a
-- pocket's, an ask is carried only under a pocket's key, and no byte is left over. Everything is bounded by the format's
-- 'maxKeyBytes' and 'maxValueBytes'.
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.Records
  ( treeOfKey
  , encodeKey
  , encodeValue
  , storableRecord
  , cornerLanes
  , cellLanes
  , laneCell
  , cellOfLanes
  , decodeKey
  , processedTag
  , wantedTag
  , widestLinkValueBytes
  , markTag
  , isMarkKey
  , markKey
  , decodeMarkKey
  , markValue
  , decodeMarkValue
  , regionOfTile
  , decodeValue
  , validateEntry
  , encodeBound
  , decodeBound
  , nodeBytesLength
  , functionName
  , encodeBoundCount
  , decodeBoundCount
  , encodeBoundChange
  , decodeBoundChange
  , isAreaKey
  , areaEntries
  , areaEnds
  , decodeAreaGroup
  , areaBlock
  , areaClassAt
  , areaCellKeyBytes
  , isAreaCellKey
  , decodeAreaCell
  , areaCellRange
  , maxCellAreas
  , areaTag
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
  , le16
  , le32
  , le64
  , levelMin
  , levelMaxExclusive
  , biased
  , tileBytes
  , getTile
  , columnBytes
  , getColumn
  , nodeBytes
  , getNode
  , flagAt
  , packed24
  ) where

import Control.Monad (foldM)
import Data.Bits (bit, complement, countLeadingZeros, finiteBitSize, shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS hiding (head, index, last, uncons, unpack, unsnoc)
import Data.Int (Int32, Int64)
import Data.Maybe (catMaybes, isJust)
import Data.Word (Word16, Word32, Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), CornerContents, CornerFill (..), MaterialId, cellCorners, contentsCorners, mkColumn, mkCornerCell)
import Hetoimasia.Terrain.Connectivity (Axis (..), keyOrigin, keyParameters, mkComponentKey)
import Hetoimasia.Terrain.Coordinate (AxisCoord, RegionCoord (..), TileCoord (..), axisFromInteger, axisValue, decomposeTile, tileCoord)
import Hetoimasia.Terrain.Discovery (Boundary (..), ChunkTodo (..), Link (..), chunkTodoPlausible, Node (..), Own (..), Record (..), RecordKey (..), Ring (..), Root (..), RunBody (..), RunValue (..), Todo (..), askDown, askUp, linkRecord, pocketNameValid, runRecord, validRun)
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Palette (Palette, mkPackedBits, packCell, packedBits, paletteIndex, paletteMaterial, unpackCell)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Shape (Corner (..), cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Encoding (..), Field (..), Tag, be64, biased, le16, le32, le64, pageAt, storedAt, tagAt, tagOf, within)

-- | The lowest supported level, @-2^62@.
levelMin ∷ Integer
levelMin = negate (2 ^ (62 ∷ Int))

-- | One past the highest supported level, @2^62@.
levelMaxExclusive ∷ Integer
levelMaxExclusive = 2 ^ (62 ∷ Int)

-- ---------------------------------------------------------------------------
-- Byte helpers

-- ---------------------------------------------------------------------------
-- Logical keys

-- | The tree a logical key belongs to.
treeOfKey ∷ RecordKey → TreeId
treeOfKey (KeyRun _ _) = TreeRuns
treeOfKey (KeyLink _) = TreeLinks
treeOfKey (KeyTodo _) = TreeTodo
treeOfKey (KeyArea _) = TreeOrder
-- a chunk's record is in the links tree, with a node's key length: a tree written by edits and discovery keeps one key length,
-- so a deletion never splits a node
treeOfKey (KeyProcessed _) = TreeLinks
treeOfKey (KeyWanted _) = TreeLinks

tileBytes ∷ TileCoord → ByteString
tileBytes (TileCoord x y z) = BS.concat [biased (axisValue x), biased (axisValue y), biased (axisValue z)]

getTile ∷ ByteString → Int → Maybe TileCoord
getTile bs off = do
  x ← storedAt Level Biased bs off
  y ← storedAt Level Biased bs (off + 8)
  z ← storedAt Level Biased bs (off + 16)
  either (const Nothing) Just (tileCoord (toInteger x) (toInteger y) (toInteger z))

columnBytes ∷ Column → ByteString
columnBytes (Column x y) = BS.append (biased (axisValue x)) (biased (axisValue y))

getColumn ∷ ByteString → Int → Maybe Column
getColumn bs off = do
  x ← storedAt Level Biased bs off
  y ← storedAt Level Biased bs (off + 8)
  either (const Nothing) Just (mkColumn (toInteger x) (toInteger y))

optionalBytes ∷ Maybe AxisCoord → ByteString
optionalBytes Nothing = BS.replicate 9 0
optionalBytes (Just c) = BS.cons 1 (biased (axisValue c))

-- | The bytes of every encoded node.
nodeBytesLength ∷ Int
nodeBytesLength = 52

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
nodeBytes (RebuiltNode made tile known) = BS.concat [BS.singleton 4, rebuiltBytes made tile known, BS.replicate 18 0]
nodeBytes (PocketNode (PocketId (RegionCoord rx ry rz) level y x)) = BS.concat [BS.singleton 5, biased rx, biased ry, biased rz, BS.pack [level, y, x], BS.replicate 24 0]
-- no record names open sky: were it asked for, its key is the one reserved byte, which no reader accepts
nodeBytes SkyNode = BS.singleton unsupportedTag

-- | What a name a closure gave is written as, without its tag: 33 bytes.
rebuiltBytes ∷ Revision → TileCoord → Bool → ByteString
rebuiltBytes (Revision made) tile known = BS.concat [be64 made, tileBytes tile, BS.singleton (if known then 1 else 0)]

getRebuilt ∷ ByteString → Int → Maybe Node
getRebuilt bs off = do
  made ← storedAt NameRevision Be64 bs off
  tile ← getTile bs (off + 8)
  RebuiltNode (Revision made) tile <$> flagAt bs (off + 32)

-- | A yes or a no.
flagAt ∷ ByteString → Int → Maybe Bool
flagAt bs off = case tagAt bs off of
  0 → Just False
  1 → Just True
  _ → Nothing

getNode ∷ ByteString → Maybe Node
getNode bs
  | BS.length bs /= nodeBytesLength = Nothing
  | otherwise = case tagAt bs 0 of
      0 → do
        origin ← getTile bs 1
        ps ← sequence [optionalAt (25 + 9 * i) axis | (i, axis) ← zip [0 ..] [AxisX, AxisY, AxisZ]]
        SrcNode <$> mkComponentKey origin [p | Just p ← ps]
      1 | zeros 25 → RunNode <$> getColumn bs 1 <*> storedAt Level Biased bs 17
      2 | zeros 25 → CellNode <$> getColumn bs 1 <*> storedAt Level Biased bs 17
      3 | zeros 33 → BornNode . Revision <$> storedAt NameRevision Be64 bs 1 <*> getTile bs 9
      4 | zeros 34 → getRebuilt bs 1
      5 | zeros 28 → do
        region ← RegionCoord <$> storedAt Level Biased bs 1 <*> storedAt Level Biased bs 9 <*> storedAt Level Biased bs 17
        -- the check a replay makes: the region holds supported tiles and the first cell lies inside the chunk
        pid ← PocketId region <$> storedAt AnyNumber Byte bs 25 <*> storedAt AnyNumber Byte bs 26 <*> storedAt AnyNumber Byte bs 27
        if pocketNameValid pid then Just (PocketNode pid) else Nothing
      _ → Nothing
  where
    zeros from = BS.all (== 0) (BS.drop from bs)
    optionalAt off axis = case tagAt bs off of
      0 | BS.all (== 0) (BS.take 8 (BS.drop (off + 1) bs)) → Just Nothing
      1 → storedAt Level Biased bs (off + 1) >>= either (const Nothing) (\c → Just (Just (axis, c))) . axisFromInteger . toInteger
      _ → Nothing

-- | A function source's name of a node: its bytes without the padding that makes a key one length. Only the kinds a function
-- source's history holds have one ('nameLength').
nameBytes ∷ Node → ByteString
nameBytes node = BS.take (maybe nodeBytesLength id (nameLength (tagAt bytes 0))) bytes
  where
    bytes = nodeBytes node

-- | The bytes of a name with this tag: a run's or a cell's void, a void born by a replacement or a pocket. No other kind is
-- named by a function source's record.
nameLength ∷ Tag → Maybe Int
nameLength = \case
  1 → Just 25
  2 → Just 25
  3 → Just 33
  5 → Just 28
  _ → Nothing

-- | A name at the front of some bytes and the bytes after it.
getName ∷ ByteString → Maybe (Node, ByteString)
getName bs
  | BS.null bs = Nothing
  | otherwise = do
      len ← nameLength (tagAt bs 0)
      if BS.length bs < len then Nothing else Just ()
      node ← getNode (BS.take len bs <> BS.replicate (nodeBytesLength - len) 0)
      Just (node, BS.drop len bs)

-- | Whether a node is of a kind a function source's record may name.
functionName ∷ Node → Bool
functionName node = isJust (nameLength (tagAt (nodeBytes node) 0))

-- | The tags of a chunk's records in the links tree: past every node's and before a mark's, in the order of 'RecordKey'.
processedTag, wantedTag ∷ Word8
processedTag = 6
wantedTag = 7

-- | The key of a chunk's record: its tag and region, and zeros to a node key's length.
chunkKey ∷ Word8 → RegionCoord → ByteString
chunkKey tag (RegionCoord x y z) = BS.concat [BS.singleton tag, biased x, biased y, biased z, BS.replicate (nodeBytesLength - 25) 0]

-- | The region a chunk record's key names, if its tag is this one and the region is a supported one.
getChunkKey ∷ Word8 → ByteString → Maybe RegionCoord
getChunkKey tag k
  | BS.length k == nodeBytesLength, tagAt k 0 == tagOf tag, BS.all (== 0) (BS.drop 25 k) = getRegion k 1
  | otherwise = Nothing

-- | A supported region at an offset: every cell of it a supported tile.
getRegion ∷ ByteString → Int → Maybe RegionCoord
getRegion bs off = RegionCoord <$> storedAt RegionColumn Biased bs off <*> storedAt RegionColumn Biased bs (off + 8) <*> storedAt RegionLevel Biased bs (off + 16)

regionBytes ∷ RegionCoord → ByteString
regionBytes (RegionCoord x y z) = BS.concat [biased x, biased y, biased z]

-- | The ordered key bytes of a logical key.
encodeKey ∷ RecordKey → ByteString
encodeKey (KeyRun col lo) = BS.append (columnBytes col) (biased lo)
encodeKey (KeyLink node) = nodeBytes node
encodeKey (KeyTodo n) = be64 n
encodeKey (KeyArea tile) = BS.cons areaTag (tileBytes tile)
encodeKey (KeyProcessed region) = chunkKey processedTag region
encodeKey (KeyWanted region) = chunkKey wantedTag region

-- | The logical key a tree's key bytes name, if they are well formed.
decodeKey ∷ TreeId → ByteString → Maybe RecordKey
decodeKey TreeRuns bs
  | BS.length bs == 24 = KeyRun <$> getColumn bs 0 <*> storedAt Level Biased bs 16
decodeKey TreeLinks bs
  | BS.length bs == nodeBytesLength = case tagAt bs 0 of
      tag
        | tag == tagOf processedTag → KeyProcessed <$> getChunkKey processedTag bs
        | tag == tagOf wantedTag → KeyWanted <$> getChunkKey wantedTag bs
        | otherwise → KeyLink <$> getNode bs
decodeKey TreeTodo bs
  | BS.length bs == 8 = KeyTodo <$> storedAt AnyNumber Be64 bs 0
decodeKey TreeOrder bs
  | isAreaKey bs = KeyArea <$> getTile bs 1
decodeKey _ _ = Nothing

-- ---------------------------------------------------------------------------
-- A region's mark

-- | The tag of a region's mark in the links tree, above every node's: the greatest a key can begin with, so a logical scan of the links,
-- which yields nodes, ends at the first mark. A mark is the store's own record, not a logical one: no 'RecordKey' names it.
markTag ∷ Word8
markTag = 0xFF

-- | Whether a key of 'TreeLinks' is a mark's (and not a node's).
isMarkKey ∷ ByteString → Bool
isMarkKey k = BS.length k == nodeBytesLength && tagAt k 0 == tagOf markTag

-- | The key of a region's mark: the tag, the region's three coordinates and zeros to a node key's length, so the tree keeps one key
-- length.
markKey ∷ RegionCoord → ByteString
markKey = chunkKey markTag

-- | The region a mark's key names, if it is well formed and a supported one: every cell of it a supported tile, which the rows of its three
-- coordinates ('RegionColumn', 'RegionLevel') allow exactly.
decodeMarkKey ∷ ByteString → Maybe RegionCoord
decodeMarkKey = getChunkKey markTag

-- | A mark's value: nothing. Its key says everything.
markValue ∷ ByteString
markValue = BS.empty

-- | Whether a value is a mark's: empty, and nothing else.
decodeMarkValue ∷ ByteString → Maybe ()
decodeMarkValue v
  | BS.null v = Just ()
  | otherwise = Nothing

-- | The region of a tile: 16 by 16 columns and 32 levels, by floor division.
regionOfTile ∷ TileCoord → RegionCoord
regionOfTile = fst . decomposeTile

-- | The value bytes of a logical record, the cells of its runs by what the store takes. A run they cannot hold (an
-- exact cell of a material the palette does not assign, air, or exact corner contents where they are refused) is the one reserved byte no reader accepts, never another run:
-- 'storableRecord' names it, and the planner refuses it before anything is encoded.
encodeValue ∷ RunCells → Record → ByteString
encodeValue _ (RecRun hi) = BS.snoc (biased hi) runAirTag
encodeValue _ (RecMaskRun hi mask) = BS.append (BS.snoc (biased hi) runMaskTag) (BS.singleton (fromIntegral (cornerMaskValue mask)))
encodeValue _ (RecRoot (Root size known)) = BS.concat [BS.singleton 0, be64 size, BS.singleton (if known then 1 else 0)]
encodeValue _ (RecChild SkyNode) = BS.singleton unsupportedTag
encodeValue _ (RecChild node) = BS.cons 1 (nodeBytes node)
encodeValue _ (RecTodo (Todo tile done)) = BS.snoc (tileBytes tile) done
encodeValue _ (RecArea (x, y, z) node) = case node of
  RebuiltNode made tile known → BS.concat [biased x, biased y, biased z, rebuiltBytes made tile known]
  -- an area is named only by a closure
  _ → BS.singleton unsupportedTag
encodeValue _ (RecChunkTodo todo) = BS.cons 1 (chunkBytes todo)
encodeValue _ (RecProcessed opens) = BS.singleton opens
encodeValue _ RecWanted = BS.singleton 0
-- a function source's names are written unpadded; one of a kind it never names, open sky among them, has no form
encodeValue _ (RecLink link (Ring next ask))
  | all functionName (maybe [] pure next <> parents) = case link of
      LinkRoot (Root size known) → BS.concat [BS.singleton 2, be64 size, BS.singleton (if known then 1 else 0), BS.singleton ask, maybe BS.empty nameBytes next]
      LinkChild parent → BS.concat [BS.singleton 3, nameBytes parent, BS.singleton ask, maybe BS.empty nameBytes next]
  | otherwise = BS.singleton unsupportedTag
  where
    parents = case link of
      LinkChild parent → [parent]
      LinkRoot _ → []
encodeValue _ (RecOwed own first)
  | functionName first = case own of
      OwnEdit (Todo tile done) → BS.concat [BS.singleton 2, tileBytes tile, BS.singleton done, nameBytes first]
      OwnChunk todo → BS.concat [BS.singleton 3, chunkBytes todo, nameBytes first]
      OwnDone → BS.cons 4 (nameBytes first)
  | otherwise = BS.singleton unsupportedTag
encodeValue cells (RecRunWith hi (RunValue body origin)) = case bodyBytes of
  Just bytes | origin /= Just SkyNode → BS.concat [biased hi, bytes, maybe BS.empty nodeBytes origin]
  _ → BS.singleton unsupportedTag
  where
    bodyBytes = case body of
      BodyAir → Just (BS.singleton runAirTag)
      BodyMask mask → Just (BS.pack [runMaskTag, fromIntegral (cornerMaskValue mask)])
      BodyExact Air → Nothing
      BodyExact (CornerExact contents) → case cellsExactCorners cells of
        AcceptExactCorners → BS.cons runCornersTag . be64 <$> cornerLanes palette contents
        RefuseExactCorners → Nothing
      BodyExact cell → either (const Nothing) (Just . BS.cons runExactTag . packed24 . packedBits) (packCell palette cell)
      BodySource → Just (BS.singleton runSourceTag)
    palette = cellsPalette cells

-- | The corners' lanes, from the least significant.
laneCorners ∷ [(Int, Corner)]
laneCorners = zip [0, 16 ..] [NorthWest, NorthEast, SouthEast, SouthWest]

-- | The four lanes of exact corner contents, or 'Nothing' for a material the palette does not assign.
cornerLanes ∷ Palette → CornerContents → Maybe Word64
cornerLanes palette = lanesOf palette . contentsCorners

-- | The four lanes of any cell: zero for air, and for a corner solid its one material full at each raised corner. Every cell has one
-- word and no two cells share one, since a cell has one form. 'Nothing' for a material the palette does not assign, and for a corner
-- solid that raises no corner, which is no cell.
cellLanes ∷ Palette → Cell → Maybe Word64
cellLanes palette cell = case (cell, cellCorners cell) of
  (CornerSolid _ _, []) → Nothing
  (_, corners) → lanesOf palette corners

lanesOf ∷ Palette → [(Corner, MaterialId, CornerFill)] → Maybe Word64
lanesOf palette corners = foldM raise 0 [(at, material, fill) | (at, corner) ← laneCorners, (raised, material, fill) ← corners, raised == corner]
  where
    raise lanes (at, material, fill) = (\index → lanes .|. ((fromIntegral index .|. codeOf fill `shiftL` 12) `shiftL` at)) <$> paletteIndex palette material
    codeOf = \case
      FullCorner → 0
      PartialCorner code → fromIntegral code

-- | The cell four lanes hold: 'Nothing' for a raised corner that names no material the palette assigns (a fill with no index is one), and
-- for lanes of a cell that has another form (none raised, or one material full at each).
cellOfLanes ∷ Palette → Word64 → Maybe Cell
cellOfLanes palette lanes = case laneCell palette lanes of
  Just cell@(CornerExact _) → Just cell
  _ → Nothing

-- | The cell of a word of 'cellLanes', whatever its form: 'Nothing' for a raised corner that names no material the palette assigns.
laneCell ∷ Palette → Word64 → Maybe Cell
laneCell palette lanes = traverse corner laneCorners >>= either (const Nothing) Just . mkCornerCell . catMaybes
  where
    corner (at, raised) = case (lanes `shiftR` at) .&. 0xFFFF of
      0 → Just Nothing
      lane → (\material → Just (raised, material, fillOf (lane `shiftR` 12))) <$> paletteMaterial palette (fromIntegral (lane .&. 0xFFF))
    fillOf = \case
      0 → FullCorner
      code → PartialCorner (fromIntegral code)

-- | A packed cell (17 bits) as three big-endian bytes.
packed24 ∷ Word32 → ByteString
packed24 w = BS.pack [fromIntegral (w `shiftR` 16), fromIntegral (w `shiftR` 8), fromIntegral w]

-- | The tag of a value this format cannot hold.
unsupportedTag ∷ Word8
unsupportedTag = 0xFF

-- | Whether this format, with these cells, can hold a record: an exact cell is a solid of materials the palette assigns, and holds
-- exact corner contents only where they are accepted.
storableRecord ∷ RunCells → Record → Bool
storableRecord cells r = encodeValue cells r /= BS.singleton unsupportedTag

-- | A chunk obligation's bytes: its region, its faces, the faces left and its position.
chunkBytes ∷ ChunkTodo → ByteString
chunkBytes (ChunkTodo region faces left at) = BS.concat [regionBytes region, BS.pack [faces, left], le16 at]

-- | The chunk obligation at an offset, and the bytes after it: one the kernel holds an obligation to ('chunkTodoPlausible': a supported
-- region with a face to compare or settle, no vertical face both compared and settled, and a position within its face).
getChunk ∷ ByteString → Int → Maybe (ChunkTodo, ByteString)
getChunk bs off
  | BS.length bs < off + 28 = Nothing
  | otherwise = do
      region ← getRegion bs off
      faces ← storedAt AnyNumber Byte bs (off + 24)
      left ← storedAt AnyNumber Byte bs (off + 25)
      at ← storedAt AnyNumber Le16 bs (off + 26)
      let todo = ChunkTodo region faces left at
      if chunkTodoPlausible todo then Just (todo, BS.drop (off + 28) bs) else Nothing

-- | The widest value a function source's link record takes: a child that names a born parent, carries an ask and names a born
-- next. The widest answer a lookup is charged for ('Hetoimasia.Terrain.Runtime.Store.Internal.Tree.recordFactBytes') rests on it.
widestLinkValueBytes ∷ Int
widestLinkValueBytes = 1 + 33 + 1 + 33

-- | The record a value names under a key, if the value is well formed and of the kind the key requires, and, for a run, if
-- every cell it names is a solid of materials the palette assigns and one the store takes.
decodeValue ∷ RunCells → RecordKey → ByteString → Maybe Record
decodeValue cells (KeyRun _ lo) bs
  | BS.length bs >= 9 = do
      hi ← storedAt LevelEnd Biased bs 0
      (body, rest) ← case tagAt bs 8 of
        tag
          | tag == tagOf runAirTag → Just (BodyAir, BS.drop 9 bs)
          | tag == tagOf runMaskTag, BS.length bs >= 10 → do
              corners ← storedAt CornerMask Byte bs 9
              mask ← either (const Nothing) Just (mkCornerMask (fromIntegral corners))
              Just (BodyMask mask, BS.drop 10 bs)
          | tag == tagOf runExactTag, BS.length bs >= 12 → do
              packed ← storedAt PackedCell Be24 bs 9 >>= either (const Nothing) Just . mkPackedBits
              cell ← either (const Nothing) Just (unpackCell (cellsPalette cells) packed)
              Just (BodyExact cell, BS.drop 12 bs)
          | tag == tagOf runCornersTag, cellsExactCorners cells == AcceptExactCorners, BS.length bs >= 17 → do
              cell ← storedAt CornerLanes Be64 bs 9 >>= cellOfLanes (cellsPalette cells)
              Just (BodyExact cell, BS.drop 17 bs)
          | tag == tagOf runSourceTag → Just (BodySource, BS.drop 9 bs)
        _ → Nothing
      origin ← if BS.null rest then Just Nothing else Just <$> getNode rest
      -- a run a record can hold: a mask is nonzero, an exact cell a solid; a run that names a node covers one level unless it is air, and a run that
      -- only names a node does name one
      if lo < hi && validRun lo hi (RunValue body origin) then Just (runRecord hi (RunValue body origin)) else Nothing
decodeValue _ (KeyLink node) bs
  | BS.null bs = Nothing
  | otherwise = case tagAt bs 0 of
      0 | BS.length bs == 10 → (\size known → RecRoot (Root size known)) <$> storedAt ClassMembers Be64 bs 1 <*> flagAt bs 9
      1 → do
        parent ← getNode (BS.drop 1 bs)
        if parent /= node then Just (RecChild parent) else Nothing
      2 | BS.length bs >= 11 → do
        root ← Root <$> storedAt ClassMembers Be64 bs 1 <*> flagAt bs 9
        ringed (LinkRoot root) (BS.drop 10 bs)
      3 → do
        (parent, rest) ← getName (BS.drop 1 bs)
        if parent /= node then ringed (LinkChild parent) rest else Nothing
      _ → Nothing
  where
    -- the ask and the next that follow the link; a ring is written only under a function source's node and only when it is not
    -- empty, an ask only under a pocket's
    ringed link rest = do
      ask ← if BS.null rest then Nothing else storedAt AnyNumber Byte rest 0
      next ← if BS.length rest == 1 then Just Nothing else (\(n, left) → if BS.null left then Just (Just n) else Nothing) =<< getName (BS.drop 1 rest)
      let ring = Ring next ask
          record = linkRecord link ring
          pocketKey = case node of PocketNode _ → True; _ → False
      if functionName node && ask .&. complement (askUp .|. askDown) == 0 && (ask == 0 || pocketKey) && record == RecLink link ring
        then Just record
        else Nothing
decodeValue _ (KeyTodo _) bs
  | BS.length bs == 25 = (\tile done → RecTodo (Todo tile done)) <$> getTile bs 0 <*> storedAt DoneEdges Byte bs 24
  | BS.null bs = Nothing
  | otherwise = case tagAt bs 0 of
      1 → getChunk bs 1 >>= \(todo, rest) → if BS.null rest then Just (RecChunkTodo todo) else Nothing
      2 | BS.length bs > 26 → do
        tile ← getTile bs 1
        done ← storedAt DoneEdges Byte bs 25
        if done >= 1 then owed (OwnEdit (Todo tile done)) (BS.drop 26 bs) else Nothing
      3 → getChunk bs 1 >>= \(todo, rest) → owed (OwnChunk todo) rest
      4 → owed OwnDone (BS.drop 1 bs)
      _ → Nothing
  where
    owed own rest = getName rest >>= \(first, left) → if BS.null left then Just (RecOwed own first) else Nothing
decodeValue _ (KeyProcessed _) bs
  | BS.length bs == 1 = storedAt AnyNumber Byte bs 0 >>= \opens → if opens < 64 then Just (RecProcessed opens) else Nothing
decodeValue _ (KeyWanted _) bs
  | bs == BS.singleton 0 = Just RecWanted
decodeValue _ (KeyArea lower) bs
  | BS.length bs == 57 = do
      upper ← getEnds bs 0
      if areaEnds lower upper then RecArea upper <$> getRebuilt bs 24 else Nothing
decodeValue _ _ _ = Nothing

-- | The upper ends of an area.
getEnds ∷ ByteString → Int → Maybe (Int64, Int64, Int64)
getEnds bs off = (,,) <$> storedAt LevelEnd Biased bs off <*> storedAt LevelEnd Biased bs (off + 8) <*> storedAt LevelEnd Biased bs (off + 16)

-- | Whether an area with this lower end may have this upper one.
areaEnds ∷ TileCoord → (Int64, Int64, Int64) → Bool
areaEnds (TileCoord x y z) (x1, y1, z1) = and [lo < hi && within LevelEnd hi | (lo, hi) ← [(axisValue x, x1), (axisValue y, y1), (axisValue z, z1)]]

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

-- | The tag of a run of exact corner contents, before its lanes.
runCornersTag ∷ Word8
runCornersTag = 4

-- ---------------------------------------------------------------------------
-- The boundary order

-- | The tag of an area's key, above every boundary's.
areaTag ∷ Word8
areaTag = 0x10

-- | Whether a key of 'TreeOrder' is an area's (and not a boundary's).
isAreaKey ∷ ByteString → Bool
isAreaKey k = BS.length k == 25 && tagAt k 0 == tagOf areaTag

-- Areas are disjoint boxes of any shape. One is found by the cells of its size class it touches: a class is, on each axis, the least
-- power of eight that is at least the area's side, and a cell of it has those sides. An area touches at most two cells an axis, and a cell
-- touches at most 'maxCellAreas' areas of its class: each is longer than an eighth of the cell on every axis, so at most nine meet it there.
--
-- The classes are grouped by threes on each axis, and the cells of a group are ordered by the block that holds them, 512 of its least
-- cells a side: what is near a tile is together in the order whatever its shape, so a lookup meets the classes near the tile alone.

-- | The size class of an area.
areaClass ∷ (Int64, Int64, Int64) → (Int64, Int64, Int64) → [Int]
areaClass (x, y, z) (x1, y1, z1) = [(finiteBitSize side - countLeadingZeros side + 2) `div` 3 | (lo, hi) ← [(x, x1), (y, y1), (z, z1)], let side = fromIntegral (hi - lo - 1) ∷ Word64]

-- | The most areas of one size class that a cell of it touches.
maxCellAreas ∷ Int
maxCellAreas = 9 * 9 * 9

-- | The bits of a cell's number below its block's, by its class.
blockBits ∷ Int → Int
blockBits c = 9 - 3 * (c `mod` 3)

areaGroupKey ∷ [Int] → ByteString
areaGroupKey classes = BS.pack (8 : map (fromIntegral . (`div` 3)) classes) <> BS.replicate 5 0

-- | A group of size classes some area has.
decodeAreaGroup ∷ ByteString → Maybe [Int]
decodeAreaGroup k
  | BS.length k == 9, tagAt k 0 == 8, BS.all (== 0) (BS.drop 4 k) = map fromIntegral <$> traverse (storedAt AreaGroup Byte k) [1, 2, 3]
  | otherwise = Nothing

-- | The key of an area's group of size classes and the entries of the cells the area touches.
areaEntries ∷ TileCoord → (Int64, Int64, Int64) → (ByteString, [(ByteString, ByteString)])
areaEntries lower@(TileCoord x y z) upper@(x1, y1, z1) =
  ( areaGroupKey classes
  , [(cellPrefix classes cell <> tileBytes lower, BS.concat [biased x1, biased y1, biased z1]) | cell ← sequence spans]
  )
  where
    lowest = (axisValue x, axisValue y, axisValue z)
    classes = areaClass lowest upper
    spans = [[lo `shiftR` (3 * c) .. (hi - 1) `shiftR` (3 * c)] | (c, (lo, hi)) ← zip classes [(axisValue x, x1), (axisValue y, y1), (axisValue z, z1)]]

cellPrefix ∷ [Int] → [Int64] → ByteString
cellPrefix classes cell =
  BS.concat (blockPrefix (map (`div` 3) classes) [v `shiftR` blockBits c | (c, v) ← zip classes cell] : BS.pack (map fromIntegral classes) : [part (v .&. (bit (blockBits c) - 1)) | (c, v) ← zip classes cell])
  where
    part v = BS.pack [fromIntegral (v `shiftR` 8), fromIntegral v]

blockPrefix ∷ [Int] → [Int64] → ByteString
blockPrefix groups block = BS.concat (BS.pack (9 : map fromIntegral groups) : map biased block)

-- | The prefix of the entries of one group in the block that holds a tile.
areaBlock ∷ [Int] → TileCoord → ByteString
areaBlock groups (TileCoord x y z) = blockPrefix groups [axisValue v `shiftR` (9 * g + 9) | (g, v) ← zip groups [x, y, z]]

-- | The size class of an entry's cell, and a key past every entry of that class in its block.
areaClassAt ∷ ByteString → Maybe ([Int], ByteString)
areaClassAt k
  | BS.length k == areaCellKeyBytes, tagAt k 0 == 9 = (\classes → (map fromIntegral classes, BS.take 31 k <> BS.replicate 30 0xFF)) <$> traverse (storedAt AreaClass Byte k) [28, 29, 30]
  | otherwise = Nothing

areaCellKeyBytes ∷ Int
areaCellKeyBytes = 61

-- | The keys of one class's cell that holds a tile: its first possible key and one past its last.
areaCellRange ∷ [Int] → TileCoord → (ByteString, ByteString)
areaCellRange classes (TileCoord x y z) = (from, from <> BS.replicate 25 0xFF)
  where
    from = cellPrefix classes [axisValue v `shiftR` (3 * c) | (c, v) ← zip classes [x, y, z]]

-- | Whether a key is one 'areaEntries' gives an area with some upper end: a cell of its class that the area's lower end is in, or the next
-- one on an axis.
isAreaCellKey ∷ ByteString → Bool
isAreaCellKey k = case (areaClassAt k, getTile k 37) of
  (Just (classes, _), Just lower@(TileCoord x y z)) | isJust (traverse (storedAt CellBlock Biased k) [4, 12, 20]) → k `elem` [cellPrefix classes cell <> tileBytes lower | cell ← sequence [[at, at + 1] | (c, v) ← zip classes [x, y, z], let at = axisValue v `shiftR` (3 * c)]]
  _ → False

-- | The area a cell's entry names, by its ends.
decodeAreaCell ∷ ByteString → ByteString → Maybe (TileCoord, (Int64, Int64, Int64))
decodeAreaCell k v
  | BS.length k == areaCellKeyBytes, tagAt k 0 == 9, BS.length v == 24 = do
      lower ← getTile k 37
      upper ← getEnds v 0
      let (_, entries) = areaEntries lower upper
      if areaEnds lower upper && (k, v) `elem` entries then Just (lower, upper) else Nothing
  | otherwise = Nothing

-- | The key of a boundary: every boundary of one kind and axis is adjacent, in ascending order.
encodeBound ∷ Boundary → Axis → Int64 → ByteString
encodeBound kind axis v = BS.cons (fromIntegral (3 * kindCode + fromEnum axis)) (biased v)
  where
    kindCode = case kind of Content → 0; Name → 1

decodeBound ∷ ByteString → Maybe (Boundary, Axis, Int64)
decodeBound k
  | BS.length k == 9 = do
      (kind, axis) ← lookup (tagAt k 0) [(0, (Content, AxisX)), (1, (Content, AxisY)), (2, (Content, AxisZ)), (3, (Name, AxisX)), (4, (Name, AxisY)), (5, (Name, AxisZ))]
      (kind, axis,) <$> storedAt LevelEnd Biased k 1
  | otherwise = Nothing

-- | How many records name a boundary; a boundary none names has no entry.
encodeBoundCount ∷ Word64 → ByteString
encodeBoundCount = be64

decodeBoundCount ∷ ByteString → Maybe Word64
decodeBoundCount v
  | BS.length v == 8 = storedAt BoundaryCount Be64 v 0
  | otherwise = Nothing

-- | A change of a boundary's count that 'TreeOrder' does not hold yet.
encodeBoundChange ∷ Int32 → ByteString
encodeBoundChange = le32 . fromIntegral

decodeBoundChange ∷ ByteString → Maybe Int32
decodeBoundChange v
  | BS.length v == 4 = storedAt BoundaryChange SignedLe32 v 0 >>= \change → if change == 0 then Nothing else Just change
  | otherwise = Nothing

-- ---------------------------------------------------------------------------
-- Bookkeeping records

-- | A free extent's bytes: key start, value length.
encodeFree ∷ Word64 → Word64 → (ByteString, ByteString)
encodeFree start len = (be64 start, be64 len)

-- | A page number in the page space.
page ∷ Word64 → ByteString → Int → Maybe Word64
page total bs off = either (const Nothing) Just (pageAt total Be64 bs off)

-- | A free extent from its bytes, with the page space it must lie in.
decodeFree ∷ Word64 → ByteString → ByteString → Maybe (Word64, Word64)
decodeFree total k v
  | BS.length k == 8 && BS.length v == 8 = do
      start ← page total k 0
      len ← storedAt ExtentPages Be64 v 0
      if toInteger start + toInteger len <= toInteger total then Just (start, len) else Nothing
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
  | isRetireEntryKey k && BS.length v == retireEntryValueBytes = do
      version ← storedAt Version Be64 k 1
      p ← page total v 0
      c ← storedAt ListedPages Le16 v 8
      d ← storedAt DonePages Le16 v 10
      if d < c then Just (version, Retire (PageNo p) c d) else Nothing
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
isRetireEntryKey k = BS.length k == retireKeyBytes && tagAt k 0 == tagOf retireEntryTag

-- | A retired-page record: the page and the version of its entry.
decodeRetiredPage ∷ Word64 → ByteString → ByteString → Maybe (Word64, Word64)
decodeRetiredPage total k v
  | BS.length k == retireKeyBytes && tagAt k 0 == tagOf retirePageTag && BS.length v == 8 = do
      p ← page total k 1
      version ← storedAt Version Be64 v 0
      Just (p, version)
decodeRetiredPage _ _ _ = Nothing

-- ---------------------------------------------------------------------------
-- Entry validation

-- | Whether a leaf entry of a tree is well formed, with the page space the store
-- has (for the bookkeeping trees' page references).
validateEntry ∷ RunCells → TreeId → Word64 → ByteString → ByteString → Either PageError ()
validateEntry cells tree total k v = case tree of
  TreeFree → maybe (Left MalformedValue) (const (Right ())) (decodeFree total k v)
  TreeRetire
    | BS.length k == retireKeyBytes && tagAt k 0 == tagOf retirePageTag → maybe (Left MalformedValue) (const (Right ())) (decodeRetiredPage total k v)
    | otherwise → maybe (Left MalformedValue) (const (Right ())) (decodeRetire total k v)
  TreePending → boundary (decodeBoundChange v)
  TreeLinks
    | isMarkKey k → do
        _ ← maybe (Left MalformedKey) Right (decodeMarkKey k)
        maybe (Left MalformedValue) Right (decodeMarkValue v)
  TreeOrder
    | Just _ ← decodeAreaGroup k → maybe (Left MalformedValue) (const (Right ())) (decodeBoundCount v)
    | BS.length k == areaCellKeyBytes → maybe (Left MalformedValue) (const (Right ())) (decodeAreaCell k v)
    | not (isAreaKey k) → boundary (decodeBoundCount v)
  _ → do
    key ← maybe (Left MalformedKey) Right (decodeKey tree k)
    _ ← maybe (Left MalformedValue) Right (decodeValue cells key v)
    Right ()
  where
    boundary ∷ Maybe a → Either PageError ()
    boundary value = do
      _ ← maybe (Left MalformedKey) Right (decodeBound k)
      maybe (Left MalformedValue) (const (Right ())) value
