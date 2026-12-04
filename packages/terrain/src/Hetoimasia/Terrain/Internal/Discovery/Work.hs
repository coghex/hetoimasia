-- | The private records of one closure preparation, and the provider that serves them.
--
-- Everything a preparation needs to continue is in these records, under ordered keys: where it is
-- ('ClosureProgress'), the boundaries it has found, the boxes of its domain and their labels, its queue,
-- the tally of each class, the roots it dissolves and the terrain records it will publish. They
-- belong to that preparation alone: no query, plan, operation or replay of the base reads them, and
-- the base header's bytes leave them out. Only the finished candidate's records become part of a
-- history.
--
-- State, ownership and lifetime: none. Pure values. The caller holds the records between steps and
-- drops them to discard the preparation.
module Hetoimasia.Terrain.Internal.Discovery.Work
  ( WorkKey (..)
  , WorkRecord (..)
  , ClosureProgress (..)
  , Phase (..)
  , sealProgress
  , sealedWork
  , hashed
  , Open (..)
  , Piece (..)
  , Tally (..)
  , WorkFetch (..)
  , WorkLookup (..)
  , WorkProvider (..)
  , WorkWrite
  , Backing
  , emptyBacking
  , applyWork
  , backingProvider
  , workBytes
  , workKeyBytes
  , workWriteBytes
  ) where

import Data.Bits (xor)
import Data.Char (ord)
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column)
import Hetoimasia.Terrain.Changes (CellReplacement)
import Hetoimasia.Terrain.Internal.Discovery.Grid (BoxKey)
import Hetoimasia.Terrain.Internal.Discovery.Limits (controlRecordBytes)
import Hetoimasia.Terrain.Internal.Discovery.Records

-- | The ordered key of a private record. The records of one kind are adjacent and sorted.
data WorkKey
  = WorkProgress
  | -- | A box of the domain.
    WorkBox !BoxKey
  | -- | The levels at which domain boxes start in one column, by x, y and level.
    WorkColumn !Int64 !Int64 !Int64
  | -- | A box still to be walked or labelled, by its position in the queue.
    WorkQueue !Word64
  | -- | The tally of a class, by its lowest box.
    WorkClass !BoxKey
  | -- | The link records of a surviving class counted so far, by its root.
    WorkCount !Node
  | -- | A forest root whose class the closure replaces.
    WorkDissolved !Node
  | -- | A class that gained known void, by its lowest box.
    WorkGain !BoxKey
  | -- | A terrain record the candidate will write or delete.
    WorkOutput !RecordKey
  deriving stock (Eq, Ord, Show)

data WorkRecord
  = WorkState !ClosureProgress
  | -- | A dissolved root: the key is the whole of it.
    WorkMark
  | -- | A domain box and, once labelled, the lowest box of its class.
    WorkMember !(Maybe BoxKey)
  | WorkWaiting !BoxKey
  | WorkCounted !Tally
  | WorkNumber !Word64
  | WorkWrites !(Maybe Record)
  deriving stock (Eq, Show)

-- | What a stretch of levels holds while runs are rewritten: an air run under the node its void
-- keeps, or any other run as it is stored.
data Piece = PieceAir !Node | PieceRun !RunValue
  deriving stock (Eq, Show)

-- | The run being rebuilt: its column, its ends and what it holds.
data Open = Open !Column !Int64 !Int64 !Piece
  deriving stock (Eq, Show)

-- | What is known of a class while its boxes are labelled.
data Tally = Tally
  { tallyKnown ∷ !Bool
  -- ^ Whether a box reaches the sky or shares volume with known void.
  , tallyGains ∷ !Bool
  -- ^ Whether a box holds void outside what was known.
  }
  deriving stock (Eq, Show)

-- | Where a preparation is. Each phase holds only a cursor, so its size does not grow with the
-- terrain.
data Phase
  = -- | Starting the domain at a changed cell: its index, then itself or one of its six faces,
    -- and the queue's tail.
    Seed !Int !Int !Word64
  | -- | Walking the old void from the queue: its head, its tail and the face.
    Walk !Word64 !Word64 !Int
  | -- | Looking for a domain box without a class, after this one.
    Scan !(Maybe BoxKey)
  | -- | Labelling a class: its lowest box, the queue's head and tail, and the box itself or a face.
    Label !BoxKey !Word64 !Word64 !Int
  | -- | Looking through the base areas after this key.
    OldAreas !(Maybe RecordKey)
  | -- | Looking through a replaced class's area, now deleted, for a void it still names outside
    -- the domain, at one of its boxes.
    DeadArea !Area !BoxKey
  | -- | Asking whether an area touches the domain, at one of its boxes.
    ProbeArea !Area !BoxKey
  | -- | Writing again the boxes of a touched area that are outside the domain.
    SplitArea !Area !BoxKey
  | -- | Writing the areas of the domain after this box, with the area being built.
    NewAreas !(Maybe BoxKey) !(Maybe Area)
  | -- | Rewriting the runs from a column and level on, with the run being built.
    Runs !(Maybe (Column, Int64)) !(Maybe Open)
  | -- | Finishing the obligations from this sequence on.
    Todos !Word64
  | -- | Looking at the dissolved roots after this one for a source component that has no record.
    Roots !(Maybe Node)
  | -- | Deleting the links of dissolved classes after this key.
    Links !(Maybe RecordKey)
  | -- | Looking through a dissolved source component for a void it still names outside the
    -- domain: its name, the link cursor to resume ('Nothing' for a root with no record, whose
    -- walk resumes at the dissolved roots), the member of the component and the box in it.
    SourceCheck !Node !(Maybe RecordKey) !Int !(Maybe BoxKey)
  | -- | Comparing each surviving class's root with the records counted for it, from after this root.
    Counts !(Maybe Node)
  | -- | Every output is written: the candidate is read from the private records.
    Complete
  deriving stock (Eq, Show)

