-- | The normalized retained records of the discovery model, and the provider
-- through which an operation reads them.
--
-- Everything the model retains is one of a few plain-data records under an
-- ordered key, plus a small always-resident 'Header'. There is no closure,
-- pointer identity or auxiliary heap index in them, so the same records
-- reconstruct the same knowledge and the same unfinished work.
--
-- @
-- 'KeyRun' column lo       -> 'RecRun' hi        an air run @[lo, hi)@ of one column
--                          -> 'RecMaskRun' hi m  a run of cells each limited to corner mask @m@
--                          -> 'RecRunWith' hi r  any other run: an exact cell, or a run that names its void
-- 'KeyLink' node           -> 'RecRoot' root     a union-find root: size and knowledge
--                          -> 'RecChild' parent  a member pointing toward its root
-- 'KeyTodo' sequence       -> 'RecTodo' todo     one removal's unfinished connections
-- 'KeyArea' lower          -> 'RecArea' upper n  a box of source cells a closure gave a class
-- 'KeyTodo' sequence       -> 'RecChunkTodo' t   one processed chunk's unfinished comparisons and settlements
-- 'KeyProcessed' region    -> 'RecProcessed' f   a chunk of a function source recorded as processed: its faces with openings
-- 'KeyWanted' region       -> 'RecWanted'        a chunk asked for and not processed
-- 'KeyLink' node           -> 'RecLink' l ring   a root or a child that names the next record of its ring or list, or asks
-- 'KeyTodo' sequence       -> 'RecOwed' own n    an obligation that heads a list of members owed a visit
-- @
--
-- The last two are a function source's alone ("Hetoimasia.Terrain.Generated"). There every link record of a hidden class names
-- the next record of its class, so the records of a class form one ring ('Ring'), and a pocket settled while hidden remembers
-- the chunks above and below it that it would have asked for. A class that becomes known puts its ring in front of the list the
-- obligation of that step heads, and each member on a list is visited once: its asks become wanted chunks and its record
-- returns to the plain form.
--
-- A history holds areas only once a closure has rebuilt it ('hRebuilt'). A tile that no run covers
-- has the void of the area that holds it, and of its source component when none does; a tile a run
-- covers has the void the run names, so an ordinary edit overrides an area by writing its run.
--
-- A run holds one 'RunBody' and, when its void is not the one its key implies,
-- the 'Node' that void keeps ('RunValue'). A void survives a replacement under the node it
-- already had, so a node may name a void that lies in a run with another key.
--
-- A node with no 'KeyLink' record is an implicit singleton root: a source
-- component is known exactly when the compiled source calls it exterior, an air
-- run and the void of a narrowed cell are unknown. Absent therefore means /confirmed/ unknown, which is a
-- different fact from a record the provider has not supplied ('Unavailable').
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Discovery.Records
  ( Node (..)
  , rebuiltName
  , pocketNameValid
  , Boundary (..)
  , Area (..)
  , RunBody (..)
  , RunValue (..)
  , plainRun
  , runRecord
  , recordRun
  , plainFloor
  , runRetained
  , bodyRetained
  , RecordKey (..)
  , Record (..)
  , Root (..)
  , Link (..)
  , Ring (..)
  , noRing
  , askUp
  , askDown
  , linkOf
  , linkRecord
  , functionNode
  , Own (..)
  , obligationOf
  , obligationRecord
  , Todo (..)
  , edgeCount
  , ChunkTodo (..)
  , faceBit
  , faceBits
  , compareBits
  , chunkTodoPlausible
  , settleTop
  , settleBottom
  , Authority (..)
  , Header (..)
  , pendingObligations
  , Lookup (..)
  , Fetch (..)
  , Provider (..)
  , keyBytes
  , recordBytes
  , entryBytes
  , nodeKeyBytes
  , entryOverheadBytes
  ) where

