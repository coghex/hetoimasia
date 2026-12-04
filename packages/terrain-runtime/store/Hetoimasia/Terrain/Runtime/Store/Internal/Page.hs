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
-- name together, since runs that agree in both are coalesced) and the free extents (disjoint and coalesced). A format version other than 3, versions 1 and 2 included,
-- is refused: there is no reader of an older one.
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
  , decodePage
  , bodyOfValid
  , packBody
  , unpackBody
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Word (Word32, Word64, Word8)
import Hetoimasia.Terrain.Discovery (RecordKey (..), recordRun, touchingRunsJoin)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Crc32c (crc32c)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Field (..), changeRoom, maxPendingEntries, within)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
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

-- | Decode and fully validate one page. The arguments are the identity the page
-- must be bound to, the number of pages in the page space (the bound of every
-- reference), the page number it was read for, and the bytes.
decodePage ∷ StoreIdentity → Word64 → PageNo → ByteString → Either PageError Page
decodePage ident total expected bs
  | BS.length bs < pageSize = Left (ShortPage (BS.length bs))
  | BS.length bs > pageSize = Left (OversizedPage (BS.length bs))
  | stored /= actual = Left (BadChecksum stored actual)
  | BS.take 4 bs /= BC.pack "HTRP" = Left BadMagic
  | version /= formatVersion = Left (UnsupportedVersion version)
  | otherwise = do
      kind ← if rawKind >= 1 && rawKind <= 3 then Right rawKind else Left (UnsupportedKind rawKind)
      tree ← maybe (Left (UnsupportedTree rawTree)) Right (treeFromCode rawTree)
      let ArenaId arena = siArena ident
      if getLe64 bs 8 /= arena then Left WrongArena else Right ()
      if getLe64 bs 16 /= siSource ident then Left WrongSource else Right ()
      let no = PageNo (getLe64 bs 24)
      if no /= expected then Left (WrongPageNumber expected no) else Right ()
      if BS.index bs 33 /= 0 || getLe16 bs 38 /= 0 then Left NonZeroReserved else Right ()
      let level = fromIntegral (BS.index bs 32) ∷ Int
          count = fromIntegral (getLe16 bs 34) ∷ Int
          used = fromIntegral (getLe16 bs 36) ∷ Int
      if not (within UsedBytes used) then Left (BadUsedBytes used) else Right ()
      if not (within EntryCount count) then Left (BadCount count) else Right ()
      if BS.any (/= 0) (BS.take (pageChecksumOffset - used) (BS.drop used bs)) then Left NonZeroPadding else Right ()
      let payload = BS.take (used - pageHeaderBytes) (BS.drop pageHeaderBytes bs)
      body ← case kind of
        1 → do
          if level /= 0 then Left (BadLevel level) else Right ()
          Leaf <$> leafEntries count payload
        2 → do
          -- the changes held are one leaf
          if not (within InnerLevel level) || tree == TreePending then Left (BadLevel level) else Right ()
          Inner <$> innerEntries no count payload
        _ → do
          if level /= 0 || tree /= TreeRetire then Left (BadLevel level) else Right ()
          uncurry List <$> listEntries no count payload
      let page = Page tree level no body
      validateBody (siPalette ident) tree total page
      Right page
  where
    stored = getLe32 bs pageChecksumOffset
    actual = crc32c (BS.take pageChecksumOffset bs)
    version = getLe16 bs 4
    rawKind = BS.index bs 6
    rawTree = BS.index bs 7
    leafEntries n payload = go n payload []
      where
        go 0 rest acc
          | BS.null rest = Right (reverse acc)
          | otherwise = Left (BadLength (BS.length rest))
        go k rest acc = case BS.unpack (BS.take 2 rest) of
          [kl, vl]
            | not (within KeyBytes kl) → Left (KeyLength (fromIntegral kl))
            | not (within ValueBytes vl) || 2 + fromIntegral kl + fromIntegral vl < minEntryBytes → Left (ValueLength (fromIntegral vl))
            | BS.length rest < 2 + fromIntegral kl + fromIntegral vl → Left (BadLength (BS.length rest))
            | otherwise →
                let body = BS.drop 2 rest
                    key = BS.take (fromIntegral kl) body
                    val = BS.take (fromIntegral vl) (BS.drop (fromIntegral kl) body)
                 in go (k - 1 ∷ Int) (BS.drop (fromIntegral kl + fromIntegral vl) body) ((key, val) : acc)
          _ → Left (BadLength (BS.length rest))
    innerEntries self n payload = go n payload []
      where
        go 0 rest acc
          | BS.null rest = Right (reverse acc)
          | otherwise = Left (BadLength (BS.length rest))
        go k rest acc = case BS.uncons rest of
          Just (kl, body)
            | not (within KeyBytes kl) → Left (KeyLength (fromIntegral kl))
            | BS.length body < fromIntegral kl + innerEntryTail → Left (BadLength (BS.length rest))
            | otherwise →
                let key = BS.take (fromIntegral kl) body
                    child = PageNo (getLe64 body (fromIntegral kl))
                    crc = getLe32 body (fromIntegral kl + 8)
                 in if refOk self child
                      then go (k - 1 ∷ Int) (BS.drop (fromIntegral kl + innerEntryTail) body) ((key, Child child crc) : acc)
                      else Left (BadReference child)
          Nothing → Left (BadLength 0)
    listEntries self n payload
      | BS.length payload /= 8 + 8 * n = Left (BadLength (BS.length payload))
      | not (within Version (getLe64 payload 0)) = Left MalformedValue
      | otherwise =
          let ps = [PageNo (getLe64 payload (8 + 8 * i)) | i ← [0 .. n - 1]]
           in case filter (not . refOk self) ps of
                (bad : _) → Left (BadReference bad)
                [] → Right (getLe64 payload 0, ps)
    refOk self child@(PageNo c) = child /= self && c < total

