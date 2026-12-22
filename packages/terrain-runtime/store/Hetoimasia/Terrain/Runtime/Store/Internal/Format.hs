-- | The constants, identities and failures of the temporary store's private page
-- format. Nothing here performs an effect.
--
-- The format is an internal session format: it is not a game-save schema, is not
-- written by @Show@ or read by @Read@, and is never read by another run. The page
-- layout is documented with the codec ("Hetoimasia.Terrain.Runtime.Store.Internal.Page").
--
-- State, ownership and lifetime: none. Plain immutable values.
module Hetoimasia.Terrain.Runtime.Store.Internal.Format
  ( -- * Sizes
    pageSize
  , pageSizeW
  , pageHeaderBytes
  , pageChecksumOffset
  , pagePayloadBytes
  , formatVersion
  , maxKeyBytes
  , minKeyBytes
  , minEntryBytes
  , worstUpdatePages
  , windowPageOverhead
  , retireKeyBytes
  , retireEntryTag
  , retirePageTag
  , retireEntryValueBytes
  , maxValueBytes
  , maxEntryBytes
  , maxLevel
  , maxListPages
  , maxTxnPages
  , maxTxnBytes
  , minNodeBytes
  , underFull
  , probeBytes

    -- * Identities
  , PageNo (..)
  , TreeId (..)
  , allTrees
  , recordTrees
  , bookkeepingTrees
  , treeCode
  , treeFromCode
  , StoreIdentity (..)
  , ExactCorners (..)
  , RunCells
  , ordinaryCells
  , storeCells
  , cellsPalette
  , cellsExactCorners
  , evaluated

    -- * Failures
  , PageError (..)
  ) where

import Data.Word (Word16, Word32, Word64, Word8)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency (ArenaId)

-- | Every page is exactly this many bytes (4 KiB), immutable once written.
pageSize ∷ Int
pageSize = 4096

-- | 'pageSize' as a 'Word64' for page-number arithmetic.
pageSizeW ∷ Word64
pageSizeW = 4096

-- | The fixed header before a page's payload.
pageHeaderBytes ∷ Int
pageHeaderBytes = 40

-- | Where the four-byte CRC32C sits: it covers every byte before it.
pageChecksumOffset ∷ Int
pageChecksumOffset = pageSize - 4

-- | The bytes a page's payload may use.
pagePayloadBytes ∷ Int
pagePayloadBytes = pageChecksumOffset - pageHeaderBytes

-- | The only format version this implementation reads or writes; one header version covers every tree and the retirement
-- lists. There is no reader of an earlier version and no mixed-version store; the file lives for one arena session.
formatVersion ∷ Word16
formatVersion = 8

-- | The most new pages one update of a tree of the given height writes: a copy of the path, a split at every level and a new
-- root. The ONE definition: the bookkeeping reserve, the pages the worst removal and the smallest unit of discovery write, and
-- the probes of their proof phases are all counted from it.
worstUpdatePages ∷ Int → Int
worstUpdatePages height = 2 * height + 1

-- | Every key of the retirement tree is this long: a one-byte NAMESPACE TAG and a big-endian 64-bit number. An entry (the pages a
-- version replaced) is @0x00 ++ version@ and a retired-page index record is @0xFF ++ page@, so the two kinds are disjoint by
-- construction and each orders by its number across the whole range of its field (a version up to 'maxBound' included), and a repack
-- can never put a longer key where a shorter one was (one key length: the separators of a parent are all the same size).
retireKeyBytes ∷ Int
retireKeyBytes = 9

-- | The tag of an entry key (a version): below every page key.
retireEntryTag ∷ Word8
retireEntryTag = 0x00

-- | The tag of a retired-page index key: above every entry key.
retirePageTag ∷ Word8
retirePageTag = 0xFF

-- | The value of a retirement entry: its list page (8), count (2) and done (2).
retireEntryValueBytes ∷ Int
retireEntryValueBytes = 12

-- | What a validated page held in a window costs beyond its 4 KiB buffer: the map entry, the boxed page number, the page record and the
-- buffer's own header. MEASURED (the suite's @Memory@ regression, forced live heap): 4,265 bytes a page, so 169 of overhead, held
-- to 192. The ONE definition: 'Hetoimasia.Terrain.Runtime.Store.Internal.State.windowPageBytes' and the window's byte count both use it.
windowPageOverhead ∷ Int
windowPageOverhead = 192

-- | The shortest key a page holds: the 8-byte sequence of the todo tree and start of a free extent. No page is written or read with a
-- shorter one, because the densest internal page, and so the largest packed overlay page, follows from it.
minKeyBytes ∷ Int
minKeyBytes = 8

-- | The fewest bytes a leaf entry takes, with its two lengths: a held boundary change's. No page is written or read with a smaller one,
-- because the densest leaf, and so what a node kept parsed retains, follows from it.
minEntryBytes ∷ Int
minEntryBytes = 2 + 9 + 4