import Data.Int (Int64)
import Data.Bits (complement, countTrailingZeros, popCount, shiftL, (.&.), (.|.))
import Data.Word (Word16, Word64, Word8)
import Hetoimasia.Terrain.Changes (ChangeRun (..), Replacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord (..))
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Opening (cellFaces)
import Hetoimasia.Terrain.Internal.Cell (Cell, Column)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Axis, ComponentKey)
import Hetoimasia.Terrain.Internal.Generated (regionSupported)
import Hetoimasia.Terrain.Internal.Pockets (PocketId (..))
import Hetoimasia.Terrain.Internal.Shape (CornerMask)
import Hetoimasia.Terrain.Residency (ArenaId, Revision)

-- | A member of the connectivity forest: a source component of the compiled
-- source, an air run named by the lowest level it had when the node was made, or
-- the void of one narrowed cell. A run whose lower end later moves keeps its old
-- node as a member of the same class, so aliases stay valid when removals
-- extend or merge runs. A narrowed cell's node is named by its own level, which
-- no edit changes, so it survives every split and coalescing of the storage run
-- that holds the cell: equal adjacent masks share a run and keep separate voids.
--
-- Once a replacement has been staged ('hReplaced'), a void that has no old void to keep is
-- named by its birth ('BornNode'): the content revision of the edit that opened it and its
-- cell. Content revisions never wrap, so no two voids share a birth, and a void opened again
-- at a position a replacement once filled never reads the forest record of the old void.
--
-- A closure names every class it rebuilds 'RebuiltNode': the content revision of the closure, the
-- lowest tile of the class in @(z, y, x)@ order and whether the class was known when it was built.
-- Every such class has a forest record from the closure that made it, until a later closure
-- replaces the class and deletes it: a name with no record is a retired one. No rebuilt class is a
-- family of voids that differ only in a coordinate: a closure reaches a box more than a tile wide
-- along an axis only through a connection along that axis, which joins all of it.
--
-- Over a function source ("Hetoimasia.Terrain.Generated") the void of an untouched cell is in one of
-- two spaces that take the place of a source component. A covered cell's void is in its chunk's
-- pocket ('PocketNode', named by the pocket's 'PocketId'), and a pocket with no record is known
-- exactly when it touches open sky. Every void below the lowest level of a source that states air there is one space, which has
-- the name of a pocket ('spaceBelow') and is unknown until something known reaches it. A cell at or above its column's sky
-- level is open sky ('SkyNode'): one space, known from the start, which no record ever names and nothing is joined to.
data Node
  = SrcNode !ComponentKey
  | RunNode !Column !Int64
  | CellNode !Column !Int64
  | BornNode !Revision !TileCoord
  | RebuiltNode !Revision !TileCoord !Bool
  | PocketNode !PocketId
  | SkyNode
  deriving stock (Eq, Ord, Show)

-- | What a boundary of a history's terrain separates: terrain itself, or only the names of voids
-- (see "Hetoimasia.Terrain.Internal.Discovery.Grid").
data Boundary = Content | Name
  deriving stock (Eq, Ord, Show)

-- | Whether a node is a name a closure gave: a run under such a name may cover any number of levels.
rebuiltName ∷ Node → Bool
rebuiltName RebuiltNode {} = True
rebuiltName _ = False

-- | Whether a pocket's name is one a chunk can give: its region holds supported tiles and its first cell lies inside the chunk.
-- Records name pockets with no source to ask, so this is all a replay can check of one.
pocketNameValid ∷ PocketId → Bool
pocketNameValid (PocketId region level y x) = regionSupported region && level < 32 && y < 16 && x < 16

-- | A box of source cells a closure gave a class: its lowest tile, one past its highest on each
-- axis (x, y, z) and the name of the class.
data Area = Area
  { areaLower ∷ !TileCoord
  , areaUpper ∷ !(Int64, Int64, Int64)
  , areaNode ∷ !Node
  }
  deriving stock (Eq, Show)

-- | What a run does to the levels it covers. 'BodyAir' makes them air and 'BodyMask' limits each
-- to a corner mask of its own source material (see "Hetoimasia.Terrain.Changes"). 'BodyExact'
-- gives every level one solid cell whatever the source holds there, exact corner contents among them over
-- a function source. 'BodySource' leaves the
-- level its source cell: such a run exists only to name the void of that cell.
data RunBody
  = BodyAir
  | BodyMask !CornerMask
  | BodyExact !Cell
  | BodySource
  deriving stock (Eq, Show)

-- | A run: what it does to its levels and, when its void is not the one its key implies, the node
-- that void keeps. An air run's implied node is @'RunNode' column lo@; the void of any other
-- level is implied to be @'CellNode' column level@, and a 'BodySource' level's to be its source
-- component. A run that names a node covers one level, except an air run, whose levels are one
-- void.
data RunValue = RunValue
  { rvBody ∷ !RunBody
  , rvOrigin ∷ !(Maybe Node)
  }
  deriving stock (Eq, Show)

-- | The run a removal or a mask tag makes: it names no node.
plainRun ∷ Replacement → RunValue
plainRun ReplaceAir = RunValue BodyAir Nothing
plainRun (ReplaceMask mask) = RunValue (BodyMask mask) Nothing

-- | The tag of a run that is only air or a mask and names no node: what the store of the first format holds.
plainFloor ∷ RunValue → Maybe Replacement
plainFloor (RunValue BodyAir Nothing) = Just ReplaceAir
plainFloor (RunValue (BodyMask mask) Nothing) = Just (ReplaceMask mask)
plainFloor _ = Nothing

-- | What a run does to the cell values of its levels, as the overlay of "Hetoimasia.Terrain.Changes" retains it: air, a mask or
-- an exact cell. A run that only names the void of a level that reads its source cell changes no cell, so it has none.
runRetained ∷ RunValue → Maybe ChangeRun
runRetained = bodyRetained . rvBody

-- | 'runRetained' of a run's body alone.
bodyRetained ∷ RunBody → Maybe ChangeRun
bodyRetained body = case body of
  BodyAir → Just (Tagged ReplaceAir)
  BodyMask mask → Just (Tagged (ReplaceMask mask))
  BodyExact cell → Just (Exact cell)
  BodySource → Nothing

-- | The ordered key of a retained record. Runs of one column are adjacent and
-- sorted by their lower end, so the run at or below a level is one floor lookup.
data RecordKey
  = KeyRun !Column !Int64
  | KeyLink !Node
  | KeyTodo !Word64
  | KeyArea !TileCoord
  | -- | A chunk of a function source recorded as processed. Over a recipe there is none.
    KeyProcessed !RegionCoord
  | -- | A chunk of a function source asked for and not yet processed. The wanted chunks are adjacent, ascending by region.
    KeyWanted !RegionCoord
  deriving stock (Eq, Ord, Show)

-- | A union-find root: the members it holds and whether the class is known.
data Root = Root
  { rootSize ∷ !Word64
  , rootKnown ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | What a link record holds besides its ring: a root, or a member pointing toward its root.
data Link
  = LinkRoot !Root
  | LinkChild !Node
  deriving stock (Eq, Show)

-- | What a link record of a function source holds beside its link. 'ringNext' is the next record of its class's ring while the
-- class is hidden, the next member of the list it is on while it is owed a visit (none at the list's end), and nothing
-- otherwise. 'ringAsk' holds the chunks a pocket settled while hidden would have asked for ('askUp', 'askDown'); only a pocket
-- carries one.
data Ring = Ring
  { ringNext ∷ !(Maybe Node)
  , ringAsk ∷ !Word8
  }
  deriving stock (Eq, Show)

-- | No next and no ask: what every link record of a recipe, and of a known class that is not owed, holds.
noRing ∷ Ring
noRing = Ring Nothing 0

-- | The ask for the chunk above a pocket.
askUp ∷ Word8
askUp = 1

-- | The ask for the chunk below a pocket.
askDown ∷ Word8
askDown = 2

-- | The link and the ring of a link record; a plain root or child has no ring.
linkOf ∷ Record → Maybe (Link, Ring)
linkOf (RecRoot root) = Just (LinkRoot root, noRing)
linkOf (RecChild parent) = Just (LinkChild parent, noRing)
linkOf (RecLink link ring) = Just (link, ring)
linkOf _ = Nothing

-- | The record of a link and its ring: the plain 'RecRoot' or 'RecChild' when the ring is empty, 'RecLink' otherwise. The one way
-- to make a link record, so equal links have one form.
linkRecord ∷ Link → Ring → Record
linkRecord (LinkRoot root) ring | ring == noRing = RecRoot root
linkRecord (LinkChild parent) ring | ring == noRing = RecChild parent
linkRecord link ring = RecLink link ring

-- | Whether a node is of a kind a function source's history holds: a pocket, an air run, a narrowed cell's void or a void born by
-- a replacement. Only these may name a next, carry an ask or be owed a visit.
functionNode ∷ Node → Bool
functionNode = \case
  PocketNode _ → True
  RunNode _ _ → True
  CellNode _ _ → True
  BornNode _ _ → True
  _ → False

-- | The part of an obligation that is its own work: an edit's connections, a chunk's comparisons and settlements, or none left.
-- An obligation whose own work is finished stays in the queue only while it heads a list ('RecOwed').
data Own
  = OwnEdit !Todo
  | OwnChunk !ChunkTodo
  | OwnDone
  deriving stock (Eq, Show)

-- | The own work of an obligation record and the first member of the list it heads.
obligationOf ∷ Record → Maybe (Own, Maybe Node)
obligationOf (RecTodo todo) = Just (OwnEdit todo, Nothing)
obligationOf (RecChunkTodo todo) = Just (OwnChunk todo, Nothing)
obligationOf (RecOwed own first) = Just (own, Just first)
obligationOf _ = Nothing

-- | The record of an obligation's own work and the first member of its list: the form the model writes today while it heads no
-- list, 'RecOwed' while it does, and none (it is retired) when its own work is finished and nothing is owed.
obligationRecord ∷ Own → Maybe Node → Maybe Record
obligationRecord own (Just first) = Just (RecOwed own first)
obligationRecord (OwnEdit todo) Nothing = Just (RecTodo todo)
obligationRecord (OwnChunk todo) Nothing = Just (RecChunkTodo todo)
obligationRecord OwnDone Nothing = Nothing

-- | One removal's unfinished connections: its cell and how many of the
-- 'edgeCount' connection slots are finished. Slot 0, the cell's own old void,
-- is joined by the removal itself (the new full-air cell contains it), so a
-- stored obligation starts at 1 (unseen), a number between 1 and 6 is pending
-- and a finished obligation is deleted (expanded). One a closure rebuilt over keeps its sequence,
-- with 0, until the head passes it: it is finished, and 'hConsumed' counts it.
data Todo = Todo
  { todoTile ∷ !TileCoord
  , todoDone ∷ !Word8
  }
  deriving stock (Eq, Show)

-- | The connections a removal introduces: its own old void and its six faces.
edgeCount ∷ Word8
edgeCount = 7

-- | One processed chunk's unfinished work, in the obligation queue edits use: the faces it compares with chunks processed
-- before it, and then the pockets it settles, one structural update at a time ("Hetoimasia.Terrain.Discovery").
--
-- 'chunkTodoFaces' is fixed when the chunk is staged: its low six bits ('compareBits') are the faces to compare, in
-- 'cellFaces' order ('faceBit'), and 'settleTop' and 'settleBottom' are the faces whose pockets are settled because the chunk
-- across was not processed then. 'chunkTodoLeft' holds the faces still to compare; the lowest is compared first. 'chunkTodoAt'
-- is the position within the current face's connecting pairs or, once no face is left, within the pockets to settle. Both lists
-- are worked out again from the ground at each update, so this position is all the record keeps of them.
data ChunkTodo = ChunkTodo
  { chunkTodoRegion ∷ !RegionCoord
  , chunkTodoFaces ∷ !Word8
  , chunkTodoLeft ∷ !Word8
  , chunkTodoAt ∷ !Word16
  }
  deriving stock (Eq, Show)

-- | The bit of a face in a mask of faces: its position in 'cellFaces'.
faceBit ∷ FaceKind → Word8
faceBit face = case lookup face (zip cellFaces [0 ..]) of
  Just i → 1 `shiftL` i
  Nothing → 0

-- | The mask of a list of faces, accumulated strictly, so a long list is walked in constant space.
faceBits ∷ [FaceKind] → Word8
faceBits = foldl' (\mask face → mask .|. faceBit face) 0

-- | Whether a chunk obligation is a state its own updates can reach, whatever the ground. It is staged with every face it compares
-- left and position 0, and an update either moves the position on within the face it compares, or clears that face (the lowest
-- left) and returns the position to 0, or, with no face left, moves it on among the pockets it settles; the update that leaves
-- nothing retires it. So:
--
-- * it names a supported region;
-- * it has work: a face to compare or one to settle;
-- * no vertical face is both compared and settled: the chunk across was either processed when it was staged, or not;
-- * the faces left are those it compares from some face on, in 'cellFaces' order: none of them was cleared before a lower one;
-- * while a face is compared, the position lies within that face's cells (512 on a wall, 256 on the top or bottom), since two
--   pockets that connect across a face share one of its cells and a cell holds one pocket a side;
-- * once no face is left it settles, and the position lies below 256 for each face it settles, since each pocket it settles
--   opens on one of those faces, and open sky that meets the space below takes the place of one; with no face left and none to
--   settle it would have been retired.
--
-- Replay, the update and 'queryObligation' all hold an obligation to it; one that is not is malformed.
chunkTodoPlausible ∷ ChunkTodo → Bool
chunkTodoPlausible (ChunkTodo region faces left at)
  | not (regionSupported region) = False
  | faces == 0 = False
  | faces .&. settleTop /= 0 && faces .&. faceBit TopFace /= 0 = False
  | faces .&. settleBottom /= 0 && faces .&. faceBit BottomFace /= 0 = False
  | left /= compareBits faces .&. complement (lowest - 1) = False
  | left /= 0 = case drop (countTrailingZeros left) cellFaces of
      face : _ → fromIntegral at < faceCells face
      [] → False
  | otherwise = fromIntegral at < 256 * popCount (faces .&. (settleTop .|. settleBottom))
  where
    -- the lowest face left; with none left, every face compared has been cleared
    lowest = if left == 0 then 0 else left .&. negate left
    faceCells ∷ FaceKind → Int
    faceCells TopFace = 256
    faceCells BottomFace = 256
    faceCells _ = 512

-- | The faces of an obligation's mask that are compared.
compareBits ∷ Word8 → Word8
compareBits = (.&. 0x3F)

-- | The bit of a chunk obligation that settles the pockets opening on its top face.
settleTop ∷ Word8
settleTop = 0x40

-- | The bit of a chunk obligation that settles the pockets opening on its bottom face.
settleBottom ∷ Word8
settleBottom = 0x80

-- | A retained record. A run is air ('RecRun') or limits each of its levels to a
-- nonzero corner mask of that level's source material ('RecMaskRun'), or is any other
-- 'RunValue' ('RecRunWith'); two runs that touch never carry the same body and node rule.
data Record
  = RecRun !Int64
  | RecMaskRun !Int64 !CornerMask
  | -- | Any other run: an exact cell, an origin-only run or a run that names its node. Never a
    -- run that 'RecRun' or 'RecMaskRun' holds.
    RecRunWith !Int64 !RunValue
  | RecRoot !Root
  | RecChild !Node
  | RecTodo !Todo
  | -- | The upper end and the name of an 'Area'.
    RecArea !(Int64, Int64, Int64) !Node
  | -- | A processed chunk's unfinished work.
    RecChunkTodo !ChunkTodo
  | -- | The faces of a processed chunk on which one of its pockets has an opening, by 'faceBit'.
    RecProcessed !Word8
  | -- | A chunk asked for.
    RecWanted
  | -- | A link record of a function source that names a next or carries an ask, never an empty 'Ring' ('linkRecord').
    RecLink !Link !Ring
  | -- | An obligation of a function source that heads a list of members owed a visit: its own work, which may be finished, and
    -- the first member. One whose own work is finished and that heads no list is retired, so it has no record.
    RecOwed !Own !Node
  deriving stock (Eq, Show)

-- | The authority every candidate is bound to: the arena incarnation and the
-- three revisions the later owner advances (content for terrain changes,
-- knowledge for knowledge changes, store for frontier and maintenance).
data Authority = Authority
  { authArena ∷ !ArenaId
  , authContent ∷ !Revision
  , authKnowledge ∷ !Revision
  , authStore ∷ !Revision
  }
  deriving stock (Eq, Show)

-- | The always-resident control state: the authority, the oldest unfinished
-- obligation, the next sequence to allocate and the accounted retained bytes.
-- The head moves strictly in sequence, so every sequence in
-- @[head, tail)@ holds exactly one 'RecTodo'. 'hReplaced' is set by the first replacement
-- and never cleared: from then on a void with no old void to keep is named by its birth
-- ('BornNode'), because a void can die and a position can be opened again. 'hRebuilt' is set by
-- the first closure and never cleared: only then is an 'Area' looked for. 'hConsumed' counts the
-- sequences in the window that a closure finished. 'hAuthority' is unpacked so that a header
-- retains no more than 'headerBytes'.
data Header = Header
  { hAuthority ∷ {-# UNPACK #-} !Authority
  , hHead ∷ !Word64
  , hTail ∷ !Word64
  , hBytes ∷ !Int
  , hReplaced ∷ !Bool
  , hRebuilt ∷ !Bool
  , hConsumed ∷ !Word64
  }
  deriving stock (Eq, Show)

-- | The unfinished obligations.
pendingObligations ∷ Header → Word64
pendingObligations h = hTail h - hHead h - hConsumed h

-- | One request of a 'Provider', as its function and its arguments: what a suspended operation
-- waits for.
data Lookup
  = LookupRecord !RecordKey
  | LookupFloor !Column !Int64
  | LookupArea !TileCoord
  | LookupNext !(Maybe RecordKey)
  | LookupBound !Boundary !Axis !Bool !Int64
  | -- | The packed chunk of this region of a function source, with its pockets: ground, not a record. Only an
    -- operation over a function source asks for one, and the caller, not the provider, supplies it.
    LookupChunk !RegionCoord
  deriving stock (Eq, Ord, Show)

-- | The answer to a record request: the record, a confirmed absence, or the lookup
-- the provider cannot answer yet. A missing record is never read as
-- absent, as air, as unknown fog or as proof that no connection exists.
data Fetch a
  = Found !a
  | Absent
  | Unavailable !Lookup
  deriving stock (Eq, Show)

-- | The bounded window through which an operation reads retained records.
-- 'fetchFloorRun' answers the run of a column with the greatest lower end at or
-- below a level (a floor lookup): its two ends and the 'RunValue' it holds.
-- 'fetchArea' answers the area that holds a tile (a point lookup, one read), 'fetchNext' the
-- record with the least key above a key, or the least of all, and 'fetchBound' the least
-- boundary of a kind on an axis at or above a coordinate (or, downwards, the greatest at or below
-- it) among those the records name. 'providerRebuilt' says whether the
-- history holds a closure: an operation given a header takes it from that header, so only a query
-- depends on it. A history with none is never asked for an area. 'providerReplaced' says whether
-- it holds a replacement, certified or not, in the same way.
data Provider = Provider
  { fetchRecord ∷ RecordKey → Fetch Record
  , fetchFloorRun ∷ Column → Int64 → Fetch (Int64, Int64, RunValue)
  , fetchArea ∷ TileCoord → Fetch Area
  , fetchNext ∷ Maybe RecordKey → Fetch (RecordKey, Record)
  , fetchBound ∷ Boundary → Axis → Bool → Int64 → Fetch Int64
  , providerRebuilt ∷ !Bool
  , providerReplaced ∷ !Bool
  }

-- | The record of a run: 'RecRun' or 'RecMaskRun' when the run is air or a mask that names no node,
-- 'RecRunWith' otherwise. The one way to make a run record, so equal runs have one form.
runRecord ∷ Int64 → RunValue → Record
runRecord hi run = case run of
  RunValue BodyAir Nothing → RecRun hi
  RunValue (BodyMask mask) Nothing → RecMaskRun hi mask
  _ → RecRunWith hi run

-- | The upper end and the run a record holds, for a run record.
recordRun ∷ Record → Maybe (Int64, RunValue)
recordRun (RecRun hi) = Just (hi, RunValue BodyAir Nothing)
recordRun (RecMaskRun hi mask) = Just (hi, RunValue (BodyMask mask) Nothing)
recordRun (RecRunWith hi run) = Just (hi, run)
recordRun _ = Nothing

-- | The accounted bytes of a node key: a source component key holds a tile and
-- three optional parameters, a run a column and a level, a birth a revision and a tile, a pocket a region and three offsets.
nodeKeyBytes ∷ Node → Int
nodeKeyBytes (SrcNode _) = 96
nodeKeyBytes (RunNode _ _) = 40
nodeKeyBytes (CellNode _ _) = 40
nodeKeyBytes (BornNode _ _) = 48
nodeKeyBytes RebuiltNode {} = 56
nodeKeyBytes (PocketNode _) = 40
-- never in a record
nodeKeyBytes SkyNode = 8

-- | The container overhead of one retained entry.
entryOverheadBytes ∷ Int
entryOverheadBytes = 48

-- | The accounted bytes of a key.
keyBytes ∷ RecordKey → Int
keyBytes (KeyRun _ _) = 32
keyBytes (KeyLink node) = 8 + nodeKeyBytes node
keyBytes (KeyTodo _) = 16
keyBytes (KeyArea _) = 32
keyBytes (KeyProcessed _) = 32
keyBytes (KeyWanted _) = 32

-- | The accounted bytes of a record's value. Cell contents are charged by their canonical payload, not their heap: an
-- exact cell is its tag and one eight-byte word, which holds a packed corner solid or the four 16-bit lanes of exact corner
-- contents alike, so both take 16 bytes and no entry passes the record bound.
recordBytes ∷ Record → Int
recordBytes (RecRun _) = 8
recordBytes (RecMaskRun _ _) = 16
recordBytes (RecRunWith _ (RunValue body origin)) = 16 + bodyBytes body + maybe 0 nodeKeyBytes origin
  where
    bodyBytes (BodyExact _) = 16
    bodyBytes _ = 8
recordBytes (RecRoot _) = 16
recordBytes (RecChild node) = 8 + nodeKeyBytes node
recordBytes (RecTodo _) = 40
recordBytes (RecArea _ node) = 24 + nodeKeyBytes node
-- a region and the two masks and the position, padded
recordBytes (RecChunkTodo _) = 48
recordBytes (RecProcessed _) = 8
recordBytes (RecWanted) = 8
-- one more name than the plain link; an ask fits in the padding of the record's flags
recordBytes (RecLink link ring) = linkBytes + maybe 0 nodeKeyBytes (ringNext ring)
  where
    linkBytes = case link of
      LinkRoot _ → 16
      LinkChild parent → 8 + nodeKeyBytes parent
-- one more name than the obligation's own record
recordBytes (RecOwed own first) = ownBytes + nodeKeyBytes first
  where
    ownBytes = case own of
      OwnChunk _ → 48
      _ → 40

-- | The accounted bytes of one entry: key, value and container overhead. At most
-- 'Hetoimasia.Terrain.Internal.Discovery.Limits.maxRecordBytes'.
entryBytes ∷ RecordKey → Record → Int
entryBytes key record = keyBytes key + recordBytes record + entryOverheadBytes