-- | The body of a page buffer that 'decodePage' already validated, parsed again without
-- re-checking: a window keeps the validated buffer (4 KiB) and not a list of entries,
-- so its memory is the page and not a pointer structure around it.
bodyOfValid ∷ ByteString → Body
bodyOfValid bs = case BS.index bs 6 of
  1 → Leaf (leaf count payload)
  2 → Inner (inner count payload)
  _ → List (getLe64 payload 0) [PageNo (getLe64 payload (8 + 8 * i)) | i ← [0 .. count - 1]]
  where
    count = fromIntegral (getLe16 bs 34) ∷ Int
    used = fromIntegral (getLe16 bs 36) ∷ Int
    payload = BS.take (used - pageHeaderBytes) (BS.drop pageHeaderBytes bs)
    leaf 0 _ = []
    leaf n p = case BS.unpack (BS.take 2 p) of
      [kl, vl] →
        let body = BS.drop 2 p
            k = BS.take (fromIntegral kl) body
            v = BS.take (fromIntegral vl) (BS.drop (fromIntegral kl) body)
         in (k, v) : leaf (n - 1 ∷ Int) (BS.drop (fromIntegral kl + fromIntegral vl) body)
      _ → []
    inner 0 _ = []
    inner n p = case BS.uncons p of
      Just (kl, body) →
        (BS.take (fromIntegral kl) body, Child (PageNo (getLe64 body (fromIntegral kl))) (getLe32 body (fromIntegral kl + 8))) : inner (n - 1 ∷ Int) (BS.drop (fromIntegral kl + innerEntryTail) body)
      Nothing → []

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
    leaf n p = case BS.unpack (BS.take 2 p) of
      [kl, vl] →
        let body = BS.drop 2 p
            k = BS.take (fromIntegral kl) body
            v = BS.take (fromIntegral vl) (BS.drop (fromIntegral kl) body)
         in (k, v) : leaf (n - 1 ∷ Int) (BS.drop (fromIntegral kl + fromIntegral vl) body)
      _ → []
    inner 0 _ = []
    inner n p = case BS.uncons p of
      Just (kl, body) →
        let k = BS.take (fromIntegral kl) body
            rest = BS.drop (fromIntegral kl) body
         in case BS.uncons rest of
              Just (t, tgt) → (k, (t, getLe64 tgt 0, getLe32 tgt 8)) : inner (n - 1 ∷ Int) (BS.drop 12 tgt)
              Nothing → []
      Nothing → []

