-- | The vocabulary of an arena's edit receipts: the operation identity a caller issues, the exact bounded request a
-- receipt answers, the receipt itself, and the bounds of the table that holds them.
--
-- A receipt is the committed result of one operation of one arena incarnation. It outlives the request that
-- produced it, later edits and the eviction of resident detail, until the caller acknowledges its operation identity
-- ('Hetoimasia.Terrain.Runtime.acknowledgeReceipt') or the arena closes. The table that holds them is the arena's: its
-- ownership, lifetime and accounting are in the package README (state table, Bounds).
module Hetoimasia.Terrain.Runtime.Receipt
  ( -- * Operation identity
    OperationId
  , operationIdValue
  , mkOperationId
  , maxOperationId

    -- * The exact request
  , ReceiptEntry (..)
  , ReceiptRequest
  , requestIncarnation
  , requestRevision
  , requestEntries
  , mkReceiptRequest
  , RequestError (..)
  , maxReceiptEntries

    -- * The receipt
  , EditReceipt (..)
  , Acknowledgment (..)

    -- * The table's bounds
  , receiptSlots
  , receiptSlotBytes
  , receiptTableBytes
  , receiptSlotParts
  , receiptSlotEntries
  , receiptExtensionBytes
  ) where

import Data.List (sortOn)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Residency (ArenaId, Revision)

-- | The identity of one operation. Every valid identity is an integer from 1 to 'maxOperationId' (the greatest Lua
-- integer), so it round-trips exactly through a Lua integer. Zero, a negative integer and anything larger are invalid;
-- an invalid identity cannot be built, so a request that names one is never admitted and reserves nothing.
newtype OperationId = OperationId Word64
  deriving stock (Eq, Ord, Show)

-- | The greatest valid operation identity: the greatest 64-bit signed integer.
maxOperationId ∷ Integer
maxOperationId = 9223372036854775807

-- | The integer a valid identity is.
operationIdValue ∷ OperationId → Integer
operationIdValue (OperationId n) = toInteger n

-- | The identity an integer names, or nothing for an integer outside @1 .. 'maxOperationId'@.
mkOperationId ∷ Integer → Maybe OperationId
mkOperationId n
  | n >= 1 && n <= maxOperationId = Just (OperationId (fromInteger n))
  | otherwise = Nothing

-- | One position of a request, with the cell the caller observed there and the cell it asks for.
data ReceiptEntry = ReceiptEntry
  { entryTile ∷ !TileCoord
  , entryObserved ∷ !Cell
  , entryFinal ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | The exact request a receipt answers: the incarnation and content revision the caller observed and one to three
-- entries at distinct positions. Entry order has no meaning: a request is kept in the order of its positions, so a
-- reversed request is the same request. Equality is the request's identity; the lease and the host endpoint that carried
-- it are no part of it.
data ReceiptRequest = ReceiptRequest !ArenaId !Revision ![ReceiptEntry]
  deriving stock (Eq, Show)

requestIncarnation ∷ ReceiptRequest → ArenaId
requestIncarnation (ReceiptRequest aid _ _) = aid

requestRevision ∷ ReceiptRequest → Revision
requestRevision (ReceiptRequest _ rev _) = rev

-- | The entries in the order of their positions.
requestEntries ∷ ReceiptRequest → [ReceiptEntry]
requestEntries (ReceiptRequest _ _ entries) = entries

-- | Why a request cannot be one.
data RequestError
  = -- | No entry.
    RequestEmpty
  | -- | More than 'maxReceiptEntries' entries.
    RequestOversized
  | -- | Two entries name one position.
    RequestDuplicatePosition
  deriving stock (Eq, Show)

-- | The most entries of a request: three observed cells, which only a function arena opened to accept exact corner contents takes; any
-- other arena takes two and refuses a third. It is no slot's layout: a slot's own charge covers 'receiptSlotEntries', and a held request
-- of a third entry is charged 'receiptExtensionBytes' beside it.
maxReceiptEntries ∷ Int
maxReceiptEntries = 3

mkReceiptRequest ∷ ArenaId → Revision → [ReceiptEntry] → Either RequestError ReceiptRequest
mkReceiptRequest aid rev entries
  | null entries = Left RequestEmpty
  | length (take (maxReceiptEntries + 1) entries) > maxReceiptEntries = Left RequestOversized
  -- in the order of their positions, two entries of one position are neighbours
  | or (zipWith (==) tiles (drop 1 tiles)) = Left RequestDuplicatePosition
  | otherwise = Right (ReceiptRequest aid rev ordered)
  where
    ordered = sortOn entryTile entries
    tiles = map entryTile ordered

-- | What a committed operation delivered, and what a replay returns: the incarnation, the content revision the
-- deciding transaction committed (the arena's revision at that moment when nothing changed), and whether it changed
-- terrain.
data EditReceipt = EditReceipt
  { receiptIncarnation ∷ !ArenaId
  , receiptRevision ∷ !Revision
  , receiptChanged ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | What an acknowledgment found.
data Acknowledgment
  = -- | The operation's receipt was retained: its slot is free again.
    Acknowledged
  | -- | The table holds no such identity (never held, or acknowledged already): nothing changed. An acknowledgment whose
    -- reply was lost is repeated, so this is not an error.
    NotRetained
  | -- | The identity is reserved by a request that has not settled: nothing changed, and no request can then commit
    -- without its receipt.
    NotSettled
  | -- | The lease's arena is closed.
    ArenaGone
  deriving stock (Eq, Show)

-- | The slots of an arena's table. A fresh identity needs a free slot.
receiptSlots ∷ Int
receiptSlots = 8

-- | The parts of one slot, in accounted bytes: the heap words each closure of a slot occupies in its fixed layout, at 8 bytes a
-- word, 208 in all, and 48 the layout does not use. A slot is one node of the arena's map, its key, the slot itself (a settled slot is
-- the larger: the request, the receipt's incarnation, revision and flag) and the request, one closure: its header, incarnation and
-- revision, and its entries, each a position of three coordinates and two cells, a cell one word of the arena's palette indices and
-- fills. No cell is kept by a material's name, so no request of as many entries is larger than another, whatever its cells hold. The layout
-- is that of 'receiptSlotEntries' entries; a third is charged beside the table ('receiptExtensionBytes'). The suite measures a full table
-- of the largest requests of each width and requires the charge to cover it.
receiptSlotParts ∷ [(String, Word64)]
receiptSlotParts =
  [ ("map node", 6 * word)
  , ("operation identity", 2 * word)
  , ("slot", 5 * word)
  , ("request", 3 * word)
  , ("entries", fromIntegral receiptSlotEntries * 5 * word)
  , ("unused", 6 * word)
  ]
  where
    word = 8

-- | The entries a slot's own charge covers.
receiptSlotEntries ∷ Int
receiptSlotEntries = 2

-- | What a held request of three entries is charged in the retained bank beside its arena's table, from the reservation of its slot until
-- the slot is free again (an acknowledgment, a failure's release or the arena's close), and until the owner's safe point where the request
-- ended while its preparation ran: the third entry's 48 bytes and a pointer. A full
-- table of them is charged 448 more, 2,496 in all.
receiptExtensionBytes ∷ Word64
receiptExtensionBytes = 56

-- | One slot's accounted bytes.
receiptSlotBytes ∷ Word64
receiptSlotBytes = sum (map snd receiptSlotParts)

-- | The whole table's accounted bytes: every slot, charged up front when the arena is created and returned when it
-- closes.
receiptTableBytes ∷ Word64
receiptTableBytes = fromIntegral receiptSlots * receiptSlotBytes