-- | The longest encoded key a page holds. The longest real key is 52 bytes (a
-- source component node); the bound leaves room and is checked on decode.
maxKeyBytes ∷ Int
maxKeyBytes = 64

-- | The longest encoded value a page holds ("The page format" in the package README). The widest real values are a run's, exact corner
-- contents that name a void (69 bytes), and a function source's link record that names a born parent and a born next and carries an
-- ask (68: 'Hetoimasia.Terrain.Runtime.Store.Internal.Records.widestLinkValueBytes'). Every figure that follows from the limit is
-- derived from this constant.
maxValueBytes ∷ Int
maxValueBytes = 72

-- | The most bytes one leaf entry takes: a one-byte key length, a one-byte value
-- length, the key and the value. An internal entry is smaller: a one-byte key length,
-- the key, the child's page number (8) and its checksum (4), whose size is defined once
-- as 'Hetoimasia.Terrain.Runtime.Store.Internal.Page.innerKeyBytes'.
maxEntryBytes ∷ Int
maxEntryBytes = 2 + maxKeyBytes + maxValueBytes

-- | The highest level of a tree: levels are @0@ (leaf) to @maxLevel@, so a tree is
-- at most 8 pages deep. A page that claims more is refused, which is what stops a
-- malformed or cyclic structure from looping, and a plan that would need a taller
-- tree is refused with a typed result and never truncated.
--
-- A legitimate tree needs more than 8 levels only when it holds more than about
-- 6.7e7 records: every non-root node holds at least a quarter of a payload
-- ('minNodeBytes'), so a leaf holds at least 7 entries and an internal node at
-- least 13 children, and a root with two children at level 7 over 13-way nodes
-- has at least 2 * 13^6 leaves of 7 entries. That is more than 9.6e6 leaf pages,
-- 36 GiB of leaves alone, so the default 1 GiB allowance and every allowance below
-- 36 GiB can never reach the bound; a larger one meets the typed refusal.
maxLevel ∷ Int
maxLevel = 7