-- | Whether an internal page's separator is a well-formed key of its tree: a record tree's
-- key decodes (a column, level and category within the coordinate range), a free extent's key
-- is a page number, a retirement tree's key is a version or a retired page's marker and number.
-- A separator that is not would make a descent skip records that exist and answer absent.
validateSeparator ∷ TreeId → ByteString → Either PageError ()
validateSeparator tree k = case tree of
  TreeFree → ok (BS.length k == 8 && within PageNumber (getBe64 k 0))
  TreeRetire → ok (BS.length k == retireKeyBytes && (BS.index k 0 == retireEntryTag && within Version (getBe64 k 1) || BS.index k 0 == retirePageTag && within PageNumber (getBe64 k 1)))
  TreePending → ok (decodeBound k /= Nothing)
  TreeOrder | not (isAreaKey k) → ok (decodeBound k /= Nothing || decodeAreaGroup k /= Nothing || isAreaCellKey k)
  TreeWork → ok (decodeWorkKey k /= Nothing || privatePageOf k /= Nothing)
  _ → ok (decodeKey tree k /= Nothing)
  where
    ok b = if b then Right () else Left MalformedKey

-- | The structure inside a decoded page: ordering and the checks that need only
-- the page itself.
validateBody ∷ Palette → TreeId → Word64 → Page → Either PageError ()
validateBody palette tree total (Page _ _ _ body) = case body of
  Leaf es → do
    increasing (map fst es)
    mapM_ (uncurry entry) es
    adjacent tree es
  Inner es → do
    increasing (map fst es)
    -- a separator is a key of the tree it indexes (the least key its child may hold)
    mapM_ (validateSeparator tree . fst) es
  List _ ps → if and (zipWith (<) ps (drop 1 ps)) then Right () else Left KeyOrder
  where
    entry k v
      | tree /= TreeWork = validateEntry palette tree total k v
      | validWorkEntry palette total k v = Right ()
      | otherwise = Left MalformedValue
    increasing ks = if and (zipWith (<) ks (drop 1 ks)) then Right () else Left KeyOrder
    adjacent TreeRuns es = pairs runOk es
    adjacent TreeFree es = pairs freeOk es
    adjacent TreePending es = if sum [maybe 0 (changeRoom . toInteger) (decodeBoundChange v) | (_, v) ← es] <= maxPendingEntries then Right () else Left MalformedValue
    adjacent _ _ = Right ()
    pairs f es = case es of
      (a : b : rest) → f a b >> pairs f (b : rest)
      _ → Right ()
    -- Runs of one column are disjoint, and two that touch carry different values, the cell payload and the node rule
    -- together: runs that agree in both are coalesced.
    runOk (ka, va) (kb, vb) = do
      ka' ← maybe (Left MalformedKey) Right (decodeKey TreeRuns ka)
      kb' ← maybe (Left MalformedKey) Right (decodeKey TreeRuns kb)
      va' ← maybe (Left MalformedValue) Right (decodeValue palette ka' va)
      vb' ← maybe (Left MalformedValue) Right (decodeValue palette kb' vb)
      case (ka', kb') of
        (KeyRun ca lo1, KeyRun cb lo2)
          | ca == cb
          , Just (hi, ra) ← recordRun va'
          , Just (_, rb) ← recordRun vb' →
              if lo2 < hi || (lo2 == hi && touchingRunsJoin True ca lo1 ra lo2 rb) then Left KeyOrder else Right ()
        _ → Right ()
    -- Free extents are disjoint and coalesced: a gap separates neighbours.
    freeOk (ka, va) (kb, _) = case (decodeFree total ka va, BS.length kb == 8) of
      (Just (s, l), True) | getBe64 kb 0 <= s + l → Left KeyOrder
      _ → Right ()
