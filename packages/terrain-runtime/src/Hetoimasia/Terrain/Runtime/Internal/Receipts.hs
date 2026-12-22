-- | The arena's receipt table: pure, with no STM. The service holds one per live arena, written only inside the
-- transactions that admit, settle, end and acknowledge requests (see the package README, state table).
--
-- A slot is reserved by the admission of a fresh identity and holds the request the reservation was made for; the
-- transaction that commits that request's terrain change settles it with the receipt. Whatever ends the request
-- otherwise releases the reservation. The table never holds more than 'receiptSlots' slots, whatever their state.
module Hetoimasia.Terrain.Runtime.Internal.Receipts
  ( ReceiptTable
  , emptyReceiptTable
  , PackedRequest
  , packRequest
  , cellTaken
  , packedPrecondition
  , packedTiles
  , packedReplacements
  , packedUnchanging
  , packedWide
  , ObservedCell (..)
  , observedCell
  , observedBy
  , Claim (..)
  , Standing (..)
  , standing
  , standingOf
  , reserveSlot
  , settleSlot
  , releaseSlot
  , releaseHeld
  , acknowledgeSlot
  , slotsHeld
  , slotsReserved
  , slotReservedBy
  , slotsWide
  , slotWidths
  ) where

import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue, tileCoord)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Residency (ArenaId (..), RequestId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (cellLanes, laneCell)

-- | One entry as a slot holds it: the position's three coordinates and the observed and final cells, each as one word by the arena's
-- stable palette indices ('cellLanes'), never by a material's name. The word tells every material and fill of a cell apart, so equal
-- entries are equal cells. Strict, unpacked fields: a request holds its entries within its own closure.
data PackedEntry = PackedEntry {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !Word64 {-# UNPACK #-} !Word64
  deriving stock (Eq)

-- | A request as a slot holds it, in fixed layout: the incarnation, the revision and one to three entries in the order of their
-- positions. Every request of as many entries takes the same room, and the caller's copy is not kept. Equality is the request's identity.
data PackedRequest
  = OneEntry {-# UNPACK #-} !Word64 {-# UNPACK #-} !Word64 {-# UNPACK #-} !PackedEntry
  | TwoEntries {-# UNPACK #-} !Word64 {-# UNPACK #-} !Word64 {-# UNPACK #-} !PackedEntry {-# UNPACK #-} !PackedEntry
  | ThreeEntries {-# UNPACK #-} !Word64 {-# UNPACK #-} !Word64 {-# UNPACK #-} !PackedEntry {-# UNPACK #-} !PackedEntry {-# UNPACK #-} !PackedEntry
  deriving stock (Eq)

-- | Pack a request against the arena's palette, or 'Nothing' for one with a cell the arena cannot hold ('packedCell'): it can never be
-- the observation or the result of an operation of this arena.
packRequest ∷ ExactCorners → Palette → ReceiptRequest → Maybe PackedRequest
packRequest exact palette request = do
  entries ← traverse packEntry (requestEntries request)
  let ArenaId aid = requestIncarnation request
      Revision rev = requestRevision request
  Just $! case entries of
    [a] → OneEntry aid rev a
    [a, b] → TwoEntries aid rev a b
    [a, b, c] → ThreeEntries aid rev a b c
    _ → error "a request has one to three entries"
  where
    packEntry e = do
      let TileCoord x y z = entryTile e
      observed ← packedCell exact palette (entryObserved e)
      final ← packedCell exact palette (entryFinal e)
      Just $! PackedEntry (axisValue x) (axisValue y) (axisValue z) observed final

-- | THE ONE CHECK OF WHAT A CELL AN EDIT NAMES MAY BE, whether a replacement observes or asks for it or a narrowing observes it: its word
-- by the arena's palette. 'Nothing' for a cell the arena cannot hold: one with a corner of a material the palette does not assign, a
-- solid that raises no corner, or exact corner contents where the arena does not accept them.
packedCell ∷ ExactCorners → Palette → Cell → Maybe Word64
packedCell exact palette cell = if cellTaken exact cell then cellLanes palette cell else Nothing

-- | Whether an arena takes such a cell from an edit at all: exact corner contents only where it was opened to accept them.
cellTaken ∷ ExactCorners → Cell → Bool
cellTaken exact cell = case (exact, cell) of
  (RefuseExactCorners, CornerExact _) → False
  _ → True

-- | The cell a narrowing's caller observed, as the request's record holds it: its word, or that the arena cannot hold such a cell. The
-- caller's copy, and the material names in it, are not kept.
data ObservedCell
  = ObservedCell {-# UNPACK #-} !Word64
  | -- | It matches no cell of the arena, so the narrowing settles stale like any other observation that differs.
    UnmatchedCell
  deriving stock (Eq)

observedCell ∷ ExactCorners → Palette → Cell → ObservedCell
observedCell exact palette = maybe UnmatchedCell ObservedCell . packedCell exact palette

-- | The observed cell again, with the materials the arena holds, or 'Nothing' for one that matches none.
observedBy ∷ Palette → ObservedCell → Maybe Cell
observedBy palette = \case
  ObservedCell word → Just (heldCell palette word)
  UnmatchedCell → Nothing

-- | The cell of a word packed with this palette, whose indices are stable: every index it holds is found.
heldCell ∷ Palette → Word64 → Cell
heldCell palette = fromMaybe (error "a packed cell names no cell of its arena") . laneCell palette

-- A packed request is also what a replacement's command holds: it keeps nothing of the caller's, and the record's charge covers it.

-- | The incarnation and content revision a request observed.
packedPrecondition ∷ PackedRequest → (ArenaId, Revision)
packedPrecondition = \case
  OneEntry aid rev _ → (ArenaId aid, Revision rev)
  TwoEntries aid rev _ _ → (ArenaId aid, Revision rev)
  ThreeEntries aid rev _ _ _ → (ArenaId aid, Revision rev)

packedEntryList ∷ PackedRequest → [PackedEntry]
packedEntryList = \case
  OneEntry _ _ a → [a]
  TwoEntries _ _ a b → [a, b]
  ThreeEntries _ _ a b c → [a, b, c]

-- | The positions a request names, in order.
packedTiles ∷ PackedRequest → [TileCoord]
packedTiles = map entryAt . packedEntryList

entryAt ∷ PackedEntry → TileCoord
entryAt (PackedEntry x y z _ _) = either (error . show) id (tileCoord (toInteger x) (toInteger y) (toInteger z))

-- | Whether a request has more entries than a slot's own charge covers ('receiptSlotEntries'): three. While its slot holds it, it is
-- charged 'receiptExtensionBytes' beside the table.
packedWide ∷ PackedRequest → Bool
packedWide = \case
  OneEntry {} → False
  TwoEntries {} → False
  ThreeEntries {} → True

-- | Whether every entry's final cell is its observed cell.
packedUnchanging ∷ PackedRequest → Bool
packedUnchanging = all (\(PackedEntry _ _ _ observed final) → observed == final) . packedEntryList

-- | A request's cells again, with the materials the arena holds. The palette is the arena's the request was packed against,
-- whose indices are stable, so every index it holds is found.
packedReplacements ∷ Palette → PackedRequest → [CellReplacement]
packedReplacements palette = map entry . packedEntryList
  where
    entry e@(PackedEntry _ _ _ observed final) = CellReplacement (entryAt e) (heldCell palette observed) (heldCell palette final)

-- | The operation a request was admitted for.
data Claim = Claim !OperationId !PackedRequest
  deriving stock (Eq)

-- | A slot, in fixed layout: a reservation names its request; a settled slot holds its receipt's incarnation, revision and flag.
data Slot
  = Reserved {-# UNPACK #-} !Word64 !PackedRequest
  | Settled !PackedRequest {-# UNPACK #-} !Word64 {-# UNPACK #-} !Word64 !Bool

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

-- | The same for a request that may not pack ('packRequest'). The held identity is
-- checked first, on the request as the caller gave it: a request that cannot be packed can never equal a held one, so for a held identity
-- it is a different request, a 'Conflict', and no packing failure preempts that. Only a free identity with a request that cannot be packed
-- is invalid input ('Nothing'): nothing is held to compare it with, and nothing could be reserved for it.
standingOf ∷ OperationId → Maybe PackedRequest → ReceiptTable → Maybe Standing
standingOf op packed table@(ReceiptTable slots) = case (Map.member op slots, packed) of
  (True, Nothing) → Just Conflict
  (_, Just request) → Just (standing op request table)
  (False, Nothing) → Nothing

standing ∷ OperationId → PackedRequest → ReceiptTable → Standing
standing op request (ReceiptTable slots) = case Map.lookup op slots of
  Nothing
    | Map.size slots >= receiptSlots → Full
    | otherwise → Fresh
  Just (Reserved _ held)
    | held == request → InFlight
    | otherwise → Conflict
  Just (Settled held aid rev changed)
    | held == request → Replay (EditReceipt (ArenaId aid) (Revision rev) changed)
    | otherwise → Conflict

-- | Reserve a slot of a fresh identity for a request. Nothing when the identity is held or no slot is free.
reserveSlot ∷ RequestId → Claim → ReceiptTable → Maybe ReceiptTable
reserveSlot (RequestId rid) (Claim op request) table@(ReceiptTable slots) = case standing op request table of
  Fresh → Just (ReceiptTable (Map.insert op (Reserved rid request) slots))
  _ → Nothing

-- | Settle the slot the request reserved with its receipt. Nothing when the slot is not that request's reservation. The exact
-- request lives only in the slot: a request names its slot by its operation identity and its own identity.
settleSlot ∷ RequestId → OperationId → EditReceipt → ReceiptTable → Maybe ReceiptTable
settleSlot (RequestId rid) op (EditReceipt (ArenaId aid) (Revision rev) changed) (ReceiptTable slots) = case Map.lookup op slots of
  Just (Reserved holder held) | holder == rid → Just (ReceiptTable (Map.insert op (Settled held aid rev changed) slots))
  _ → Nothing

-- | Release a reservation the request holds. A slot another request reserved, or one already settled, is left alone.
releaseSlot ∷ RequestId → OperationId → ReceiptTable → ReceiptTable
releaseSlot (RequestId rid) op (ReceiptTable slots) = case Map.lookup op slots of
  Just (Reserved holder _) | holder == rid → ReceiptTable (Map.delete op slots)
  _ → ReceiptTable slots

-- | Release whatever reservation a request holds, for a request that no longer keeps its operation identity.
releaseHeld ∷ RequestId → ReceiptTable → ReceiptTable
releaseHeld (RequestId rid) (ReceiptTable slots) = ReceiptTable (Map.filter held slots)
  where
    held = \case
      Reserved holder _ → holder /= rid
      Settled {} → True

-- | Free the slot of a settled receipt. A reservation is never freed, and an identity the table does not hold changes
-- nothing.
acknowledgeSlot ∷ OperationId → ReceiptTable → (Acknowledgment, ReceiptTable)
acknowledgeSlot op (ReceiptTable slots) = case Map.lookup op slots of
  Nothing → (NotRetained, ReceiptTable slots)
  Just (Reserved _ _) → (NotSettled, ReceiptTable slots)
  Just (Settled {}) → (Acknowledged, ReceiptTable (Map.delete op slots))

-- | The slots in use, reserved or settled.
slotsHeld ∷ ReceiptTable → Int
slotsHeld (ReceiptTable slots) = Map.size slots

-- | The slots reserved and not yet settled.
slotsReserved ∷ ReceiptTable → Int
slotsReserved (ReceiptTable slots) = Map.size (Map.filter reserved slots)
  where
    reserved = \case
      Reserved _ _ → True
      Settled {} → False

-- | Whether a slot is still reserved under a request.
slotReservedBy ∷ RequestId → ReceiptTable → Bool
slotReservedBy (RequestId rid) (ReceiptTable slots) = or [holder == rid | Reserved holder _ ← Map.elems slots]

-- | The slots, reserved or settled, that hold a request charged beside the table ('packedWide').
slotsWide ∷ ReceiptTable → Int
slotsWide (ReceiptTable slots) = Map.size (Map.filter (packedWide . slotRequest) slots)

-- | How many entries the request of each slot holds, for a check of the charge that asks nothing of 'packedWide'.
slotWidths ∷ ReceiptTable → [Int]
slotWidths (ReceiptTable slots) = map (length . packedEntryList . slotRequest) (Map.elems slots)

slotRequest ∷ Slot → PackedRequest
slotRequest = \case
  Reserved _ request → request
  Settled request _ _ _ → request
