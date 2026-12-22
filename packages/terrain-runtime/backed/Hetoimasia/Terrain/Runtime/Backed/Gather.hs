{-# LANGUAGE BangPatterns #-}
-- | Reading the replacement runs (air or a corner mask) of some columns from a pinned committed version of the store,
-- through the storage backend, as a resumable state machine.
--
-- Every read of terrain a client can ask for (a cell, a column's runs, a surface) and every
-- load of resident detail is answered from the immutable source plus the removals that are
-- authoritative in the store. This is how those replacements are fetched: a reader pins one
-- committed version ('startGather'), the runs of each column are read in key order through a
-- window that holds at most the pages one reader may pin ('readerPinnedCacheBytes'), and the
-- caller builds the answer with the pure query functions over the runs it was given. A page
-- the read needs and the window lacks is a read job to the backend, never an empty answer, never
-- air and never the pristine source: a missing or contradicting page is a typed outcome.
--
-- == One wait, no polling
--
-- 'stepGather' takes every step that needs no waiting and, when it needs a page, submits ONE
-- read job and names the wait ('GBlocked'); the owner composes that wait with its other sources
-- and calls it again. The pin is released by 'endGather' on EVERY exit: success, a typed
-- failure, a cancellation, an exception.
--
-- == State, owner, thread, lifetime
--
-- A 'Gather' and the 'Store' it pins are the terrain owner's, on its one thread. The pin is a
-- record in the store (accounted as a reader record) and lives from 'startGather' to 'endGather'.
-- The window's pages are copies the window made (the service's result buffer is retired inside the
-- outcome's borrow), at most 'gatherPinLimit' of them.
module Hetoimasia.Terrain.Runtime.Backed.Gather
  ( Gather
  , GatherRun
  , PackedRuns (..)
  , packedRunList
  , packedRunListDescending
  , packedRunCount
  , packedRunColumns
  , packedRunPalette
  , packedRunKinds
  , packedRunsOf
  , keepRuns
  , chunkRuns
  , Chunks
  , chunkList
  , GatherRefusal (..)
  , pinCommitted
  , startGather
  , startGatherWith
  , startGatherCapped
  , startGatherFloored
  , startGatherChanges
  , startGatherLoad
  , observingWrites
  , gatherOnPin
  , gatherWindow
  , stepGather
  , cancelGather
  , endGather
  , gatherInFlight
  , gatherDraining
  , gatherVersion
  , GProgress (..)
  , gatherWindowPages
  , gatherPeakWindow
  , gatherCap
  , gatherAsked
  , gatherPin
  , gatherFetching
  , gatherPinLimit
  , loadPinLimit
  , lostTicket
  , supplied
  ) where

import Control.Concurrent.STM (STM, atomically)
import Control.Monad.ST (RealWorld, stToIO)
import Data.Int (Int64)
import Data.Maybe (fromMaybe, isNothing)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Bits (countTrailingZeros, popCount, shiftL, shiftR, (.&.), (.|.))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Lazy as BL
import Data.ByteString.Short (ShortByteString)
import qualified Data.ByteString.Short as SBS
import Data.Word (Word64)
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Cell (..), Column, mkColumn, mkZRange)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), regionLevels)
import Hetoimasia.Terrain.Residency (Coverage, coverageIntervals)
import Hetoimasia.Terrain.Changes
  ( Changes
  , ChangesBuilder
  , appendChangeRun
  , finishChangesAtCapacity
  , gatheredChunkRuns
  , gatheredStepBytes
  , newChangesBuilder
  , replacementRunsMeetingLevels
  )
