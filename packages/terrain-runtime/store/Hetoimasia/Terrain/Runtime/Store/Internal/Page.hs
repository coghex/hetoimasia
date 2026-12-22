-- | The private page codec: a 4 KiB immutable page, its layout, its checksum and
-- every check a decoded page passes before anything uses it.
--
-- = Layout
--
-- Every multi-byte header field is little-endian; keys inside entries are the
-- order-preserving big-endian forms of "Hetoimasia.Terrain.Runtime.Store.Internal.Records".
--
-- @
--    0  4  magic "HTRP"
--    4  2  format version (2)
--    6  1  kind: 1 leaf, 2 internal, 3 retirement list
--    7  1  tree: 0 runs, 1 links, 2 todo, 3 free, 4 retire (a list page is tree 4)
--    8  8  arena incarnation
--   16  8  source identity
--   24  8  this page's own number
--   32  1  level: 0 for a leaf or a list, 1 .. 7 for an internal page
--   33  1  reserved, zero
--   34  2  entry count
--   36  2  end of the payload (40 + payload bytes)
--   38  2  reserved, zero
--   40     payload, then zero padding up to 4092
-- 4092  4  CRC32C of bytes 0 .. 4091
-- @
--
-- Leaf entries are @keyLen(1) valueLen(1) key value@; internal entries are
-- @keyLen(1) key childPage(8) childCrc(4)@, the key being the least key the child may hold and
-- the checksum the child page must carry; a
-- list is the eight-byte version of the retirement entry that names it, then a
-- strictly increasing sequence of eight-byte page numbers.
--
-- = What a decode checks
--
-- Length (a short or oversized buffer is refused before it is read), the checksum,
-- magic, version, kind, tree, arena, source and the page's own number (a page read
-- from the wrong place is refused), the reserved bytes, the level against the kind,
-- the count and payload length against the bytes available, every entry's lengths
-- against the key and value bounds before it is sliced, that the entries end
-- exactly at the stated end and that the padding is zero, strictly increasing
-- keys, every child and list reference inside the page space and never the page
-- itself, and the structure of each leaf entry (a well-formed key and value of the
-- tree's own category), the runs of a column (disjoint; two that touch carry different values, the cell they make and the void they
-- name together, since runs that agree in both are coalesced) and the free extents (disjoint and coalesced). A format version other than 'formatVersion', every earlier one
-- included, is refused: there is no reader of an older one.
-- A page with a recomputed valid checksum but a malformed structure is refused by
-- the same checks. Nothing partial is returned.
--
-- State, ownership and lifetime: none. Pure functions over strict byte strings.
module Hetoimasia.Terrain.Runtime.Store.Internal.Page
  ( Body (..)
  , Child (..)
  , Page (..)
  , bodyBytes
  , entryBytes
  , innerEntryBytes
  , innerKeyBytes
  , innerEntryTail
  , overlayOverheadBytes
  , overlayNodeBytes
  , maxPackedPayloadBytes
  , encodePage
  , PageHead (..)
  , Shape (..)
  , Entry (..)
  , foldPage
  , checkPage
  , decodePage
  , bodyOfValid
  , packBody
  , unpackBody
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as BS hiding (head, index, last, uncons, unpack, unsnoc)
import qualified Data.ByteString.Char8 as BC
import Data.Bifunctor (bimap, first)
import Data.Either (isRight)
import Data.Maybe (isJust)
import Data.Word (Word32, Word64, Word8)
import Hetoimasia.Terrain.Discovery (RecordKey (..), recordRun, touchingRunsJoin)
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Crc32c (crc32c)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Encoding (..), Field (..), changeRoom, heldAt, maxPendingEntries, pageAt, readAt, storedAt, tagAt, tagOf, within)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork (validFunctionEntry, validFunctionKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (decodeWorkKey, privatePageOf, validWorkEntry)

-- | A child of an internal page: its page number and the checksum its page carries.
data Child = Child
  { childPage ∷ !PageNo
  , childCrc ∷ !Word32
  }
  deriving stock (Eq, Show)

-- | A page's content.
data Body
  = -- | Sorted key and value byte strings.
    Leaf [(ByteString, ByteString)]
  | -- | Sorted separator keys, each with its child: the page and the checksum the child
    -- page must carry (its last four bytes). A pointer names a version of its child, not only
    -- a place: a stale page that is valid in itself (a replaced copy of the same node, with
    -- keys inside the same bounds) carries another checksum and is refused when it is loaded.
    Inner [(ByteString, Child)]
  | -- | The version of the retirement entry that names the page, and a strictly
    -- increasing list of page numbers (retirement work). The version lets a page be
    -- told apart from a live list without a sweep of the retirement tree.
    List !Word64 [PageNo]
  deriving stock (Eq, Show)

-- | A decoded, validated page.
data Page = Page
  { pgTree ∷ !TreeId
  , pgLevel ∷ !Int
  , pgNo ∷ !PageNo
  , pgBody ∷ !Body
  }
  deriving stock (Eq, Show)

-- | The bytes one leaf entry takes.
entryBytes ∷ (ByteString, ByteString) → Int
entryBytes (k, v) = 2 + BS.length k + BS.length v

-- | The bytes one internal entry takes in a page, given its key: the one-byte key length, the key, the
-- child's page number (8) and the child's checksum (4). This is the ONE definition of the encoded size of an
-- internal entry: every sizing decision (split, merge, redistribution, the accounting of a node) uses it,
-- and the encoder and decoder of the page are held to it by the codec suite.
innerKeyBytes ∷ ByteString → Int
innerKeyBytes k = 1 + BS.length k + innerEntryTail

-- | What holds a new page packed beyond its payload: the two map entries (the page and its size), the packed record and the byte
-- string's header. MEASURED (the suite's @Memory@ regression, forced live heap, the edit kept alive): 262 bytes around a 4,050-byte
-- payload, held to 320; the 160 reasoned before counted the header only.
overlayOverheadBytes ∷ Int
overlayOverheadBytes = 320