-- | The control record of a preparation.
data ClosureProgress = ClosureProgress
  { progressBase ∷ !Authority
  -- ^ The authority the preparation is pinned to.
  , progressEntries ∷ ![CellReplacement]
  -- ^ The request's changed and unchanged entries, in tile order.
  , progressPhase ∷ !Phase
  , progressBytes ∷ !Int
  -- ^ The accounted bytes of every private record, this one included.
  , progressGrown ∷ !Int
  -- ^ The change in retained bytes the outputs make.
  , progressDelta ∷ !Int
  -- ^ The accounted bytes of the outputs: each written entry, and each deleted one as it was.
  , progressWrites ∷ !Int
  -- ^ How many outputs there are.
  , progressChanged ∷ !Int
  -- ^ The entries that change their cell.
  , progressGained ∷ !Int
  -- ^ The classes that gained known void.
  , progressDigest ∷ !Word64
  -- ^ The sum of the hashes of every output.
  , progressGainDigest ∷ !Word64
  -- ^ The sum of the hashes of every gaining class.
  , progressConsumed ∷ !Word64
  -- ^ Obligations the closure finishes.
  , progressSeal ∷ !Word64
  -- ^ The hash of everything else here: the request and how far its preparation is. 'sealProgress' makes it.
  }
  deriving stock (Eq, Show)

-- | The control record with the hash of what it holds.
sealProgress ∷ ClosureProgress → ClosureProgress
sealProgress p = p {progressSeal = hashed (show p {progressSeal = 0})}

-- | The 64-bit FNV-1a hash of a string's code points.
hashed ∷ String → Word64
hashed = foldl' (\h c → (h `xor` fromIntegral (ord c)) * 1099511628211) 14695981039346656037

-- | The private records, without a control record whose hash is not its own: one a preparation did not write.
sealedWork ∷ WorkProvider → WorkProvider
sealedWork work = work {workRecord = \key → case workRecord work key of
  WorkFound (WorkState p) | sealProgress p /= p → WorkAbsent
  answer → answer}

-- | A lookup of the private records: one record, or the record of the least key above a key.
data WorkLookup = WorkAt !WorkKey | WorkAfter !WorkKey
  deriving stock (Eq, Show)

-- | The answer to a request for a private record.
data WorkFetch a
  = WorkFound !a
  | WorkAbsent
  | WorkUnavailable !WorkLookup
  deriving stock (Eq, Show)

-- | Serves the private records by key: one record, and the record of the least key above a key.
data WorkProvider = WorkProvider
  { workRecord ∷ WorkKey → WorkFetch WorkRecord
  , workAbove ∷ WorkKey → WorkFetch (WorkKey, WorkRecord)
  }

-- | A write of a private record; 'Nothing' deletes.
type WorkWrite = (WorkKey, Maybe WorkRecord)

-- | The private records held in memory.
type Backing = Map WorkKey WorkRecord

emptyBacking ∷ Backing
emptyBacking = Map.empty

applyWork ∷ [WorkWrite] → Backing → Backing
applyWork writes backing = foldl' write backing writes
  where
    write m (k, Just v) = Map.insert k v m
    write m (k, Nothing) = Map.delete k m

backingProvider ∷ Backing → WorkProvider
backingProvider m =
  WorkProvider
    { workRecord = \k → maybe WorkAbsent WorkFound (Map.lookup k m)
    , workAbove = \k → maybe WorkAbsent WorkFound (Map.lookupGT k m)
    }

-- | The accounted bytes of a private key.
workKeyBytes ∷ WorkKey → Int
workKeyBytes key = case key of
  WorkProgress → 8
  WorkBox _ → 32
  WorkColumn {} → 32
  WorkQueue _ → 16
  WorkClass _ → 32
  WorkCount node → 8 + nodeKeyBytes node
  WorkDissolved node → 8 + nodeKeyBytes node
  WorkGain _ → 32
  WorkOutput k → 8 + keyBytes k

-- | The accounted bytes of one private write: its entry, or for a deletion its key and the
-- container overhead.
workWriteBytes ∷ WorkWrite → Int
workWriteBytes (key, record) = maybe (entryOverheadBytes + workKeyBytes key) (workBytes key) record

-- | The accounted bytes of one private entry, key and container overhead included. None is above
-- 'Hetoimasia.Terrain.Internal.Discovery.Limits.maxRecordBytes' but the control record, which
-- is 'controlRecordBytes'.
workBytes ∷ WorkKey → WorkRecord → Int
workBytes key record = entryOverheadBytes + workKeyBytes key + value
  where
    value = case record of
      -- with its key and overhead, 'controlRecordBytes' whatever the phase and the entries
      WorkState _ → controlRecordBytes - entryOverheadBytes - workKeyBytes WorkProgress
      WorkNumber _ → 8
      WorkMark → 8
      WorkMember _ → 32
      WorkWaiting _ → 32
      WorkCounted _ → 8
      WorkWrites written → maybe 8 recordBytes written
