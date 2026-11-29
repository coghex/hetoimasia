-- | The normalized retained records of the discovery model, and the provider
-- through which an operation reads them.
--
-- Everything the model retains is one of four plain-data records under an
-- ordered key, plus a small always-resident 'Header'. There is no closure,
-- pointer identity or auxiliary heap index in them, so the same records
-- reconstruct the same knowledge and the same unfinished work.
--
-- @
-- 'KeyRun' column lo       -> 'RecRun' hi        an air run @[lo, hi)@ of one column
--                          -> 'RecMaskRun' hi m  a run of cells each limited to corner mask @m@
-- 'KeyLink' node           -> 'RecRoot' root     a union-find root: size and knowledge
--                          -> 'RecChild' parent  a member pointing toward its root
-- 'KeyTodo' sequence       -> 'RecTodo' todo     one removal's unfinished connections
-- @
--
-- A node with no 'KeyLink' record is an implicit singleton root: a source
-- component is known exactly when the compiled source calls it exterior, an air
-- run and the void of a narrowed cell are unknown. Absent therefore means /confirmed/ unknown, which is a
-- different fact from a record the provider has not supplied ('Unavailable').
--
-- A replacement of cells keeps the same records and adds three more, so that the classes it rebuilt from terrain are
-- found by position and replay needs only the records and the immutable source:
--
-- @
-- 'KeyRun' column lo       -> 'RecExactRun' hi c  a run of one exact cell: material and shape, whatever the source holds
-- 'KeyMember' column i lo  -> 'RecMember' hi n    the void @i@ of the cells of @[lo, hi)@ of one column is in class @n@
-- 'KeyCut' component axis at -> 'RecCut'          the grid of the source component is cut at this coordinate of the axis
-- 'KeyPiece' component z y x i -> 'RecPiece' n    void @i@ of the piece of the component whose lowest cell is @(x, y, z)@ is in class @n@
-- @
--
-- A class an exchange rebuilt is a 'ClassNode', named by an identity the header allocates and never reuses.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Discovery.Records
  ( Node (..)
  , RecordKey (..)
  , Record (..)
  , Root (..)
  , Todo (..)
  , edgeCount
  , RunValue (..)
  , Authority (..)
  , Header (..)
  , pendingObligations
  , Fetch (..)
  , Provider (..)
  , unorderedProvider
  , keyBytes
  , recordBytes
  , entryBytes
  , nodeKeyBytes
  , entryOverheadBytes
  ) where

import Data.Int (Int64)
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell)
import Hetoimasia.Terrain.Changes (Replacement)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Internal.Cell (Column)
import Hetoimasia.Terrain.Internal.Connectivity.Index (ComponentKey)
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
-- A class a replacement rebuilt is a 'ClassNode': its identity is allocated by the header ('hNextClass') and never reused, so no
-- void, whatever position it is made at, inherits the class of one that was closed.
data Node
  = SrcNode !ComponentKey
  | RunNode !Column !Int64
  | CellNode !Column !Int64
  | ClassNode !Word64
  | -- | One instance of a rebuilt /family/: levels (or rows) that are classes of their own, named by the family's class and the
    -- coordinates of the instance on the axes the family spans (zero on the others). A family is one record whatever its extent.
    FamNode !Word64 !Int64 !Int64 !Int64
  deriving stock (Eq, Ord, Show)

-- | The ordered key of a retained record. Runs of one column are adjacent and
-- sorted by their lower end, so the run at or below a level is one floor lookup.
data RecordKey
  = KeyRun !Column !Int64
  | KeyLink !Node
  | KeyTodo !Word64
  | -- | The class of a void of a run's cells: the column, the void's index in its cell and the lower level of the piece, so
    -- the piece that holds a level is one floor lookup.
    KeyMember !Column !Int !Int64
  | -- | A cut of the grid of one source component: the component, the axis (0 X, 1 Y, 2 Z) and the coordinate.
    KeyCut !ComponentKey !Word8 !Int64
  | -- | A piece of the grid of one source component, by its lowest cell in (z, y, x) order and the void index.
    KeyPiece !ComponentKey !Int64 !Int64 !Int64 !Int
  deriving stock (Eq, Ord, Show)

