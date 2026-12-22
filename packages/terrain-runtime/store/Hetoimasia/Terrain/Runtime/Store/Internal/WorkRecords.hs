-- | The byte form of a closure's private records, the entries of 'TreeWork'.
--
-- A key is the tag of its kind and the ordered bytes of what it names, so the order of the bytes is the order of 'WorkKey'. The
-- control record is longer than a value may be: it is written as 'progressChunks' values of 'progressChunkBytes', the last padded with
-- zeros, under one key each, so a write always replaces all of it.
--
-- @
-- key  0 chunk(8)                                         9
--      1 box(24)        2 x(8) y(8) level(8)             25
--      3 position(8)                                      9
--      4 box(24)        7 box(24)                        25
--      5 node(52)       6 node(52)                       53
--      8 kind(1) record-key                         10 .. 54
--      9 page(8)        10 page(8)                        9   -- a page the candidate made; a page of the base it replaced, whatever the build is over
--      11, 12                                                  -- work over function ground ("FunctionWork"), read by none of these
-- val  a chunk of the control record                     64
--      0 | 1 box(24)                                1 .. 25   -- a domain box, and its class once labelled
--      box(24)                                           24   -- a queued box
--      flags(1)                                           1   -- a tally: known 1, gains 2
--      number(8)                                          8
--      0                                                  1   -- a dissolved root, a gaining class
--      zeros                                              4   -- an output that deletes, a page
--      the record's own value                        9 .. 64   -- an output that writes
-- @
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords
  ( encodeWorkKey
  , decodeWorkKey
  , encodeWork
  , decodeWork
  , progressChunks
  , progressKeys
  , validWorkEntry
  , storableWork
  , packRequest
  , PrivatePage (..)
  , privatePageKey
  , privatePageOf
  , privatePageMark
  , noRecord
  , progressChunkBytes

    -- * Codecs, for the work over function ground ("Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork")
  , Codec (..)
  , as
  , (&.)
  , number
  , ranged
  , word
  , tag
  , only
  , flag
  , tile
  , authority
  , whole
  ) where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS hiding (head, index, last, uncons, unpack, unsnoc)
import Data.ByteString.Short (ShortByteString, toShort)
import Data.Int (Int64)
import Data.Maybe (isJust)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell, Column)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Discovery.Stored
import Hetoimasia.Terrain.Palette (Palette, mkPackedBits, packCell, packedBits, unpackCell)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Encoding (..), Field (..), Tag, encodedBytes, fieldRange, pageAt, storedAt, tagAt, tagOf, written)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
import Hetoimasia.Terrain.Shape (cornerMaskValue, mkCornerMask)

-- ---------------------------------------------------------------------------
-- Codecs

-- | Both directions of one type's bytes.
data Codec a = Codec
  { put ∷ a → ByteString
  , get ∷ ByteString → Maybe (a, ByteString)
  }

fixed ∷ Int → (a → ByteString) → (ByteString → Maybe a) → Codec a
fixed size to from = Codec to $ \bs → do
  guard (BS.length bs >= size)
  a ← from (BS.take size bs)
  Just (a, BS.drop size bs)

as ∷ (b → a) → (a → b) → Codec a → Codec b
as to from c = Codec (put c . to) (\bs → (\(a, rest) → (from a, rest)) <$> get c bs)

infixr 5 &.