-- | The accounted bytes of one overlay page: its packed entries and what holds them.
overlayNodeBytes ∷ Int → Int
overlayNodeBytes payload = payload + overlayOverheadBytes

-- | The most bytes a new page occupies packed. A leaf packs to its page payload; an internal page packs each entry one byte larger
-- (the tag of the reference it is packed with), so at the shortest key ('minKeyBytes') it packs up to
-- @pagePayloadBytes / (1 + minKeyBytes + innerEntryTail)@ bytes more (192).
maxPackedPayloadBytes ∷ Int
maxPackedPayloadBytes = pagePayloadBytes + pagePayloadBytes `div` (1 + minKeyBytes + innerEntryTail)

-- | What follows the key in an internal entry: the child's page number and checksum.
innerEntryTail ∷ Int
innerEntryTail = 8 + 4

-- | The bytes one internal entry takes.
innerEntryBytes ∷ (ByteString, Child) → Int
innerEntryBytes (k, _) = innerKeyBytes k

-- | The payload bytes of a body.
bodyBytes ∷ Body → Int
bodyBytes (Leaf es) = sum (map entryBytes es)
bodyBytes (Inner es) = sum (map innerEntryBytes es)
bodyBytes (List _ ps) = 8 + 8 * length ps

kindOf ∷ Body → Int
kindOf (Leaf _) = 1
kindOf (Inner _) = 2
kindOf (List _ _) = 3

countOf ∷ Body → Int
countOf (Leaf es) = length es
countOf (Inner es) = length es
countOf (List _ ps) = length ps