import Hetoimasia.Terrain.Discovery (RecordKey (..), RunBody (..), RunValue (..), bodyRetained, recordRun)
import Hetoimasia.Terrain.Palette (Palette, mkPackedBits, packCell, packedBits, unpackCell)
import Hetoimasia.Terrain.Shape (cornerMaskValue, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Backed.Backend
import Hetoimasia.Terrain.Runtime.Backed.Fault
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service
  ( BackingView (..)
  , Outcome
  , ReadMode (..)
  , Ticket
  , awaitTicket
  , backingView
  , cancelTicket
  , discardTicket
  , pollTicket
  , submitRead
  , withOutcome
  )
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (StorageFailure (BackingClosed))
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (readerPinnedCacheBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo, TreeId (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
  ( Condition (..)
  , ReadOutcome (..)
  , ReaderRefusal
  , ReaderToken
  , Store
  , acquireReader
  , maxRangeRecords
  , readerRangeFold
  , readerVersion
  , readerWindow
  , releaseReader
  , storeConfig
  )
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (IntegrityWhy, RangeStart (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (cellOfLanes, cornerLanes, encodeKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreConfig, cfgTotalPages, windowPageBytes)
import Hetoimasia.Terrain.Runtime.Store.Internal.Protocol (Supply (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window, windowInsert, windowPalette, windowSize)

-- | One run of a column as the store holds it: its levels @[lo, hi)@ and what it does to them (air, a corner mask of the
-- source's own cell, one exact cell, or nothing but naming the void of levels that read the source). The void a run names is
-- not carried: a reader of cells and the plan of a region's knowledge need where the runs are and what they make, and the
-- node of a void is read from the store by the query that needs it. A consumer of cells reads
-- 'Hetoimasia.Terrain.Discovery.bodyRetained' of the body.
type GatherRun = (Column, Int64, Int64, RunBody)

-- | The pages one reader may pin: its window never holds more.
gatherPinLimit ∷ Int
gatherPinLimit = fromIntegral (readerPinnedCacheBytes `div` fromIntegral windowPageBytes)

-- | The pages a load's gather may pin: the reader's credit less the step in flight ('gatheredStepBytes').
loadPinLimit ∷ Int
loadPinLimit = fromIntegral ((readerPinnedCacheBytes - gatheredStepBytes) `div` fromIntegral windowPageBytes)

-- | A reader's pinned continuation.
data Gather = Gather
  { gToken ∷ !ReaderToken
  , gWindow ∷ !Window
  , gColumns ∷ !Demand
  -- ^ Columns still to read (the one in progress first), each with the levels its request needs,
  -- @[lo, hi)@: only the runs that meet them are read on to and kept.
  , gStart ∷ !(Maybe RangeStart)
  -- ^ Where the column in progress resumes; 'Nothing' before its first call.
  , gPin ∷ !Int
  -- ^ The pages this reader may pin.
  , gLimit ∷ !Int
  -- ^ Records the next ranged read asks for; halved when a fresh window of 'gatherPinLimit' pages is not enough.
  , gStrikes ∷ !Int
  -- ^ Times in a row the window filled before the call could finish.
  , gPeak ∷ !Int
  -- ^ The most pages the window held when a ranged read answered.
  , gRuns ∷ ![(Column, Chunks)]
  -- ^ Runs found, by column in the order the columns were read, the column in progress first, each run as the 24 bytes a kept run is charged ('packGathered'): its two
  -- ends and one payload word. A column holds the chunks of its batches, newest first, each at most one read's records, so a batch is appended without copying
  -- what the column already holds.
  , gSink ∷ !(Maybe Sink)
  -- ^ 'Just' the overlay being written, for a gather that keeps no runs but their overlay (a load: 'startGatherChanges'); 'Nothing' for one that keeps them
  -- packed ('gRuns'). Both are fed by the same stream of batches, and only one of them retains it.
  , gCap ∷ !Int
  -- ^ The most runs the gather may keep: what the ranges it reads can hold ('maxBound' for a load).
  -- Keeping more is a defect, checked at every step.
  , gKept ∷ !Int
  -- ^ How many runs 'gRuns' holds.
  , gAsked ∷ ![(Column, Int64, Int64)]
  -- ^ The columns and levels the gather was asked to read (for the evidence of its cap); none for a load, which has no cap.
  , gFetch ∷ !(Maybe (PageNo, Ticket))
  , gVersion ∷ !Word64
  -- ^ The committed version the pin holds.
  , gDraining ∷ !Bool
  -- ^ The owner cancelled the gather: a read in flight is drained, never taken.
  , gRefused ∷ !(Map PageNo Condition)
  -- ^ Pages a regional build already failed to read, with the cause it recorded: a step that needs
  -- one answers 'HandlePausedFor' that cause instead of reading it again. Empty for every other read.
  , gFloored ∷ !Bool
  -- ^ Whether each range also keeps the run at or below its lower end when that run ends before it: the nearest run
  -- below the range, which a surface read steps down to. 'startGatherFloored'.
  , gObserve ∷ !(IO ())
  -- ^ For a suite: run while a load's step holds both the runs it decoded and the overlay it writes them to.
  -- 'observingWrites'; nothing otherwise.
  }

-- | The columns a gather has still to read, ascending by column, each with the levels its request needs.
data Demand
  = -- | Given one by one.
    Listed ![(Column, Int64, Int64)]
  | -- | A load's: columns of one region, all over the levels @[lo, hi)@. It is where the region's columns begin, those
    -- levels, and a bit for each column still to read, bit @16 x + y@ of the region's, in four words. It holds no column:
    -- each is made as it is read, so a load's demand takes the same few words however many columns it has.
    Marked !Int64 !Int64 !Int64 !Int64 !Word64 !Word64 !Word64 !Word64

-- | The column to read next and what remains after it.
nextDemand ∷ Demand → Maybe ((Column, Int64, Int64), Demand)
nextDemand = \case
  Listed [] → Nothing
  Listed (first : more) → Just (first, Listed more)
  Marked x y lo hi a b c d
    | a /= 0 → Just (marked 0 a, Marked x y lo hi (cleared a) b c d)
    | b /= 0 → Just (marked 64 b, Marked x y lo hi a (cleared b) c d)
    | c /= 0 → Just (marked 128 c, Marked x y lo hi a b (cleared c) d)
    | d /= 0 → Just (marked 192 d, Marked x y lo hi a b c (cleared d))
    | otherwise → Nothing
    where
      cleared word = word .&. (word - 1)
      marked base word =
        let (lx, ly) = (base + countTrailingZeros word) `divMod` 16
            -- a load's columns were checked as columns when it was dispatched ('startGatherLoad')
            column = either (error . show) id (mkColumn (toInteger x + toInteger lx) (toInteger y + toInteger ly))
         in (column, lo, hi)

-- | A gather that runs the action each time a load's step is about to write its decoded runs into the overlay, both
-- then live, for a suite to read the heap there. It changes nothing the gather does.
observingWrites ∷ IO () → Gather → Gather
observingWrites action g = g {gObserve = action}

-- | The packed overlay a load's gather writes as it reads. Its arrays are allocated once, at its first step, for the
-- most columns and runs its ranges can hold, and no step grows or copies them.
data Sink
  = -- | Not allocated yet: the columns and the runs it will hold at the most.
    Unopened !Int !Int
  | -- | The owner's alone, on its one thread: a step writes it in place.
    Open !(ChangesBuilder RealWorld)

-- | The window the gather holds, in pages (for the bound's example and the evidence).
gatherWindowPages ∷ Gather → Int
gatherWindowPages = windowSize . gWindow

-- | The most pages the window held when a ranged read answered (the evidence of the window's bound).
gatherPeakWindow ∷ Gather → Int
gatherPeakWindow = gPeak

-- | The page whose read the gather has submitted and not yet taken, if any.
gatherFetching ∷ Gather → Maybe PageNo
gatherFetching = fmap fst . gFetch

-- | The pages the gather's window may pin.
gatherPin ∷ Gather → Int
gatherPin = gPin

-- | The most runs the gather may keep.
gatherCap ∷ Gather → Int
gatherCap = gCap

-- | The columns and levels the gather was asked to read.
gatherAsked ∷ Gather → [(Column, Int64, Int64)]
gatherAsked = gAsked

-- | Where a step left the gather.
data GProgress
  = -- | A step was taken and nothing is owed: step again (after serving whatever else the owner has to do).
    GMore
  | -- | Wait for this (one read job), then 'stepGather' again.
    GBlocked !(STM ())
  | -- | Every run of every column, ascending by column and level. The pin is still held: 'endGather'.
    GDone !PackedRuns
  | -- | A gather that built the packed overlay of its runs as it read ('startGatherChanges'), and how many runs it read. The pin is still held: 'endGather'.
    GChanges !Changes !Int
  | -- | The read ended with the decision for its cause. The pin is still held: 'endGather'.
    GFailed !Handling
  | -- | The gather was cancelled and its read job has drained: nothing of the backend is held for it. The
    -- pin is still held: 'endGather'.
    GDrained

-- | Why a gather could not begin.
data GatherRefusal
  = -- | The store has as many readers as it may pin: wait for one to be released.
    NoPin !ReaderRefusal
  | -- | The pin the store had just handed out was refused by its own window: a defect.
    PinRefused
  deriving stock (Eq, Show)

-- | Pin the committed version for a read, with its window and its version. Every read of the live side begins here (a gather, a load, a
-- query, a regional build). A store that accepts exact corner contents is read as any other: each of them has a form for the four lanes.
pinCommitted ∷ Store → Either GatherRefusal (ReaderToken, Store, Window, Word64)
pinCommitted store = case acquireReader store of
  Left refusal → Left (NoPin refusal)
  Right (token, pinned) → case (readerWindow pinned token, readerVersion pinned token) of
    (Right window, Right version) → Right (token, pinned, window, version)
    _ → Left PinRefused

-- | Pin the committed version and begin reading the runs of the columns that meet their ranges.
startGather ∷ Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGather = startGatherWith gatherPinLimit

-- | 'startGather' with a smaller number of pinned pages, so a suite can reach the window's limit with a
-- small store. The production bound is 'gatherPinLimit'.
startGatherWith ∷ Int → Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherWith pin = startGatherCapped pin maxBound

-- | 'startGatherWith' keeping at most @cap@ runs: the reader's window then pins at most @pin@ pages, the
-- reader's pin credit less what the kept runs may hold, so the two together never pass the credit. The
-- cap is what the ranges read can hold, so it never cuts an answer short: a step that would keep more is
-- a defect ('GFailed', 'HandleDefect'), never a truncation.
startGatherCapped ∷ Int → Int → Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherCapped = startGatherWhere False

-- | 'startGatherCapped' that also keeps, for each range, the run at or below its lower end when it ends before the range:
-- the nearest run below it. A surface read steps down to it across a gap no run covers, and a range placed above every
-- run keeps the column's last run. The cap counts it: one more for each range.
startGatherFloored ∷ Int → Int → Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherFloored = startGatherWhere True

-- | A gather for a load: it keeps no runs, only the packed overlay they make, written as each batch is read, so it holds what the load's scratch is reserved
-- for (24 bytes a run and 48 a column its ranges can hold, allocated at the first step) and its demand. It pins the reader's
-- credit less the step in flight ('loadPinLimit') and has no cap. Here the columns are given one by one, each once.
startGatherChanges ∷ Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherChanges store columns =
  -- a column's ranges hold at most a run for each of their levels
  loading (length columns) (sum [replacementRunsMeetingLevels (fromIntegral (hi - lo)) | (_, lo, hi) ← columns]) <$> startGatherOf False loadPinLimit maxBound store (Listed columns) []

-- | 'startGatherChanges' of what a load job reads of its region: every column its coverage touches, each over the
-- region's loadable extent (@levels@ of the region's levels from its floor), not only its cells: what it makes resident
-- merges with the column's resident segments in the region, which are rebuilt with it, and those lie only where
-- something was loaded. The coverage's columns must be columns, as 'Hetoimasia.Terrain.Runtime.Backed.LoadJob.checkPieces'
-- checks. The gather keeps neither the coverage nor a list of its columns.
startGatherLoad ∷ Int64 → RegionCoord → Coverage → Store → Either GatherRefusal (Store, Gather)
startGatherLoad levels (RegionCoord rx ry rz) cover store =
  loading count (count * replacementRunsMeetingLevels (fromIntegral height)) <$> startGatherOf False loadPinLimit maxBound store demand []
  where
    count = popCount a + popCount b + popCount c + popCount d
    height = min levels (fromIntegral regionLevels)
    bottom = fromIntegral rz * fromIntegral regionLevels
    demand = Marked (fromIntegral rx * 16) (fromIntegral ry * 16) bottom (bottom + height) a b c d
    Bits4 a b c d = foldl' mark (Bits4 0 0 0 0) (map fst (coverageIntervals cover))
    mark (Bits4 p q r t) (lx, ly) =
      let (word, bit) = (16 * lx + ly) `divMod` 64
          set = (.|. (1 `shiftL` bit))
       in case word of
            0 → Bits4 (set p) q r t
            1 → Bits4 p (set q) r t
            2 → Bits4 p q (set r) t
            _ → Bits4 p q r (set t)

-- | The four words of a demand's columns as they are marked.
data Bits4 = Bits4 !Word64 !Word64 !Word64 !Word64

-- | A pinned gather made to write the overlay of at most these columns and runs.
loading ∷ Int → Int → (Store, Gather) → (Store, Gather)
loading !columns !runs (store, g) = (store, g {gSink = Just (Unopened columns runs), gLimit = chunkRuns})

startGatherWhere ∷ Bool → Int → Int → Store → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherWhere floored pin cap store columns = startGatherOf floored pin cap store (Listed columns) columns

-- | Pin the committed version for a gather of this demand, keeping @asked@ as what it was asked to read.
startGatherOf ∷ Bool → Int → Int → Store → Demand → [(Column, Int64, Int64)] → Either GatherRefusal (Store, Gather)
startGatherOf floored pin cap store demand asked = do
  (token, pinned, window, version) ← pinCommitted store
  Right (pinned, Gather token window demand Nothing pin maxRangeRecords 0 0 [] Nothing cap 0 asked Nothing version False Map.empty floored (pure ()))

-- | A gather on a pin its caller already holds and keeps (a regional build's one committed version):
-- it reads through the window it is given, refuses the pages the caller already failed to read, and
-- never releases the pin ('endGather' is the caller's own, once, for the pin as a whole). The caller
-- takes the window back with 'gatherWindow' for its next read on the same pin. Its window may pin the
-- pages it is given (the reader's whole credit, 'gatherPinLimit', in production): what it keeps is charged to its caller's reservation, as a load's is.
gatherOnPin ∷ Int → ReaderToken → Word64 → Window → Map PageNo Condition → Int → [(Column, Int64, Int64)] → Gather
gatherOnPin pin token version window refused cap columns = Gather token window (Listed columns) Nothing pin maxRangeRecords 0 0 [] Nothing cap 0 columns Nothing version False refused False (pure ())

-- | The window the gather reads through, for the next read on the same pin.
gatherWindow ∷ Gather → Window
gatherWindow = gWindow

-- | End a gather: the pin is released (releasing twice changes nothing). Called on every exit, and only
-- once no read of it is in flight ('GDone', 'GFailed' or 'GDrained').
endGather ∷ Store → Gather → Store
endGather store g = snd (releaseReader (gToken g) store)

-- | Whether the gather was cancelled and waits for its read to drain.
gatherDraining ∷ Gather → Bool
gatherDraining = gDraining

-- | Whether a read job of the gather is in flight (submitted and not yet taken).
gatherInFlight ∷ Gather → Bool
gatherInFlight = maybe False (const True) . gFetch

-- | The version the gather pinned.
gatherVersion ∷ Gather → Word64
gatherVersion = gVersion

-- | What a step's fold over its records holds between two records. Every field is strict, so a record is not held once it has passed.
data Stepped = Stepped
  { stSeen ∷ !Int
  -- ^ Records read.
  , stPhase ∷ !Phase
  , stEnded ∷ !Bool
  -- ^ A record after the column, or a run past its range, has passed.
  , stGroup ∷ ![(Int64, Int64, RunBody)]
  -- ^ Runs to keep that are not packed yet, newest first, at most 'chunkRuns'.
  , stGroupSize ∷ !Int
  , stRuns ∷ ![(Column, Chunks)]
  , stKept ∷ !Int
  -- ^ Runs this step kept.
  , stRanged ∷ !Bool
  -- ^ A run of the column has passed.
  , stUnpacked ∷ !Bool
  -- ^ A run had no packed form.
  , stLast ∷ !(Maybe RecordKey)
  }

-- | Where a step's read is against its column: before its records, among them, or past them.
data Phase = Before | Within | After

-- | The records a ranged read of this gather asks for at the most: a load's step keeps its runs unpacked until the
-- step ends, so it reads no more than one group holds.
stepRecords ∷ Gather → Int
stepRecords g = maybe maxRangeRecords (const chunkRuns) (gSink g)

-- | Take ONE step: take a finished read's outcome, or make one ranged read of the store (which may ask for
-- one page). The owner calls it masked. A step is bounded by one ranged read: at most 'maxRangeRecords'
-- records through a window of at most the gather's pinned pages.
stepGather ∷ Io → Closing → Store → Gather → IO (Gather, GProgress)
stepGather io closing store g = case gFetch g of
  Just (page, ticket) → do
    finished ← atomically (pollTicket (ioService io) ticket)
    if not finished
      then pure (g, GBlocked (awaitTicket (ioService io) ticket))
      else
        if gDraining g
          then discardTicket (ioService io) ticket >> pure (g {gFetch = Nothing}, GDrained)
          else
            withOutcome (ioService io) ticket (\outcome → pure $! supplied closing (storeConfig store) page (gWindow g) outcome) >>= \case
              -- a finished job whose outcome cannot be taken: the closure, or a lost ticket (never a spin)
              Nothing → (\handling → (g {gFetch = Nothing}, GFailed handling)) <$> lostTicket closing io
              Just (Left handling) → pure (g {gFetch = Nothing}, GFailed handling)
              Just (Right window) → pure (g {gWindow = window, gFetch = Nothing}, GMore)
  Nothing
    | gDraining g → pure (g, GDrained)
    | otherwise → case nextDemand (gColumns g) of
        Nothing → case gSink g of
          Nothing → pure (g, GDone (PackedRuns palette (gRuns g)))
          Just sink →
            opened sink >>= \case
              Left why → pure (g, GFailed (unpackable why))
              Right builder →
                -- no copy: the load's scratch reserves the arrays' capacities, and nothing for a second pair
                stToIO (finishChangesAtCapacity builder) >>= \case
                  Right changes → pure (g {gSink = Just (Open builder)}, GChanges changes (gKept g))
                  Left why → pure (g, GFailed (unpackable why))
        Just ((column, from, to), rest) →
          -- A COLUMN IS READ ONLY OVER THE LEVELS ITS REQUEST NEEDS: from the run at or below the range's
          -- floor (a run that began below it may reach into it), up to the first run that starts at or past
          -- its top; only the runs that meet the range are kept
          let start = maybe (RangeFloor (KeyRun column from)) id (gStart g)
           in case readerRangeFold store (gToken g) (gWindow g) TreeRuns start (gLimit g) (absorb column from to) (steppedFrom g) of
                Read stepped →
                  let done = if isNothing (gSink g) then flush column stepped else stepped
                      -- the column ends at the first record of another column after it, at a run past its range,
                      -- or when the tree ends
                      ended = stEnded done || stSeen done < gLimit g
                      g' = g {gRuns = stRuns done, gKept = gKept g + stKept done, gStrikes = 0, gPeak = max (gPeak g) (windowSize (gWindow g))}
                      advanced sunk
                        | ended = (sunk {gColumns = rest, gStart = Nothing, gLimit = stepRecords sunk}, GMore)
                        | otherwise = (sunk {gStart = RangeAfter <$> stLast done}, GMore)
                   in -- WHAT IS KEPT NEVER PASSES THE CAP, at any step: the cap is what the ranges can hold
                      -- (disjoint runs, at least a level each), so passing it is a defect
                      if stUnpacked done
                        then pure (g, GFailed (HandleDefect "a run named a cell the arena's palette cannot pack"))
                        else
                          if gKept g' > gCap g
                            then pure (g, GFailed (HandleDefect (Text.pack ("a read kept " <> show (gKept g') <> " runs, more than the " <> show (gCap g) <> " its ranges can hold"))))
                            else case gSink g of
                              Nothing → pure (advanced g')
                              -- a load writes the step's runs into its overlay, and keeps none of them
                              Just sink →
                                opened sink >>= \case
                                  Left why → pure (g, GFailed (unpackable why))
                                  Right builder →
                                    gObserve g >> sinkRuns builder column (reverse (stGroup done)) >>= \case
                                      Right () → pure (advanced g' {gSink = Just (Open builder)})
                                      Left why → pure (g, GFailed (unpackable why))
                ReadNeeds page
                  | Just cause ← Map.lookup page (gRefused g) → pure (g, GFailed (HandlePausedFor cause))
                  | windowSize (gWindow g) >= gPin g →
                      -- the pin holds no more pages. A fresh window first; if the same call fills a fresh
                      -- window too, it asks for fewer records
                      pure $
                        if gStrikes g == 0
                          then ((restart g) {gStrikes = 1}, GMore)
                          else
                            if gLimit g > 1
                              then ((restart g) {gLimit = gLimit g `div` 2, gStrikes = 0}, GMore)
                              else (g, GFailed (HandleDefect "one record did not fit the pages a reader may pin"))
                  | otherwise →
                      submitRead (ioService io) (ioBacking io) (ioClass io) (storeConfig store) page 1 ReadValidated >>= \case
                        Left failure → pure (g, GFailed (classifyFailure closing JkRead failure))
                        Right ticket → pure (g {gFetch = Just (page, ticket)}, GBlocked (awaitTicket (ioService io) ticket))
                ReadCorrupt why → pure (g, GFailed (corrupt why))
                ReadStale → pure (g, GFailed (HandleDefect "a reader's own pin was stale"))
                ReadWrongWindow why → pure (g, GFailed (HandleDefect (Text.pack ("a reader's window was refused: " <> show why))))
  where
    palette = windowPalette (gWindow g)
    steppedFrom x = Stepped 0 Before False [] 0 (gRuns x) 0 False False Nothing
    opened = \case
      Open builder → pure (Right builder)
      Unopened columns runs → stToIO (newChangesBuilder palette columns 0 runs)
    -- a run that only names a void changes no cell
    sinkRuns _ _ [] = pure (Right ())
    sinkRuns builder column ((lo, hi, body) : more) = case bodyRetained body of
      Nothing → sinkRuns builder column more
      Just run →
        stToIO (appendChangeRun builder column (either (error . show) id (mkZRange (toInteger lo) (toInteger hi))) run)
          >>= either (pure . Left) (const (sinkRuns builder column more))
    unpackable why = HandleDefect (Text.pack ("a load's runs could not be packed: " <> show why))
    -- one record of a step's read, folded: nothing of it is held once it has passed, but its levels and body while its group of at most 'chunkRuns' fills.
    -- The floor may land on an earlier column's last run: it is passed over. ONLY keys below the column are (the tree orders keys by their bytes, the
    -- column's first): the first key of a later column ends the column, read or not
    absorb column from to st key record =
      let seen = st {stSeen = stSeen st + 1, stLast = Just key}
       in case (stPhase st, key) of
            (Before, KeyRun col _) | columnKey col < columnKey column → seen
            (After, _) → seen {stEnded = True}
            (_, KeyRun col lo)
              | col == column
              , Just (hi, RunValue body _) ← recordRun record →
                  let -- the nearest run below the range, when the gather is floored and this is the column's first read
                      nearest = gFloored g && isNothing (gStart g) && not (stRanged seen) && lo <= from && hi <= from
                      within = seen {stPhase = Within, stRanged = True, stEnded = stEnded seen || lo >= to}
                   in if nearest || (hi > from && lo < to) then emit column within lo hi body else within
            _ → seen {stPhase = After, stEnded = True}
    emit column st !lo !hi !body =
      let !item = (lo, hi, body)
          grown = st {stGroup = item : stGroup st, stGroupSize = stGroupSize st + 1, stKept = stKept st + 1}
       in if stGroupSize grown >= chunkRuns && isNothing (gSink g) then flush column grown else grown
    -- the group is packed into chunks, evaluated here; a load's group is instead written to its overlay when the step ends
    flush column st
      | stGroupSize st == 0 = st
      | otherwise =
          let runs = [(column, lo, hi, body) | (lo, hi, body) ← reverse (stGroup st)]
              emptied = st {stGroup = [], stGroupSize = 0}
           in case keepRuns palette runs (stRuns st) of
                Just kept → emptied {stRuns = kept}
                Nothing → emptied {stUnpacked = True}
    restart x = either (const x) (\w → x {gWindow = w}) (readerWindow store (gToken x))
    -- a column's place in the runs tree's key order: the leading bytes of its keys
    columnKey col = BS.take 16 (encodeKey (KeyRun col 0))
    corrupt ∷ IntegrityWhy → Handling
    corrupt why = HandlePause CondIntegrity (FaultIntegrity (FromStore why))

-- | The owner no longer wants this gather (its request ended, its arena closed). A read in flight is
-- withdrawn if queued and stopped at its next safe point if running; nothing is released until it has
-- returned. The owner calls it masked, then steps the gather until 'GDrained'.
cancelGather ∷ Io → Gather → IO (Gather, GProgress)
cancelGather io g
  -- already cancelled: wait for the job, then retire its outcome untaken
  | gDraining g = case gFetch g of
      Nothing → pure (g, GDrained)
      Just (_, ticket) → do
        finished ← atomically (pollTicket (ioService io) ticket)
        if finished
          then discardTicket (ioService io) ticket >> pure (g {gFetch = Nothing}, GDrained)
          else pure (g, GBlocked (awaitTicket (ioService io) ticket))
  | otherwise = case gFetch g of
  Nothing → pure (g {gDraining = True}, GDrained)
  Just (_, ticket) →
    cancelTicket (ioService io) ticket >>= \result → case reactToCancel result of
      CancelWithdrawn → discardTicket (ioService io) ticket >> pure (g {gFetch = Nothing, gDraining = True}, GDrained)
      CancelOutcomeStands → discardTicket (ioService io) ticket >> pure (g {gFetch = Nothing, gDraining = True}, GDrained)
      CancelWaitsForDrain → pure (g {gDraining = True}, GBlocked (awaitTicket (ioService io) ticket))
      CancelDefect why → pure (g {gFetch = Nothing, gDraining = True}, GFailed (HandleDefect why))

-- | A finished job whose outcome cannot be taken: the backing is closing or gone (the decision for a closed
-- backing), or the ticket is lost (a defect).
lostTicket ∷ Closing → Io → IO Handling
lostTicket closing io = do
  view ← atomically (backingView (ioService io) (ioBacking io))
  pure $ case view of
    Nothing → classifyFailure closing JkRead BackingClosed
    Just v
      | bvClosing v → classifyFailure closing JkRead BackingClosed
      | otherwise → HandleDefect "a finished read named a ticket the service does not hold"

-- | The page a read job returned, put in the window inside the outcome's borrow: the window keeps its
-- OWN copy, so the service's result is retired when the body returns and nothing retains a view of it.
supplied ∷ Closing → StoreConfig → PageNo → Window → Outcome → Either Handling Window
supplied closing cfg page window outcome = case reactTo closing JkRead outcome of
  GotPages [(p, bytes)]
    | p == page → either (\err → Left (classifySupply (PageRefusedByWindow page err))) Right (windowInsert (cfgTotalPages cfg) page bytes window)
  GotPages other → Left (HandleDefect (Text.pack ("a read of one page answered " <> show (map fst other))))
  GotFailure handling _ → Left handling
  GotCancelled _ → Left (classifyUnaskedCancel closing)
  GotBacking {} → mismatch
  GotWritten _ → mismatch
  GotGrowthPrepared {} → mismatch
  GotGrowthNoChange → mismatch
  GotReleased → mismatch
  GotMismatch why → Left (HandleDefect why)
  where
    mismatch = Left (HandleDefect "a read job answered with another kind of outcome")

-- | The runs of a finished gather, as the bytes it kept them in: 24 a run (two ends and a payload word), in chunks of at most 'chunkRuns' runs of one
-- column. It is a value a consumer reads as many times as it needs, each read decoding afresh and holding no list: 'packedRunList' is consumed by ONE fold,
-- and two folds are two decodings, never one retained list.
--
-- THE PAYLOAD WORD of exact corner contents is their four lanes as the store writes them ('cornerLanes'): 16 bits a corner, the north-west
-- one lowest, each its material's index with its fill above it. Every other kind is told by its lowest 16 bits, which no lane can be, for
-- each has a fill and the index 0: 'maskKind', 'packedKind' and 'voidKind', with the mask or the arena palette's packed cell from bit 16
-- up. Air is the word 0. So no bit of a lane is ever read as a kind, and two words are equal exactly when the runs' values are.
data PackedRuns = PackedRuns !Palette ![(Column, Chunks)]

-- | A column's chunks, newest first: a strict list whose cell holds its chunk's array itself, so that a chunk takes its cell
-- and its array's header, 40 bytes, within the 48 'gatheredOverheadBytes' charges for one.
data Chunks = NoChunk | Chunk {-# UNPACK #-} !ShortByteString !Chunks

chunkList ∷ Chunks → [ShortByteString]
chunkList = \case
  NoChunk → []
  Chunk chunk rest → chunk : chunkList rest

-- | A column's chunks, oldest first, each found by walking the list to it as it is taken: a fold over them builds nothing
-- that outlives the chunk in hand, where a reversed copy would be held beside a delivery's answer. A column keeps few
-- chunks (its levels over 'chunkRuns'), so the walks are short.
oldestFirst ∷ Chunks → [ShortByteString]
oldestFirst chunks = from (count 0 chunks - 1)
  where
    count ∷ Int → Chunks → Int
    count !n = \case
      NoChunk → n
      Chunk _ rest → count (n + 1) rest
    -- no list of the chunks is made: one built here could be shared between the walks and so held through the fold
    -- the chunk @n@ from the newest, then those newer than it
    from ∷ Int → [ShortByteString]
    from n
      | n < 0 = []
      | otherwise = nth n chunks
      where
        nth ∷ Int → Chunks → [ShortByteString]
        nth k = \case
          NoChunk → []
          Chunk chunk rest
            | k == 0 → chunk : from (n - 1)
            | otherwise → nth (k - 1) rest

-- | The runs of every column, in the order the columns were read and in level order within a column, decoded as the list is consumed. Every record was packed
-- by 'keepRuns' from a run that has a packed form (it fails the gather otherwise), so one that does not unpack is a defect of this module and not a result of
-- the store: nothing is checked again in one owner step.
packedRunList ∷ PackedRuns → [GatherRun]
packedRunList (PackedRuns palette kept) = concatMap column (reverse kept)
  where
    column (col, chunks) =
      [ (col, lo, hi, body)
      | chunk ← oldestFirst chunks
      , n ← [0 .. SBS.length chunk `div` 24 - 1]
      , let (lo, hi, body) = unpackRun palette chunk (24 * n)
      ]

-- | The runs of every column, the last column read first and, within a column, the highest run first: 'packedRunList' read
-- backward, decoded as the list is consumed. The chunks of a column are kept newest first, so it walks them as they lie, and a
-- chunk from its last record to its first; no list of the runs, and no reversed copy of one, is built.
packedRunListDescending ∷ PackedRuns → [GatherRun]
packedRunListDescending (PackedRuns palette kept) = concatMap column kept
  where
    column (col, chunks) =
      [ (col, lo, hi, body)
      | chunk ← chunkList chunks
      , n ← [SBS.length chunk `div` 24 - 1, SBS.length chunk `div` 24 - 2 .. 0]
      , let (lo, hi, body) = unpackRun palette chunk (24 * n)
      ]

-- | The record of a chunk at a byte offset: it was packed by 'keepRuns', so one that does not unpack is a defect of this module.
unpackRun ∷ Palette → ShortByteString → Int → (Int64, Int64, RunBody)
unpackRun palette chunk off0 = fromMaybe (error "a gathered run does not unpack: it was packed by this module") (unpackAt off0)
  where
    unpackAt off =
      let payload = wordAt chunk (off + 16)
          kind = payload .&. 0xFFFF
          low = payload `shiftR` 16
          !lo = fromIntegral (wordAt chunk off) ∷ Int64
          !hi = fromIntegral (wordAt chunk (off + 8)) ∷ Int64
       in (\ !body → (lo, hi, body)) <$> bodyOf payload kind low
    bodyOf payload kind low
      | payload == 0 = Just BodyAir
      | kind == maskKind = BodyMask <$> either (const Nothing) Just (mkCornerMask (fromIntegral low))
      | kind == packedKind = do
          packed ← either (const Nothing) Just (mkPackedBits (fromIntegral low))
          cell ← either (const Nothing) Just (unpackCell palette packed)
          if cell == Air then Nothing else Just (BodyExact cell)
      | payload == voidKind = Just BodySource
      | otherwise = do
          !cell ← cellOfLanes palette payload
          Just (BodyExact cell)
    wordAt bytes at = foldl' (\acc i → (acc `shiftL` 8) .|. fromIntegral (SBS.index bytes (at + i))) (0 ∷ Word64) [0 .. 7]

-- | How many runs there are, from the sizes of the chunks.
packedRunCount ∷ PackedRuns → Int
packedRunCount (PackedRuns _ kept) = sum [SBS.length chunk `div` 24 | (_, chunks) ← kept, chunk ← chunkList chunks]

-- | How many columns the runs are of (each read of a column that kept a run, once).
packedRunColumns ∷ PackedRuns → Int
packedRunColumns (PackedRuns _ kept) = length kept

-- | The palette the runs' exact cells are packed in.
packedRunPalette ∷ PackedRuns → Palette
packedRunPalette (PackedRuns palette _) = palette

-- | How many air runs, and how many holding a mask or an exact cell, these runs make once each column's touching runs of
-- one value are joined: read from each kept run's ends and payload word, without decoding it. A run that only names a
-- void is neither.
packedRunKinds ∷ PackedRuns → (Int, Int)
packedRunKinds (PackedRuns _ kept) = foldl' column (0, 0) kept
  where
    column counts (_, chunks) = case foldl' chunk (counts, Nothing) (oldestFirst chunks) of (after, _) → after
    chunk state bytes = foldl' (record bytes) state [0, 24 .. SBS.length bytes - 24]
    -- @before@ is the last run of the column counted or joined: its end and its payload word
    record bytes (counts@(!air, !others), before) off
      | payload == voidKind = (counts, before)
      | before == Just (wordAt off, payload) = (counts, next)
      | payload == 0 = ((air + 1, others), next)
      | otherwise = ((air, others + 1), next)
      where
        wordAt at = foldl' (\acc i → (acc `shiftL` 8) .|. fromIntegral (SBS.index bytes (at + i))) (0 ∷ Word64) [0 .. 7]
        payload = wordAt (off + 16)
        !next = let !end = wordAt (off + 8) in Just (end, payload)

-- | A value of runs from a list of them, for a caller with no gather (a test, a fixture): 'Nothing' for a run that has no packed form.
packedRunsOf ∷ Palette → [GatherRun] → Maybe PackedRuns
packedRunsOf palette runs = PackedRuns palette <$> keepRuns palette runs []

-- | A chunk holds at most this many runs of one column: 1,536 bytes ('gatheredChunkRuns', which the accounting of a gather's chunks is made from).
chunkRuns ∷ Int
chunkRuns = gatheredChunkRuns

-- | Keep gathered runs beside those already kept: they are packed 24 bytes a run into chunks of at most 'chunkRuns' runs of one column. A column's newest
-- chunk takes the next runs until it is full (a copy of at most one chunk), so a column of @n@ runs holds at most @ceiling (n / chunkRuns)@ chunks whatever
-- size the batches are, and appending never copies what was kept before the newest chunk. A chunk is built from at most 'chunkRuns' runs at once (through a
-- builder, whose buffer is the chunk's own size), so nothing but one chunk's bytes is in flight beside the batch the read decoded. 'Nothing' for a run that
-- has no packed form.
keepRuns ∷ Palette → [GatherRun] → [(Column, Chunks)] → Maybe [(Column, Chunks)]
keepRuns palette runs kept = go runs kept
  where
    -- the batch is taken one column's run of it at a time, and each of those 'chunkRuns' runs at a time: a group's words are made, packed and dropped before the
    -- next group's, and no list of the batch's words exists
    go [] acc = Just acc
    go rs@((col, _, _, _) : _) acc =
      let (mine, others) = span (\(c, _, _, _) → c == col) rs
       in appendColumn col [(lo, hi, body) | (_, lo, hi, body) ← mine] acc >>= go others
    appendColumn col group acc = do
      let (head', (kept', rest')) = case acc of
            (c, Chunk chunk chunks) : rest | c == col → (Just chunk, (chunks, rest))
            (c, NoChunk) : rest | c == col → (Nothing, (NoChunk, rest))
            _ → (Nothing, (NoChunk, acc))
          room = maybe 0 (\chunk → chunkRuns - SBS.length chunk `div` 24) head'
          (fillRuns, later) = splitAt room group
      filled ← case head' of
        Just chunk | not (null fillRuns) → (\packed → let !joined = chunk <> packed in joined) <$> packGroup fillRuns
        Just chunk → Just chunk
        Nothing → Just SBS.empty
      -- the chunks of the rest are made one at a time, each forced before the next group is taken
      opened ← packRest (if SBS.null filled then kept' else Chunk filled kept') later
      Just ((col, opened) : rest')
    packRest !cs [] = Just cs
    packRest !cs g = let (now, later) = splitAt chunkRuns g in packGroup now >>= \ !chunk → packRest (Chunk chunk cs) later
    packGroup g = do
      triples ← traverse (\(lo, hi, body) → runWords palette lo hi body) g
      let !chunk = packTriples triples
      Just chunk

-- | One run's three words: its lower and upper ends and its payload ('PackedRuns').
runWords ∷ Palette → Int64 → Int64 → RunBody → Maybe (Word64, Word64, Word64)
runWords palette lo hi body = (\payload → (fromIntegral lo, fromIntegral hi, payload)) <$> payloadOf
  where
    payloadOf = case body of
      BodyAir → Just 0
      BodyMask mask → Just (maskKind .|. (fromIntegral (cornerMaskValue mask) `shiftL` 16))
      BodyExact (CornerExact contents) → cornerLanes palette contents
      BodyExact cell → case (cell, packCell palette cell) of
        (Air, _) → Nothing
        (_, Right packed) → Just (packedKind .|. (fromIntegral (packedBits packed) `shiftL` 16))
        (_, Left _) → Nothing
      BodySource → Just voidKind

-- | The lowest 16 bits of the payload word of a run that is neither air nor exact corner contents ('PackedRuns').
maskKind, packedKind, voidKind ∷ Word64
maskKind = 0x1000
packedKind = 0x2000
voidKind = 0x3000

-- | The bytes of up to 'chunkRuns' runs, evaluated.
packTriples ∷ [(Word64, Word64, Word64)] → ShortByteString
packTriples triples = SBS.toShort (BL.toStrict (BB.toLazyByteString (foldMap (\(a, b, c) → BB.word64BE a <> BB.word64BE b <> BB.word64BE c) triples)))

