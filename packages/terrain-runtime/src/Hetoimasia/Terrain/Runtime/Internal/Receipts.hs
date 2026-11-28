-- | The arena's receipt table: pure, with no STM. The service holds one per live arena, written only inside the
-- transactions that admit, settle, end and acknowledge requests (see the package README, state table).
--
-- A slot is reserved by the admission of a fresh identity and holds the request the reservation was made for; the
-- transaction that commits that request's terrain change settles it with the receipt. Whatever ends the request
-- otherwise releases the reservation. The table never holds more than 'receiptSlots' slots, whatever their state.
module Hetoimasia.Terrain.Runtime.Internal.Receipts
  ( ReceiptTable
  , emptyReceiptTable
  , Claim (..)
  , Standing (..)
  , standing
  , reserveSlot
  , settleSlot
  , releaseSlot
  , acknowledgeSlot
  , slotsHeld
  , slotsReserved
  ) where

import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Residency (RequestId)
import Hetoimasia.Terrain.Runtime.Receipt

-- | The operation a request was admitted for.
data Claim = Claim !OperationId !ReceiptRequest
  deriving stock (Eq, Show)

data Slot
  = Reserved !RequestId !ReceiptRequest
  | Settled !ReceiptRequest !EditReceipt

newtype ReceiptTable = ReceiptTable (Map.Map OperationId Slot)

emptyReceiptTable ∷ ReceiptTable
emptyReceiptTable = ReceiptTable Map.empty

-- | What the table says of an operation a request names, at admission.
data Standing
  = -- | The identity is free and so is a slot.
    Fresh
  | -- | The identity is free and no slot is.
    Full
  | -- | A settled slot holds this identity and this very request: its receipt.
    Replay !EditReceipt
  | -- | A reservation holds this identity for this very request, not yet settled.
    InFlight
  | -- | The identity is held for a different request, settled or not.
    Conflict

standing ∷ OperationId → ReceiptRequest → ReceiptTable → Standing
standing op request (ReceiptTable slots) = case Map.lookup op slots of
  Nothing
    | Map.size slots >= receiptSlots → Full
    | otherwise → Fresh
  Just (Reserved _ held)
    | held == request → InFlight
    | otherwise → Conflict
  Just (Settled held receipt)
    | held == request → Replay receipt
    | otherwise → Conflict

-- | Reserve a slot of a fresh identity for a request. Nothing when the identity is held or no slot is free.
reserveSlot ∷ RequestId → Claim → ReceiptTable → Maybe ReceiptTable
reserveSlot rid (Claim op request) table@(ReceiptTable slots) = case standing op request table of
  Fresh → Just (ReceiptTable (Map.insert op (Reserved rid request) slots))
  _ → Nothing

-- | Settle the slot the request reserved with its receipt. Nothing when the slot is not that request's reservation. The exact
-- request lives only in the slot: a request names its slot by its operation identity and its own identity.
settleSlot ∷ RequestId → OperationId → EditReceipt → ReceiptTable → Maybe ReceiptTable
settleSlot rid op receipt (ReceiptTable slots) = case Map.lookup op slots of
  Just (Reserved holder held) | holder == rid → Just (ReceiptTable (Map.insert op (Settled held receipt) slots))
  _ → Nothing

-- | Release a reservation the request holds. A slot another request reserved, or one already settled, is left alone.
releaseSlot ∷ RequestId → OperationId → ReceiptTable → ReceiptTable
releaseSlot rid op (ReceiptTable slots) = case Map.lookup op slots of
  Just (Reserved holder _) | holder == rid → ReceiptTable (Map.delete op slots)
  _ → ReceiptTable slots

-- | Free the slot of a settled receipt. A reservation is never freed, and an identity the table does not hold changes
-- nothing.
acknowledgeSlot ∷ OperationId → ReceiptTable → (Acknowledgment, ReceiptTable)
acknowledgeSlot op (ReceiptTable slots) = case Map.lookup op slots of
  Nothing → (NotRetained, ReceiptTable slots)
  Just (Reserved _ _) → (NotSettled, ReceiptTable slots)
  Just (Settled _ _) → (Acknowledged, ReceiptTable (Map.delete op slots))

-- | The slots in use, reserved or settled.
slotsHeld ∷ ReceiptTable → Int
slotsHeld (ReceiptTable slots) = Map.size slots

-- | The slots reserved and not yet settled.
slotsReserved ∷ ReceiptTable → Int
slotsReserved (ReceiptTable slots) = Map.size (Map.filter reserved slots)
  where
    reserved = \case
      Reserved _ _ → True
      Settled _ _ → False