-- | Encode a page, refusing a body that does not fit or breaks a bound.
encodePage ∷ StoreIdentity → Page → Either PageError ByteString
encodePage ident (Page tree level (PageNo no) body)
  | bodyBytes body > pagePayloadBytes = Left (EntryTooLarge (bodyBytes body))
  | not (within EntryCount (countOf body)) = Left (BadCount (countOf body))
  | otherwise = do
      payload ← payloadOf body
      let used = pageHeaderBytes + BS.length payload
          ArenaId arena = siArena ident
          header =
            BS.concat
              [ BC.pack "HTRP"
              , le16 formatVersion
              , BS.pack [fromIntegral (kindOf body), treeCode tree]
              , le64 arena
              , le64 (siSource ident)
              , le64 no
              , BS.pack [fromIntegral level, 0]
              , le16 (fromIntegral (countOf body))
              , le16 (fromIntegral used)
              , le16 0
              ]
          unsealed = BS.concat [header, payload, BS.replicate (pageChecksumOffset - used) 0]
      Right (BS.append unsealed (le32 (crc32c unsealed)))
  where
    payloadOf (Leaf es) = BS.concat <$> traverse leafEntry es
    payloadOf (Inner es) = BS.concat <$> traverse innerEntry es
    payloadOf (List v ps) = Right (BS.concat (le64 v : [le64 p | PageNo p ← ps]))
    leafEntry (k, v)
      | not (within KeyBytes (BS.length k)) = Left (KeyLength (BS.length k))
      | not (within ValueBytes (BS.length v)) || 2 + BS.length k + BS.length v < minEntryBytes = Left (ValueLength (BS.length v))
      | otherwise = Right (BS.concat [BS.pack [fromIntegral (BS.length k), fromIntegral (BS.length v)], k, v])
    innerEntry (k, Child (PageNo c) crc)
      | not (within KeyBytes (BS.length k)) = Left (KeyLength (BS.length k))
      | otherwise = Right (BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64 c, le32 crc])

-- | What a page says of itself beside its entries.
data PageHead = PageHead
  { headTree ∷ !TreeId
  , headLevel ∷ !Int
  , headNo ∷ !PageNo
  , headShape ∷ !Shape
  , headEntries ∷ !Int
  , headPayloadBytes ∷ !Int
  }
  deriving stock (Eq, Show)

-- | The kind of a page's entries; a list page has the version of the retirement entry that names it.
data Shape = LeafShape | InnerShape | ListShape !Word64
  deriving stock (Eq, Show)

-- | One entry of a page, its strings slices of the buffer.
data Entry
  = LeafEntry !ByteString !ByteString
  | InnerEntry !ByteString !Child
  | ListEntry !PageNo

-- | What a check keeps between one entry and the next: the entry before, the room its boundary changes take, and the first fault by rank.
data Seen = Seen !(Maybe Entry) !Int !(Maybe (Int, PageError))