-- | The accounted bytes of one page probe a window keeps: its map entry, tag, level and the key it keeps, copied out of the page buffer
-- (at most 'maxKeyBytes') as a compact byte array. MEASURED (the suite's @Memory@ regression): 168 bytes at the longest key a page
-- holds (52), held to 256 for the 64-byte bound. The same copy as a pinned @ByteString@ measured 615.
probeBytes ∷ Int
probeBytes = 256

-- | The most page numbers one retirement list page holds.
maxListPages ∷ Int
maxListPages = (pagePayloadBytes - 8) `div` 8

-- | The most new encoded pages one transaction writes, metadata included: 1 MiB.
maxTxnPages ∷ Int
maxTxnPages = 256

-- | The most new encoded bytes one transaction writes.
maxTxnBytes ∷ Int
maxTxnBytes = maxTxnPages * pageSize

-- | The occupancy below which a node is rebalanced after a deletion: a quarter of
-- the payload.
minNodeBytes ∷ Int
minNodeBytes = pagePayloadBytes `div` 4

-- | Whether a page of a tree holding this many payload bytes is under-full: any page but the root of its tree
-- holds at least 'minNodeBytes', because every plan that removes an entry repacks a node that falls below it.
-- The ONE definition of the rule: the store refuses such a page when it descends to it, and the independent
-- checker of the test suite applies the same function.
underFull ∷ Bool → Int → Bool
underFull isRoot payload = not isRoot && payload < minNodeBytes

-- | A page number: the page's index in the store's page space, not a byte offset.
newtype PageNo = PageNo Word64
  deriving stock (Eq, Ord, Show)

-- | The indexes. The first three hold #661's logical record categories, the next two are the allocator
-- and the retirement work, and the last two serve the ordered lookups.
data TreeId
  = -- | Replacement runs: @KeyRun column lo → RecRun hi@ (air), @RecMaskRun hi mask@ or @RecRunWith hi run@ (an exact cell, or a run that names its void).
    TreeRuns
  | -- | Component, union and knowledge records: @KeyLink node@.
    TreeLinks
  | -- | Pending discovery obligations: @KeyTodo sequence@.
    TreeTodo
  | -- | Free extents of pages: start page → length.
    TreeFree
  | -- | Retirement work: the version that replaced the pages → the list of them.
    TreeRetire
  | -- | The areas a closure made and the boundaries the records name, each with how many records name it.
    TreeOrder
  | -- | Changes of those boundary counts not yet folded into 'TreeOrder': one leaf.
    TreePending
  | -- | The private records of a closure under construction, and the pages it made and replaced. No reader reads it.
    TreeWork
  deriving stock (Eq, Ord, Show, Enum, Bounded)

allTrees ∷ [TreeId]
allTrees = [minBound .. maxBound]

-- | The trees a reader may traverse.
recordTrees ∷ [TreeId]
recordTrees = [TreeRuns, TreeLinks, TreeTodo, TreeOrder, TreePending]

-- | The owner-private trees: the allocator, the retirement work and a closure under construction.
bookkeepingTrees ∷ [TreeId]
bookkeepingTrees = [TreeFree, TreeRetire, TreeWork]

-- | The tree's byte in a page header.
treeCode ∷ TreeId → Word8
treeCode = fromIntegral . fromEnum

treeFromCode ∷ Word8 → Maybe TreeId
treeFromCode c
  | fromIntegral c <= fromEnum (maxBound ∷ TreeId) = Just (toEnum (fromIntegral c))
  | otherwise = Nothing

-- | A value with nothing left to evaluate. Whatever is kept past the plan that made it goes through here, so that it holds none of the plan's
-- pages: comparing it with itself evaluates all of it.
evaluated ∷ Eq a ⇒ a → a
evaluated a = (a == a) `seq` a

-- | What a decoded page must be bound to: the arena incarnation, the source
-- identity the owner supplied and the arena's palette, which gives an exact cell its index. A page of another arena or
-- source is refused even when its checksum is valid; a run that names an index the palette does not assign is a malformed
-- value. The palette is the incarnation's own and never changes: it is interned from the immutable source when the arena opens.
-- Whether its runs may hold exact corner contents is as fixed.
data StoreIdentity = StoreIdentity
  { siArena ∷ !ArenaId
  , siSource ∷ !Word64
  , siPalette ∷ !Palette
  , siExactCorners ∷ !ExactCorners
  }
  deriving stock (Eq, Show)

-- | Whether a store's runs may hold exact corner contents ('Hetoimasia.Terrain.Cell.CornerExact'). It is its owner's to say, and only of a
-- store over a function's ground: nothing derives it, not from a palette nor from what a history lacks. It is part of the store's identity,
-- so a window, its facts, a reader's pin, a plan and a transaction of one store are refused by a store that differs in it alone.
data ExactCorners
  = -- | A recipe's store, and that of every function arena not opened to accept them: such a run is refused before it is planned, and its
    -- bytes are malformed.
    RefuseExactCorners
  | -- | A function source's store whose arena was opened to accept them, in a service that sets aside what they hold.
    AcceptExactCorners
  deriving stock (Eq, Show)

-- | What the codec reads and writes the cells of a run by: the palette that gives a material its index, and whether exact corner contents
-- have a form. There are two ways to one: a store's records go by what its identity says ('storeCells'), and a build's private
-- records, whichever store holds them, never take exact contents ('ordinaryCells').
data RunCells = RunCells !Palette !ExactCorners

-- | Cells that refuse exact corner contents.
ordinaryCells ∷ Palette → RunCells
ordinaryCells palette = RunCells palette RefuseExactCorners

-- | The cells the records of a store take.
storeCells ∷ StoreIdentity → RunCells
storeCells ident = RunCells (siPalette ident) (siExactCorners ident)

cellsPalette ∷ RunCells → Palette
cellsPalette (RunCells palette _) = palette

cellsExactCorners ∷ RunCells → ExactCorners
cellsExactCorners (RunCells _ exact) = exact

-- | Why a page or a record could not be used. Every one is an explicit integrity
-- or format result: none reads as absent history, empty terrain or pristine
-- source.
data PageError
  = ShortPage !Int
  | OversizedPage !Int
  | BadMagic
  | UnsupportedVersion !Word16
  | UnsupportedKind !Word8
  | UnsupportedTree !Word8
  | BadChecksum !Word32 !Word32
  | WrongArena
  | WrongSource
  | WrongPageNumber !PageNo !PageNo
  | NonZeroReserved
  | BadLevel !Int
  | BadCount !Int
  | BadLength !Int
  | BadUsedBytes !Int
  | NonZeroPadding
  | KeyLength !Int
  | ValueLength !Int
  | KeyOrder
  | MalformedKey
  | MalformedValue
  | BadReference !PageNo
  | Overflow
  | KindMismatch
  | -- | A child page's checksum is not the one its parent records for it: the checksum the
    -- parent expects, the one the page carries.
    ChildChecksum !Word32 !Word32
  | -- | A root page was asked for with no checksum recorded for it by the root record (or the pin) the
    -- window was built from: a root is never read unchecked, except through the test-only
    -- 'Hetoimasia.Terrain.Runtime.Store.Internal.Tree.windowUnchecked'.
    RootChecksumMissing
  | EntryTooLarge !Int
  | -- | A page of a tree that is not its root holds fewer payload bytes than the least every plan keeps ('minNodeBytes'): the bytes it holds. No plan writes one.
    UnderFull !Int
  deriving stock (Eq, Show)