(&.) ∷ Codec a → Codec b → Codec (a, b)
a &. b = Codec (\(x, y) → put a x <> put b y) $ \bs → do
  (x, rest) ← get a bs
  (y, rest') ← get b rest
  Just ((x, y), rest')

-- | A number in its field's range.
number ∷ Integral n ⇒ Field → Encoding n → Codec n
number field encoding = fixed (encodedBytes encoding) (written encoding) (\bs → storedAt field encoding bs 0)

ranged ∷ Field → Codec Int
ranged field = as fromIntegral fromIntegral (number field Biased)

word ∷ Field → Codec Word64
word field = number field Be64

-- | What a value is. Its bytes are written by whoever writes the value.
tag ∷ ByteString → Maybe (Tag, ByteString)
tag bs = if BS.null bs then Nothing else Just (tagAt bs 0, BS.drop 1 bs)

-- | A codec that reads back only what passes.
only ∷ (a → Bool) → Codec a → Codec a
only ok c = c {get = \bs → get c bs >>= \r → if ok (fst r) then Just r else Nothing}

-- | Three coordinates of a tile. A search may be made with any; only a tile's are read back.
place ∷ Codec (Int64, Int64, Int64)
place = triple Level

triple ∷ Field → Codec (Int64, Int64, Int64)
triple field = as (\(x, y, z) → (x, (y, z))) (\(x, (y, z)) → (x, y, z)) (number field Biased &. number field Biased &. number field Biased)

-- | A level, or the end past the last.
level ∷ Codec Int64
level = number LevelEnd Biased

-- | A place in a build's queue.
queued ∷ Codec Word64
queued = word QueuePlace

flag ∷ Codec Bool
flag = fixed 1 (BS.singleton . fromIntegral . fromEnum) (`flagAt` 0)

optional ∷ Codec a → Codec (Maybe a)
optional c = Codec (maybe (BS.singleton 0) (BS.cons 1 . put c)) $ \bs →
  get flag bs >>= \case
    (False, rest) → Just (Nothing, rest)
    (True, rest) → (\(a, rest') → (Just a, rest')) <$> get c rest

tile ∷ Codec TileCoord
tile = fixed 24 tileBytes (`getTile` 0)

column ∷ Codec Column
column = fixed 16 columnBytes (`getColumn` 0)

node ∷ Codec Node
node = fixed 52 nodeBytes getNode

box ∷ Codec BoxKey
box = as (\(BoxKey z y x) → (z, y, x)) (\(z, y, x) → BoxKey z y x) (triple Level)

area ∷ Codec Area
area = only (\(Area lower upper _) → areaEnds lower upper) (as (\(Area lower upper name) → (lower, (upper, name))) (\(lower, (upper, name)) → Area lower upper name) (tile &. triple LevelEnd &. node))

-- | A record key under the tag of its kind, in the order of 'RecordKey'.
recordKey ∷ Codec RecordKey
recordKey = Codec (\k → BS.cons (kind k) (encodeKey k)) $ \bs → do
  (kindTag, rest) ← tag bs
  (tree, size) ← lookup kindTag [(0, (TreeRuns, 24)), (1, (TreeLinks, 52)), (2, (TreeTodo, 8)), (3, (TreeOrder, 25))]
  guard (BS.length rest >= size)
  key ← decodeKey tree (BS.take size rest)
  guard (tagOf (kind key) == kindTag)
  Just (key, BS.drop size rest)
  where
    -- a closure works over a recipe, so its records never name a chunk of a function source: such a key has a tag no reader accepts
    kind = \case KeyRun _ _ → 0; KeyLink _ → 1; KeyTodo _ → 2; KeyArea _ → 3; KeyProcessed _ → 0xFF; KeyWanted _ → 0xFF

-- | A cell by the arena's palette. One the palette does not assign is a word no packed cell has, which no reader accepts.
cell ∷ Palette → Codec Cell
cell palette = fixed 3 (either (const (BS.pack [0xFF, 0xFF, 0xFF])) (packed24 . packedBits) . packCell palette) $ \bs → do
  packed ← storedAt PackedCell Be24 bs 0 >>= either (const Nothing) Just . mkPackedBits
  either (const Nothing) Just (unpackCell palette packed)

runValue ∷ Palette → Codec RunValue
runValue palette = as (\(RunValue body origin) → (body, origin)) (uncurry RunValue) (runBody &. optional node)
  where
    runBody = Codec toBytes $ \bs →
      tag bs >>= \case
        (0, rest) → Just (BodyAir, rest)
        (1, rest) → do
          (m, rest') ← get (number CornerMask Byte) rest
          mask ← either (const Nothing) Just (mkCornerMask (fromIntegral m))
          Just (BodyMask mask, rest')
        (2, rest) → (\(c, rest') → (BodyExact c, rest')) <$> get (cell palette) rest
        (3, rest) → Just (BodySource, rest)
        _ → Nothing
    toBytes = \case
      BodyAir → BS.singleton 0
      BodyMask mask → BS.pack [1, fromIntegral (cornerMaskValue mask)]
      BodyExact c → BS.cons 2 (put (cell palette) c)
      BodySource → BS.singleton 3

open ∷ Palette → Codec Open
open palette = only (\(Open _ lo hi piece) → lo < hi && case piece of PieceAir _ → True; PieceRun value → validRun lo hi value) $ as (\(Open col lo hi piece) → (col, (lo, (hi, piece)))) (\(col, (lo, (hi, piece))) → Open col lo hi piece) (column &. level &. level &. pieceC)
  where
    pieceC = Codec (\case PieceAir name → BS.cons 0 (put node name); PieceRun value → BS.cons 1 (put (runValue palette) value)) $ \bs →
      tag bs >>= \case
        (0, rest) → (\(name, rest') → (PieceAir name, rest')) <$> get node rest
        (1, rest) → (\(value, rest') → (PieceRun value, rest')) <$> get (runValue palette) rest
        _ → Nothing

phase ∷ Palette → Codec Phase
phase palette = Codec to from
  where
    to = \case
      Seed index step tailAt → tagged 0 (ranged RequestEntry &. ranged CellOrFace &. queued) (index, (step, tailAt))
      Walk headAt tailAt face → tagged 1 (queued &. queued &. ranged BoxFace) (headAt, (tailAt, face))
      Scan after → tagged 2 (optional box) after
      Label lowest headAt tailAt face → tagged 3 (box &. queued &. queued &. ranged CellOrFace) (lowest, (headAt, (tailAt, face)))
      OldAreas after → tagged 4 (optional recordKey) after
      DeadArea old at → tagged 5 (area &. box) (old, at)
      ProbeArea old at → tagged 6 (area &. box) (old, at)
      SplitArea old at → tagged 7 (area &. box) (old, at)
      NewAreas after building → tagged 8 (optional box &. optional area) (after, building)
      Runs from' building → tagged 9 (optional (column &. level) &. optional (open palette)) (from', building)
      Todos next → tagged 10 (word AnyNumber) next
      Roots after → tagged 11 (optional node) after
      Links after → tagged 12 (optional recordKey) after
      SourceCheck name cursor member' at → tagged 13 (node &. optional recordKey &. ranged SourceMember &. optional box) (name, (cursor, (member', at)))
      Counts after → tagged 14 (optional node) after
      Complete → BS.singleton 15
    tagged t c a = BS.cons t (put c a)
    -- a cursor outside its range is not one the code writes: the record is refused where it is read
    from = get (only inOrder (Codec to parsed))
    inOrder = \case
      Walk headAt tailAt _ → headAt <= tailAt
      Label _ headAt tailAt _ → headAt <= tailAt
      _ → True
    parsed bs =
      tag bs >>= \case
        (0, rest) → with rest (ranged RequestEntry &. ranged CellOrFace &. queued) (\(index, (step, tailAt)) → Seed index step tailAt)
        (1, rest) → with rest (queued &. queued &. ranged BoxFace) (\(headAt, (tailAt, face)) → Walk headAt tailAt face)
        (2, rest) → with rest (optional box) Scan
        (3, rest) → with rest (box &. queued &. queued &. ranged CellOrFace) (\(lowest, (headAt, (tailAt, face))) → Label lowest headAt tailAt face)
        (4, rest) → with rest (optional recordKey) OldAreas
        (5, rest) → with rest (area &. box) (uncurry DeadArea)
        (6, rest) → with rest (area &. box) (uncurry ProbeArea)
        (7, rest) → with rest (area &. box) (uncurry SplitArea)
        (8, rest) → with rest (optional box &. optional area) (uncurry NewAreas)
        (9, rest) → with rest (optional (column &. level) &. optional (open palette)) (uncurry Runs)
        (10, rest) → with rest (word AnyNumber) Todos
        (11, rest) → with rest (optional node) Roots
        (12, rest) → with rest (optional recordKey) Links
        (13, rest) → with rest (node &. optional recordKey &. ranged SourceMember &. optional box) (\(name, (cursor, (member', at))) → SourceCheck name cursor member' at)
        (14, rest) → with rest (optional node) Counts
        (15, rest) → Just (Complete, rest)
        _ → Nothing
    with ∷ ByteString → Codec a → (a → Phase) → Maybe (Phase, ByteString)
    with rest c make = (\(a, rest') → (make a, rest')) <$> get c rest

-- | The control record: at most 305 bytes, with two entries and the longest phase.
progress ∷ Palette → Codec ClosureProgress
progress palette =
  as
    (\p → (progressBase p, (progressEntries p, (counts p, (digests p, progressPhase p)))))
    ( \(base, (asked, ((held, (grown, (delta, (writes, (changed, gained))))), ((digest, (gainDigest, consumed)), at)))) →
        ClosureProgress base asked at held grown delta writes changed gained digest gainDigest consumed
    )
    (authority &. entries palette &. (ranged PrivateBytes &. ranged GrownBytes &. ranged OutputBytes &. ranged Outputs &. ranged ChangedCells &. ranged GainedClasses) &. (word AnyNumber &. word AnyNumber &. word FinishedObligations) &. phase palette)
  where
    counts p = (progressBytes p, (progressGrown p, (progressDelta p, (progressWrites p, (progressChanged p, progressGained p)))))
    digests p = (progressDigest p, (progressGainDigest p, progressConsumed p))

authority ∷ Codec Authority
authority =
  as
    (\(Authority (ArenaId arena) (Revision content) (Revision knowledge) (Revision store)) → (arena, (content, (knowledge, store))))
    (\(arena, (content, (knowledge, store))) → Authority (ArenaId arena) (Revision content) (Revision knowledge) (Revision store))
    (word AnyNumber &. word AnyNumber &. word AnyNumber &. word AnyNumber)

-- | The cells of a request, one or two.
entries ∷ Palette → Codec [CellReplacement]
entries palette = Codec (\es → BS.cons (fromIntegral (length es)) (BS.concat (map (put replacement) es))) $ \bs →
  get (number RequestCells Byte) bs >>= \(n, rest) → if n == 1 then (\(a, rest') → ([a], rest')) <$> get replacement rest else (\((a, b), rest') → ([a, b], rest')) <$> get (replacement &. replacement) rest
  where
    replacement = as (\(CellReplacement at observed final) → (at, (observed, final))) (\(at, (observed, final)) → CellReplacement at observed final) (tile &. cell palette &. cell palette)

-- | A request as the root set keeps it: at most 61 bytes, whatever its materials are called.
packRequest ∷ Palette → [CellReplacement] → ShortByteString
packRequest palette = toShort . put (entries palette)

-- ---------------------------------------------------------------------------
-- Keys and values

-- | The bytes of each value the control record takes: 64, the value limit it was laid out under, kept when the page's value limit
-- rose to 72 (D-19 as amended), so the record's format does not change with it.
progressChunkBytes ∷ Int
progressChunkBytes = 64

-- | How many values the control record takes.
progressChunks ∷ Int
progressChunks = fromInteger (snd (fieldRange ProgressChunk)) + 1

-- | The keys of the control record's values, in order.
progressKeys ∷ [ByteString]
progressKeys = [BS.cons 0 (be64 (fromIntegral i)) | i ← [0 .. progressChunks - 1]]

-- | The ordered bytes of a private key; those of the control record are the first of 'progressKeys'.
encodeWorkKey ∷ WorkKey → ByteString
encodeWorkKey = \case
  WorkProgress → BS.cons 0 (be64 0)
  WorkBox at → BS.cons 1 (put box at)
  WorkColumn x y z → BS.cons 2 (put place (x, y, z))
  WorkQueue n → BS.cons 3 (be64 n)
  WorkClass at → BS.cons 4 (put box at)
  WorkCount name → BS.cons 5 (nodeBytes name)
  WorkDissolved name → BS.cons 6 (nodeBytes name)
  WorkGain at → BS.cons 7 (put box at)
  WorkOutput key → BS.cons 8 (put recordKey key)

decodeWorkKey ∷ ByteString → Maybe WorkKey
decodeWorkKey bs = do
  (kind, rest) ← tag bs
  case kind of
    0 → whole (word ProgressChunk) rest (const WorkProgress)
    1 → whole box rest WorkBox
    2 → whole place rest (\(x, y, z) → WorkColumn x y z)
    3 → whole queued rest WorkQueue
    4 → whole box rest WorkClass
    5 → whole node rest WorkCount
    6 → whole node rest WorkDissolved
    7 → whole box rest WorkGain
    8 → whole recordKey rest WorkOutput
    _ → Nothing

whole ∷ Codec a → ByteString → (a → b) → Maybe b
whole c bs make = case get c bs of
  Just (a, rest) | BS.null rest → Just (make a)
  _ → Nothing

-- | The entries a private record is written as. 'Nothing' deletes every one of them.
encodeWork ∷ Palette → WorkKey → Maybe WorkRecord → [(ByteString, Maybe ByteString)]
encodeWork palette key record = case key of
  WorkProgress → zip progressKeys (maybe (repeat Nothing) (map Just . chunks . padded) bytes)
  _ → [(encodeWorkKey key, bytes)]
  where
    bytes = value <$> record
    padded bs = bs <> BS.replicate (progressChunks * progressChunkBytes - BS.length bs) 0
    chunks bs = [BS.take progressChunkBytes (BS.drop (i * progressChunkBytes) bs) | i ← [0 .. progressChunks - 1]]
    value = \case
      WorkState p → put (progress palette) p
      WorkMark → BS.singleton 0
      WorkMember held → put (optional box) held
      WorkWaiting at → put box at
      WorkCounted (Tally known gains) → BS.singleton (fromIntegral (fromEnum known + 2 * fromEnum gains))
      WorkNumber n → be64 n
      WorkWrites record' → maybe noRecord (encodeValue (ordinaryCells palette)) record'

-- | Whether the private pages can hold a record: a control record whose every cell, and an output whose record, has a form that reads back.
-- Exact corner contents have none, whatever the store takes, for a build works over a recipe. One that cannot be held is refused before
-- it is planned: its bytes would be read as malformed, never as a deletion or another record.
storableWork ∷ Palette → WorkRecord → Bool
storableWork palette = \case
  WorkState p → (fst <$> get (progress palette) (put (progress palette) p)) == Just p
  WorkWrites record → maybe True (storableRecord (ordinaryCells palette)) record
  _ → True

-- | The private record a key's value bytes hold; the control record's are its chunks joined in order.
decodeWork ∷ Palette → WorkKey → ByteString → Maybe WorkRecord
decodeWork palette key bs = case key of
  WorkProgress → do
    (p, rest) ← get (progress palette) bs
    guard (BS.length bs == progressChunks * progressChunkBytes && BS.all (== 0) rest)
    Just (WorkState p)
  WorkBox _ → whole (optional box) bs WorkMember
  WorkColumn {} → mark
  WorkQueue _ → whole box bs WorkWaiting
  WorkClass _ | BS.length bs == 1 → WorkCounted <$> lookup (tagAt bs 0) [(0, Tally False False), (1, Tally True False), (2, Tally False True), (3, Tally True True)]
  WorkCount _ → whole (word CountedLinks) bs WorkNumber
  WorkDissolved _ → mark
  WorkGain _ → mark
  WorkOutput k
    | bs == noRecord → Just (WorkWrites Nothing)
    | otherwise → WorkWrites . Just <$> decodeValue (ordinaryCells palette) k bs
  _ → Nothing
  where
    mark = if bs == BS.singleton 0 then Just WorkMark else Nothing

-- | Which of the pages a build answers for a page is.
data PrivatePage
  = -- | Written for the candidate: no committed or pinned tree reaches it.
    PageMade
  | -- | A page of the base the candidate no longer reaches.
    PageReplaced
  deriving stock (Eq, Show, Enum, Bounded)

privatePageKey ∷ PrivatePage → PageNo → ByteString
privatePageKey kind (PageNo n) = BS.cons (9 + fromIntegral (fromEnum kind)) (be64 n)

privatePageOf ∷ Word64 → ByteString → Maybe (PrivatePage, PageNo)
privatePageOf total k
  | BS.length k == 9 = do
      kind ← lookup (tagAt k 0) [(9, PageMade), (10, PageReplaced)]
      either (const Nothing) (Just . (kind,) . PageNo) (pageAt total Be64 k 1)
  | otherwise = Nothing

-- | The value of a page's entry.
privatePageMark ∷ ByteString
privatePageMark = noRecord

-- | What an entry holds that has no more to say, where its key is short ('minEntryBytes'). No record is encoded so.
noRecord ∷ ByteString
noRecord = BS.replicate 4 0

-- | Whether an entry of 'TreeWork' has a key and a value its kind takes, with the page space a marked page lies in.
validWorkEntry ∷ Palette → Word64 → ByteString → ByteString → Bool
validWorkEntry palette total k v = case decodeWorkKey k of
  _ | isJust (privatePageOf total k) → v == privatePageMark
  Just WorkProgress → BS.length v == progressChunkBytes
  Just key → decodeWork palette key v /= Nothing
  Nothing → False