-- | A union-find root: the members it holds and whether the class is known.
data Root = Root
  { rootSize ∷ !Word64
  , rootKnown ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | One removal's unfinished connections: its cell and how many of the
-- 'edgeCount' connection slots are finished. Slot 0, the cell's own old void,
-- is joined by the removal itself (the new full-air cell contains it), so a
-- stored obligation starts at 1 (unseen), a number between 1 and 6 is pending
-- and a finished obligation is deleted (expanded).
data Todo = Todo
  { todoTile ∷ !TileCoord
  , todoDone ∷ !Word8
  }
  deriving stock (Eq, Show)

-- | The connections a removal introduces: its own old void and its six faces.
edgeCount ∷ Word8
edgeCount = 7

-- | A retained record. A run is air ('RecRun') or limits each of its levels to a
-- nonzero corner mask of that level's source material ('RecMaskRun'); two runs
-- that touch never carry the same payload.
data Record
  = RecRun !Int64
  | RecMaskRun !Int64 !CornerMask
  | RecExactRun !Int64 !Cell
  | RecRoot !Root
  | RecChild !Node
  | RecTodo !Todo
  | RecMember !Int64 !Node
  | RecCut
  | RecPiece !Node
  | -- | The link of a rebuilt class that is a family: the axes (bit 0 X, 1 Y, 2 Z) along which its instances are separate classes,
    -- and whether an instance is known until a record says otherwise.
    RecFamily !Word8 !Bool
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
-- Obligations are finished strictly in sequence, so every sequence in
-- @[head, tail)@ holds exactly one 'RecTodo'.
data Header = Header
  { hAuthority ∷ !Authority
  , hHead ∷ !Word64
  , hTail ∷ !Word64
  , hBytes ∷ !Int
  , hDone ∷ !Word64
  -- ^ The obligations between the head and the tail that a replacement consumed (markers the head has not reached yet): sequences
  -- that were issued and whose work is finished, which are not unfinished work.
  , hNextClass ∷ !Word64
  -- ^ The next class identity a replacement may allocate: zero while no replacement has been staged, which is how an
  -- operation knows its history holds no rebuilt class and reads no membership record.
  }
  deriving stock (Eq, Show)

-- | The unfinished obligations.
pendingObligations ∷ Header → Word64
pendingObligations h = hTail h - hHead h - hDone h

-- | The answer to a record request: the record, a confirmed absence, or a
-- record the provider has not supplied. A missing record is never read as
-- absent, as air, as unknown fog or as proof that no connection exists.
data Fetch a
  = Found !a
  | Absent
  | Unavailable !RecordKey
  deriving stock (Eq, Show)

-- | The bounded window through which an operation reads retained records.
-- 'fetchFloorRun' answers the run of a column with the greatest lower end at or
-- below a level (a floor lookup): its two ends and what it does to its levels.
--
-- 'fetchFloor' and 'fetchNext' are the ordered reads of a replacement: the record with the greatest key at or below a key and
-- the record with the least key above it, 'Absent' when there is none. The records an ordinary removal, narrowing or discovery
-- step reads are the exact ones and the floor of a run, as before.
data Provider = Provider
  { fetchRecord ∷ RecordKey → Fetch Record
  , fetchFloorRun ∷ Column → Int64 → Fetch (Int64, Int64, RunValue)
  , fetchFloor ∷ RecordKey → Fetch (RecordKey, Record)
  , fetchNext ∷ RecordKey → Fetch (RecordKey, Record)
  , providerLive ∷ !Bool
  -- ^ Whether the retained value holds a replacement: only then does an operation read the membership records, so a history with
  -- no replacement reads exactly the records it always did.
  }

-- | What a run does to its levels, as a provider answers a floor lookup: a source-relative tag (air, or a corner mask of
-- the level's own material), or one exact cell in every level.
data RunValue
  = RunTag !Replacement
  | RunExact !Cell
  deriving stock (Eq, Show)

-- | A provider of the records an ordinary removal, narrowing or discovery step reads and of no replacement: every ordered read it is
-- asked is a record it has not supplied.
unorderedProvider ∷ (RecordKey → Fetch Record) → (Column → Int64 → Fetch (Int64, Int64, RunValue)) → Provider
unorderedProvider record floorRun' = Provider record floorRun' Unavailable Unavailable False

-- | The accounted bytes of a node key: a source component key holds a tile and
-- three optional parameters, a run a column and a level.
nodeKeyBytes ∷ Node → Int
nodeKeyBytes (SrcNode _) = 96
nodeKeyBytes (RunNode _ _) = 40
nodeKeyBytes (CellNode _ _) = 40
nodeKeyBytes (ClassNode _) = 16
nodeKeyBytes (FamNode _ _ _ _) = 40

-- | The container overhead of one retained entry.
entryOverheadBytes ∷ Int
entryOverheadBytes = 48

-- | The accounted bytes of a key.
keyBytes ∷ RecordKey → Int
keyBytes (KeyRun _ _) = 32
keyBytes (KeyLink node) = 8 + nodeKeyBytes node
keyBytes (KeyTodo _) = 16
keyBytes (KeyMember _ _ _) = 40
keyBytes (KeyCut _ _ _) = 8 + 96 + 16
keyBytes (KeyPiece _ _ _ _ _) = 8 + 96 + 32

-- | The accounted bytes of a record's value.
recordBytes ∷ Record → Int
recordBytes (RecRun _) = 8
recordBytes (RecMaskRun _ _) = 16
recordBytes (RecRoot _) = 16
recordBytes (RecChild node) = 8 + nodeKeyBytes node
recordBytes (RecTodo _) = 40
recordBytes (RecExactRun _ _) = 24
recordBytes (RecMember _ node) = 8 + nodeKeyBytes node
recordBytes RecCut = 0
recordBytes (RecPiece node) = nodeKeyBytes node
recordBytes (RecFamily _ _) = 8

-- | The accounted bytes of one entry: key, value and container overhead. At most
-- 'Hetoimasia.Terrain.Internal.Discovery.Limits.maxRecordBytes'.
entryBytes ∷ RecordKey → Record → Int
entryBytes key record = keyBytes key + recordBytes record + entryOverheadBytes
