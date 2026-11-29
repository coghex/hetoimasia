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
-- @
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
  , Todo (..)
  , edgeCount
  , Authority (..)
  , Header (..)
  , pendingObligations
  , Fetch (..)
  , Provider (..)
  , keyBytes
  , recordBytes
  , entryBytes
  , nodeKeyBytes
  , entryOverheadBytes
  ) where

import Data.Int (Int64)
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Changes (ChangeRun (..), Replacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Internal.Cell (Cell, Column)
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
-- Once a replacement has been staged ('hReplaced'), a void that has no old void to keep is
-- named by its birth ('BornNode'): the content revision of the edit that opened it and its
-- cell. Content revisions never wrap, so no two voids share a birth, and a void opened again
-- at a position a replacement once filled never reads the forest record of the old void.
data Node
  = SrcNode !ComponentKey
  | RunNode !Column !Int64
  | CellNode !Column !Int64
  | BornNode !Revision !TileCoord
  deriving stock (Eq, Ord, Show)

-- | What a run does to the levels it covers. 'BodyAir' makes them air and 'BodyMask' limits each
-- to a corner mask of its own source material (see "Hetoimasia.Terrain.Changes"). 'BodyExact'
-- gives every level one solid cell whatever the source holds there. 'BodySource' leaves the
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
-- @[head, tail)@ holds exactly one 'RecTodo'. 'hReplaced' is set by the first replacement
-- and never cleared: from then on a void with no old void to keep is named by its birth
-- ('BornNode'), because a void can die and a position can be opened again.
data Header = Header
  { hAuthority ∷ !Authority
  , hHead ∷ !Word64
  , hTail ∷ !Word64
  , hBytes ∷ !Int
  , hReplaced ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | The unfinished obligations.
pendingObligations ∷ Header → Word64
pendingObligations h = hTail h - hHead h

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
-- below a level (a floor lookup): its two ends and the 'RunValue' it holds.
data Provider = Provider
  { fetchRecord ∷ RecordKey → Fetch Record
  , fetchFloorRun ∷ Column → Int64 → Fetch (Int64, Int64, RunValue)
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
-- three optional parameters, a run a column and a level, a birth a revision and a tile.
nodeKeyBytes ∷ Node → Int
nodeKeyBytes (SrcNode _) = 96
nodeKeyBytes (RunNode _ _) = 40
nodeKeyBytes (CellNode _ _) = 40
nodeKeyBytes (BornNode _ _) = 48

-- | The container overhead of one retained entry.
entryOverheadBytes ∷ Int
entryOverheadBytes = 48

-- | The accounted bytes of a key.
keyBytes ∷ RecordKey → Int
keyBytes (KeyRun _ _) = 32
keyBytes (KeyLink node) = 8 + nodeKeyBytes node
keyBytes (KeyTodo _) = 16

-- | The accounted bytes of a record's value.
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

-- | The accounted bytes of one entry: key, value and container overhead. At most
-- 'Hetoimasia.Terrain.Internal.Discovery.Limits.maxRecordBytes'.
entryBytes ∷ RecordKey → Record → Int
entryBytes key record = keyBytes key + recordBytes record + entryOverheadBytes
