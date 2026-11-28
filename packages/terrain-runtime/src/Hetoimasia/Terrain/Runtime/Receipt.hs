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
  , receiptRequestBytes
  , receiptSlotBytesFor
  , receiptSlotBytes
  , receiptTableBytes
  , receiptSlotParts
  ) where

import Data.List (sortOn)
import Data.Word (Word64)
import qualified Data.ByteString as BS
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Hetoimasia.Terrain.Cell (Cell (..), materialIdString, maxMaterialIdBytes)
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

-- | One position of a request, with the cell the caller observed there and the cell it asks for. Side 0 and corner 15
-- are distinct observations, so they are different input.
data ReceiptEntry = ReceiptEntry
  { entryTile ∷ !TileCoord
  , entryObserved ∷ !Cell
  , entryFinal ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | The exact request a receipt answers: the incarnation and content revision the caller observed and one or two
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

-- | The most entries of a request: a slot holds the request exactly, so it holds at most this many.
maxReceiptEntries ∷ Int
maxReceiptEntries = 2

mkReceiptRequest ∷ ArenaId → Revision → [ReceiptEntry] → Either RequestError ReceiptRequest
mkReceiptRequest aid rev entries
  | null entries = Left RequestEmpty
  | length (take (maxReceiptEntries + 1) entries) > maxReceiptEntries = Left RequestOversized
  | otherwise = case sortOn entryTile entries of
      [a, b] | entryTile a == entryTile b → Left RequestDuplicatePosition
      ordered → Right (ReceiptRequest aid rev ordered)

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

-- | The accounted bytes of one cell a slot retains: its tag and mask, and its material's UTF-8 bytes.
cellBytes ∷ Cell → Word64
cellBytes cell = 8 + case cell of
  Air → 0
  Solid material _ → materialBytes material
  CornerSolid material _ → materialBytes material
  where
    materialBytes = fromIntegral . BS.length . Text.encodeUtf8 . Text.pack . materialIdString

-- | The accounted bytes a slot retains of a request: the incarnation and revision, and each entry's position of three
-- coordinates and its two cells, material names included. A material name is at most 'maxMaterialIdBytes' bytes, so an
-- entry is at most @3 * 8 + 2 * (8 + 'maxMaterialIdBytes')@.
receiptRequestBytes ∷ ReceiptRequest → Word64
receiptRequestBytes (ReceiptRequest _ _ entries) = 16 + sum [3 * 8 + cellBytes (entryObserved e) + cellBytes (entryFinal e) | e ← entries]

-- | What one slot holds for a request: the operation identity, the request itself, the receipt (incarnation, revision,
-- changed flag) and the slot's own state (its kind and the reserving request).
receiptSlotBytesFor ∷ ReceiptRequest → Word64
receiptSlotBytesFor request = receiptSlotFixedBytes + receiptRequestBytes request

receiptSlotFixedBytes ∷ Word64
receiptSlotFixedBytes = 8 + 24 + 16

-- | The parts of one slot at their worst case, in accounted bytes: the operation identity, the request at its largest
-- (two entries whose four cells each name a material of 'maxMaterialIdBytes' bytes), the receipt and the slot's state.
receiptSlotParts ∷ [(String, Word64)]
receiptSlotParts =
  [ ("operation identity", 8)
  , ("request header", 16)
  , ("request entries", fromIntegral maxReceiptEntries * (3 * 8 + 2 * (8 + fromIntegral maxMaterialIdBytes)))
  , ("receipt", 24)
  , ("slot state", 16)
  ]

-- | One slot's accounted bytes at its worst case: no request retains more ('receiptSlotBytesFor').
receiptSlotBytes ∷ Word64
receiptSlotBytes = sum (map snd receiptSlotParts)

-- | The whole table's accounted bytes: every slot, charged up front when the arena is created and returned when it
-- closes.
receiptTableBytes ∷ Word64
receiptTableBytes = fromIntegral receiptSlots * receiptSlotBytes
