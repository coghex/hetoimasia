-- | One point lookup of the count of a region's changed cells ('readerRegionCount') against a pinned committed version of the store, through
-- the storage backend, as a resumable state machine.
--
-- The count is the store's own record of how many cells of a region are under a retained terrain run, written in the transaction that changes
-- them, so one lookup answers whether a region holds a change and no run is read. A page the lookup needs and the window lacks is a read job to
-- the backend, never an absence: the step submits ONE read job and names the wait, and when the page is in the window the lookup runs again. A page
-- that fails or reads back invalid fails the lookup typed, and a region is never answered no for it. One lookup reads at most
-- 'readLandingPages' of the tree's height pages, far under the pages one reader may pin: a lookup that finds the window full starts again on an
-- empty one, and one that fills an empty window is a defect of the bound.
--
-- State, owner, thread, lifetime: as "Hetoimasia.Terrain.Runtime.Backed.Gather": the terrain owner's, on its one thread. The pin belongs to the
-- caller (a regional build's one committed version): the lookup holds a window of it and releases nothing.
module Hetoimasia.Terrain.Runtime.Backed.Count
  ( Count
  , countOnPin
  , countWindow
  , stepCount
  , cancelCount
  , CProgress (..)
  ) where

import Control.Concurrent.STM (STM, atomically)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Text as Text
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Runtime.Backed.Backend
import Hetoimasia.Terrain.Runtime.Backed.Fault
import Hetoimasia.Terrain.Runtime.Backed.Gather (lostTicket, supplied)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service
  ( ReadMode (..)
  , Ticket
  , awaitTicket
  , cancelTicket
  , discardTicket
  , pollTicket
  , submitRead
  , withOutcome
  )
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
  ( Condition (..)
  , ReadOutcome (..)
  , ReaderToken
  , Store
  , readerRegionCount
  , readerWindow
  , storeConfig
  )
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, windowSize)

-- | A pinned lookup's continuation.
data Count = Count
  { cToken ∷ !ReaderToken
  , cWindow ∷ !Window
  , cRegion ∷ !RegionCoord
  , cFetch ∷ !(Maybe (PageNo, Ticket))
  , cDraining ∷ !Bool
  , cPin ∷ !Int
  -- ^ The pages this lookup may pin.
  , cFresh ∷ !Bool
  -- ^ The window holds only what this lookup read: one that filled a window it did not start empty is begun again on an empty one, once.
  , cRefused ∷ !(Map PageNo Condition)
  -- ^ Pages the build already failed to read, with their cause: a lookup that needs one fails with 'HandlePausedFor' that cause and never reads it
  -- again.
  }

data CProgress
  = CMore
  | CBlocked !(STM ())
  | -- | The cells of the region under a retained terrain run at the pinned version: 'Nothing' for a region with none.
    CDone !(Maybe Int)
  | CFailed !Handling
  | CDrained

-- | A lookup on a pin its caller holds and keeps, through the window an earlier read on that pin left, which the caller takes back with 'countWindow'.
countOnPin ∷ Int → ReaderToken → Window → Map PageNo Condition → RegionCoord → Count
countOnPin pin token window refused region = Count token window region Nothing False pin False refused

-- | The window the lookup reads through, for the next read on the same pin.
countWindow ∷ Count → Window
countWindow = cWindow

-- | One step: take a finished read's outcome, or make the lookup once (which may ask for one page). Called masked.
stepCount ∷ Io → Closing → Store → Count → IO (Count, CProgress)
stepCount io closing store c = case cFetch c of
  Just (page, ticket) → do
    finished ← atomically (pollTicket (ioService io) ticket)
    if not finished
      then pure (c, CBlocked (awaitTicket (ioService io) ticket))
      else
        if cDraining c
          then discardTicket (ioService io) ticket >> pure (c {cFetch = Nothing}, CDrained)
          else
            withOutcome (ioService io) ticket (\outcome → pure $! supplied closing (storeConfig store) page (cWindow c) outcome) >>= \case
              Nothing → (\handling → (c {cFetch = Nothing}, CFailed handling)) <$> lostTicket closing io
              Just (Left handling) → pure (c {cFetch = Nothing}, CFailed handling)
              Just (Right window) → pure (c {cWindow = window, cFetch = Nothing}, CMore)
  Nothing
    | cDraining c → pure (c, CDrained)
    | otherwise → case readerRegionCount store (cToken c) (cWindow c) (cRegion c) of
        Read count → pure (c, CDone count)
        ReadCorrupt why → pure (c, CFailed (HandlePause CondIntegrity (FaultIntegrity (FromStore why))))
        ReadStale → pure (c, CFailed (HandleDefect "a lookup's own pin was stale"))
        ReadWrongWindow why → pure (c, CFailed (HandleDefect (Text.pack ("a lookup's window was refused: " <> show why))))
        ReadNeeds page
          | Just cause ← Map.lookup page (cRefused c) → pure (c, CFailed (HandlePausedFor cause))
          | windowSize (cWindow c) >= cPin c →
              pure $ case readerWindow store (cToken c) of
                Right fresh | not (cFresh c) → (c {cWindow = fresh, cFresh = True}, CMore)
                Right _ → (c, CFailed (HandleDefect "one lookup did not fit the pages a reader may pin"))
                Left why → (c, CFailed (HandleDefect (Text.pack ("a lookup's own pin was refused: " <> show why))))
          | otherwise →
              submitRead (ioService io) (ioBacking io) (ioClass io) (storeConfig store) page 1 ReadValidated >>= \case
                Left failure → pure (c, CFailed (classifyFailure closing JkRead failure))
                Right ticket → pure (c {cFetch = Just (page, ticket)}, CBlocked (awaitTicket (ioService io) ticket))

-- | The owner no longer wants the lookup: a read in flight is withdrawn or drained. Called masked.
cancelCount ∷ Io → Count → IO (Count, CProgress)
cancelCount io c
  | cDraining c = case cFetch c of
      Nothing → pure (c, CDrained)
      Just (_, ticket) → do
        finished ← atomically (pollTicket (ioService io) ticket)
        if finished
          then discardTicket (ioService io) ticket >> pure (c {cFetch = Nothing}, CDrained)
          else pure (c, CBlocked (awaitTicket (ioService io) ticket))
  | otherwise = case cFetch c of
      Nothing → pure (c {cDraining = True}, CDrained)
      Just (_, ticket) →
        cancelTicket (ioService io) ticket >>= \result → case reactToCancel result of
          CancelWithdrawn → discardTicket (ioService io) ticket >> pure (c {cFetch = Nothing, cDraining = True}, CDrained)
          CancelOutcomeStands → discardTicket (ioService io) ticket >> pure (c {cFetch = Nothing, cDraining = True}, CDrained)
          CancelWaitsForDrain → pure (c {cDraining = True}, CBlocked (awaitTicket (ioService io) ticket))
          CancelDefect why → pure (c {cFetch = Nothing, cDraining = True}, CFailed (HandleDefect why))