-- | Decode and fully validate one page, folding its entries into a result: the only decoder. The arguments are the identity the page must be
-- bound to, the number of pages in the page space (the bound of every reference), the page number it was read for, and the bytes. The check keeps
-- one entry, whatever the page holds. The result means nothing unless the page is whole, which is known when the fold ends.
foldPage ∷ StoreIdentity → Word64 → PageNo → ByteString → (a → Entry → a) → a → Either PageError (PageHead, a)
foldPage ident total expected bs step start
  | BS.length bs < pageSize = Left (ShortPage (BS.length bs))
  | BS.length bs > pageSize = Left (OversizedPage (BS.length bs))
  | stored /= actual = Left (BadChecksum stored actual)
  | BS.take 4 bs /= BC.pack "HTRP" = Left BadMagic
  | otherwise = do
      _ ← first UnsupportedVersion (readAt FormatVersion Le16 bs 4)
      kind ← first UnsupportedKind (readAt PageKind Byte bs 6)
      code ← first UnsupportedTree (readAt TreeCode Byte bs 7)
      tree ← maybe (Left (UnsupportedTree code)) Right (treeFromCode code)
      let ArenaId arena = siArena ident
      if heldAt Expected Le64 bs 8 /= arena then Left WrongArena else Right ()
      if heldAt Expected Le64 bs 16 /= siSource ident then Left WrongSource else Right ()
      let no = PageNo (heldAt Expected Le64 bs 24)
      if no /= expected then Left (WrongPageNumber expected no) else Right ()
      if tagAt bs 33 /= 0 || heldAt Expected Le16 bs 38 /= 0 then Left NonZeroReserved else Right ()
      used ← first (BadUsedBytes . fromIntegral) (fromIntegral <$> readAt UsedBytes Le16 bs 36)
      count ← first (BadCount . fromIntegral) (fromIntegral <$> readAt EntryCount Le16 bs 34) ∷ Either PageError Int
      if BS.any (/= 0) (BS.take (pageChecksumOffset - used) (BS.drop used bs)) then Left NonZeroPadding else Right ()
      let payload = BS.take (used - pageHeaderBytes) (BS.drop pageHeaderBytes bs)
      (shape, entries) ← case kind of
        1 → level LeafLevel >> Right (LeafShape, payload)
        -- the changes held are one leaf
        2 → level InnerLevel >>= \n → if tree == TreePending then Left (BadLevel n) else Right (InnerShape, payload)
        _ → level LeafLevel >>= \n → if tree /= TreeRetire then Left (BadLevel n) else listed count payload
      result ← go tree no shape count entries (Seen Nothing 0 Nothing) start
      Right (PageHead tree (fromIntegral (heldAt InnerLevel Byte bs 32)) no shape count (BS.length payload), result)
  where
    stored = heldAt Expected Le32 bs pageChecksumOffset
    level field = bimap (BadLevel . fromIntegral) fromIntegral (readAt field Byte bs 32)
    actual = crc32c (BS.take pageChecksumOffset bs)
    listed count payload
      | BS.length payload /= 8 + 8 * count = Left (BadLength (BS.length payload))
      | otherwise = (\version → (ListShape version, BS.drop 8 payload)) <$> first (const MalformedValue) (readAt Version Le64 payload 0)
    go tree no shape = loop
      where
        loop 0 rest seen acc
          | BS.null rest = acc <$ soundEntries tree seen
          | otherwise = Left (BadLength (BS.length rest))
        loop n rest seen acc = do
          (entry, rest') ← nextEntry total no shape rest
          let !seen' = checkEntry (storeCells ident) tree total seen entry
              !acc' = step acc entry
          loop (n - 1 ∷ Int) rest' seen' acc'

-- | The first entry of a page's remaining bytes, its lengths and references checked, and the bytes after it.
nextEntry ∷ Word64 → PageNo → Shape → ByteString → Either PageError (Entry, ByteString)
nextEntry total self shape rest = case shape of
  LeafShape
    | BS.length rest < 2 → Left (BadLength (BS.length rest))
    | otherwise → do
        kl ← fromIntegral <$> first (KeyLength . fromIntegral) (readAt KeyBytes Byte rest 0)
        vl ← fromIntegral <$> first (ValueLength . fromIntegral) (readAt ValueBytes Byte rest 1)
        let size = kl + vl
            body = BS.drop 2 rest
        if 2 + size < minEntryBytes then Left (ValueLength vl) else Right ()
        if BS.length body < size then Left (BadLength (BS.length rest)) else Right ()
        Right (LeafEntry (BS.take kl body) (BS.take vl (BS.drop kl body)), BS.drop size body)
  InnerShape
    | BS.null rest → Left (BadLength 0)
    | otherwise → do
        kl ← fromIntegral <$> first (KeyLength . fromIntegral) (readAt KeyBytes Byte rest 0)
        let body = BS.drop 1 rest
        if BS.length body < kl + innerEntryTail then Left (BadLength (BS.length rest)) else Right ()
        child ← reference body kl
        Right (InnerEntry (BS.take kl body) (Child child (heldAt Expected Le32 body (kl + 8))), BS.drop (kl + innerEntryTail) body)
  ListShape _ → (\pg → (ListEntry pg, BS.drop 8 rest)) <$> reference rest 0
  where
    reference from off = do
      child ← bimap (BadReference . PageNo) PageNo (pageAt total Le64 from off)
      if child /= self then Right child else Left (BadReference child)

-- | Decode one page whole, with the list of its entries.
decodePage ∷ StoreIdentity → Word64 → PageNo → ByteString → Either PageError Page
decodePage ident total expected bs = do
  (page, entries) ← foldPage ident total expected bs (flip (:)) []
  let !body = case headShape page of
        LeafShape → let !es = inOrder (\case LeafEntry k v → Just (k, v); _ → Nothing) entries in Leaf es
        InnerShape → let !es = inOrder (\case InnerEntry k child → Just (k, child); _ → Nothing) entries in Inner es
        ListShape version → let !ps = inOrder (\case ListEntry pg → Just pg; _ → Nothing) entries in List version ps
  Right (Page (headTree page) (headLevel page) (headNo page) body)
  where
    inOrder ofShape = foldl' (\es entry → maybe es (: es) (ofShape entry)) []

-- | Decode and fully validate one page and keep none of its entries.
checkPage ∷ StoreIdentity → Word64 → PageNo → ByteString → Either PageError PageHead
checkPage ident total expected bs = fst <$> foldPage ident total expected bs const ()

-- | The body of a page buffer that 'decodePage' already validated, parsed again without
-- re-checking: a window keeps the validated buffer (4 KiB) and not a list of entries,
-- so its memory is the page and not a pointer structure around it.
bodyOfValid ∷ ByteString → Body
bodyOfValid bs = case heldAt PageKind Byte bs 6 of
  1 → Leaf (leaf count payload)
  2 → Inner (inner count payload)
  _ → List (heldAt Version Le64 payload 0) [PageNo (heldAt PageNumber Le64 payload (8 + 8 * i)) | i ← [0 .. count - 1]]
  where
    count = fromIntegral (heldAt EntryCount Le16 bs 34) ∷ Int
    used = fromIntegral (heldAt UsedBytes Le16 bs 36) ∷ Int
    payload = BS.take (used - pageHeaderBytes) (BS.drop pageHeaderBytes bs)
    leaf 0 _ = []
    leaf n p = case leafParts p of
      (k, v, rest) → (k, v) : leaf (n - 1 ∷ Int) rest
    inner 0 _ = []
    inner n p =
      let kl = fromIntegral (heldAt KeyBytes Byte p 0) ∷ Int
          body = BS.drop 1 p
       in (BS.take kl body, Child (PageNo (heldAt PageNumber Le64 body kl)) (heldAt Expected Le32 body (kl + 8))) : inner (n - 1 ∷ Int) (BS.drop (kl + innerEntryTail) body)

-- | The first entry of a leaf's bytes, and the bytes after it.
leafParts ∷ ByteString → (ByteString, ByteString, ByteString)
leafParts p = (BS.take kl body, BS.take vl (BS.drop kl body), BS.drop (kl + vl) body)
  where
    kl = fromIntegral (heldAt KeyBytes Byte p 0) ∷ Int
    vl = fromIntegral (heldAt ValueBytes Byte p 1) ∷ Int
    body = BS.drop 2 p

-- | A node's entries packed into one byte string (the form an overlay page is kept in):
-- leaf entries as @keyLen valueLen key value@, internal entries as @keyLen key tag
-- target(8)@ where the tag says whether the target is a committed page (0) or an
-- overlay page (1). One packed page costs its bytes and a small header, not a list
-- cell, a pair and two string headers per entry.
packBody ∷ Either [(ByteString, ByteString)] [(ByteString, (Word8, Word64, Word32))] → ByteString
packBody (Left es) = BS.concat [BS.concat [BS.pack [fromIntegral (BS.length k), fromIntegral (BS.length v)], k, v] | (k, v) ← es]
packBody (Right es) = BS.concat [BS.concat [BS.singleton (fromIntegral (BS.length k)), k, BS.singleton t, le64 c, le32 crc] | (k, (t, c, crc)) ← es]

-- | The inverse of 'packBody' for @count@ entries of the stated kind.
unpackBody ∷ Bool → Int → ByteString → Either [(ByteString, ByteString)] [(ByteString, (Word8, Word64, Word32))]
unpackBody isLeaf count0 payload0
  | isLeaf = Left (leaf count0 payload0)
  | otherwise = Right (inner count0 payload0)
  where
    leaf 0 _ = []
    leaf n p = case leafParts p of
      (k, v, rest) → (k, v) : leaf (n - 1 ∷ Int) rest
    inner 0 _ = []
    inner n p =
      let kl = fromIntegral (heldAt KeyBytes Byte p 0) ∷ Int
          target = BS.drop (kl + 1) p
       in (BS.take kl (BS.drop 1 p), (heldAt AnyNumber Byte target 0, heldAt PageNumber Le64 target 1, heldAt Expected Le32 target 9)) : inner (n - 1 ∷ Int) (BS.drop 13 target)

-- | Whether an internal page's separator is a well-formed key of its tree: a record tree's
-- key decodes (a column, level and category within the coordinate range), a free extent's key
-- is a page number, a retirement tree's key is a version or a retired page's marker and number.
-- A separator that is not would make a descent skip records that exist and answer absent.
validateSeparator ∷ RunCells → Word64 → TreeId → ByteString → Either PageError ()
validateSeparator cells total tree k = case tree of
  TreeFree → ok (BS.length k == 8 && isRight (pageAt total Be64 k 0))
  TreeRetire → ok (BS.length k == retireKeyBytes && (tagAt k 0 == tagOf retireEntryTag && isJust (storedAt Version Be64 k 1) || tagAt k 0 == tagOf retirePageTag && isRight (pageAt total Be64 k 1)))
  TreePending → ok (decodeBound k /= Nothing)
  TreeOrder | not (isAreaKey k) → ok (decodeBound k /= Nothing || decodeAreaGroup k /= Nothing || isAreaCellKey k)
  TreeWork → ok (decodeWorkKey k /= Nothing || privatePageOf total k /= Nothing || validFunctionKey cells k)
  -- the links tree's keys are a node's or a region's mark's
  TreeLinks → ok (decodeKey tree k /= Nothing || decodeMarkKey k /= Nothing)
  _ → ok (decodeKey tree k /= Nothing)
  where
    ok b = if b then Right () else Left MalformedKey

-- | One entry against the page it is in and the entry before it. Of several faults the page's is the first of the lowest rank: the order of the
-- keys (1), an entry in itself (2), then an entry beside its neighbour (3).
checkEntry ∷ RunCells → TreeId → Word64 → Seen → Entry → Seen
checkEntry cells tree total (Seen before room fault) entry = Seen (Just entry) room' (note 3 beside (note 2 itself (note 1 increasing fault)))
  where
    note rank found held = case found of
      Left why | maybe True ((> rank) . fst) held → Just (rank ∷ Int, why)
      _ → held
    ordered earlier later = if earlier < later then Right () else Left KeyOrder
    increasing = case (before, entry) of
      (Just (LeafEntry a _), LeafEntry b _) → ordered a b
      (Just (InnerEntry a _), InnerEntry b _) → ordered a b
      (Just (ListEntry a), ListEntry b) → ordered a b
      _ → Right ()
    itself = case entry of
      LeafEntry k v
        | tree /= TreeWork → validateEntry cells tree total k v
        | validWorkEntry (cellsPalette cells) total k v || validFunctionEntry cells k v → Right ()
        | otherwise → Left MalformedValue
      -- a separator is a key of the tree it indexes (the least key its child may hold)
      InnerEntry k _ → validateSeparator cells total tree k
      ListEntry _ → Right ()
    beside = case (before, entry) of
      (Just (LeafEntry ka va), LeafEntry kb vb)
        | tree == TreeRuns → runOk (ka, va) (kb, vb)
        | tree == TreeFree → freeOk (ka, va) kb
      _ → Right ()
    !room' = case entry of
      LeafEntry _ v | tree == TreePending → room + maybe 0 (changeRoom . toInteger) (decodeBoundChange v)
      _ → room
    -- Runs of one column are disjoint, and two that touch carry different values, the cell payload and the node rule
    -- together: runs that agree in both are coalesced.
    runOk (ka, va) (kb, vb) = do
      ka' ← maybe (Left MalformedKey) Right (decodeKey TreeRuns ka)
      kb' ← maybe (Left MalformedKey) Right (decodeKey TreeRuns kb)
      va' ← maybe (Left MalformedValue) Right (decodeValue cells ka' va)
      vb' ← maybe (Left MalformedValue) Right (decodeValue cells kb' vb)
      case (ka', kb') of
        (KeyRun ca lo1, KeyRun cb lo2)
          | ca == cb
          , Just (hi, ra) ← recordRun va'
          , Just (_, rb) ← recordRun vb' →
              if lo2 < hi || (lo2 == hi && touchingRunsJoin True ca lo1 ra lo2 rb) then Left KeyOrder else Right ()
        _ → Right ()
    -- Free extents are disjoint and coalesced: a gap separates neighbours.
    freeOk (ka, va) kb = case (decodeFree total ka va, BS.length kb == 8) of
      (Just (s, l), True) | heldAt PageNumber Be64 kb 0 <= s + l → Left KeyOrder
      _ → Right ()

-- | The verdict on a page's entries once every one was seen.
soundEntries ∷ TreeId → Seen → Either PageError ()
soundEntries tree (Seen _ room fault) = case fault of
  Just (_, why) → Left why
  Nothing | tree == TreePending, room > maxPendingEntries → Left MalformedValue
  Nothing → Right ()
