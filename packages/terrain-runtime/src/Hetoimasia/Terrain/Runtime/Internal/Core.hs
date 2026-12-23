-- | The service's transactions: admission, cancellation, closure, leases,
-- views, holds and the invariants that tie them to the accounting model.
--
-- == Writers
--
-- Every function here is one STM transaction (or a piece of one). The public
-- port runs the admission, cancellation, release and closure functions on the
-- caller's thread: they write the request table, the leases, the names and the
-- accounting model, which is bookkeeping. They never write the contents of an
-- arena. The owner thread, in "Hetoimasia.Terrain.Runtime.Internal.Owner", is
-- the only writer of an arena's resident detail, palette, retained changes,
-- content revision and residency generation.
--
-- A settlement is always delivered by 'terminate' or by a commit in the owner
-- module, inside the transaction that removes the request, so a request is
-- settled once: whoever finds it in the table settles it, and nobody finds it
-- twice.
module Hetoimasia.Terrain.Runtime.Internal.Core
  ( -- * State access
    readSt
  , modifySt
  , applyEvent
  , analysedChunkBytes
  , analysedChunkLimit
  , analysisReservation
  , chainOf
  , modifyChain
  , chainChunkArrived
  , endChainOf
  , leaveLine
  , slotHoldsGround
  , slotHoldsHand
  , endSlotHand
  , dropOrphanAnalyses
  , readAnalysedChunkLimit
  , readAnalysisReservation
  , dropOrphanReadAnalyses
  , endReadHand
  , orphanAnalyses
  , analysisClaimed
  , recordDefect
  , recordFatalDefect
  , takeUnreportedSTM
  , markFreed

    -- * Authorities
  , clientOf
  , leaseOf

    -- * Admission
  , Submission (..)
  , pausedFault
  , permittedWhilePaused
  , readmitSTM
  , releaseCredit
  , admitting
  , Host (..)
  , hostFirst
  , noChecks
  , admit
  , admitRead
  , AskedSky (..)
  , AskedSkies (..)
  , knowledgeColumns
  , knowledgeSkies
  , namedSkies
  , knowledgeChunks
  , copyBuildOf
  , copyChunks
  , chunkHeld
  , askCopySTM
  , askCopyAgainSTM
  , endCopyAskSTM
  , followCopySTM
  , copyAskWaits
  , editChunksOf
  , editGroundOf
  , threeCells
  , takesBuild
  , editAsksChunk
  , restartSurfaceSTM
  , replacementRefusalSTM
  , readAnswer
  , columnAnswer
  , generatedAnswer
  , generatedColumnAnswer
  , skyLevelOf
  , demandsOf
  , awaitedDemand
  , functionArena
  , noteJobSkies
  , callJobs
  , dropTaker
  , settleCallsSTM
  , acknowledgeEnded
  , endJob
  , leaveCall
  , surfaceAnswer
  , surfaceLevels
  , surfaceStep
  , isDemandless
  , demandlessCmd
  , demandFor
  , commandRanges
  , resultRecordBytes
  , surfaceWindowLevels
  , keepCap
  , rangeKeep
  , extentLevels
  , pendingEdits
  , isEdit
  , EditEffect (..)
  , preconditionStale
  , editEffect
  , stagedEditEffectOf
  , isDone
  , editTarget
  , requestedCells
  , EditTarget (..)
  , editDemands

    -- * The read-only record of the owner's running work
  , startJobWork
  , endJobWork

    -- * Settlement
  , terminate
  , acknowledgeReceiptSTM
  , terminateWith
  , releaseReq
  , withdrawRecord
  , beginRunning
  , safePointSTM
  , cancelRequest
  , retireRequest
  , takeRequest
  , requestBorrowHeld
  , TakeOutcome (..)

    -- * Closure
  , closeArena
  , releaseLeaseSTM
  , endClientSTM
  , closeServiceSTM

    -- * Clients, views and holds
  , registerClientSTM
  , openViewSTM
  , setViewDemandSTM
  , setViewDemandTrackedSTM
  , viewLoadFailuresSTM
  , recordViewFailures
  , clearViewDemandSTM
  , closeViewSTM
  , acquireSnapshotSTM
  , releaseSnapshotSTM
  , DemandReceipt (..)

    -- * Regional snapshots
  , releaseRegionalSTM
  , releaseRegionBorrowSTM
  , releaseOrphanedSTM
  , releaseAllOrphansSTM
  , regionalCharge
  , isRegionalReq

    -- * Invariants
  , invariants
  , LimitRow (..)
  , limitRows
  , editedOutstanding
  , bumpGeneration
  , waitingReadmission
  , replacePrecondition
  , isOvertaken
  , isDecided
  , storeMoved
  , ownsBuild
  , buildOwnerOf
  , requestReads
  , settledEdit
  , settledRead
  , stagedReadReq
  , readRegions
  , demandedRegions
  , retainedBankUse
  , orphanOpens
  , retireInFlightSTM
  , releaseVictimSTM
  , modelLimitsFor
  , ReplacementCeilings (..)
  , replacementCeilingsOf
  , takesThree
  , modelLimitsChecked
  , compileBankFor
  , compileBankChecked
  , perArenaShared
  , sharedCharge
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM
import Control.Exception (SomeException)
import Control.Monad (forM_, unless, when, void)
import qualified Data.Map.Strict as Map
import Data.Functor ((<&>))
import Data.Int (Int64)
import Data.Maybe (fromMaybe, isJust, isNothing)
import qualified Data.Sequence as Seq
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Foundation.Failure (catchSTMRestarting)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (CellReplacement (..), ChangeRun, Changes, changeColumnBytes, emptyChanges, narrowedCell, replacementRunBytes, replacementRunsMeetingLevels, resolveReplacements, resolveReplacementsOver)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Coordinate
import qualified Hetoimasia.Terrain.Connectivity as C
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Query as Q
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Admission, Grant)
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId (..), HoldId (..), RegionDemand, RequestId (..), Revision (..), ViewId (..))
import Hetoimasia.Terrain.Runtime.Internal.Content
import Hetoimasia.Terrain.Runtime.Internal.Receipts (Claim (..), Standing (..), acknowledgeSlot, cellTaken, emptyReceiptTable, observedCell, packRequest, packedPrecondition, packedReplacements, packedTiles, packedWide, releaseHeld, releaseSlot, reserveSlot, slotReservedBy, slotWidths, slotsHeld, slotsWide, standingOf, PackedRequest, packedUnchanging)
import Hetoimasia.Terrain.Runtime.Receipt (Acknowledgment (..), EditReceipt (..), OperationId, ReceiptEntry (..), ReceiptRequest, maxReceiptEntries, receiptExtensionBytes, receiptSlotEntries, receiptTableBytes, requestEntries)
import Hetoimasia.Terrain.Runtime.Internal.Snapshot
import Hetoimasia.Terrain.Resident (ResidentStats (..), columnIndexBytes, discardRegion, residentStats)
import Hetoimasia.Terrain.Segment (maxSegmentPayloadBytes)
import Hetoimasia.Terrain.Runtime.Internal.Types
import qualified Hetoimasia.Terrain.Runtime.Backed.Txn as Txn
import Hetoimasia.Terrain.Runtime.Backed.Fault (StorageFault)
import Hetoimasia.Terrain.Runtime.Backed.Surface (surfaceProbe)
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (generatedReservation, regionReservation)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Runtime.Backed.Regional (Build, buildAsk, buildChunks, buildInHand, buildProbing)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition (..), GrowthDecision (..), buildLive, conditions, functionReady, proposeGrowth, storeVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreConfig, maxReaders)
import Hetoimasia.Terrain.Source (Source)
import Hetoimasia.Terrain.Generated (GroundFailure, Chunks, GeneratedSource, askedChunks, dropChunk, generatedHighest, generatedLowest, generatedMaterials, holding, readsSky, statesAir, withSkyLevel)

-- ---------------------------------------------------------------------------
-- State access

readSt ∷ Service → STM St
readSt = readTVar . serviceState

modifySt ∷ Service → (St → St) → STM ()
modifySt svc = modifyTVar' (serviceState svc)

-- | Something that may free capacity happened; the owner retries what waits.
markFreed ∷ Service → STM ()
markFreed svc = modifySt svc (\st → st {stateFreed = True, stateDispatchIdle = False})

-- | The regions a decision committed as victims, for the owner to discard.
-- Each is taken whole (its detail and its chunk) or only its chunk goes.
decisionVictims ∷ R.Decision → [(R.RegionKey, Bool)]
decisionVictims (R.Accepted admission) = victimsOf admission
decisionVictims decision@R.CameraSet {} = concatMap victimsOf (R.cameraAdmitted decision)
decisionVictims (R.Serviced served) = concatMap (victimsOf . snd) served
-- a reveal chain's ask takes victims as a view's demand does
decisionVictims (R.ChunkAsked admission) = victimsOf admission
decisionVictims _ = []

victimsOf ∷ R.Admission → [(R.RegionKey, Bool)]
victimsOf admission = [(key, True) | key ← R.admissionVictims admission] <> [(key, False) | key ← R.admissionChunkVictims admission]

-- | Step the accounting model. A refusal leaves it as it was. A report's
-- victims are queued for the owner and the arenas it finished releasing are
-- dropped from the retiring set.
applyEvent ∷ Service → R.Event → STM (Either R.Refusal R.Report)
applyEvent svc event = do
  st <- readSt svc
  let (model, outcome) = R.step (stateModel st) event
  case outcome of
    Left _ → pure outcome
    Right report → do
      writeTVar (serviceState svc) $
        (if freesCapacity event then \x → x {stateFreed = True, stateDispatchIdle = False} else id)
        st
          { stateModel = model
          , stateVictims = stateVictims st <> Seq.fromList (decisionVictims (R.reportDecision report))
          , stateRetiring = foldr Map.delete (stateRetiring st) (R.reportSettled report)
            -- a retiring arena's compiled connectivity is dropped with it: its share of the compile
            -- account returns when its retirement completes, not before
          , stateCompileUse = stateCompileUse st - min (stateCompileUse st) (sum [arenaShared a | aid ← R.reportSettled report, Just a ← [Map.lookup aid (stateRetiring st)]])
          , stateWork = syncWork model (stateWork st)
          }
      -- AN ASK OF THE PIECE IN HAND THE MODEL DROPPED, OR WHOSE JOB FAILED, ENDS THE PIECE: recorded here, in the transaction
      -- that reports it, and the piece ends at the owner's next step; its work stays owed. A report that fails the job with the
      -- chain among the failed owners is a failed load, whether or not it also lists the ask as dropped; an ask dropped with no
      -- such failure was refused for room.
      let failed = case R.reportDecision report of
            R.JobFailedFor jid owners _ _ →
              [(a, R.jobRegion j) | R.OwnerChain a ← owners, j ← R.modelJobs (stateModel st), R.jobId j == jid]
            _ → []
          dropped = R.reportChainDropped report
          record p =
            let here = [r | (a, r) ← dropped, a == pieceArena p, r `elem` pieceAsks p]
                end
                  | or [a == pieceArena p && r `elem` pieceAsks p | (a, r) ← failed] = Just EndFailed
                  -- the asks in the order the piece made them, the dropped ones included: the order the line's dry run asks in
                  | not (null here) = Just (EndRoom (pieceAsks p))
                  | otherwise = Nothing
             in p {pieceEnd = pieceEnd p <|> end, pieceAsks = filter (`notElem` here) (pieceAsks p)}
      unless (null failed && null dropped) $ modifySt svc (\cur → cur {statePiece = fmap record (statePiece cur)})
      pure outcome

-- | The bytes reserved from the staging bank for one analysed chunk ("Analysed chunks" in the package README): at least the most the
-- service holds for one beside its packed chunk, while a worker makes it and while it is held. Measured on the chunk with the
-- most pockets a generator can return (every covered cell a slope of its own, 8,192 pockets): the finished analysis keeps
-- at most 2,601,384 bytes alive beside its packed chunk: 2,598,728 by a walk of its heap before it kept sky levels, and at most
-- 2,656 more for the levels of its columns and of those across its sides (#926). Making it holds beside that at most about 3.42 MB (the
-- pieces, their lists, the union-find and the maps that group them, worked out from "Hetoimasia.Terrain.Internal.Pockets").
-- The worker also holds the one packed chunk it was handed at its claim until it reports, the chunk figure at most (18,008
-- bytes, 'maxPackedChunkBytes'), whether or not its arena still charges for it. 8 MiB covers all three (about 6.04 MB), and a
-- chunk whose pockets have more face openings than that one.
analysedChunkBytes ∷ Word64
analysedChunkBytes = 8 * 1024 * 1024

-- | The analysed chunks the service holds at most, one being made counted.
analysedChunkLimit ∷ Int
analysedChunkLimit = 2

-- | What the staging bank reserves at construction for the chains' analysed chunks: twice one's reservation when the chunk
-- figure is not zero, and nothing when the service serves recipes only.
analysisReservation ∷ R.Limits → Word64
analysisReservation limits
  | R.limitChunkBytes limits == 0 = 0
  | otherwise = fromIntegral analysedChunkLimit * analysedChunkBytes

-- | The analysed chunks the knowledge read in hand holds at most, one being made counted: a tile's own chunk and those across its
-- faces, of which a cell of a chunk's corner meets three.
readAnalysedChunkLimit ∷ Int
readAnalysedChunkLimit = 4

-- | What the staging bank reserves at construction for the knowledge read in hand, beside the chains' reservation: 16 MiB when the
-- chunk figure is not zero. One analysis is made at a time for a read, so it holds at most four finished ones' bytes and what making
-- one takes beyond them: by 'analysedChunkBytes'' parts 4 x 2,601,384 bytes, face openings of at most about 383 KB in each of the four
-- (a chunk has 2,560 face cells), about 3.42 MB of working memory and the one packed input of 18,008 bytes, about 15.4 MB.
readAnalysisReservation ∷ R.Limits → Word64
readAnalysisReservation limits
  | R.limitChunkBytes limits == 0 = 0
  | otherwise = 16 * 1024 * 1024

-- | A function arena's chain, or a new one.
chainOf ∷ St → ArenaId → Chain
chainOf st aid = Map.findWithDefault newChain aid (stateChains st)

-- | Change a live function arena's chain; nothing for any other arena.
modifyChain ∷ Service → ArenaId → (Chain → Chain) → STM ()
modifyChain svc aid f = modifySt svc $ \st → case Map.lookup aid (stateArenas st) >>= arenaGenerator of
  Just _ → st {stateChains = Map.insert aid (f (chainOf st aid)) (stateChains st)}
  Nothing → st

-- | A CHUNK OF A FUNCTION ARENA ARRIVED and is held: it is owed its staging. If the piece in hand asked for it, it joins the
-- arena's current pass; if not, its arrival starts the arena's pass afresh, every piece counting as not tried, so work that a
-- failed load of that chunk ended goes on now that it is held. The piece's own chunk is marked tried (it is being tried in this
-- pass: one that fails waits for the next); another chunk the piece asked is owed its staging in this pass.
chainChunkArrived ∷ Service → ArenaId → RegionCoord → STM ()
chainChunkArrived svc aid region = do
  st ← readSt svc
  let asked = maybe False (\p → pieceArena p == aid && region `elem` pieceAsks p) (statePiece st)
      own = maybe False (\p → pieceArena p == aid && pieceTarget p `elem` [ChainWant region, ChainStage region]) (statePiece st)
      version = maybe 0 (storeVersion . arenaStore) (Map.lookup aid (stateArenas st))
  modifyChain svc aid $ \c →
    c
      { chainUnstaged = Set.insert region (chainUnstaged c)
      , chainPass =
          if not asked
            then newPass version
            else (chainPass c) {passTried = (if own then Set.insert else Set.delete) region (passTried (chainPass c))}
      }
  -- a pass started afresh: the arena's read waiting in the line is a read from the start, and takes a new place ('leaveLine')
  unless asked $ modifySt svc (\s → s {stateReadLine = Map.delete (ReadOfChain aid) (stateReadLine s)})

-- | A chunk of a function arena left memory: one not staged is owed nothing on that account, and its next arrival is staged.
chainChunkLeft ∷ Service → ArenaId → RegionCoord → STM ()
chainChunkLeft svc aid region = modifyChain svc aid $ \c →
  c {chainUnstaged = Set.delete region (chainUnstaged c), chainPass = (chainPass c) {passTried = Set.delete region (passTried (chainPass c))}}

-- | THE LINE IS SETTLED: its head's try ended, or the head is owed nothing any more, or its arena paused, closed or retired. The
-- line is left empty and every arena's pass starts afresh, at its store's version now; the first piece refused for room after
-- that is the new head.
leaveLine ∷ Service → STM ()
leaveLine svc = modifySt svc $ \st →
  st
    { stateLineHead = Nothing
    , -- every pass starts afresh, so a chain's read waiting in the line of reads is a read from the start: it is not the read that
      -- took the place, and takes a new one when it is found waiting
      stateReadLine = Map.filterWithKey (\key _ → case key of ReadOfChain _ → False; _ → True) (stateReadLine st)
    , stateChains = Map.mapWithKey (\aid c → c {chainPass = newPass (maybe (passVersion (chainPass c)) (storeVersion . arenaStore) (Map.lookup aid (stateArenas st)))}) (stateChains st)
    }

-- | THE END OF AN ARENA'S CHAIN, by its close or its retirement, and of its piece in hand: its asks go with the arena's other
-- demand ('R.RetireArena'), its analysed chunks are released (one a worker has claimed ends when the worker reports, as a claimed
-- packing call does), and a head of the line in the arena leaves it. Nothing stays reserved for the chain of an arena that is
-- gone. A plan the slot runs for the arena is cancelled at the owner's next step; until then its planner holds the ground it
-- was given, and its analyses stay counted ('dropOrphanAnalyses').
endChainOf ∷ Service → ArenaId → STM ()
endChainOf svc aid = do
  st ← readSt svc
  forM_ (statePiece st) $ \p → when (pieceArena p == aid) $ do
    emptyGround (pieceGround p)
    modifySt svc (\cur → cur {statePiece = Nothing})
  modifySt svc (\cur → cur {stateChains = Map.delete aid (stateChains cur)})
  when (fmap headArena (stateLineHead st) == Just aid) (leaveLine svc)
  dropOrphanAnalyses svc

-- | Empty a piece's ground: its analysed chunks are released.
emptyGround ∷ PieceGround → STM ()
emptyGround (PieceGround _ _ analysed) = writeTVar analysed Map.empty

-- | Whether the slot runs a plan of this arena's chain that still holds its planner, and with it the ground it was given.
slotHoldsGround ∷ St → ArenaId → Bool
slotHoldsGround st aid = case stateSlot st of
  Just task
    | slotArena task == aid
    , slotChain task
    , SlotTxn run ← slotRun task →
        Txn.runHoldsPlanner run
  _ → False

-- | Whether the slot runs this edit's plan and it still holds its planner, and with it the analysed chunk it was given from the
-- edit's hand. The transaction that takes the slot away ends that hand ('endSlotHand').
slotHoldsHand ∷ St → RequestId → Bool
slotHoldsHand st rid = case stateSlot st of
  Just task
    | SlotRemoval srid ← slotWork task
    , srid == rid
    , SlotTxn run ← slotRun task →
        Txn.runHoldsPlanner run
  _ → False

-- | THE END OF AN EDIT'S HAND WITH ITS SLOT, in the transaction that takes the slot away from the task it ran: the end of a
-- transaction that did not publish, a publication, and the owner's terminal step. Called once the slot no longer holds the plan's
-- planner, it releases the hand of the removal the task ran, whatever has become of its request; nothing for any other task.
endSlotHand ∷ Service → SlotTask → STM ()
endSlotHand svc task = case slotWork task of
  SlotRemoval rid → endReadHand svc rid
  _ → pure ()

-- | The analyses no piece in hand owns, which no plan the slot runs holds and no worker has claimed: dropped by
-- 'dropOrphanAnalyses'.
orphanAnalyses ∷ St → [R.RegionKey]
orphanAnalyses st = [key | (key@(a, _), rec) ← Map.toList (stateAnalyses st), not (analysisClaimed rec), not (owned rec), not (slotHoldsGround st a)]
  where
    owned rec = maybe False ((== analysisAttempt rec) . pieceAttempt) (statePiece st)

-- | THE ONE PLACE THAT REMOVES ANALYSED CHUNKS' RECORDS: those no piece in hand owns, that no worker has claimed and whose ground
-- no plan in the slot still holds. The piece's end, an arena's end, the service's close, a worker's report or exit and the end of
-- a plan of the slot all go through it.
dropOrphanAnalyses ∷ Service → STM ()
dropOrphanAnalyses svc = do
  st ← readSt svc
  modifySt svc (\cur → cur {stateAnalyses = foldr Map.delete (stateAnalyses cur) (orphanAnalyses st)})

-- | THE ONE PLACE THAT REMOVES THE RECORDS OF READS' ANALYSED CHUNKS: those the read in hand does not own and no worker has claimed.
-- The hand's end and a worker's report or exit go through it.
dropOrphanReadAnalyses ∷ Service → STM ()
dropOrphanReadAnalyses svc = modifySt svc $ \st →
  let owned rec = maybe False ((== analysisAttempt rec) . handAttempt) (stateReadHand st)
   in st {stateReadAnalyses = Map.filter (\rec → analysisClaimed rec || owned rec) (stateReadAnalyses st)}

-- | THE END OF A REQUEST'S HAND, in one step, whatever ends it: a knowledge read's answer's staging, a request's end ('releaseReq'),
-- a read's admission again ('readmitSTM'), the end of an edit's plan's transaction, published or not, or an edit no longer offered.
-- Every analysed chunk it holds is released; an analysis a worker has claimed stays counted until that worker reports, and its
-- result is dropped. A request that waits for the hand gives up its place. Nothing for any other request.
--
-- WHILE THE SLOT RUNS THE EDIT'S PLAN AND THAT PLAN STILL HOLDS ITS PLANNER ('slotHoldsHand'), the hand is kept, its request's end
-- notwithstanding: the planner holds the analysed chunk it was given, so the chunk stays counted and no other request takes the hand
-- until the transaction that takes the slot away ends the hand ('endSlotHand'): the run's end, published or not, or the owner's
-- terminal step.
endReadHand ∷ Service → RequestId → STM ()
endReadHand svc rid = do
  st ← readSt svc
  when (Map.member rid (stateHandLine st)) $ modifySt svc (\cur → cur {stateHandLine = Map.delete rid (stateHandLine cur)})
  forM_ (stateReadHand st) $ \hand → when (handRequest hand == rid && not (slotHoldsHand st rid)) $ do
    emptyGround (handGround hand)
    modifySt svc (\cur → cur {stateReadHand = Nothing})
    dropOrphanReadAnalyses svc

analysisClaimed ∷ AnalysisRec → Bool
analysisClaimed rec = case analysisPhase rec of
  AnalysisClaimed _ → True
  _ → False

-- | Events whose acceptance may have returned credits, so that what waits for
-- capacity should be tried again. Every release path goes through 'applyEvent',
-- so none can forget to say so.
freesCapacity ∷ R.Event → Bool
freesCapacity = \case
  R.Withdraw {} → True
  R.RetireArena {} → True
  R.ClearCameraDemand {} → True
  R.SetCameraDemand {} → True
  R.ReleaseHold {} → True
  R.JobCompleted {} → True
  R.JobFailed {} → True
  R.JobAcknowledged {} → True
  R.VictimReleased {} → True
  R.HandoffConfirmed {} → True
  R.HandoffFailed {} → True
  R.RemovalCommitted {} → True
  R.ReplacementCommitted {} → True
  -- a chain's ask released: on the one list, whether or not it freed room
  R.ReleaseChunkAsk {} → True
  _ → False

-- | Record a defect that the caller is about to throw itself: it is counted as
-- reported, so the owner does not report it a second time as cleanup evidence.
recordFatalDefect ∷ Service → Defect → STM ()
recordFatalDefect svc = addDefect svc True

-- | The defects recorded and not yet reported, oldest first, now marked reported.
-- Reporting is tracked per defect, so a defect the caller is about to throw never
-- hides another one recorded earlier.
takeUnreportedSTM ∷ Service → STM [Defect]
takeUnreportedSTM svc = do
  st <- readSt svc
  let unreported = [defectOf r | r <- reverse (stateDefects st), not (defectReported r)]
  writeTVar (serviceState svc) st {stateDefects = [r {defectReported = True} | r <- stateDefects st]}
  pure unreported

-- | Keep a bounded record of an unexpected defect.
recordDefect ∷ Service → Defect → STM ()
recordDefect svc = addDefect svc False

-- | Record a defect. Every unreported one is kept; of the reported ones the latest
-- sixteen are.
addDefect ∷ Service → Bool → Defect → STM ()
addDefect svc reported defect =
  modifySt svc $ \st →
    let record = DefectRecord (stateDefectCount st) reported defect
        kept = keep (16 ∷ Int) (record : stateDefects st)
        keep _ [] = []
        keep n (r : rest)
          | not (defectReported r) = r : keep n rest
          | n > 0 = r : keep (n - 1) rest
          | otherwise = keep n rest
     in st {stateDefects = kept, stateDefectCount = stateDefectCount st + 1}

-- ---------------------------------------------------------------------------
-- Authorities

clientOf ∷ Service → Client → St → Either Refused Word64
clientOf svc (Client tag cid) st
  | tag /= serviceTag svc = Left RefusedAuthority
  | Map.member cid (stateClients st) = Right cid
  | otherwise = Left RefusedAuthority

leaseOf ∷ Service → ArenaLease → St → Either Refused (Word64, LeaseRec)
leaseOf svc (ArenaLease tag lid) st
  | tag /= serviceTag svc = Left RefusedAuthority
  | otherwise = maybe (Left RefusedAuthority) (\l → Right (lid, l)) (Map.lookup lid (stateLeases st))

-- | Allocate from a counter without wrap: the last value is never issued.
allocate ∷ Word64 → Either Refused Word64
allocate n = if n == maxBound then Left RefusedExhausted else Right n

-- | Whether the service accepts new admissions, including its parent session ('hostFirst': the session, then the state).
admitting ∷ Service → STM (Either Refused St)
admitting svc = hostFirst svc noChecks $ \host st _ →
  pure (if statePhase st /= Running || not (hostOpen host) then Left RefusedClosed else Right st)

-- | THE HOST'S ANSWERS a deciding step decides by ('hostFirst').
data Host = Host
  { -- | Whether the parent session admits work, read after every eligibility callback of the step.
    hostOpen ∷ !Bool
  , -- | A request's eligibility. In the step's checks it is the host's own callback, its answer recorded; in the step's
    -- decision it is only the answer the checks recorded (a request they never asked counts as not eligible).
    hostEligible ∷ RequestId → Req → STM Bool
  }

-- | A step with no host check but the session's.
noChecks ∷ Host → St → Admission → STM ()
noChecks _ _ _ = pure ()

-- | THE HOST'S CHECKS FIRST, BY CONSTRUCTION. A deciding transaction is run as its checks and then its decision. The checks ask
-- the host (the session; each request's eligibility, through 'hostEligible') on the state as it stands, and record every answer:
-- they decide nothing and write nothing but what the host's callbacks write. A callback may change the state (release a lease,
-- acknowledge a receipt, close an arena or the session), so the checks run again on the state after it, asking only what was
-- not asked yet, until a run asks nothing new: then no callback has run since that run read the session and the state, which
-- are given to the decision with the recorded answers: the decision cannot call the host, and it has no state but the one read
-- after every check. Every request the decision consults was asked, because the checks
-- consult what the decision does on the same state. A session that closes during the step (open when the step began, closed
-- by one of its callbacks) is asked nothing more: before each callback not yet asked the session is read, and once it has
-- closed the request counts as not eligible without a call, so the checks end and the decision gets the closed session. A
-- session already closed when the step began is asked as before (the close settles what it asks about).
hostFirst ∷ Service → (Host → St → Admission → STM ()) → (Host → St → Admission → STM a) → STM a
hostFirst svc checks decision = do
  openAtStart ← sessionOpen (serviceAdmission svc)
  let closedSinceStart = if openAtStart then not <$> sessionOpen (serviceAdmission svc) else pure False
      asking asked rid req =
        Map.lookup rid <$> readTVar asked >>= \case
          Just answer → pure answer
          Nothing →
            closedSinceStart >>= \case
              -- not recorded: no callback ran, so the checks end on the closed session
              True → pure False
              False → do
                answer ← endpointEligible (reqEndpoint req)
                modifyTVar' asked (Map.insert rid answer)
                pure answer
      settle known = do
        open ← sessionOpen (serviceAdmission svc)
        st ← readSt svc
        adm ← readTVar (serviceEditBank svc)
        asked ← newTVar known
        checks (Host open (asking asked)) st adm
        answers ← readTVar asked
        -- a run that asked nothing new ran no callback: the session and the state it read are those after every check
        if Map.size answers > Map.size known
          then settle answers
          else decision (Host open (\rid _ → pure (Map.findWithDefault False rid answers))) st adm
  settle Map.empty

registerClientSTM ∷ Service → STM (Either Refused Client)
registerClientSTM svc =
  admitting svc >>= \case
    Left refused → pure (Left refused)
    Right st
      | Map.size (stateClients st) >= configMaxClients (serviceConfig svc) → pure (Left (RefusedBusy BusyClients))
      | otherwise → case allocate (stateNextClient st) of
       Left refused → pure (Left refused)
       Right cid → do
        writeTVar (serviceState svc) st {stateNextClient = cid + 1, stateClients = Map.insert cid (ClientRec Set.empty Set.empty) (stateClients st)}
        pure (Right (Client (serviceTag svc) cid))

-- ---------------------------------------------------------------------------
-- Admission

-- | What a caller asks to admit.
data Submission
  = -- | An open, with the store configuration of its arena (validated before admission).
    SubOpen !Client !Text !ArenaGround !ExactCorners !StoreConfig
  | -- | An open whose definition was refused before admission: it settles with this failure once its client is checked.
    SubOpenInvalid !Client !Failure
  | -- | An attach by name.
    SubAttach !Client !Text
  | -- | An attach through a live creator lease of this service: the destination client and the source lease.
    SubAttachFrom !Client !ArenaLease
  | -- | A cell read, with its column's sky level if its caller asked it.
    SubCell !ArenaLease !TileCoord !AskedSky
  | -- | A column read, with its column's sky level as a cell read has it.
    SubColumn !ArenaLease !Column !ZRange !AskedSky
  | -- | A read over a function arena whose own column's sky level failed when its caller asked it: it settles with the failure
    -- once closure and the lease are checked, and creates nothing.
    SubReadFailed !ArenaLease !Failure
  | -- | A surface read, with its column's sky level as a cell read has it.
    SubSurface !ArenaLease !Column !AskedSky
  | SubRemove !ArenaLease !TileCoord !(Maybe Precondition)
  | -- | A conditional narrowing: the cell the caller observed and the corners it keeps.
    SubNarrow !ArenaLease !TileCoord !Cell !CornerMask !(Maybe Precondition)
  | -- | What is known of a cell, with the sky levels its answer can depend on if its caller asked them.
    SubKnowledge !ArenaLease !TileCoord !AskedSkies
  | -- | A replacement of one to three observed cells under an operation identity: the operation and its exact request.
    SubReplace !ArenaLease !OperationId !ReceiptRequest
  | -- | The creator's growth of an arena's allowance to a size in bytes.
    SubGrow !ArenaLease !Integer
  | -- | The creator's explicit retry of a paused arena.
    SubRetry !ArenaLease
  | -- | A regional snapshot of some regions (#690).
    SubRegions !ArenaLease ![RegionCoord]
  | -- | Whether each of some regions was edited, and whether its host prepares its settlement ('endpointPrepare').
    SubEdited !ArenaLease !Bool ![RegionCoord]

-- | Whether slot work of this kind may go on (or publish) in the arena as it is: anything while it
-- is not paused; while it is, a growth or a release (they clear capacity), and reclamation unless
-- the pause is for integrity.
permittedWhilePaused ∷ SlotWork → Arena → Bool
permittedWhilePaused work arena = case conditions (arenaStore arena) of
  [] → True
  conds → case work of
    SlotGrowth _ → True
    SlotRelease _ → True
    SlotReclaim → CondIntegrity `notElem` conds
    SlotAbandon → CondIntegrity `notElem` conds
    -- the request it makes room for is settled by the pause
    SlotRoom → False
    -- a write probe is a maintenance-class transaction: it re-tests what paused the arena for I/O
    SlotWriteProbe _ → CondIntegrity `notElem` conds
    SlotRemoval _ → False
    SlotDiscovery → False

-- | The fault a paused arena recorded, the most serious first (integrity, then I/O, then
-- capacity): what a new mutation of it settles with.
pausedFault ∷ Arena → Maybe StorageFault
pausedFault arena = case [record | (condition, record) ← Map.toDescList (arenaFaults arena), condition `elem` conditions (arenaStore arena)] of
  -- only a fault whose condition still pauses the store: one that growth or a retry cleared settles nothing
  record : _ → Just (faultOf record)
  [] → Nothing

-- | How an admission ended short of a request in the table.
data Short
  = ShortRefused !Refused
  | ShortFailed !Failure
  | -- | A read admission would take, submitted with no sky level asked over a function arena whose stated levels its answer can
    -- depend on: nothing of it is written, and its caller asks the level and submits it again.
    ShortNeedsSky !Generator

-- | A read's own column's sky level as its submission carries it: not yet asked, or asked on its caller's thread.
data AskedSky = SkyNotAsked | SkyAsked {-# UNPACK #-} !Int64
  deriving stock (Eq, Show)

-- | A knowledge read's sky levels as its submission carries them: not yet asked, or asked on its caller's thread.
data AskedSkies = SkiesNotAsked | SkiesAsked {-# UNPACK #-} !KnowledgeSkies
  deriving stock (Eq, Show)

-- | The columns whose sky levels what is known of a tile can depend on, in the order 'KnowledgeSkies' keeps their levels: its own, and
-- the four beside it, each where it lies in the supported coordinates.
knowledgeColumns ∷ TileCoord → [Maybe Column]
knowledgeColumns tile = [columnOf <$> either (const Nothing) Just (translateTile dx dy 0 tile) | (dx, dy) ← [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)]]
  where
    columnOf (TileCoord x y _) = Column x y

-- | The levels asked for 'knowledgeColumns', in its order; none for a column with none.
knowledgeSkies ∷ [Maybe Int64] → KnowledgeSkies
knowledgeSkies levels = case map (fromMaybe minBound) levels of
  [own, a, b, c, d] → KnowledgeSkies own a b c d
  _ → noSkies

noSkies ∷ KnowledgeSkies
noSkies = KnowledgeSkies minBound minBound minBound minBound minBound

-- | The levels a knowledge read keeps, each with the column it was asked for.
namedSkies ∷ TileCoord → KnowledgeSkies → [(Column, Integer)]
namedSkies tile (KnowledgeSkies own a b c d) =
  [(column, toInteger level) | (Just column, level) ← zip (knowledgeColumns tile) [own, a, b, c, d], level /= minBound]

busyWhy ∷ R.Refusal → Short
busyWhy refusal = case refusal of
  R.Busy reason → ShortRefused (RefusedBusy (BusyModel reason))
  -- the model's edit reservation is sized so that it never refuses (every command slot can hold
  -- the largest edit's, three cells): a refusal is an accounting defect, never busy
  R.RetainedEditsExhausted {} → ShortFailed (HostFailure "accounting: the model's edit reservation refused a removal")
  R.Invalid reason → ShortRefused (RefusedInvalid (Text.pack (show reason)))
  R.Stale _ → ShortFailed ArenaClosed
  R.ContractFailure reason → ShortFailed (HostFailure (Text.pack ("accounting: " <> show reason)))

-- | The demand a read puts on the model, from a source and the removals known for the
-- column (at admission none are read: removals only lower a column's top, so the
-- source's top is where a surface read demands detail until its staging gather says
-- otherwise). Cheap and bounded: a cell, the regions of a bounded range, or the cell
-- holding a column's top.
demandFor ∷ Source → Changes → Cmd → Either String [RegionDemand]
demandFor source changes cmd = case cmd of
  CCell tile _ → Right [tileDemand tile]
  CColumn column range _ _ → columnDemands column range
  CSurface column → demandAt column (Q.highestOccupied source changes column)
  CRemove tile _ → Right [tileDemand tile]
  CNarrow tile _ _ _ → Right [tileDemand tile]
  CReplace request → Right (editDemands (packedTiles request))
  CKnowledge tile → Right [tileDemand tile]
  _ → Left "not a data command"

-- | The demand a data command puts on the model over an arena's ground: 'demandFor' over a recipe (with no removals read); over
-- a function, a cell's or a column's, asking for each region's chunk that the kernel's read asks for, given the sky level its
-- caller asked ('Hetoimasia.Terrain.Generated.askedChunks'). A read with no sky level asks for no chunk.
demandsOf ∷ ArenaGround → Cmd → Either String [RegionDemand]
demandsOf ground cmd = case ground of
  RecipeSource source → demandFor source emptyChanges cmd
  FunctionSource (GenSource source _ _) → functionDemands source cmd

-- | 'demandsOf' over a function source.
functionDemands ∷ GeneratedSource s → Cmd → Either String [RegionDemand]
functionDemands source = \case
  CCell tile@(TileCoord x y z) sky → withChunks (asked sky (Column x y) (axisValue z) (axisValue z + 1)) [tileDemand tile]
  CColumn column range sky _ → columnDemands column range >>= withChunks (asked sky column (fromInteger (zRangeLo range)) (fromInteger (zRangeHi range)))
  -- a surface read's whole demand: a column read's of the levels its answer can lie in, nothing where they are empty
  CGeneratedSurface column lo hi sky
    | lo >= hi → Right []
    | otherwise → either (Left . show) Right (mkZRange (toInteger lo) (toInteger hi)) >>= columnDemands column >>= withChunks (asked sky column lo hi)
  CGeneratedKnowledge tile skies _ → Right (knowledgeDemands source tile skies)
  -- an edit's: its cell, and its region's chunk where it asks for it
  CRemove tile _ → Right [editDemand (editAsksOver source tile) tile]
  CNarrow tile _ _ _ → Right [editDemand (editAsksOver source tile) tile]
  CReplace request → Right (cellDemands [(tile, editAsksOver source tile) | tile ← packedTiles request])
  _ → Left "not a read over a function"
  where
    asked ∷ ReadSky → Column → Int64 → Int64 → Set.Set RegionCoord
    asked SkyNotNeeded _ _ _ = Set.empty
    asked (SkyAt level) column lo hi = Set.fromList (askedChunks source column (toInteger level) (toInteger lo) (toInteger hi))
    withChunks chunks demands = Right [d {R.demandChunk = Set.member (R.demandRegion d) chunks} | d ← demands]

-- | THE WHOLE DEMAND OF A KNOWLEDGE READ over a function source, fixed by the tile and the sky levels its caller asked: the tile's
-- region with the tile's cell, and its chunk where the untouched cell is read from it; and for each cell across its six faces that
-- is read from its chunk, by its own column's level, that region's chunk and no cell, whatever the read's own tile is: a solid built
-- in open sky looks across its faces, and the cell below it can be generated ground. Demands of one region are one: at most four.
-- The extent bounds the tile alone.
knowledgeDemands ∷ GeneratedSource s → TileCoord → KnowledgeSkies → [RegionDemand]
knowledgeDemands source tile skies =
  [R.RegionDemand region cover asks | (region, (cover, asks)) ← Map.toAscList (Map.fromListWith joined (own : ours <> across))]
  where
    levels = namedSkies tile skies
    cell = tileDemand tile
    own = (R.demandRegion cell, (R.demandCoverage cell, False))
    chunkOnly region = (region, (R.coverageDifference (R.demandCoverage cell) (R.demandCoverage cell), True))
    joined (c, a) (c', a') = (R.coverageUnion c c', a || a')
    ours = map chunkOnly (asked tile)
    across =
      [ chunkOnly region
      | (dx, dy, dz) ← [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]
      , Right beside ← [translateTile dx dy dz tile]
      , region ← asked beside
      ]
    skyAt (TileCoord x y _) = lookup (Column x y) levels
    asked at@(TileCoord x y az) = maybe [] (\sky → askedChunks source (Column x y) sky (toInteger (axisValue az)) (toInteger (axisValue az) + 1)) (skyAt at)

-- | A knowledge read's command over a function source, with the count of the regions it demands.
generatedKnowledge ∷ GeneratedSource s → TileCoord → KnowledgeSkies → Cmd
generatedKnowledge source tile skies = CGeneratedKnowledge tile skies (length (knowledgeDemands source tile skies))

-- | The chunks a request's knowledge read asks for, from its command: none for a read that asks for none, or any other request.
knowledgeChunks ∷ St → Req → [RegionCoord]
knowledgeChunks st req = case (reqCmd req, reqArena req >>= \aid → Map.lookup aid (stateArenas st) >>= arenaGenerator) of
  (CGeneratedKnowledge tile skies _, Just (GenSource source _ _)) → [R.demandRegion d | d ← knowledgeDemands source tile skies, R.demandChunk d]
  _ → []

-- | The build of a regional copy of a function arena that a request has in flight, if it has one.
copyBuildOf ∷ St → RequestId → Maybe Build
copyBuildOf st rid = case Map.lookup (GatherRequest rid) (stateGathers st) of
  Just task | RegionalRead b ← gatherRun task, isJust (buildChunks b) → Just b
  _ → Nothing

-- | The chunks a regional copy's build needs analysed to go on ('buildInHand'): those of the part of a region's knowledge it is in.
-- None for any other request, or at any other step.
copyChunks ∷ St → RequestId → [RegionCoord]
copyChunks st rid = maybe [] buildInHand (copyBuildOf st rid)

-- | Whether a function arena holds a region's chunk and is not letting it go, as the model charges it.
chunkHeld ∷ St → ArenaId → RegionCoord → Bool
chunkHeld st aid region = case R.modelRegion (stateModel st) aid region of
  Just r → isJust (R.regionChunkBytes r) && not (R.regionEvicting r) && not (R.regionChunkEvicting r)
  Nothing → False

-- | WHETHER AN EDIT ASKS FOR ITS CELL'S CHUNK: over a function arena, exactly when the cell lies between the stated levels, whatever
-- its column's sky level, so a cell of open sky between them asks too; below the lowest or at or above the highest it asks for none.
-- Never over a recipe.
editAsksChunk ∷ Arena → TileCoord → Bool
editAsksChunk arena tile = case arenaGenerator arena of
  Just (GenSource source _ _) → editAsksOver source tile
  Nothing → False

editAsksOver ∷ GeneratedSource s → TileCoord → Bool
editAsksOver source (TileCoord _ _ z) = level >= generatedLowest source && level < generatedHighest source
  where
    level = toInteger (axisValue z)

-- | An edit's demand: its cell, asking for its region's chunk or not.
editDemand ∷ Bool → TileCoord → RegionDemand
editDemand asks tile = (tileDemand tile) {R.demandChunk = asks}

-- | The chunks an edit of a function arena asks for, in region order: its cells' regions', of each cell that asks ('editAsksChunk'),
-- one for all its cells of one region. A removal or a narrowing asks for one at most, a replacement for three. None for any other request.
editChunksOf ∷ St → Req → [RegionCoord]
editChunksOf st req = case reqArena req >>= \aid → Map.lookup aid (stateArenas st) of
  Just arena → Set.toAscList (Set.fromList [fst (decomposeTile tile) | tile ← editTiles (reqCmd req), editAsksChunk arena tile])
  Nothing → []

-- | The cells a pending edit writes, from its command: one for a removal or a narrowing, one to three for a replacement. None for any
-- other command, a settled or overtaken edit's included.
editTiles ∷ Cmd → [TileCoord]
editTiles = \case
  CRemove tile _ → [tile]
  CNarrow tile _ _ _ → [tile]
  CReplace request → packedTiles request
  _ → []

-- | THE DEMAND A REQUEST THAT WAITS TO BE PREPARED WAITS FOR: of an edit, whose record keeps none ('reqDemand'), the one its command puts
-- on its arena's ground ('demandsOf'), which is the one the model was given; of any other request, the one its record keeps. Nothing
-- where an edit's cannot be made (its arena is gone): that is no demand met, never an empty one.
awaitedDemand ∷ St → Req → Maybe [RegionDemand]
awaitedDemand st req
  | null (editTiles (reqCmd req)) = Just (reqDemand req)
  | otherwise = do
      arena ← reqArena req >>= \aid → Map.lookup aid (stateArenas st)
      either (const Nothing) Just (demandsOf (arenaGround arena) (reqCmd req))

-- | Whether a command is a replacement of three cells.
threeCells ∷ Cmd → Bool
threeCells = \case
  CReplace request → packedWide request
  _ → False

-- | THE CHUNKS AN EDIT NEEDS ANALYSED IN HAND FOR ITS NEXT TRANSACTION: every one it asked for, or none. One or two cells need theirs for
-- their one plan. Three need them to begin their build, once the store is ready for it ('functionReady'), and for the step of their own
-- live build that has named one ('closureGround'); while they wait for room, for the end of another's build or for a step that reads no
-- ground they need none, and hold no hand.
editGroundOf ∷ St → RequestId → Req → [RegionCoord]
editGroundOf st rid req = if wanted then editChunksOf st req else []
  where
    wanted = case (reqCmd req, reqArena req >>= \aid → Map.lookup aid (stateArenas st)) of
      (cmd, Just arena) | threeCells cmd → if ownsBuild rid arena then maybe False closureGround (arenaClosure arena) else functionReady (arenaStore arena)
      _ → True

-- | A SURFACE READ THAT A COMMIT SUPERSEDES STARTS OVER, before it is admitted again ('readmitSTM'): over a function arena its
-- command names again the whole of the levels of its first admission ('surfaceLevels'), whatever one tile an earlier walk found,
-- and its walk starts from the top at the new revision. Nothing for any other request.
restartSurfaceSTM ∷ Service → RequestId → STM ()
restartSurfaceSTM svc rid = modifySt svc $ \st → case Map.lookup rid (stateRequests st) of
  Just req
    | CGeneratedSurface column _ _ sky ← reqCmd req
    , Just (GenSource source _ _) ← reqArena req >>= \aid → Map.lookup aid (stateArenas st) >>= arenaGenerator →
        let (lo, hi) = surfaceLevels source sky
         in st {stateRequests = Map.insert rid req {reqCmd = CGeneratedSurface column lo hi sky} (stateRequests st), stateSurfaceWindow = Map.delete rid (stateSurfaceWindow st)}
  _ → st

-- | Whether an arena is over a function.
functionArena ∷ Arena → Bool
functionArena = isJust . arenaGenerator

-- | Keep, in the record of each load job a function arena's read created, the sky level the read's caller asked, from the job's
-- creation to its end ('R.noteJobSky').
noteJobSkies ∷ Service → Cmd → R.Report → STM ()
noteJobSkies svc cmd report = case (skyOf cmd, R.reportDecision report) of
  (SkyAt level, R.Accepted admission) | not (null (R.admissionJobs admission)) →
    modifySt svc (\st → st {stateModel = foldr (\(jid, _) → R.noteJobSky jid level) (stateModel st) (R.admissionJobs admission)})
  _ → pure ()
  where
    skyOf = \case
      CCell _ sky → sky
      CColumn _ _ sky _ → sky
      CGeneratedSurface _ _ _ sky → sky
      -- the jobs that load no cell ask no level of it
      CGeneratedKnowledge _ (KnowledgeSkies own _ _ _ _) _ | own /= minBound → SkyAt own
      _ → SkyNotNeeded

-- | The jobs a call or an arrived chunk is with: those that wait for each call and those that took each arrival.
callJobs ∷ St → Set.Set R.JobId
callJobs st = Set.unions (map callWaiting (Map.elems (stateCalls st)) <> Map.elems (stateTakers st))

-- | A job that took an arrived chunk has ended without publishing it: it no longer has it, and the chunk is discarded once no job
-- has it. Nothing for a job with no arrival.
dropTaker ∷ Service → R.JobId → STM ()
dropTaker svc jid = do
  st ← readSt svc
  forM_ [key | (key, jobs) ← Map.toList (stateTakers st), Set.member jid jobs] $ \key@(aid, region) → do
    let left = Set.delete jid (Map.findWithDefault Set.empty key (stateTakers st))
    modifySt svc (\cur → cur {stateTakers = if Set.null left then Map.delete key (stateTakers cur) else Map.insert key left (stateTakers cur)})
    when (Set.null left) (discardArrival st aid region)
  where
    discardArrival st aid region =
      forM_ ((Map.lookup aid (stateArenas st) <|> Map.lookup aid (stateRetiring st)) >>= arenaGenerator) $ \(GenSource _ _ chunks) →
        modifyTVar' chunks (\c → c {genArrived = Map.delete region (genArrived c)})

-- | THE CLOSING TRANSACTION SETTLES GENERATION WORK: every call no worker has claimed is removed and its jobs are acknowledged (no
-- worker runs it), and so is every call that has ended and whose result the owner has not yet given (an arrived chunk is
-- discarded with it). A claimed call stays: its jobs keep their credits until its worker lets go of it, by its report or its
-- guard, and that transaction ends them ('acknowledgeEnded'). Run where the service is closed, by whoever closes it.
settleCallsSTM ∷ Service → STM ()
settleCallsSTM svc = do
  st ← readSt svc
  forM_ (Map.toList (stateCalls st)) $ \(key@(aid, region), call) → case callPhase call of
    CallClaimed _ → pure ()
    _ → do
      modifySt svc (\cur → cur {stateCalls = Map.delete key (stateCalls cur)})
      case callGenerator call of
        GenSource _ _ chunks → when (Map.notMember key (stateTakers st)) (modifyTVar' chunks (\c → c {genArrived = Map.delete region (genArrived c)}))
      _ ← pure aid
      forM_ (Set.toList (callWaiting call)) (acknowledgeEnded svc)
  -- the piece in hand ends with the close, and its ground with it; its analyses go by the one place that removes them, which
  -- keeps one a worker has claimed (its worker's to let go of) and one a plan in the slot still holds (until the owner cancels it)
  forM_ (statePiece st) (emptyGround . pieceGround)
  modifySt svc (\cur → cur {statePiece = Nothing, stateLineHead = Nothing})
  dropOrphanAnalyses svc

-- | End a job that waited for a call the close took, or whose worker let go of it with the service closed: in the model and here,
-- in one transaction, so its every credit returns now. A cancelling job is acknowledged. One still running (an interest the owner
-- withdraws only at its safe point still needs it, a preparing read's) fails with nothing stored; the requests it served are the
-- close's to settle, and what they hold stays theirs until then. What the service keeps for the job goes only once the model no
-- longer holds it.
acknowledgeEnded ∷ Service → R.JobId → STM ()
acknowledgeEnded svc jid = do
  st ← readSt svc
  case [R.jobPhase j | j ← R.modelJobs (stateModel st), R.jobId j == jid] of
    [R.JobCancellingPhase] → void (applyEvent svc (R.JobAcknowledged jid))
    [R.JobRunningPhase] → void (applyEvent svc (R.JobFailed jid))
    _ → pure ()
  after ← readSt svc
  unless (any ((== jid) . R.jobId) (R.modelJobs (stateModel after))) (endJob svc jid)

-- | A JOB HAS ENDED, whichever way: reported, failed, or its cancellation acknowledged. Everything the service keeps for it goes
-- in the transaction that ends it, by this one function: its running-work record, its load record, its place among a call's
-- waiters and the arrived chunk it took (discarded once no job has it).
endJob ∷ Service → R.JobId → STM ()
endJob svc jid = do
  endJobWork svc jid
  modifySt svc (\cur → cur {stateLoadJobs = Map.delete jid (stateLoadJobs cur)})
  leaveCall svc jid
  dropTaker svc jid
  markFreed svc

-- | A job that waited for a call leaves it. The call stays whatever its phase: every call is taken by a worker or by the closing
-- transaction, and the owner's giving of its result discards a chunk no job has.
leaveCall ∷ Service → R.JobId → STM ()
leaveCall svc jid = do
  st ← readSt svc
  forM_ [(key, call) | (key, call) ← Map.toList (stateCalls st), Set.member jid (callWaiting call)] $ \(key, call) → do
    let left = Set.delete jid (callWaiting call)
    modifySt svc $ \cur →
      cur {stateCalls = Map.insert key call {callWaiting = left} (stateCalls cur)}

-- | The columns a command's answer reads: the runs of these, gathered from one committed
-- version of the arena's store, are all the removals the answer depends on.
-- | WHAT A REQUEST READS OF A COLUMN: only the levels it needs, @[lo, hi)@, never the column's whole
-- history. A cell: its level. A removal: its level and the two beside it (the runs it coalesces with). A
-- column query: its range (bounded by the query limits). A surface: a WINDOW of at most
-- 'limitRangeLevels' levels, first the 'surfaceWindowLevels' below the source's top, then, while the
-- levels read hold no occupied cell, the window below the last one (see 'stageFromRuns'); nothing for a
-- column whose source is empty. The others read no column.
commandRanges ∷ Maybe (Int64, Int64) → Cmd → [(Column, Int64, Int64)]
commandRanges surfaceWindow = \case
  CCell (TileCoord x y z) _ → [(Column x y, axisValue z, axisValue z + 1)]
  CColumn column range _ _ → [(column, fromInteger (zRangeLo range), fromInteger (zRangeHi range))]
  CSurface column → [(column, lo, hi)] where (lo, hi) = fromMaybe surfaceProbe surfaceWindow
  -- the whole of a walk's levels; its preparation reads one step of them at a time instead
  CGeneratedSurface column lo hi _ → [(column, lo, hi) | lo < hi]
  CRemove (TileCoord x y z) _ → [(Column x y, axisValue z - 1, axisValue z + 2)]
  CNarrow (TileCoord x y z) _ _ _ → [(Column x y, axisValue z - 1, axisValue z + 2)]
  CReplace request → replacementRanges (packedTiles request)
  CSettledReplace → []
  CSettledEdit → []
  CSettledRead {} → []
  COvertaken → []
  CAnswered → []
  CKnowledge _ → []
  CGeneratedKnowledge {} → []
  CRegions {} → []
  CEdited {} → []
  CEditedRead {} → []
  CEditedSettled {} → []
  COpen {} → []
  CAttach {} → []
  CAttachFrom {} → []
  CGrow {} → []
  CRetry → []
  CReplayed {} → []
  CConflicted → []

-- | The demand of the cells an edit writes, none asking for a chunk: one for each region, covering the cells it writes there.
editDemands ∷ [TileCoord] → [RegionDemand]
editDemands tiles = cellDemands [(tile, False) | tile ← tiles]

-- | The demand of the cells an edit writes, as the model takes them ('R.SubmitReplacement'): one for each region, covering the
-- cells it writes there, and asking for the region's chunk when any of them asks for it. Two cells of one region ask for one chunk.
cellDemands ∷ [(TileCoord, Bool)] → [RegionDemand]
cellDemands tiles =
  [ R.RegionDemand region cover asks
  | (region, (cover, asks)) ← Map.toAscList (Map.fromListWith joined [(R.demandRegion d, (R.demandCoverage d, ask)) | (tile, ask) ← tiles, let d = tileDemand tile])
  ]
  where
    joined (c, a) (c', a') = (R.coverageUnion c c', a || a')

-- | A replacement's cells as the model takes them: each asking for its region's chunk where it lies between the stated levels of
-- a function arena ('editAsksChunk'), whatever its column's sky level; none over a recipe.
replacementAsks ∷ Arena → [TileCoord] → [(TileCoord, Bool)]
replacementAsks arena tiles = [(tile, editAsksChunk arena tile) | tile ← tiles]

-- | What a replacement reads: the 3 x 3 columns around each entry, the levels the detour test looks over (the entry's
-- and the two beside it, which hold the cells themselves too). A column two entries share at different levels is read
-- once for each; the runs of one read replace equal runs of the other.
replacementRanges ∷ [TileCoord] → [(Column, Int64, Int64)]
replacementRanges tiles =
  Set.toList
    ( Set.fromList
        [ (Column x y, axisValue z - 1, axisValue z + 2)
        | tile@(TileCoord _ _ z) ← tiles
        , dx ← [-1, 0, 1]
        , dy ← [-1, 0, 1]
        , Right (TileCoord x y _) ← [translateTile dx dy 0 tile]
        ]
    )

-- | The most runs a read of these ranges keeps, by its kind: what its ranges can hold ('rangeKeep'), so
-- the cap never cuts a read short. A cell one, a removal three (its level and the two beside it), a column
-- query up to 'limitRangeLevels', a surface's window likewise: runs of different tags may alternate at every
-- level. NOT the returned-run limit: replaced runs that meet source air merge with it, so an answer may be far
-- shorter than what its read keeps. The others keep nothing ('maxBound': a load keeps its runs in its job's scratch, never in
-- its pin).
keepCap ∷ [(Column, Int64, Int64)] → Cmd → Int
keepCap ranges = \case
  CCell {} → held
  CRemove {} → held
  CNarrow {} → held
  CReplace {} → held
  CColumn {} → held
  -- a surface read also keeps the nearest run below its window: one more
  CSurface {} → held + length ranges
  CGeneratedSurface {} → held
  _ → maxBound
  where
    held = sum [rangeKeep lo hi | (_, lo, hi) ← ranges]

-- | The most replacement runs that meet the levels @[lo, hi)@ of one column: runs are disjoint and
-- adjacent runs may differ in tag, so there is one for each level at the most, the one holding the lowest
-- level included.
rangeKeep ∷ Int64 → Int64 → Int
rangeKeep lo hi = fromIntegral (replacementRunsMeetingLevels (hi - lo))

-- | The levels of a region a load may make resident (the configured extent's height), which a load
-- reads of every column it touches.
extentLevels ∷ Integral a ⇒ Config → a
extentLevels config = let (_, _, z) = R.limitExtent (configLimits config) in fromIntegral z

-- | The first window a surface reads, down from its source's top: one region's height.
surfaceWindowLevels ∷ Int64
surfaceWindowLevels = fromIntegral regionLevels

-- | The answer of a cell or surface read from an arena's source and the removals of the columns it reads
-- (gathered from one committed version), with the demand that answer needs resident. It is
-- pure and is recomputed whenever the content revision it was computed at is superseded.
readAnswer ∷ ArenaId → Revision → Source → Changes → Cmd → Either Failure (Answer, [RegionDemand])
readAnswer aid rev source changes cmd = case cmd of
  -- each answer is found before this returns: what is staged holds nothing of the changes it was read from
  CCell tile _ → let !value = Q.cellAt source changes tile in Right (ACell (CellAnswer aid rev value), [tileDemand tile])
  CSurface column → let !found = Q.highestOccupied source changes column in surfaceAnswer aid rev column found
  _ → Left (HostFailure "not a read")

-- | A column's answer from the runs its read gathered, folded with no overlay built for them, and the demand it needs
-- resident. The answer is built before this returns and keeps nothing of the runs.
columnAnswer ∷ Config → ArenaId → Revision → Source → Column → ZRange → [(ZRange, ChangeRun)] → Either Failure (Answer, [RegionDemand])
columnAnswer config aid rev source column range retained = case Q.columnRunsOf (configQueryLimits config) source column range retained of
  -- a recipe's store takes no exact corner contents: a run that held them is the store's defect
  Left Q.ExactCornersInRuns → Left (HostFailure "the runs a column read gathered hold exact corner contents")
  Left err → Left (TooLarge err)
  Right !runs → do
      demands <- either (Left . SourceFailure . Text.pack) Right (columnDemands column range)
      Right (AColumn (ColumnAnswer aid rev runs), demands)

-- | A cell's answer over a function arena: the kernel's read over the chunks the arena holds, with the read's own
-- column's sky level as its caller asked it, so no function of the game is called; and the demand it was admitted with. A read is
-- answered once every chunk it named is held, and its interest keeps them, so a chunk it lacks is the service's defect.
generatedAnswer ∷ ArenaId → Revision → GeneratedSource s → Chunks s → Changes → Cmd → Either Failure (Answer, [RegionDemand])
generatedAnswer aid rev source held changes cmd = do
  demands ← either (Left . SourceFailure . Text.pack) Right (functionDemands source cmd)
  let over sky = withSkyLevel (skyLevelOf source sky) (holding source held)
  case cmd of
    CCell tile sky → case Q.cellAt (over sky) changes tile of
      Left failure → Left (lacking failure)
      Right !value → Right (ACell (CellAnswer aid rev value), demands)
    _ → Left (HostFailure "not a read over a function")
  where
    lacking = lackedChunk

-- | A column's answer over a function arena, folded from the packed runs its read gathered as a recipe's is ('columnAnswer'): no overlay
-- is built, so its delivery holds the runs, the fold and the answer, which is what the reader's credit is checked to cover.
generatedColumnAnswer ∷ Config → ArenaId → Revision → GeneratedSource s → Chunks s → Column → ZRange → ReadSky → [(ZRange, ChangeRun)] → Cmd → Either Failure (Answer, [RegionDemand])
generatedColumnAnswer config aid rev source held column range sky retained cmd = do
  demands ← either (Left . SourceFailure . Text.pack) Right (functionDemands source cmd)
  case Q.columnRunsOf (configQueryLimits config) (withSkyLevel (skyLevelOf source sky) (holding source held)) column range retained of
    Left failure → Left (lackedChunk failure)
    Right (Left err) → Left (TooLarge err)
    Right (Right !runs) → Right (AColumn (ColumnAnswer aid rev runs), demands)

-- | A read of held ground that lacked a chunk it named: the service's defect.
lackedChunk ∷ GroundFailure → Failure
lackedChunk failure = HostFailure (Text.pack ("a read over a function arena lacked what it named: " <> show failure))

-- | The sky level the owner reads a column with: the one the read's caller asked; for a read that asked none (it meets no stated
-- level, so no level it reads depends on the sky level), the lowest level, so that no function of the game is ever called here.
skyLevelOf ∷ GeneratedSource s → ReadSky → Integer
skyLevelOf source = \case
  SkyAt level → toInteger level
  SkyNotNeeded → toInteger (generatedLowest source)

-- | The levels @[lo, hi)@ a surface read over a function source can find its answer in, given its column's sky level as its caller
-- asked it ('SkyNotNeeded' where the stated levels are equal, when the sky level is the lowest): from the level under the stated
-- lowest, where the read demands one ('surfaceUnder'), otherwise from the stated lowest, up to the sky level, which is at most the
-- stated highest. Empty when the read demands no level under the lowest and the sky level is the lowest. Over air stated below the
-- lowest level a solid cell there is a stored change, which the read finds with no demand.
surfaceLevels ∷ GeneratedSource s → ReadSky → (Int64, Int64)
surfaceLevels source sky = (fromInteger (fromMaybe (generatedLowest source) (surfaceUnder source)), fromInteger (skyLevelOf source sky))

-- | The level under the stated lowest, which a surface read demands because the named material answers there. None where the source
-- states air below its lowest level, or where the lowest level is the lowest supported one.
surfaceUnder ∷ GeneratedSource s → Maybe Integer
surfaceUnder source
  | statesAir source || lowest <= axisMinValue = Nothing
  | otherwise = Just (lowest - 1)
  where
    lowest = generatedLowest source

-- | ONE STEP OF A SURFACE'S WALK over a function arena: the highest solid cell of the levels @[lo, top)@ of a column, all of them in
-- one region, over the chunks the arena holds and the changes the step read, with the read's own sky level. It reads only those
-- levels, so it asks for no chunk below them, and it answers what the kernel's 'Q.highestOccupied' answers when the column has no
-- solid cell at or above @top@. A level it cannot read is the service's defect: the step runs only once its region's part of the
-- demand is resident and its chunk held.
surfaceStep ∷ GeneratedSource s → Chunks s → Changes → Column → ReadSky → Int64 → Int64 → Either Failure (Maybe Q.Occupied)
surfaceStep source held changes column sky lo top = case mkZRange (toInteger lo) (toInteger top) of
  Left err → Left (HostFailure (Text.pack ("a surface's step has no levels: " <> show err)))
  Right range → case Q.columnRuns limits (withSkyLevel (skyLevelOf source sky) (holding source held)) changes column range of
    Left failure → Left (HostFailure (Text.pack ("a surface's step lacked what its demand named: " <> show failure)))
    Right (Left err) → Left (HostFailure (Text.pack ("a surface's step was refused: " <> show err)))
    Right (Right runs) → case [occupied | Q.Run range' cell ← reverse runs, Right level ← [axisFromInteger (zRangeHi range' - 1)], Just occupied ← [Q.mkOccupied level cell]] of
      occupied : _ → Right (Just occupied)
      [] → Right Nothing
  where
    -- a step is one region's levels at most: its runs are bounded by them, whatever the returned-run limit is
    limits = Q.QueryLimits {Q.limitReturnedRuns = regionLevels, Q.limitRangeLevels = regionLevels}

-- | A surface's answer from the highest solid cell its read found, with the demand it needs resident ('demandAt').
surfaceAnswer ∷ ArenaId → Revision → Column → Maybe Q.Occupied → Either Failure (Answer, [RegionDemand])
surfaceAnswer aid rev column found = do
  demands <- either (Left . SourceFailure . Text.pack) Right (demandAt column found)
  Right (ASurface (SurfaceAnswer aid rev found), demands)

-- | The demand of a surface: the cell holding the column's highest solid cell (level 0 for a column with none).
demandAt ∷ Column → Maybe Q.Occupied → Either String [RegionDemand]
demandAt column = demandAtLevel column . maybe 0 (axisValue . Q.occupiedLevel)

-- | The demand of a surface whose top is at this level: the cell of the column at it. A staged surface keeps the level its answer found,
-- and is admitted again with this demand when the answer goes stale ('readmitSTM').
demandAtLevel ∷ Column → Int64 → Either String [RegionDemand]
demandAtLevel column level = do
  tile <- either (Left . show) Right (tileCoord (toInteger (axisValue (columnX column))) (toInteger (axisValue (columnY column))) (toInteger level))
  Right [tileDemand tile]

-- | Where an admitted command goes in the request table.
data Insertion = Insertion
  { insCmd ∷ !Cmd
  , insLease ∷ !(Maybe Word64)
  , insClient ∷ !Word64
  , insArena ∷ !(Maybe ArenaId)
  , insModel ∷ !Bool
  , insDemand ∷ ![RegionDemand]
  , insClaim ∷ !(Maybe Text)
  }

isOpenCmd ∷ Req → Bool
isOpenCmd req = case reqCmd req of COpen {} → True; _ → False

isAcquisition ∷ Req → Bool
isAcquisition req = case reqCmd req of COpen {} → True; CAttach {} → True; CAttachFrom {} → True; _ → False

isEdit ∷ Req → Bool
isEdit req = case reqCmd req of CRemove {} → True; CNarrow {} → True; CReplace {} → True; CSettledReplace → True; CSettledEdit → True; COvertaken → True; _ → False

-- | Whether an arena has moved past a precondition (another incarnation, or a content revision other than the one the caller displayed):
-- the one test every place that settles or admits an edit applies, at admission, at the decision and in the staged-effect query.
preconditionStale ∷ ArenaId → Arena → Maybe Precondition → Bool
preconditionStale aid arena = \case
  Just (Precondition pa pr) → pa /= aid || pr /= arenaRevision arena
  Nothing → False

-- | What a staged edit does at its commit, on the arena as it is now. THE ONE FUNCTION the commit decides by and the staged-effect query
-- answers by (the publication decision and the arbitration branch on it, and the query maps it), so a host's view of an edit cannot
-- differ from what publication will do: an edit whose precondition the arena has moved past settles @stale_view@ whatever its cell is
-- now; otherwise one that changes a cell advances the revision; a narrowing that changes nothing is stale (its observed cell is not
-- the cell now), as is a replacement whose observation differs; a replacement the detour test does not certify seals: it advances
-- the revision too, through the store's build of its closure; one of three cells that changes any advances it through a build of its own
-- ('EditBuilds'); any other edit changes nothing and commits unchanged. Nothing for work that is no edit.
data EditEffect = EditAdvances | EditUnchanged | EditStale | EditSeals | EditBuilds
  deriving stock (Eq, Show)

-- | Whether an edit advances the revision by the store's build, a transaction a step, rather than in one transaction.
takesBuild ∷ EditEffect → Bool
takesBuild effect = effect == EditSeals || effect == EditBuilds

editEffect ∷ Cmd → StagedWork → ArenaId → Arena → Maybe EditEffect
editEffect cmd work aid arena = case work of
  StagedEdit verdict → Just (unlessStale (removalEffect verdict))
  StagedReplacement verdict _ → Just (unlessStale (replacementEffect verdict))
  _ → Nothing
  where
    unlessStale effect = if preconditionStale aid arena precondition then EditStale else effect
    removalEffect = \case
      EditChanges → EditAdvances
      EditKeeps
        | CNarrow {} ← cmd → EditStale
        | otherwise → EditUnchanged
    replacementEffect = \case
      ReplaceStale → EditStale
      ReplaceUnchanged → EditUnchanged
      ReplaceSeals → EditSeals
      ReplaceAdvances
        | threeCells cmd → EditBuilds
        | otherwise → EditAdvances
    precondition = case cmd of
      CRemove _ p → p
      CNarrow _ _ _ p → p
      CReplace request → Just (replacePrecondition request)
      _ → Nothing

-- | The effect of the edit a request has staged, on the arena as it stands: what the commit will do with it. Nothing when it has staged no
-- edit (or its arena is gone), and nothing for cells read at a store version since replaced, which are read again. The owner's dispatch of every staged edit and the staged-effect query both read it here.
stagedEditEffectOf ∷ St → RequestId → Req → Staged → Maybe EditEffect
stagedEditEffectOf st rid req sg = do
  aid ← stagedArena sg
  arena ← Map.lookup aid (stateArenas st)
  if storeMoved rid arena (stagedWork sg) then Nothing else editEffect (reqCmd req) (stagedWork sg) aid arena

-- | What an edit's transaction is planned from: the cell a whole-cell removal removes, the cell and corners a narrowing
-- keeps, or the entries of a replacement.
data EditTarget
  = TargetRemove !TileCoord
  | TargetNarrow !TileCoord !CornerMask
  | TargetReplace ![CellReplacement]
  | -- | The first step of a sealing replacement: it begins the build of its closure.
    TargetClose ![CellReplacement]
  | -- | The next step of the request's own live build: private records, or the switch.
    TargetBuild
  | -- | The first step of a replacement of three cells of function ground: it begins their build.
    TargetFunction ![CellReplacement]
  | -- | The next step of the request's own live build of three cells: private records, or the switch.
    TargetFunctionBuild
  deriving stock (Eq, Show)

editTarget ∷ Palette → Cmd → Maybe EditTarget
editTarget palette = \case
  CRemove tile _ → Just (TargetRemove tile)
  CNarrow tile _ target _ → Just (TargetNarrow tile target)
  CReplace request → Just (TargetReplace (packedReplacements palette request))
  _ → Nothing

-- | The cells a replacement's request names, as its arena holds them.
requestedCells ∷ Arena → PackedRequest → [CellReplacement]
requestedCells arena = packedReplacements (arenaPalette arena)

isDone ∷ Req → Bool
isDone req = case reqPhase req of Done → True; _ → False

countReqs ∷ (Req → Bool) → St → Int
countReqs p st = Map.size (Map.filter p (stateRequests st)) + Map.size (Map.filter p (stateGhosts st))

-- | The accounted bytes of a one-region record in the retained bank (the size of a one-region command record). Used by name for a
-- settled regional snapshot, which keeps only its hold until it is taken or released ('requestRecordBytes'); for the room that
-- an open, an attach, a growth and a retry need for their record at admission ('capacityRefusal'); and for the room an open leaves
-- beside the receipt tables while none holds a slot. 'recordBytesOf' charges a removal and a narrowing the same, pending or settled:
-- a settled edit keeps its endpoint and neither its command nor a demand ('settledEdit'). A settled read keeps no demand either
-- ('settledRead'), and while the model still charges its record it holds none of these bytes.
resultRecordBytes ∷ Word64
resultRecordBytes = 160

-- | Bytes the retained bank holds: outstanding snapshots' backing, untaken
-- results, the arenas' receipt tables and what the requests of three entries they hold are charged beside them.
retainedBankUse ∷ Config → St → Word64
retainedBankUse config st = sum (Map.elems (stateSnapshots st)) + sum (map regionalCharge (Map.elems (stateRegional st))) + sum (Map.elems (stateEditedHeld st)) + retainedRecordBytes config st + receiptTableBytes * fromIntegral (receiptTables st) + receiptExtensions st

-- | What the held requests of three entries are charged beside their tables ('receiptExtensionBytes' each). It is read from their holders
-- themselves, the slots of the live tables and the requests withdrawn behind a running preparation ('ghostReplacements'), so it is taken by
-- the transaction that reserves such a slot and returned by the one that frees it or closes its arena, or at the owner's safe point where
-- the request's preparation runs until then (R1).
receiptExtensions ∷ St → Word64
receiptExtensions st = receiptExtensionBytes * fromIntegral (sum (map (slotsWide . arenaReceipts) (Map.elems (stateArenas st))) + length (filter packedWide (ghostReplacements st)))

-- | The replacements withdrawn behind a running preparation whose entries no reservation holds any more. One whose slot is still
-- reserved under it is that slot's, so a request is charged for its entries once, whatever withdrew it.
ghostReplacements ∷ St → [PackedRequest]
ghostReplacements st = [request | (rid, req) ← Map.toList (stateGhosts st), CReplace request ← [reqCmd req], not (reserved rid req)]
  where
    reserved rid req = maybe False (slotReservedBy rid . arenaReceipts) (reqArena req >>= \aid → Map.lookup aid (stateArenas st))

-- | The receipt tables the service holds, each charged 'receiptTableBytes' in the retained bank from the admission of the open that
-- creates its arena until the arena closes: every live arena, every pending open and every open that ended while its task still
-- drains. An arena that has closed and only retires holds no table.
receiptTables ∷ St → Int
receiptTables st = arenaUse st - Map.size (stateRetiring st)

-- | The bytes of the records the service itself holds for requests, each charged
-- its 'requestRecordBytes' in the retained bank from admission to take, discard or
-- cancellation. Every request reserves one when it is admitted, because every
-- request can come to hold a record the model does not charge (a result not yet
-- taken, a wait to be admitted again), and the reservation is then simply kept.
-- Only a settled read, whose record the model still charges, holds none.
retainedRecordBytes ∷ Config → St → Word64
retainedRecordBytes config st = held (stateRequests st) + held (stateGhosts st)
  where
    held = Map.foldl' (\total req → total + requestRecordBytes (configQueryLimits config) req) 0

-- | What the service's own record of a request is charged in the retained bank now: nothing for a settled read whose record the
-- model still charges; the one-region record for a settled regional snapshot, which keeps only its hold until it is taken or
-- released; otherwise its command's 'recordBytesOf' under the service's query limits, a read's 384 and a column's runs from its
-- admission until its answer is settled included.
requestRecordBytes ∷ Q.QueryLimits → Req → Word64
requestRecordBytes limits req
  | isDone req && reqModel req = 0
  | isDone req, CRegions {} ← reqCmd req = resultRecordBytes
  | otherwise = recordBytesOf limits (reqCmd req)

-- | Command slots the service holds for requests the model has no record of: a
-- settled result not yet taken, and a pending open or attach. A regional request's is here but while the model holds the ask a
-- copy of a function arena makes for a part ('askCopySTM'), whose record has the slot then.
slotsHeldHere ∷ St → Int
slotsHeldHere st = retainedResults st + pendingAcquisitions st + countReqs waitingReadmission st + countReqs (\req → (isCreatorCommand req || (isRegionalReq req && not (reqModel req)) || isFixedReq req || isDemandless req) && not (isDone req)) st

-- | Opens and attaches admitted and not yet settled. A settled one holds no
-- acquisition: it either made its arena and lease (and left the table) or failed
-- (and its untaken result is counted as a result).
pendingAcquisitions ∷ St → Int
pendingAcquisitions = countReqs (\req → isAcquisition req && not (isDone req))

-- | Arena incarnations the service holds, for the service-wide arena limit: every
-- live arena, every pending open, and every arena that is closed but still
-- retiring because a snapshot of it is borrowed (its resident detail stays
-- charged until the last borrower returns it). An arena leaves the count only when
-- its retirement has completed.
--
-- An open whose request ended while a job of it was in flight (it unwinds) also counts, and so does a
-- retiring arena: each still holds its share of the compile account, which is sized for at most this
-- many arenas (so valid work can never exhaust it).
arenaUse ∷ St → Int
arenaUse st =
  Map.size (stateArenas st)
    + Map.size (stateRetiring st)
    + countReqs (\req → isOpenCmd req && not (isDone req)) st
    + orphanOpens st

-- | Opens whose request has ended while their task still drains a job or closes a file.
orphanOpens ∷ St → Int
orphanOpens st = Map.size (Map.filterWithKey (\rid _ → not (Map.member rid (stateRequests st)) && not (Map.member rid (stateGhosts st))) (stateOpens st))

-- | Leases the service holds, for the lease limit: every lease record (live or
-- revoked, until released) and every pending acquisition.
leasesInUse ∷ St → Int
leasesInUse st = Map.size (stateLeases st) + pendingAcquisitions st

-- | One service-wide limit, what the admission test counts against it, and what
-- an independent enumeration of the entities holding the resource finds.
data LimitRow = LimitRow
  { limitRowName ∷ !String
  , limitRowMax ∷ !Word64
  , limitRowCounted ∷ !Word64
  , limitRowHeld ∷ !Word64
  }
  deriving stock (Eq, Show)

-- | Every service-wide limit with its count and an enumeration that reads only the service's own
-- structures (its arena maps, name claims, client records, request table and the record of the
-- snapshots it handed out), never the accounting model or the retained-bank ledger.
limitRows ∷ Config → St → [LimitRow]
limitRows config st =
  [ LimitRow "arenas" (w (configMaxArenas config)) (w (arenaUse st)) (w (Map.size (stateArenas st)) + w (length (Map.keys (stateRetiring st))) + w (length [() | ClaimPending _ ← Map.elems (stateNames st)]) + w (orphanOpens st))
  , LimitRow "leases" (w (configMaxLeases config)) (w (leasesInUse st)) (sum [w (Set.size (clientLeases c)) | c ← Map.elems (stateClients st)] + w (length [() | req ← requestsAndGhosts, isAcquisition req, not (isDone req)]))
  , LimitRow "views" (w (configMaxViews config)) (w (Map.size (stateViews st))) (sum [w (Set.size (clientViews c)) | c ← Map.elems (stateClients st)])
  , LimitRow "clients" (w (configMaxClients config)) (w (Map.size (stateClients st))) (w (length (Map.keys (stateClients st))))
  , LimitRow "command slots" slotLimit (fromIntegral (R.slotInUse model R.CommandSlot) + w (slotsHeldHere st)) (w (length [() | req ← requestsAndGhosts, reqModel req]) + sum (map slotOf requestsAndGhosts))
  , -- the analysed chunks, counted by their records, and held as the piece in hand names them, with those whose piece has ended
    -- while a worker made them or a plan still holds them
    LimitRow
      "analysed chunks"
      (if analysisReservation (configLimits config) == 0 then 0 else w analysedChunkLimit)
      (w (Map.size (stateAnalyses st)))
      ( w (length [() | Just p ← [statePiece st], region ← pieceNamed p, Just rec ← [Map.lookup (pieceArena p, region) (stateAnalyses st)], analysisAttempt rec == pieceAttempt p])
          + w (length [() | rec ← Map.elems (stateAnalyses st), not (owned rec)])
      )
  , -- and the request in hand's own (a knowledge read's or an edit's), held as it names them, with one whose request has ended while
    -- a worker made it
    LimitRow
      "knowledge reads' analysed chunks"
      (if readAnalysisReservation (configLimits config) == 0 then 0 else w readAnalysedChunkLimit)
      (w (Map.size (stateReadAnalyses st)))
      ( w (length [() | Just hand ← [stateReadHand st], region ← handChunks hand, Just rec ← [Map.lookup (handArena hand, region) (stateReadAnalyses st)], analysisAttempt rec == handAttempt hand])
          + w (length [() | rec ← Map.elems (stateReadAnalyses st), not (maybe False ((== analysisAttempt rec) . handAttempt) (stateReadHand st))])
      )
  , LimitRow "retained bank" (configRetainedBytes config) (retainedBankUse config st) (sum [bytes | (_, bytes) ← Map.elems (rwHolds (stateWork st))] + sum [bytes | (_, bytes) ← Map.elems (rwRegional (stateWork st))] + sum (Map.elems (editedRecordsOwed st)) + sum (map recordOf requestsAndGhosts) + receiptHeld)
  ]
  where
    model = stateModel st
    slotLimit = fromIntegral (R.limitSlot (R.modelLimits model) R.CommandSlot) ∷ Word64
    requestsAndGhosts = Map.elems (stateRequests st) <> Map.elems (stateGhosts st)
    owned rec = maybe False ((== analysisAttempt rec) . pieceAttempt) (statePiece st)
    w ∷ Int → Word64
    w = fromIntegral
    -- The slot a request holds beyond the model's own record of it.
    slotOf ∷ Req → Word64
    slotOf req
      | isDone req = if reqModel req then 0 else 1
      | isAcquisition req = 1
      | isCreatorCommand req = 1
      | isFixedReq req = 1
      | isRegionalReq req = if reqModel req then 0 else 1
      | isDemandless req = 1
      | waitingReadmission req = 1
      | otherwise = 0
    recordOf = requestRecordBytes (configQueryLimits config)
    -- the receipt tables, enumerated from the holders: each live arena's table, and the table each pending or orphaned open is
    -- to create; and an extension for each request of more entries than a slot covers, that a table holds or a ghost whose slot is gone
    receiptHeld =
      receiptTableBytes * (w (Map.size (stateArenas st)) + w (length [() | ClaimPending _ ← Map.elems (stateNames st)]) + w (orphanOpens st))
        + sum [receiptExtensionBytes | width ← concatMap (slotWidths . arenaReceipts) (Map.elems (stateArenas st)) <> map (length . packedTiles) (ghostReplacements st), width > receiptSlotEntries]

-- | Why one more request cannot be admitted for want of command slots or retained
-- bytes, if it cannot. Every admission consults this, so no kind bypasses it.
capacityRefusal ∷ Config → St → Bool → Maybe R.Refusal
capacityRefusal config st producesRecord = recordRefusal config st (if producesRecord then resultRecordBytes else 0)

-- | 'capacityRefusal' for a request whose record takes these bytes (none for one that produces no record).
recordRefusal ∷ Config → St → Word64 → Maybe R.Refusal
recordRefusal config st record
  | held >= limit = Just (R.Busy (R.SlotFull R.CommandSlot limit held 1))
  | record > 0 && retainedBankUse config st + record > configRetainedBytes config =
      Just (R.Busy (R.BankFull R.StagingBank (configRetainedBytes config) (retainedBankUse config st) record))
  | otherwise = Nothing
  where
    model = stateModel st
    limit = R.limitSlot (R.modelLimits model) R.CommandSlot
    held = R.slotInUse model R.CommandSlot + fromIntegral (slotsHeldHere st)

-- | A read or removal that was withdrawn from the model to be admitted again at a
-- newer revision and has not been: the service still holds its request, with its
-- command and endpoint and, of a read, the demand it is to be admitted with (an edit's
-- record keeps no demand in any state), so it stays charged, like any record the service holds for a request,
-- until it is readmitted or ends.
waitingReadmission ∷ Req → Bool
waitingReadmission req = case (reqCmd req, reqPhase req) of
  (COpen {}, _) → False
  (CAttach {}, _) → False
  (CAttachFrom {}, _) → False
  (CGrow {}, _) → False
  (CRetry, _) → False
  (CReplayed {}, _) → False
  (CConflicted, _) → False
  -- a regional snapshot is never admitted again: its slot is counted once, as a pending regional request
  -- ('slotsHeldHere'), from its admission to its settlement
  (CRegions {}, _) → False
  (CEdited {}, _) → False
  (CEditedRead {}, _) → False
  (CEditedSettled {}, _) → False
  -- a surface over a function whose demand is empty is never in the model: it holds its slot as a command that names no region
  (cmd, _) | demandlessCmd cmd → False
  -- an overtaken replacement waits for its host with nothing in the model
  (_, Announced) → True
  (_, Waiting) → not (reqModel req)
  _ → False

-- | The precondition of a replacement: the incarnation and revision its request observed.
replacePrecondition ∷ PackedRequest → Precondition
replacePrecondition = uncurry Precondition . packedPrecondition

-- | Whether a command already decides its request's outcome: a replay, an identity conflict, or an overtaken replacement.
-- Nothing is read or staged for it: its host is told the outcome is ready ('Announced') and the arbitration settles it.
isDecided ∷ Cmd → Bool
isDecided = \case
  CReplayed {} → True
  CConflicted → True
  CEditedRead {} → True
  cmd → isOvertaken cmd

-- | Whether a command is a replacement a content commit has overtaken ('overtakeSTM'). Its outcome is fixed: it needs no
-- reservation, read or storage, only its host's grant.
isOvertaken ∷ Cmd → Bool
isOvertaken = \case
  COvertaken → True
  _ → False

-- | Whether a replacement's cells were read at a store version that is no longer the arena's: a version published since,
-- content or not, has it compared and checked again. The versions of the request's own live build are no such change: the
-- store ends a build at the publication that changes what it is pinned to. A stale verdict stands whatever is published,
-- and no other staged work is bound to the store version.
storeMoved ∷ RequestId → Arena → StagedWork → Bool
storeMoved rid arena = \case
  StagedReplacement _ readAt → storeVersion (arenaStore arena) /= readAt && not (ownsBuild rid arena)
  _ → False

-- | Whether the store's build is live and is this request's.
ownsBuild ∷ RequestId → Arena → Bool
ownsBuild rid arena = buildLive (arenaStore arena) && fmap closureOwner (arenaClosure arena) == Just rid

-- | The request the store's live build is for, while it still wants it: in the table, pending and not overtaken. A live
-- build with no such request is one the owner ends.
buildOwnerOf ∷ St → ArenaId → Arena → Maybe (RequestId, Req)
buildOwnerOf st aid arena = do
  rid ← closureOwner <$> arenaClosure arena
  req ← Map.lookup rid (stateRequests st)
  if buildLive (arenaStore arena) && reqArena req == Just aid && not (isDone req) && not (isOvertaken (reqCmd req)) then Just (rid, req) else Nothing


-- | Whether a request still wants what it reads: it is in the table and is no overtaken replacement. A gather for a request that
-- does not is cancelled and drained, and its outcome, failed or not, is discarded: the one test the gathers ask. A knowledge read
-- that needs analysed chunks wants its gather only while it is the read in hand: admitted again, it takes the hand and reads afresh.
requestReads ∷ St → RequestId → Bool
requestReads st rid = maybe False wants (Map.lookup rid (stateRequests st))
  where
    wants req = not (isOvertaken (reqCmd req)) && (null (knowledgeChunks st req) || fmap handRequest (stateReadHand st) == Just rid)

-- | THE ONE TRANSITION INTO OVERTAKEN: a content commit has passed a pending replacement's precondition. Its model record, with every
-- reservation, its demand, entries, operation identity and hand are given up (the receipt slot stays reserved under the request), and it
-- waits for the owner to tell its host the stale outcome is ready ('Announced'). Its gather, if one is running, is cancelled
-- because 'requestReads' no longer holds.
overtakeSTM ∷ Service → RequestId → Req → STM ()
overtakeSTM svc rid req = do
  -- its hand ends with its demand: it plans nothing more ('endReadHand' keeps it while the slot's plan still holds its planner)
  endReadHand svc rid
  when (reqModel req) (withdrawRecord svc rid req)
  modifySt svc $ \s → s {stateRequests = Map.insert rid req {reqCmd = COvertaken, reqModel = False, reqDemand = [], reqReceipt = Nothing, reqPhase = Waiting} (stateRequests s)}

-- | The record of an edit that has just settled with its answer, as the service keeps it until it is taken: no model record, no
-- demand and nothing of its command: no cell, entry, observation or precondition, nor a replacement's operation identity (its receipt
-- slot is the arena's now, and nothing of the record releases it).
settledEdit ∷ Req → Req
settledEdit req =
  req
    { reqPhase = Done
    , reqModel = False
    , reqDemand = []
    , reqReceipt = Nothing
    , reqCmd = case reqCmd req of
        CReplace {} → CSettledReplace
        _ → CSettledEdit
    }

-- | The record of a request that has just settled with its staged answer, as the service keeps it until it is taken. A read
-- keeps nothing of its command or demand: of the model's reads only the count of regions demanded, of a regional snapshot only
-- its hold. It runs in the settlement's transaction, so the count is read from the command in constant time, never from the
-- demand ('readRegions').
settledRead ∷ Req → Req
settledRead req =
  req
    { reqPhase = Done
    , reqDemand = []
    , reqCmd = case reqCmd req of
        cmd | Just n ← readRegions cmd → CSettledRead n
        CRegions _ hid → CRegions [] hid
        other → other
    }

-- | The record of a read whose answer has just been staged, as the service keeps it while the answer waits for its host's grant
-- ('ReqPhase'): this phase, no demand (the count of regions the model charges it for is read from its command, 'demandedRegions'),
-- and, of a regional snapshot, no region named, only its hold.
stagedReadReq ∷ ReqPhase → Req → Req
stagedReadReq phase req =
  req
    { reqPhase = phase
    , reqDemand = []
    , reqCmd = case reqCmd req of
        CRegions _ hid → CRegions [] hid
        other → other
    }

-- | How many regions a read's command demands of the model, from the command in constant time: one for a cell, a surface and a
-- cell's knowledge, and the regions a column's range spans, as its demand names them ('columnDemands'). Nothing for another command.
readRegions ∷ Cmd → Maybe Int
readRegions = \case
  CCell {} → Just 1
  CColumn _ range _ _ → Just (columnRegionCount range)
  CSurface {} → Just 1
  -- over a function, the regions of the levels it holds: its whole demand, or its answer's tile once its walk found one
  CGeneratedSurface _ lo hi _
    | lo >= hi → Just 0
    | otherwise → Just (fromInteger ((toInteger hi - 1) `div` regionLevelsInteger - toInteger lo `div` regionLevelsInteger + 1))
  CKnowledge {} → Just 1
  CGeneratedKnowledge _ _ n → Just n
  _ → Nothing

-- | How many regions a request demands of the model: those of its demand, or, of a request that keeps none, the count its command
-- gives: of a pending edit the regions of the cells it writes ('editTiles'), of a read whose answer is staged or settled 'readRegions'.
demandedRegions ∷ Req → Int
demandedRegions req = case reqCmd req of
  CSettledRead n → n
  cmd | isJust (stagedReadOf (reqPhase req)), Just n ← readRegions cmd → n
  cmd | tiles@(_ : _) ← editTiles cmd → Set.size (Set.fromList (map (fst . decomposeTile) tiles))
  _ → Set.size (Set.fromList (map R.demandRegion (reqDemand req)))

-- | Whether a command can only ever leave the content as it is: a replacement whose final cells are all the observed ones.
neverAdvances ∷ Cmd → Bool
neverAdvances = \case
  CReplace request → packedUnchanging request
  _ → False

-- | Settled results the model no longer records but their holder has not taken.
retainedResults ∷ St → Int
retainedResults = countReqs (\req → isDone req && not (reqModel req))

-- | The edits of an arena that could still advance its content revision: the pending ones, less a replacement that never can, one
-- overtaken, and one whose cells, read at the current revision, were found stale (a later reading of the same content
-- finds the same).
pendingEdits ∷ ArenaId → St → Int
pendingEdits aid st = countReqs (\req → isEdit req && not (isDone req) && reqArena req == Just aid && mayAdvance req) st
  where
    mayAdvance req = not (neverAdvances (reqCmd req) || isOvertaken (reqCmd req) || judgedAgainst req)
    judgedAgainst req = case reqPhase req of
      StagedPhase sg
        | StagedReplacement verdict _ ← stagedWork sg
        , Just arena ← Map.lookup aid (stateArenas st)
        , stagedRevision sg == arenaRevision arena →
            verdict == ReplaceStale
      _ → False

-- | The state a submission is decided against, or the refusal every submission meets.
admissible ∷ Service → STM (Either Refused St)
admissible svc =
  admitting svc <&> (>>= \st → if stateNextRequest st == maxBound || stateNextSeq st == maxBound then Left RefusedExhausted else Right st)

-- | The refusal 'replaceWith' would answer this replacement with now, or 'Nothing' for one it would admit, whatever it
-- would then settle as. It is admission's own decision with the model's step not kept: it reserves and writes nothing,
-- holds no identity and no slot, and decides nothing for a later submission.
replacementRefusalSTM ∷ Service → ArenaLease → OperationId → ReceiptRequest → STM (Maybe Refused)
replacementRefusalSTM svc lease op asked =
  admissible svc >>= \case
    Left refused → pure (Just refused)
    Right st →
      decide preview svc st (RequestId (stateNextRequest st)) (SubReplace lease op asked) <&> \case
        Left (ShortRefused refused) → Just refused
        _ → Nothing
  where
    preview event = readSt svc <&> \st → snd (R.step (stateModel st) event)

-- | Admit a command, or refuse it. A refusal creates no request, no work and no
-- reservation. A command whose outcome is already known (a name in use, a
-- closed arena) is admitted as a request that is settled at once.
admit ∷ Service → Endpoint → Submission → STM (Either Refused Request)
admit svc ep sub =
  admitRead svc ep sub <&> \case
    Right admitted → admitted
    -- only a read submitted with no sky level asked needs one, and its caller submits it through 'admitRead'
    Left _ → Left (RefusedInvalid "a read whose answer can depend on its column's sky level was submitted without one")

-- | 'admit', or, for a read over a function arena submitted with no sky level asked whose answer can depend on it and that
-- admission would take, the arena's generator, with nothing written: the caller asks the read's level and submits it again.
-- A read admission refuses or settles at once is refused or settled here, by the transaction that decided it.
admitRead ∷ Service → Endpoint → Submission → STM (Either Generator (Either Refused Request))
admitRead svc ep sub =
  admissible svc >>= \case
    Left refused → pure (Right (Left refused))
    Right st0 → do
      let rid = stateNextRequest st0
          request = Request (serviceTag svc) (RequestId rid)
      decided <- decide (applyEvent svc) svc st0 (RequestId rid) sub
      case decided of
        Left (ShortNeedsSky generator) → pure (Left generator)
        Left (ShortRefused refused) → pure (Right (Left refused))
        -- An outcome known at admission (a stale precondition, a paused or closed arena) settles at once. A host callback that throws is
        -- a provider defect here as wherever the service settles for a host: recorded, never escaping into the submitting thread.
        Left (ShortFailed failure) → do
          modifySt svc (\st → st {stateNextRequest = rid + 1})
          endpointSettle ep (Failed failure) `catchSTMRestarting` \(thrown ∷ SomeException) →
            recordDefect svc (ProviderDefect (Text.pack ("settlement callback failed: " <> show thrown)))
          pure (Right (Right request))
        Right ins → do
          -- The model may have moved while deciding: insert into the fresh state.
          st <- readSt svc
          -- only the replacement of a fresh identity reserves a slot: a replay or a conflict is a request with a fixed outcome
          let claim = case (sub, insCmd ins, insArena ins >>= \aid → Map.lookup aid (stateArenas st)) of
                (SubReplace _ op _, CReplace held, Just _) → Just (Claim op held)
                _ → Nothing
              req = Req (stateNextSeq st) (insCmd ins) ep (identOf (insLease ins)) (insClient ins) (identOf (fmap (\(ArenaId a) → a) (insArena ins))) Waiting (insModel ins) (insDemand ins) (fmap (\(Claim op _) → op) claim)
              names = case insClaim ins of
                Nothing → stateNames st
                Just name → Map.insert name (ClaimPending (RequestId rid)) (stateNames st)
              -- the slot is reserved in the transaction that admits the request: a fresh identity found a free slot in this
              -- same transaction, and nothing between wrote the table
              arenas = case (claim, insArena ins) of
                (Just held, Just aid) → Map.adjust (\a → a {arenaReceipts = fromMaybe (arenaReceipts a) (reserveSlot (RequestId rid) held (arenaReceipts a))}) aid (stateArenas st)
                _ → stateArenas st
          writeTVar (serviceState svc) st {stateNextRequest = rid + 1, stateNextSeq = stateNextSeq st + 1, stateRequests = Map.insert (RequestId rid) req (stateRequests st), stateNames = names, stateArenas = arenas, stateDispatchIdle = False}
          pure (Right (Right request))

-- | What 'admit' decides of a submission. An edit's model event is applied by @editStep@: 'applyEvent', or for
-- 'replacementRefusalSTM' a step that is not kept, so that the one decision serves both and writes nothing there.
decide ∷ (R.Event → STM (Either R.Refusal R.Report)) → Service → St → RequestId → Submission → STM (Either Short Insertion)
decide editStep svc st rid = \case
  SubOpen client name source exact store → pure $ do
    cid <- first' ShortRefused (clientOf svc client st)
    checkName name
    when (Map.member name (stateNames st)) (Left (ShortFailed NameInUse))
    when (arenaUse st >= configMaxArenas config) (Left (ShortRefused (RefusedBusy BusyArenas)))
    when (leaseUse >= configMaxLeases config) (Left (ShortRefused (RefusedBusy BusyLeases)))
    forM_ (capacityRefusal config st True) (Left . busyWhy)
    -- The arena's whole receipt table is charged up front: an arena whose table cannot be funded is never created. A table stays
    -- until its arena closes, so while any table holds a receipt or a reservation the open must also leave a replacement
    -- record's room beside every table, its own included: the receipt then stays replayable once the requests and borrows that
    -- hold the rest of the bank are gone. A reservation is made only with that room free (its replacement's record).
    let spare
          | any ((> 0) . slotsHeld . arenaReceipts) (Map.elems (stateArenas st)) = replacementRecordBytes
          | otherwise = resultRecordBytes
    when (retainedBankUse config st + spare + receiptTableBytes > configRetainedBytes config) (Left (ShortRefused (RefusedBusy BusyRetained)))
    Right (Insertion (COpen name source exact cid store) Nothing cid Nothing False [] (Just name))
  SubOpenInvalid client failure → pure $ do
    _ <- first' ShortRefused (clientOf svc client st)
    Left (ShortFailed failure)
  SubAttach client name → pure $ do
    cid <- first' ShortRefused (clientOf svc client st)
    checkName name
    when (leaseUse >= configMaxLeases config) (Left (ShortRefused (RefusedBusy BusyLeases)))
    forM_ (capacityRefusal config st True) (Left . busyWhy)
    Right (Insertion (CAttach name cid) Nothing cid Nothing False [] Nothing)
  -- AN ATTACH THROUGH A CREATOR LEASE validates its source here and again where the destination lease is issued: a lease of another
  -- service, or a live lease that is not an owner lease, is not authority (a refusal); a lease that is gone, ended or whose arena has
  -- closed is an expired grant, settled not_found at once (no request, claim or lease is held for it).
  SubAttachFrom client (ArenaLease tag lid) → pure $ do
    cid <- first' ShortRefused (clientOf svc client st)
    when (tag /= serviceTag svc) (Left (ShortRefused RefusedAuthority))
    case Map.lookup lid (stateLeases st) of
      Nothing → Left (ShortFailed NotFound)
      Just ls
        | not (leaseLive ls) || not (Map.member (leaseArena ls) (stateArenas st)) → Left (ShortFailed NotFound)
        | not (leaseOwner ls) → Left (ShortRefused RefusedAuthority)
        | otherwise → Right ()
    when (leaseUse >= configMaxLeases config) (Left (ShortRefused (RefusedBusy BusyLeases)))
    forM_ (capacityRefusal config st True) (Left . busyWhy)
    Right (Insertion (CAttachFrom lid cid) Nothing cid Nothing False [] Nothing)
  SubCell lease tile@(TileCoord _ _ z) asked → readCommand lease asked (CCell tile) (toInteger (axisValue z)) (toInteger (axisValue z) + 1) False
  SubColumn lease column range asked
    -- Before any region is enumerated: a range of any length is refused here, in
    -- constant time, however many levels it names.
    | zRangeLevels range > toInteger (Q.limitRangeLevels (configQueryLimits config)) →
        pure (Left (ShortRefused (RefusedInvalid "column range exceeds the level limit")))
    | otherwise → readCommand lease asked (\sky → CColumn column range sky (either (const RefuseExactCorners) (\(_, _, _, arena) → arenaExactCorners arena) (liveArena lease))) (zRangeLo range) (zRangeHi range) (Q.limitReturnedRuns (configQueryLimits config) <= 0)
  SubReadFailed lease failure → pure $ case liveArena lease of
    Left short → Left short
    Right _ → Left (ShortFailed failure)
  SubSurface lease column asked → surfaceCommand lease column asked
  SubKnowledge lease tile asked → knowledgeCommand lease tile asked
  SubGrow lease bytes → case liveArena lease of
    Left short → pure (Left short)
    Right (_, _, _, arena) → case proposeGrowth (arenaStore arena) bytes of
      GrowthInvalid why → pure (Left (ShortRefused (RefusedInvalid (Text.pack ("an allowance that can never be granted: " <> show why)))))
      GrowthNoOp → creatorCommand lease (CGrow (fromInteger bytes))
      GrowthNotIncreased → creatorCommand lease (CGrow (fromInteger bytes))
      GrowthProposed _ → creatorCommand lease (CGrow (fromInteger bytes))
  SubRetry lease → creatorCommand lease CRetry
  -- A REGIONAL SNAPSHOT is admitted or refused at once and never blocks: an invalid set is refused before
  -- anything is reserved; then the request's slot and record, and the reservation of everything its
  -- result can hold, in the retained bank; then the model's copied borrow of its regions (a hold that
  -- needs none of them resident). All of it is charged from here until the borrow's release.
  -- WHETHER SOME REGIONS WERE EDITED is admitted or refused at once like a regional snapshot, by the same bounds on its set, and
  -- creates nothing beyond its request: a command slot and a record that grows with the regions it names (the list it keeps, then
  -- its answer's entry for each), with no hold, no reservation and no demand of the model, because it loads no region and copies
  -- no content.
  SubEdited lease prepares regions → case liveArena lease of
    Left short → pure (Left short)
    Right (lid, ls, aid, _) → case regionsInvalid regions of
      Just why → pure (Left (ShortRefused (RefusedInvalid why)))
      Nothing → pure $ case recordRefusal config st (recordBytesOf (configQueryLimits config) command) of
        Just refusal → Left (busyWhy refusal)
        Nothing → Right (Insertion command (Just lid) (leaseClient ls) (Just aid) False [] Nothing)
        where
          -- counted once, here, where 'regionsInvalid' has already bounded the list by the hold's cap
          command = CEdited (editedUnits prepares (length regions)) regions
  SubRegions lease regions → case liveArena lease of
    Left short → pure (Left short)
    Right (lid, ls, aid, arena) → case if functionArena arena then copyInvalid <|> regionsInvalid regions else regionsInvalid regions of
      Just why → pure (Left (ShortRefused (RefusedInvalid why)))
      Nothing → case allocate (stateNextHold st) of
        Left refused → pure (Left (ShortRefused refused))
        Right hid → case recordRefusal config st readRecordBytes of
          Just refusal → pure (Left (busyWhy refusal))
          Nothing
            | retainedBankUse config st + readRecordBytes + reservation > configRetainedBytes config →
                pure (Left (ShortRefused (RefusedBusy BusyRetained)))
            | otherwise →
                applyEvent svc (R.AcquireHold (HoldId hid) aid R.Copied regions) >>= \case
                  Left refusal → pure (Left (busyWhy refusal))
                  Right _ → do
                    modifySt svc $ \cur →
                      cur
                        { stateNextHold = hid + 1
                        , stateBorrowers = stateBorrowers cur + 1
                        , stateRegional = Map.insert (HoldId hid) (RegionalRec aid (length regions) reservation Nothing (OwnedByRequest rid)) (stateRegional cur)
                        , stateWork = (stateWork cur) {rwRegional = Map.insert (HoldId hid) (fromIntegral (length regions), reservation) (rwRegional (stateWork cur))}
                        }
                    pure (Right (Insertion (CRegions regions (HoldId hid)) (Just lid) (leaseClient ls) (Just aid) False [] Nothing))
      where
        reservation = (if functionArena arena then generatedReservation (arenaExactCorners arena) else regionReservation) (length regions)
  SubRemove lease tile precondition → editCommand lease tile precondition (CRemove tile precondition)
  -- A REPLACEMENT: the arena's table decides first (a retained receipt for this very request answers at once, whatever the content
  -- is now and with the table full; the identity held for another request conflicts; one still in flight is refused), then the
  -- request itself (a malformed entry or an undeclared final material is invalid), then the table's room. Only then is it admitted as
  -- an edit, under the precondition of the request's incarnation and revision.
  -- TWO CLASSES OF OUTCOME. What the arena decides at admission from its own state, with no host involved (a closed arena, a stale
  -- precondition, a paused arena), settles at admission as it does for every edit, with the provider-defect guard: it takes no command
  -- capacity and no eligibility wait, so it is never a busy refusal and never delayed. What answers the host's own operation (the replay of
  -- a committed receipt, an identity conflict) is an ordinary request with a fixed outcome, settled in the owner's arbitration.
  SubReplace lease op asked → case liveArena lease of
    Left short → pure (Left short)
    -- THE HELD IDENTITY IS CHECKED FIRST, before anything that inspects the request's cells: a held identity answers by its own rules
    -- whatever this request could do, and a request that cannot be packed (a material the arena does not hold, exact corner
    -- contents it does not accept) is a different request than any held one, so it conflicts rather than being refused as invalid. OVER A FUNCTION ARENA
    -- the same, the final materials checked against those the generator declares, and its demand asking for the chunk of each cell
    -- between the stated levels ('replacementAsks'): the model refuses an ask its limits cannot hold as invalid, creating nothing.
    Right (lid, ls, aid, arena) →
      let entries = [CellReplacement (entryTile e) (entryObserved e) (entryFinal e) | e ← requestEntries asked]
          resolved = case arenaGround arena of
            RecipeSource source → resolveReplacements source entries
            FunctionSource (GenSource source _ _) → resolveReplacementsOver (generatedMaterials source) entries
          invalid = Left (ShortRefused (RefusedInvalid "a replacement names a solid with no corner, a material the arena does not hold, or exact corner contents the arena does not accept"))
          full = Left (ShortRefused (RefusedBusy BusyReceipts))
          packed = packRequest (arenaExactCorners arena) (arenaPalette arena) asked
          shapeChanges = length [() | e ← requestEntries asked, cellShapeKey (entryObserved e) /= cellShapeKey (entryFinal e)]
          obligationLimit = D.limitPendingObligations (configDiscovery config)
       in case standingOf op packed (arenaReceipts arena) of
            -- a free identity whose request cannot be packed names a cell the arena cannot hold, observed or final: invalid input,
            -- before any room or comparison
            Nothing → pure invalid
            Just held → case held of
              -- A REPLAY OR A CONFLICT IS AN ORDINARY REQUEST whose outcome the table fixed at admission: it takes a command slot and a
              -- record as any request does, and settles through the owner's arbitration, with its host's eligibility, delivery and
              -- defect handling
              Replay receipt → fixed lid ls aid (CReplayed op (receiptIncarnation receipt) (receiptRevision receipt) (receiptChanged receipt))
              Conflict → fixed lid ls aid CConflicted
              InFlight → pure full
              fresh → case (resolved, packed) of
                -- an arena that takes two cells takes no third, whatever is free: said before its ground judges the cells
                _ | length entries > receiptSlotEntries, not (takesThree arena) → pure (Left (ShortRefused (RefusedInvalid "a replacement of three cells needs an arena over a function that was opened to accept exact corner contents")))
                (Just _, Just request)
                  -- each cell whose shape changes needs a pending obligation: more of them than the limit holds can never fit
                  | shapeChanges > obligationLimit → pure (Left (busyWhy (R.Invalid (R.EditTooLarge shapeChanges (fromIntegral obligationLimit)))))
                  -- A FRESH REQUEST OF THREE CELLS meets every refusal no state can lift before any that will pass, a full table's
                  -- included; one or two cells meet them in the order they always did
                  | Just refusal ← wideRefusal aid arena request → pure (Left refusal)
                  | otherwise → case fresh of
                      Full → pure full
                      _ →
                        let asks = replacementAsks arena (packedTiles request)
                         in admitEdit lease (Just (replacePrecondition request)) (CReplace request) (\here revision → R.SubmitReplacement rid here revision asks)
                _ → pure invalid
  -- A NARROWING is refused before admission when the pair is no narrowing (air, a corner solid of
  -- mask 0, a target that equals or adds to the observed corners): no request, credit or reservation. A well-formed pair is
  -- admitted like a removal, and whether the cell is still the observed one is decided where the content is read. EXACT CORNER CONTENTS
  -- are refused whole by the check a replacement's cells meet ('cellTaken'), where the arena was not opened to accept them. The request
  -- keeps the observed cell by the arena's palette: one of a material the arena does not hold matches no cell, and settles stale.
  SubNarrow lease tile expected target precondition → case liveArena lease of
    Left short → pure (Left short)
    Right (_, _, _, arena)
      | not (cellTaken (arenaExactCorners arena) expected) → pure (Left (ShortRefused (RefusedInvalid "a narrowing observes exact corner contents the arena does not accept")))
      | Nothing ← narrowedCell expected target → pure (Left (ShortRefused (RefusedInvalid "a narrowing must clear corners of an observed solid")))
      | otherwise →
          let !observed = observedCell (arenaExactCorners arena) (arenaPalette arena) expected
           in editCommand lease tile precondition (CNarrow tile observed target precondition)
  where
    config = serviceConfig svc
    -- WHY A REPLACEMENT OF THREE CELLS CAN NEVER BE ADMITTED TO AN ARENA THAT TAKES THREE, whatever is free: what the model finds invalid from
    -- every state (a cell outside the extent, more cells than its ceilings hold with their chunks or without), asked of the model's own step,
    -- which is not kept; and a retained bank that could not hold its record and receipt with nothing else in it.
    wideRefusal aid arena request
      | not (packedWide request) = Nothing
      | Left (R.Invalid why) ← modelAnswer = Just (busyWhy (R.Invalid why))
      | not (fundsThree config) = Just (busyWhy (R.Invalid (R.EditTooLarge (length (packedTiles request)) (fromIntegral receiptSlotEntries))))
      | otherwise = Nothing
      where
        modelAnswer = snd (R.step (stateModel st) (R.SubmitReplacement rid aid (arenaRevision arena) (replacementAsks arena (packedTiles request))))
    -- WHETHER THE CONFIGURATION CAN NEVER SERVE A COPY OF A FUNCTION ARENA, decided from it alone: a part of a copy asks for up to
    -- 'readAnalysedChunkLimit' chunks in one query, and one reader pin of the arena is left that no copy's build holds ('pinToSpare')
    copyInvalid
      | R.limitQueryRegions (configLimits config) < fromIntegral readAnalysedChunkLimit = Just "the configured query limit holds fewer regions than a part of a function arena's copy asks for"
      | min (toInteger maxReaders) (A.ebsReadersPerArena (configEditBank config)) < 2 = Just "a copy of a function arena needs two reader pins an arena, and the edit bank is configured for fewer"
      | otherwise = Nothing
    -- Whether a region set can never be a snapshot: decided before any region is enumerated beyond the
    -- hold's cap, from the request and the configuration alone.
    regionsInvalid regions
      | null regions = Just "a request for whole regions names no region"
      | length (take (fromIntegral cap + 1) regions) > fromIntegral cap = Just "a request for whole regions names more regions than a hold may"
      | Set.size (Set.fromList regions) /= length regions = Just "a request for whole regions names a region twice"
      | not (all wholeRegion regions) = Just "a request for whole regions names a region outside the supported coordinates"
      -- a copy covers whole regions, and a request naming a cell outside the configured extent is invalid
      -- from every state ('R.limitExtent'): under an extent smaller than a region, every region set is
      | R.limitExtent (R.modelLimits (stateModel st)) /= (16, 16, 32) = Just "a request for whole regions names regions beyond the configured extent"
      | otherwise = Nothing
      where
        cap = R.limitHoldRegions (R.modelLimits (stateModel st))
        wholeRegion region = case (mkLocalCoord 0 0 0, mkLocalCoord 15 15 31) of
          (Right low, Right high) → either (const False) (const True) (composeTile region low) && either (const False) (const True) (composeTile region high)
          _ → False
    -- A settled result that has not been taken occupies a command slot until it is
    -- (a removal's result no longer has a model record, so it is counted here):
    -- admission is busy once accepted commands and untaken results fill the slots.
    leaseUse = leasesInUse st
    first' f = either (Left . f) Right
    -- A name is held in the name map, so it is bounded: nonempty, 256 characters.
    checkName name
      | Text.null name = Left (ShortRefused (RefusedInvalid "an arena name is empty"))
      | Text.compareLength name 256 == GT = Left (ShortRefused (RefusedInvalid "an arena name is longer than 256 characters"))
      | otherwise = Right ()
    liveArena lease = do
      (lid, ls) <- first' ShortRefused (leaseOf svc lease st)
      if not (leaseLive ls)
        then Left (ShortFailed ArenaClosed)
        else case Map.lookup (leaseArena ls) (stateArenas st) of
          Nothing → Left (ShortFailed ArenaClosed)
          Just arena → Right (lid, ls, leaseArena ls, arena)
    stale = preconditionStale
    -- each pending removal can advance the content, knowledge and store revisions by one: a removal
    -- that could need the last value of any of them is refused before any work
    revisionExhausted aid arena =
      let auth = arenaAuthority arena
          near (Revision n) = toInteger n + toInteger (pendingEdits aid st) + 1 >= toInteger (maxBound ∷ Word64)
       in near (D.authContent auth) || near (D.authKnowledge auth) || near (D.authStore auth)
    fixed lid ls aid cmd = do
      let refusal = recordRefusal config st (recordBytesOf (configQueryLimits config) cmd)
      pure $ case refusal of
        Just why → Left (busyWhy why)
        Nothing → Right (Insertion cmd (Just lid) (leaseClient ls) (Just aid) False [] Nothing)
    -- A WHOLE-CELL REMOVAL OR A NARROWING: any live lease of the arena, creator or attached, may submit one. A stale precondition
    -- settles at once; a paused arena takes no new history: the edit settles at once with the fault its pause recorded
    -- (requirement 8), never left hanging and never repeated after recovery. Over a function arena it asks for its cell's chunk
    -- where the cell lies between the stated levels ('editAsksChunk'); the model refuses an ask its limits cannot hold as invalid.
    editCommand lease tile precondition cmd =
      let asks = either (const False) (\(_, _, _, arena) → editAsksChunk arena tile) (liveArena lease)
       in admitEdit lease precondition cmd (\aid revision → R.SubmitRemoval rid aid revision tile asks)
    -- every edit's admission: the model event that names its demand and reserves it. Its record keeps no demand ('reqDemand')
    admitEdit lease precondition cmd event = case liveArena lease of
      Left short → pure (Left short)
      Right (lid, ls, aid, arena)
        | stale aid arena precondition → pure (Left (ShortFailed StaleView))
        | Just fault ← pausedFault arena → pure (Left (ShortFailed (StorageFailed fault)))
        | not (neverAdvances cmd), revisionExhausted aid arena → pure (Left (ShortRefused RefusedExhausted))
        -- the record first, then what a request of three entries is charged beside its table
        | Just refusal ← recordRefusal config st record → pure (Left (busyWhy refusal))
        | retainedBankUse config st + record + extension > configRetainedBytes config → pure (Left (ShortRefused (RefusedBusy BusyRetained)))
        | otherwise →
            editStep (event aid (arenaRevision arena)) <&> \case
              Left refusal → Left (busyWhy refusal)
              Right _ → Right (Insertion cmd (Just lid) (leaseClient ls) (Just aid) True [] Nothing)
      where
        record = recordBytesOf (configQueryLimits config) cmd
        extension = case cmd of
          CReplace request | packedWide request → receiptExtensionBytes
          _ → 0
    -- A READ'S SKY LEVEL. Over a function arena, a read of the levels @[lo, hi)@ whose answer can depend on its column's sky level
    -- ('readsSky') is never a request without that level. Submitted with none asked, it is decided as a read that needs none, with
    -- the model's step not kept: a refusal or an outcome settled at once applies here, in the transaction that decided it; a read
    -- admission would take is 'ShortNeedsSky', and nothing of it is written (its caller asks the level and submits it again, to be
    -- decided anew). Of these, one that returns no run (@noRuns@) and starts below the lowest level (so reaches into the stated
    -- levels) settles 'TooManyRuns' as the kernel answers it, its first run being below the lowest, and loads nothing. Any other
    -- read needs no level.
    readCommand lease asked command lo hi noRuns = case liveArena lease of
      Left short → pure (Left short)
      Right (_, _, _, arena) → case (asked, arenaGenerator arena) of
        (SkyAsked level, _) → dataCommand lease (command (SkyAt level))
        (SkyNotAsked, Just generator@(GenSource source _ _))
          | readsSky source lo hi →
              dataCommandWith preview lease (command SkyNotNeeded) <&> \case
                Right _
                  | noRuns && lo < toInteger (generatedLowest source) → Left (ShortFailed (TooLarge (Q.TooManyRuns 0)))
                  | otherwise → Left (ShortNeedsSky generator)
                decided → decided
        _ → dataCommand lease (command SkyNotNeeded)
    -- A KNOWLEDGE READ over a recipe is decided as ever. Over a function arena its demand follows from five sky levels
    -- ('knowledgeDemands'), which it needs where its cell, the one above it or the one below it lies between the stated levels. Submitted with none
    -- asked, it is decided as a cell read is, on its one cell with the model's step not kept: a refusal or an outcome settled at once
    -- applies here, and a read admission would take is 'ShortNeedsSky'. With its levels its whole demand is admitted or refused at once.
    knowledgeCommand lease tile@(TileCoord _ _ z) asked = case liveArena lease of
      Left short → pure (Left short)
      Right (_, _, _, arena) → case (asked, arenaGenerator arena) of
        (_, Nothing) → dataCommand lease (CKnowledge tile)
        (SkiesAsked skies, Just (GenSource source _ _)) → dataCommand lease (generatedKnowledge source tile skies)
        (SkiesNotAsked, Just generator@(GenSource source _ _))
          | readsSky source (toInteger (axisValue z) - 1) (toInteger (axisValue z) + 2) →
              dataCommandWith preview lease (generatedKnowledge source tile noSkies) <&> \case
                Right _ → Left (ShortNeedsSky generator)
                decided → decided
          | otherwise → dataCommand lease (generatedKnowledge source tile noSkies)
    preview event = readSt svc <&> \cur → snd (R.step (stateModel cur) event)
    -- A SURFACE READ over a recipe is decided as ever. Over a function arena it states its whole demand at admission: a column
    -- read's of the levels its answer can lie in ('surfaceLevels'), which needs its column's sky level where the stated levels
    -- differ. Before that level is asked come the refusals that need no function of the game: a column outside the extent and,
    -- where the read demands the level under the stated lowest ('surfaceUnder'), that level outside it or a cap the one tile there
    -- already exceeds; then the command slot, the record and the model's decision on that one tile, as for any read that needs no level. A read that
    -- passes them and needs the level is 'ShortNeedsSky', and nothing of it is written. With its level (or none needed) the demand is decided: over the range limit or the region cap,
    -- or meeting a cell outside the extent, it is invalid; an empty one is admitted with no demand submitted to the model, as a
    -- command that names no region is, and settles in its turn; any other is admitted as a column read of those levels is.
    surfaceCommand lease column asked = case liveArena lease of
      Left short → pure (Left short)
      Right (lid, ls, aid, arena) → case arenaGenerator arena of
        Nothing → dataCommand lease (CSurface column)
        Just generator@(GenSource source _ _)
          | Just why ← beforeSky source → pure (Left (ShortRefused (RefusedInvalid why)))
          | otherwise → case (asked, generatedLowest source < generatedHighest source) of
              -- the smallest demand it can have, the one tile under the stated lowest, is decided with the model's step not kept, as a
              -- read that needs no level is: whatever refuses that tile refuses every demand the level could give
              (SkyNotAsked, True)
                | Just level ← surfaceUnder source →
                    let under = fromInteger level
                     in dataCommandWith preview lease (CGeneratedSurface column under (under + 1) SkyNotNeeded) <&> \case
                          Right _ → Left (ShortNeedsSky generator)
                          decided → decided
                | otherwise → pure $ case recordRefusal config st readRecordBytes of
                    Just refusal → Left (busyWhy refusal)
                    Nothing → Left (ShortNeedsSky generator)
              _ →
                let sky = case asked of
                      SkyAsked level → SkyAt level
                      SkyNotAsked → SkyNotNeeded
                    (lo, hi) = surfaceLevels source sky
                    command = CGeneratedSurface column lo hi sky
                    decided
                      | lo >= hi = pure $ case recordRefusal config st (recordBytesOf (configQueryLimits config) command) of
                          Just refusal → Left (busyWhy refusal)
                          Nothing → Right (Insertion command (Just lid) (leaseClient ls) (Just aid) False [] Nothing)
                      | toInteger hi - toInteger lo > toInteger (Q.limitRangeLevels (configQueryLimits config)) =
                          pure (Left (ShortRefused (RefusedInvalid "a surface's levels exceed the level limit")))
                      | otherwise = dataCommand lease command
                 in decided
      where
        (extentX, extentY, extentZ) = R.limitExtent (configLimits config)
        Column cx cy = column
        localOf level = either (const Nothing) (Just . snd . decomposeTile) (tileCoord (toInteger (axisValue cx)) (toInteger (axisValue cy)) level)
        beforeSky ∷ GeneratedSource s → Maybe Text
        beforeSky source = case localOf 0 of
          Nothing → Just "a surface's column is outside the supported coordinates"
          Just local
            | fromIntegral (localX local) >= extentX || fromIntegral (localY local) >= extentY → Just "a surface's column is outside the configured extent"
            | Just level ← surfaceUnder source → case localOf level of
                Just under
                  | fromIntegral (localZ under) >= extentZ → Just "the level under a surface's stated lowest is outside the configured extent"
                  | Q.limitRangeLevels (configQueryLimits config) < 1 → Just "a surface's smallest demand exceeds the level limit"
                  | R.limitQueryRegions (configLimits config) < 1 → Just "a surface's smallest demand exceeds the region cap"
                  | otherwise → Nothing
                Nothing → Just "the level under a surface's stated lowest is outside the supported coordinates"
            | otherwise → Nothing
    -- Growth and retry are the creator's: an owner lease of a live arena. Their size
    -- rules are the store's own pure proposal, decided here before anything is admitted.
    creatorCommand lease cmd = case liveArena lease of
      Left short → pure (Left short)
      Right (lid, ls, aid, _)
        | not (leaseOwner ls) → pure (Left (ShortRefused RefusedAuthority))
        | otherwise →
            pure $ case capacityRefusal config st True of
              Just refusal → Left (busyWhy refusal)
              Nothing → Right (Insertion cmd (Just lid) (leaseClient ls) (Just aid) False [] Nothing)
    dataCommand = dataCommandWith (applyEvent svc)
    dataCommandWith step lease cmd = case liveArena lease of
      Left short → pure (Left short)
      Right (lid, ls, aid, arena) → case demandsOf (arenaGround arena) cmd of
        Left why → pure (Left (ShortFailed (SourceFailure (Text.pack why))))
        Right demands → do
          outcome <- case recordRefusal config st (recordBytesOf (configQueryLimits config) cmd) of
            Just refusal → pure (Left refusal)
            Nothing → step (R.SubmitQuery rid aid (arenaRevision arena) demands)
          either (const (pure ())) (noteJobSkies svc cmd) outcome
          pure $ case outcome of
            Left refusal → Left (busyWhy refusal)
            Right _ → Right (Insertion cmd (Just lid) (leaseClient ls) (Just aid) True demands Nothing)

-- ---------------------------------------------------------------------------
-- Settlement

-- | Remove a request from the table and give back what it holds: its name
-- claim, its model record with every credit that record owns, and what the owner
-- keeps for it between reads (a surface's window, a retry's write-probe result).
-- Every terminal path of a request that can hold those passes here.
releaseReq ∷ Service → RequestId → Req → STM ()
releaseReq svc rid req = do
  modifySt svc $ \st →
    st
      { stateRequests = Map.delete rid (stateRequests st)
      -- a receipt slot the request reserved and did not settle is released with it, whatever ended it (cancellation, a stale
      -- comparison, a lease release, a client end, a closure); a settled slot is the arena's, and stays
      , stateArenas = case (reqReceipt req, reqArena req) of
          (Just op, Just aid) → Map.adjust (\a → a {arenaReceipts = releaseSlot rid op (arenaReceipts a)}) aid (stateArenas st)
          (Nothing, Just aid) | isOvertaken (reqCmd req) → Map.adjust (\a → a {arenaReceipts = releaseHeld rid (arenaReceipts a)}) aid (stateArenas st)
          _ → stateArenas st
      , stateSurfaceWindow = Map.delete rid (stateSurfaceWindow st)
      , stateWriteProbed = Map.delete rid (stateWriteProbed st)
      , stateNames = case reqCmd req of
          COpen name _ _ _ _ | Just (ClaimPending claimed) <- Map.lookup name (stateNames st), claimed == rid → Map.delete name (stateNames st)
          _ → stateNames st
      }
  endReadHand svc rid
  withdrawRecord svc rid req
  case reqCmd req of
    CRegions _ hid → regionalRequestEnded svc rid hid
    CEdited {} → editedRequestEnded svc rid req
    CEditedRead {} → editedRequestEnded svc rid req
    CEditedSettled {} → editedRequestEnded svc rid req
    _ → pure ()
  markFreed svc

-- | A request whether regions were edited has left the table. While its build still holds the regions it names and the flags it
-- has found, or its delivery holds its answer, its record stays charged in the retained bank: until the build has drained and the
-- delivery has ended ('releaseOrphanedSTM'), so another request cannot spend bytes the owner has yet to drop.
editedRequestEnded ∷ Service → RequestId → Req → STM ()
editedRequestEnded svc rid req = do
  st <- readSt svc
  when (Map.member (GatherRequest rid) (stateGathers st) || Map.member rid (stateDelivering st)) $
    modifySt svc (\s → s {stateEditedHeld = Map.insert rid (recordBytesOf (configQueryLimits (serviceConfig svc)) (reqCmd req)) (stateEditedHeld s)})

-- | A regional snapshot's request has left the table. A borrow its request still owns (pending, or a
-- result nobody took) is the service's to release: now, or, while its build still holds what it read or
-- the owner is turning its copies into a snapshot, at the owner's safe point (the build drained, the
-- delivery ended). A borrow its holder took is the holder's, and nothing here releases it.
regionalRequestEnded ∷ Service → RequestId → HoldId → STM ()
regionalRequestEnded svc rid hid = do
  st <- readSt svc
  forM_ (Map.lookup hid (stateRegional st)) $ \rec → case regionalOwner rec of
    OwnedByRequest owner
      | owner == rid →
          if Map.member (GatherRequest rid) (stateGathers st) || Map.member rid (stateDelivering st)
            then modifySt svc (\s → s {stateRegional = Map.insert hid rec {regionalOwner = Orphaned rid} (stateRegional s)})
            else releaseRegionalSTM svc hid
    _ → pure ()

-- | Release a regional borrow: its model hold, its charge in the retained bank and its count among the
-- borrowers. The one place a regional borrow is released; whoever finds it owes its release calls it,
-- and a borrow already released is not found, so each is released exactly once.
releaseRegionalSTM ∷ Service → HoldId → STM ()
releaseRegionalSTM svc hid = do
  st <- readSt svc
  forM_ (Map.lookup hid (stateRegional st)) $ \_ → do
    applyEvent svc (R.ReleaseHold hid) >>= \case
      Right _ → pure ()
      Left refusal → recordDefect svc (AccountingDefect (Text.pack ("a regional borrow's hold was refused its release: " <> show refusal)))
    modifySt svc $ \s →
      s
        { stateRegional = Map.delete hid (stateRegional s)
        , stateBorrowers = stateBorrowers s - 1
        , stateWork = (stateWork s) {rwRegional = Map.delete hid (rwRegional (stateWork s))}
        }
    markFreed svc

-- | The holder's release of a regional borrow. Idempotent: a borrow already released, or another
-- service's, is left alone. A result its holder has not taken yet (a host that read the settlement
-- and releases it at once) is taken and released in the same transaction.
releaseRegionBorrowSTM ∷ Service → RegionBorrow → STM ()
releaseRegionBorrowSTM svc (RegionBorrow tag hid _)
  | tag /= serviceTag svc = pure ()
  | otherwise = do
      st <- readSt svc
      forM_ (Map.lookup hid (stateRegional st)) $ \rec → case regionalOwner rec of
        OwnedByHolder → releaseRegionalSTM svc hid
        OwnedByRequest rid
          | Just req ← Map.lookup rid (stateRequests st)
          , isDone req →
              releaseReq svc rid req
        _ → pure ()

-- | A request's build has drained, or its delivery ended: a borrow whose request ended while either ran
-- is released now.
releaseOrphanedSTM ∷ Service → RequestId → STM ()
releaseOrphanedSTM svc rid = do
  st <- readSt svc
  when (Map.member rid (stateEditedHeld st)) (modifySt svc (\s → s {stateEditedHeld = Map.delete rid (stateEditedHeld s)}) >> markFreed svc)
  forM_ [hid | (hid, rec) ← Map.toList (stateRegional st), regionalOwner rec == Orphaned rid] (releaseRegionalSTM svc)

-- | Every borrow whose request ended while its build ran, once the owner has forgotten its builds (its
-- terminal step).
releaseAllOrphansSTM ∷ Service → STM ()
releaseAllOrphansSTM svc = do
  st <- readSt svc
  modifySt svc (\s → s {stateEditedHeld = Map.empty})
  forM_ [hid | (hid, rec) ← Map.toList (stateRegional st), Orphaned _ ← [regionalOwner rec]] (releaseRegionalSTM svc)

-- | What a regional borrow is charged in the retained bank: its reservation while it is built, then
-- its snapshot's exact footprint.
regionalCharge ∷ RegionalRec → Word64
regionalCharge rec = fromMaybe (regionalReserved rec) (regionalFootprint rec)

-- | A request whose outcome was fixed at admission (a receipt's replay or conflict): it holds its command slot until it settles.
-- | A surface read over a function arena whose demand is empty ('CGeneratedSurface'): it asks the model for nothing, holds its command
-- slot from its admission to its settlement as a command that names no region does, and settles in its turn.
isDemandless ∷ Req → Bool
isDemandless = demandlessCmd . reqCmd

demandlessCmd ∷ Cmd → Bool
demandlessCmd = \case
  CGeneratedSurface _ lo hi _ → lo >= hi
  _ → False

isFixedReq ∷ Req → Bool
isFixedReq req = case reqCmd req of CReplayed {} → True; CConflicted → True; _ → False

-- | A request about whole regions that is labelled with the version it read and orders against nothing: a regional snapshot,
-- or whether some regions were edited. It holds its command slot from admission to settlement and
-- demands nothing of the model.
isRegionalReq ∷ Req → Bool
isRegionalReq req = case reqCmd req of CRegions {} → True; CEdited {} → True; CEditedRead {} → True; CEditedSettled {} → True; _ → False

-- | THE ONLY PLACE a request's model record, and every credit it owns, is given back
-- (R1). While the owner is running that request's preparation, which computes with
-- values captured under what it holds, the release waits: the request leaves the
-- table (its outcome is already decided) but stays a ghost holding everything (its
-- command slot and record charge, and its model record where it holds one), and
-- 'safePointSTM' gives it back once the preparation has ended. A request that holds
-- no model record withdraws none.
withdrawRecord ∷ Service → RequestId → Req → STM ()
withdrawRecord svc rid req = do
  st <- readSt svc
  case stateRunning st of
    Just (running, _) | running == rid → modifySt svc (\s → s {stateGhosts = Map.insert rid req (stateGhosts s)})
    _ → when (reqModel req) (void (applyEvent svc (R.Withdraw rid)))

-- | Retire an arena in the model, which gives back every credit its requests and
-- views hold. Deferred while a preparation of that arena is running (R1).
retireArenaRecord ∷ Service → ArenaId → STM ()
retireArenaRecord svc aid = do
  st <- readSt svc
  case stateRunning st of
    Just (_, Just running) | running == aid → modifySt svc (\s → s {stateDeferredRetire = Set.insert aid (stateDeferredRetire s)})
    _ → void (applyEvent svc (R.RetireArena aid))

-- | What a preparation holds, from the command it runs: the command record it reads
-- under and, for a removal, the resident growth, staging and retained-edit bytes its
-- buffers and its result can hold (a segment's worst case, 'maxSegmentPayloadBytes': a dense
-- segment of 32 cells, two bytes and a tag bit each; in an arena that accepts exact corner contents, theirs beside it). Recorded for inspection only.
preparationWorkOf ∷ ExactCorners → RequestId → Req → PreparationWork
preparationWorkOf exact rid req = case reqCmd req of
  CRemove {} → editWork 1
  CNarrow {} → editWork 1
  CReplace request → editWork (fromIntegral (length (packedTiles request)))
  _ → PreparationWork rid (reqArena req) False recordBytes 0 0 0
  where
    editWork cells = PreparationWork rid (reqArena req) True recordBytes (cells * growth) (cells * staging) (cells * R.removalRetainedBytes)
    (growth, staging) = case exact of
      RefuseExactCorners → (fromIntegral maxSegmentPayloadBytes - 2, R.removalStagingBytes)
      AcceptExactCorners → (R.exactEditResidentGrowthBytes, R.exactRemovalStagingBytes)
    recordBytes = R.commandRecordBytes (fromIntegral (demandedRegions req))

-- | Keep the record of accepted load jobs in step with the jobs the model holds, in the
-- transaction of every model event: a job the model has admitted is recorded with the
-- reservation and scratch it was granted at that moment, and with the least its coverage
-- can hold from the data layer's own sizes; a job the model no longer holds is dropped
-- unless the owner is running it (the owner ends that one with its report, so a model
-- that forgets a running job is seen); and a view's description the model no longer holds
-- is dropped. Read-only bookkeeping: nothing decides by it.
syncWork ∷ R.Model → RunningWork → RunningWork
syncWork model rw =
  rw
    { rwJobs = Map.union kept added
    , rwViews = Map.filterWithKey (\view _ → Set.member view liveViews) (rwViews rw)
    }
  where
    jobs = R.modelJobs model
    ids = Set.fromList (map R.jobId jobs)
    kept = Map.filterWithKey (\jid work → Set.member jid ids || jobWorkSlots work > 0) (rwJobs rw)
    added = Map.fromList [(R.jobId j, jobWorkOfModel j) | j ← jobs, not (Map.member (R.jobId j) (rwJobs rw))]
    liveViews = Set.fromList (map R.viewId (R.modelViews model))

-- | A job as granted: what the model reserved for it and its scratch at this moment (so a
-- later reduction is seen). The least the job holds is not claimed here: a job that waits
-- holds nothing the service owns, only a promise. The owner records that when it runs the
-- job ('startJobWork'), from the coverage it is given to load.
jobWorkOfModel ∷ R.JobInfo → JobWork
jobWorkOfModel j = JobWork (R.jobId j) (R.jobArena j) (R.jobRegion j) (R.jobActive j + R.jobDeferred j) (R.jobScratch j) 0 0 0

-- | The owner starts running a load job: it holds a load-job slot from now to its report,
-- and the least it can hold is worked out from the coverage it is given to load (the
-- decision's value, which is also the input of the work itself) and the data layer's own
-- sizes, not the model's cost functions: a column index entry is 'columnIndexBytes' (48), a
-- segment is 32 bytes of metadata and at least two of payload (a uniform one), and the
-- scratch is a 256-byte frame, four bytes for each cell it decodes (the whole segment each interval merges into, at most 32 cells, and at most the extent's levels in a column: a decoded 32-bit cell), and the replacement runs the job reads of its
-- columns (a column of l levels holds at most l runs, alternating tags: by "Hetoimasia.Terrain.Changes"'s
-- tagged-run figures, 24 bytes a run and an entry a column).
startJobWork ∷ Service → R.JobId → R.Coverage → STM ()
startJobWork svc jid cover =
  modifySt svc $ \st →
    st {stateWork = (stateWork st) {rwJobs = Map.adjust running jid (rwJobs (stateWork st))}}
  where
    running (JobWork a b c d e _ _ _) =
      JobWork a b c d e (R.coverageColumns cover * fromIntegral columnIndexBytes + R.coverageSegments cover * (32 + 2)) (256 + 4 * decoded + runs) 1
    -- the cells a load decodes: the whole segment each interval merges into (at most 32 cells), at most the
    -- extent's levels in each column
    decoded = min (R.coverageColumns cover * extentLevels (serviceConfig svc)) (32 * R.coverageSegments cover)
    -- every column the job touches, over the region's loadable extent (what the job reads)
    runs = R.coverageColumns cover * (replacementRunsMeetingLevels (extentLevels (serviceConfig svc)) * fromIntegral replacementRunBytes + fromIntegral changeColumnBytes)

-- | The job's report (completed, failed or acknowledged) ends its record, in the
-- transaction that reports it.
endJobWork ∷ Service → R.JobId → STM ()
endJobWork svc jid = modifySt svc (\st → st {stateWork = (stateWork st) {rwJobs = Map.delete jid (rwJobs (stateWork st))}})

-- | The owner starts running a request's preparation, if the request is still
-- there to prepare: from now until the safe point nothing it holds is released.
beginRunning ∷ Service → RequestId → STM Bool
beginRunning svc rid = do
  st <- readSt svc
  case Map.lookup rid (stateRequests st) of
    Nothing → pure False
    Just req → do
      modifySt svc (\s → s {stateRunning = Just (rid, reqArena req), stateWork = (stateWork s) {rwPreparation = Just (preparationWorkOf (maybe RefuseExactCorners arenaExactCorners (reqArena req >>= \aid → Map.lookup aid (stateArenas st))) rid req)}})
      pure True

-- | The owner's safe point: no preparation is running, so what was deferred is
-- released now, requests first, then arenas.
safePointSTM ∷ Service → STM ()
safePointSTM svc = do
  st <- readSt svc
  modifySt svc (\s → s {stateRunning = Nothing, stateGhosts = Map.empty, stateDeferredRetire = Set.empty, stateWork = (stateWork s) {rwPreparation = Nothing}})
  forM_ [rid | (rid, ghost) ← Map.toList (stateGhosts st), reqModel ghost] $ \rid → applyEvent svc (R.Withdraw rid)
  forM_ (Set.toList (stateDeferredRetire st)) (applyEvent svc . R.RetireArena)
  markFreed svc

-- | Deliver a request's terminal outcome and give back what it holds. A request
-- already settled (its accepted result is only waiting to be retired) is
-- retired without a second delivery.
terminate ∷ Service → RequestId → Settlement → STM ()
terminate = terminateWith True

-- | 'terminate', with a host settlement callback that fails either kept as a
-- defect (closure paths must reach every request) or let propagate, abandoning
-- the transaction (an explicit cancellation, whose caller owns the host). The
-- kept callback is guarded by 'catchSTMRestarting': it is the host's code, which
-- may allocate nothing, inside a transaction that has already read the
-- service's state, and a bare 'catchSTM' could rerun it without end.
--
-- THE PARENT SESSION'S CLOSURE COMES FIRST, for both kinds of ground. Once the session has closed and until the owner closes the
-- service (the next thing it does), an outcome the service decided for a request it has not settled (a failure of its work, an
-- answer) is not delivered: the request stays, holding what it holds, and the close settles it as it settles every request
-- ('ArenaClosed', or 'Cancelled' for one of no arena) and gives that back.
-- A commit waits for the same reason ('commitWaits'). The close's own outcomes, a cancellation, and the retirement of a request
-- already settled go ahead.
terminateWith ∷ Bool → Service → RequestId → Settlement → STM ()
terminateWith guarded svc rid outcome = do
  st <- readSt svc
  open <- sessionOpen (serviceAdmission svc)
  forM_ (Map.lookup rid (stateRequests st)) $ \req →
    unless (statePhase st == Running && not open && not (isDone req) && decided outcome) $ do
      releaseReq svc rid req
      unless (isDone req) $
        if guarded
          then
            endpointSettle (reqEndpoint req) outcome `catchSTMRestarting` \(failure ∷ SomeException) →
              recordDefect svc (ProviderDefect (Text.pack ("settlement callback failed: " <> show failure)))
          else endpointSettle (reqEndpoint req) outcome
  where
    decided = \case
      Failed ArenaClosed → False
      Cancelled → False
      _ → True

-- | Cancel an unsettled request. Cancellation and every other settlement are
-- decided by the one transaction that finds the request in the table.
cancelRequest ∷ Service → Request → STM CancelResult
cancelRequest svc (Request tag rid)
  | tag /= serviceTag svc = pure CancelForeign
  | otherwise = do
      st <- readSt svc
      case Map.lookup rid (stateRequests st) of
        Just req | not (isDone req) → terminateWith False svc rid Cancelled >> pure CancelWon
        _ → pure AlreadySettled

-- | Retire a settled request's accepted result: its credits return. A regional snapshot nobody took is
-- the service's, and is released with it.
retireRequest ∷ Service → Request → STM ()

retireRequest svc (Request tag rid)
  | tag /= serviceTag svc = pure ()
  | otherwise = do
      st <- readSt svc
      forM_ (Map.lookup rid (stateRequests st)) $ \req → when (isDone req) (releaseReq svc rid req)

-- | What a take handed over.
data TakeOutcome
  = -- | The request was settled and still the service's: its result is retired, and what it hands over (a
    -- regional snapshot's borrow) is the taker's from this transaction on.
    Taken
  | -- | Nothing was handed over: the request is not settled, or no longer the service's (taken already,
    -- retired, or released with its lease, its client, its arena or the service).
    TakeReleased
  deriving stock (Eq, Show)

-- | Retire a settled request's accepted result and take what it hands over, checking in this one
-- transaction that the request still owns it: a regional snapshot's borrow moves from the service to the
-- holder only while the request owns it, and from then on only the holder releases it (no retirement,
-- client end or closure can release it behind the holder). A borrow already released is never handed
-- over ('TakeReleased'). For any other settled result it is 'retireRequest' and answers 'Taken'.
takeRequest ∷ Service → Request → STM TakeOutcome
takeRequest svc (Request tag rid)
  | tag /= serviceTag svc = pure TakeReleased
  | otherwise = do
      st <- readSt svc
      case Map.lookup rid (stateRequests st) of
        Just req | isDone req → do
          outcome <- case reqCmd req of
            CRegions _ hid → case Map.lookup hid (stateRegional st) of
              Just r | regionalOwner r == OwnedByRequest rid → do
                modifySt svc (\s → s {stateRegional = Map.insert hid r {regionalOwner = OwnedByHolder} (stateRegional s)})
                pure Taken
              _ → pure TakeReleased
            _ → pure Taken
          releaseReq svc rid req
          pure outcome
        _ → pure TakeReleased

-- | Acknowledge an operation's receipt through a lease: the slot of a settled receipt in the table of the arena incarnation the lease
-- names is freed, in this one transaction. Any live lease of that arena, creator or attached, may acknowledge any identity of its
-- table: the identity is not tied to the lease, request or client that reserved it. A lease of another service or one released is no
-- authority ('RefusedAuthority', nothing freed); one whose arena closed finds 'ArenaGone'. An identity the table does not hold, and one
-- whose reservation has not settled, free nothing.
acknowledgeReceiptSTM ∷ Service → ArenaLease → OperationId → STM (Either Refused Acknowledgment)
acknowledgeReceiptSTM svc lease op =
  admitting svc >>= \case
    Left refused → pure (Left refused)
    Right st → case leaseOf svc lease st of
      Left refused → pure (Left refused)
      Right (_, ls) → case Map.lookup (leaseArena ls) (stateArenas st) of
        Just arena | leaseLive ls → do
          let (outcome, table) = acknowledgeSlot op (arenaReceipts arena)
          when (outcome == Acknowledged) $
            modifySt svc (\cur → cur {stateArenas = Map.adjust (\a → a {arenaReceipts = table}) (leaseArena ls) (stateArenas cur)})
          pure (Right outcome)
        _ → pure (Right ArenaGone)

-- | Whether the service still holds a regional borrow charged to this request: pending, staged or untaken, or its request ended while
-- its build or its delivery was running, so that the borrow waits for the owner's safe point ('regionalRequestEnded'). A borrow its holder
-- took is the holder's, and a borrow already released is not found. A request of another service, or one with no borrow, holds none.
requestBorrowHeld ∷ Service → Request → STM Bool
requestBorrowHeld svc (Request tag rid)
  | tag /= serviceTag svc = pure False
  | otherwise = any charged . Map.elems . stateRegional <$> readSt svc
  where
    charged rec = case regionalOwner rec of
      OwnedByRequest owner → owner == rid
      Orphaned owner → owner == rid
      OwnedByHolder → False

-- ---------------------------------------------------------------------------
-- Closure

-- | End an arena incarnation: settle every request of it, revoke its leases,
-- free its name and hand it to the model to retire. Its resident detail stays
-- charged, and stays in the retiring set, until the model reports it released.
--
-- Its store and backing move to the closing set in the same transaction: from now on
-- nothing can publish into this incarnation (the decision finds no live arena), and the
-- owner drains what of it is in flight (its transaction, its gathers) and then closes its
-- file ('Closing''). The retiring copy keeps the resident detail only: its store field is
-- never read again.
closeArena ∷ Service → ArenaId → STM ()
closeArena svc aid = do
  st <- readSt svc
  forM_ (Map.lookup aid (stateArenas st)) $ \arena → do
    forM_ [rid | (rid, req) <- Map.toList (stateRequests st), reqArena req == Just aid] $ \rid →
      terminate svc rid (Failed ArenaClosed)
    modifySt svc $ \cur →
      cur
        { stateArenas = Map.delete aid (stateArenas cur)
        , stateClosing = Map.insert aid (Closing' (arenaStore arena) (arenaBacking arena)) (stateClosing cur)
        -- the table ends with its arena's closure, whatever keeps the retiring record: its charge is returned at once, so nothing of it
        -- may stay reachable
        , stateRetiring = Map.insert aid arena {arenaReceipts = emptyReceiptTable} (stateRetiring cur)
        , stateNames = case Map.lookup (arenaName arena) (stateNames cur) of
            Just (ClaimLive claimed) | claimed == aid → Map.delete (arenaName arena) (stateNames cur)
            _ → stateNames cur
        , stateLeases = foldr (Map.adjust (\l → l {leaseLive = False})) (stateLeases cur) (Set.toList (arenaLeases arena))
          -- a tracked demand over the arena ends with its close, whenever the model retires the arena
        , stateViews = Map.map (\r → if fmap trackedArena (viewTracked r) == Just aid then r {viewTracked = Nothing} else r) (stateViews cur)
        }
    endChainOf svc aid
    retireArenaRecord svc aid

-- | Release a lease. Idempotent. It cancels the requests made through it, and
-- releasing the creator's final owner lease closes the arena.
releaseLeaseSTM ∷ Service → Word64 → STM ()
releaseLeaseSTM svc lid = do
  st <- readSt svc
  forM_ (Map.lookup lid (stateLeases st)) $ \ls → do
    forM_ [rid | (rid, req) <- Map.toList (stateRequests st), reqLease req == Just lid] $ \rid →
      terminate svc rid Cancelled
    modifySt svc $ \cur →
      cur
        { stateLeases = Map.delete lid (stateLeases cur)
        , stateClients = Map.adjust (\c → c {clientLeases = Set.delete lid (clientLeases c)}) (leaseClient ls) (stateClients cur)
        , stateArenas = Map.adjust (\a → a {arenaLeases = Set.delete lid (arenaLeases a)}) (leaseArena ls) (stateArenas cur)
        }
    after <- readSt svc
    when (leaseOwner ls && leaseLive ls) $
      forM_ (Map.lookup (leaseArena ls) (stateArenas after)) $ \arena →
        unless (any (\other → maybe False leaseOwner (Map.lookup other (stateLeases after))) (Set.toList (arenaLeases arena))) $
          closeArena svc (leaseArena ls)

-- | End a client: its pending acquisitions are cancelled, its leases and views
-- released.
endClientSTM ∷ Service → Word64 → STM ()
endClientSTM svc cid = do
  st <- readSt svc
  forM_ (Map.lookup cid (stateClients st)) $ \client → do
    forM_ [rid | (rid, req) <- Map.toList (stateRequests st), reqClient req == cid, reqLease req == Nothing] $ \rid →
      terminate svc rid Cancelled
    forM_ (Set.toList (clientLeases client)) (releaseLeaseSTM svc)
    forM_ (Set.toList (clientViews client)) (closeViewByIdSTM svc)
    modifySt svc (\cur → cur {stateClients = Map.delete cid (stateClients cur)})

-- | Close admission, settle every request exactly once, end every arena and
-- every view demand. Idempotent.
closeServiceSTM ∷ Service → STM ()
closeServiceSTM svc = do
  modifySt svc (\st → st {statePhase = Closing})
  st <- readSt svc
  forM_ (Map.toList (stateRequests st)) $ \(rid, req) →
    terminate svc rid (if isJust (reqArena req) then Failed ArenaClosed else Cancelled)
  after <- readSt svc
  forM_ (Map.keys (stateArenas after)) (closeArena svc)
  forM_ (Map.keys (stateViews after)) (closeViewByIdSTM svc)
  modifySt svc (\cur → cur {stateLeases = fmap (\l → l {leaseLive = False}) (stateLeases cur)})
  settleCallsSTM svc

-- ---------------------------------------------------------------------------
-- Views

-- | What a view demand did, for its producer.
data DemandReceipt = DemandReceipt
  { receiptAdmitted ∷ ![RegionCoord]
  , receiptPending ∷ ![RegionCoord]
  , receiptWithdrawn ∷ ![RegionCoord]
  , receiptExcluded ∷ ![RegionCoord]
  , receiptTruncated ∷ ![RegionCoord]
  }
  deriving stock (Eq, Show)

openViewSTM ∷ Service → Client → STM (Either Refused View)
openViewSTM svc client =
  admitting svc >>= \case
    Left refused → pure (Left refused)
    Right st → case clientOf svc client st of
      Left refused → pure (Left refused)
      Right cid
        | Map.size (stateViews st) >= configMaxViews (serviceConfig svc) → pure (Left (RefusedBusy BusyViews))
        | otherwise → case allocate (stateNextView st) of
            Left refused → pure (Left refused)
            Right vid → do
              writeTVar (serviceState svc) st
                { stateNextView = vid + 1
                , stateViews = Map.insert (ViewId vid) (ViewRec cid Nothing) (stateViews st)
                , stateClients = Map.adjust (\c → c {clientViews = Set.insert (ViewId vid) (clientViews c)}) cid (stateClients st)
                }
              pure (Right (View (serviceTag svc) (ViewId vid)))

setViewDemandSTM ∷ Service → View → ArenaLease → [RegionDemand] → STM (Either Refused DemandReceipt)
setViewDemandSTM svc view lease demands = fmap fst <$> setViewDemandWith False svc view lease demands

-- | 'setViewDemandSTM', and a fresh handle to the demand it stored when the model stores a description ('ViewDemand', #982).
setViewDemandTrackedSTM ∷ Service → View → ArenaLease → [RegionDemand] → STM (Either Refused (DemandReceipt, Maybe ViewDemand))
setViewDemandTrackedSTM = setViewDemandWith True

-- | THE ONE REPLACEMENT OF A VIEW'S DEMAND, for both setters. A refusal changes nothing: the current demand, its registration
-- and its recorded failures stay. A success replaces the view's registration in the same transaction as the model's
-- replacement: the old tracked demand, if any, is dropped with its failures, and a tracked replacement whose description the
-- model stored installs a fresh identity with none.
setViewDemandWith ∷ Bool → Service → View → ArenaLease → [RegionDemand] → STM (Either Refused (DemandReceipt, Maybe ViewDemand))
setViewDemandWith tracked svc (View tag vid) lease demands =
  admitting svc >>= \case
    Left refused → pure (Left refused)
    Right st
      | tag /= serviceTag svc → pure (Left RefusedAuthority)
      | otherwise → case (Map.lookup vid (stateViews st), leaseOf svc lease st) of
          (Just viewRec, Right (_, ls))
            | viewClient viewRec /= leaseClient ls → pure (Left RefusedAuthority)
            | not (leaseLive ls) → pure (Left RefusedAuthority)
            | tracked && storesDescription st ls, Left refused ← allocate (stateNextDemand st) →
                -- a fresh identity is needed only for a description the model would store: refused before anything is written
                pure (Left refused)
            | otherwise → do
                outcome <- applyEvent svc (cameraEvent st ls)
                modifySt svc (\cur → cur {stateDispatchIdle = False})
                case outcome of
                  Right report → do
                    let given = fromMaybe (DemandReceipt [] [] [] [] []) (receipt (R.reportDecision report))
                        described = Set.size (Set.fromList (receiptAdmitted given <> receiptPending given))
                    modifySt svc (\cur → cur {stateWork = (stateWork cur) {rwViews = (if described == 0 then Map.delete vid else Map.insert vid (fromIntegral described)) (rwViews (stateWork cur))}})
                    after <- readSt svc
                    -- the model stores a description exactly when it keeps the view after the replacement
                    let stored = any ((== vid) . R.viewId) (R.modelViews (stateModel after))
                        ident = stateNextDemand after
                        install = if tracked && stored then Just (TrackedDemand ident (leaseArena ls) Map.empty) else Nothing
                    writeTVar (serviceState svc) after
                      { stateViews = Map.adjust (\r → r {viewTracked = install}) vid (stateViews after)
                      , stateNextDemand = if isJust install then ident + 1 else ident
                      }
                    pure (Right (given, ViewDemand (serviceTag svc) vid ident <$ install))
                  Left refusal → pure (Left (either id (const RefusedAuthority) (shortRefused refusal)))
          _ → pure (Left RefusedAuthority)
  where
    -- A view never says which chunks: whatever the caller's demands say, over a recipe none is asked for, and over a function
    -- a region's chunk is asked for exactly when one of its levels lies between the stated lowest and highest. No function
    -- of the game is called here.
    cameraEvent st ls =
      let asks = case Map.lookup (leaseArena ls) (stateArenas st) >>= arenaGenerator of
            Just (GenSource source _ _) → \region → regionMeetsLevels source region
            Nothing → const False
       in R.SetCameraDemand vid (leaseArena ls) [d {R.demandChunk = asks (R.demandRegion d)} | d <- demands]
    -- whether the model, given the event now, accepts it and keeps the view's description: the model is a pure value, so this
    -- previews exactly the step 'applyEvent' then takes in this transaction
    storesDescription st ls = case R.step (stateModel st) (cameraEvent st ls) of
      (model, Right _) → any ((== vid) . R.viewId) (R.modelViews model)
      (_, Left _) → False
    receipt = \case
      R.CameraSet adm pending withdrawn _ _ excluded truncated →
        Just
          DemandReceipt
            { receiptAdmitted = concat [map snd (R.admissionJobs a) <> R.admissionShared a | a <- adm]
            , receiptPending = pending
            , receiptWithdrawn = withdrawn
            , receiptExcluded = excluded
            , receiptTruncated = truncated
            }
      _ → Nothing
    shortRefused refusal = case busyWhy refusal of
      ShortRefused refused → Left refused
      _ → Right ()

-- | Whether one of a region's levels lies between a function source's stated lowest and highest: only then does a load of it need
-- its chunk.
regionMeetsLevels ∷ GeneratedSource s → RegionCoord → Bool
regionMeetsLevels source (RegionCoord _ _ rz) =
  max base (generatedLowest source) < min (base + regionLevelsInteger) (generatedHighest source)
  where
    base = toInteger rz * regionLevelsInteger

clearViewDemandSTM ∷ Service → View → STM (Either Refused ())
clearViewDemandSTM svc (View tag vid)
  | tag /= serviceTag svc = pure (Left RefusedAuthority)
  | otherwise = do
      st <- readSt svc
      if Map.member vid (stateViews st)
        then do
          _ <- applyEvent svc (R.ClearCameraDemand vid)
          modifySt svc (\cur → cur {stateViews = Map.adjust (\r → r {viewTracked = Nothing}) vid (stateViews cur), stateWork = (stateWork cur) {rwViews = Map.delete vid (rwViews (stateWork cur))}})
          pure (Right ())
        else pure (Left RefusedAuthority)

-- | The current load failures of a tracked view demand, read in one transaction: the arena incarnation the demand is over and,
-- for each region of it whose load failed, the content revision the load had and its original 'Failure' (a generator's reason
-- and coordinates, a storage fault), the first cause of each region kept until the demand ends. Its regions are exactly the
-- view's failed regions. An empty map means no failure is recorded; it says nothing of readiness. Reading changes nothing:
-- it consumes no failure, calls nothing of the game and asks for no work, so a host may read it repeatedly, or wait on it with
-- its own checks. A later edit never relabels a recorded failure.
--
-- 'RefusedClosed' once the service is closed; 'RefusedAuthority' for another service's handle, or once the demand has ended:
-- a successful replacement through either setter, 'clearViewDemand', 'closeView', the client's end or the arena's close. A
-- value read earlier is a snapshot; it grants nothing over a later demand.
viewLoadFailuresSTM ∷ Service → ViewDemand → STM (Either Refused (ArenaId, Map.Map RegionCoord (Revision, Failure)))
viewLoadFailuresSTM svc (ViewDemand tag vid ident) = do
  st <- readSt svc
  pure $
    if statePhase st /= Running
      then Left RefusedClosed
      else case Map.lookup vid (stateViews st) >>= viewTracked of
        Just t | tag == serviceTag svc, trackedIdentity t == ident → Right (trackedArena t, trackedFailures t)
        _ → Left RefusedAuthority

-- | Record a failed load for the views a model report failed, in the transaction that applies the report: each view's tracked
-- demand over that arena gains the region with the revision and failure, unless it already has a cause for it. A view the report
-- does not name, or one with no tracked demand, gains nothing.
recordViewFailures ∷ Service → ArenaId → RegionCoord → Revision → Failure → [ViewId] → STM ()
recordViewFailures svc aid region revision why vids =
  modifySt svc $ \st → st {stateViews = foldr (Map.adjust record) (stateViews st) vids}
  where
    record r = case viewTracked r of
      Just t
        | trackedArena t == aid → r {viewTracked = Just t {trackedFailures = Map.insertWith (\_ first' → first') region (revision, why) (trackedFailures t)}}
      _ → r

closeViewSTM ∷ Service → View → STM ()
closeViewSTM svc (View tag vid) = when (tag == serviceTag svc) (closeViewByIdSTM svc vid)

closeViewByIdSTM ∷ Service → ViewId → STM ()
closeViewByIdSTM svc vid = do
  st <- readSt svc
  forM_ (Map.lookup vid (stateViews st)) $ \viewRec → do
    modifySt svc $ \cur →
      cur
        { stateViews = Map.delete vid (stateViews cur)
        , stateClients = Map.adjust (\c → c {clientViews = Set.delete vid (clientViews c)}) (viewClient viewRec) (stateClients cur)
        , stateWork = (stateWork cur) {rwViews = Map.delete vid (rwViews (stateWork cur))}
        }
    () <$ applyEvent svc (R.ClearCameraDemand vid)

-- ---------------------------------------------------------------------------
-- Holds

-- | Take a borrow of resident regions and the snapshot it protects.
acquireSnapshotSTM ∷ Service → ArenaLease → [RegionCoord] → STM (Either Refused (HoldId, Snapshot))
acquireSnapshotSTM svc lease regions =
  admitting svc >>= \case
    Left refused → pure (Left refused)
    Right st → case leaseOf svc lease st of
      Left refused → pure (Left refused)
      Right (_, ls)
        | not (leaseLive ls) → pure (Left RefusedAuthority)
        | length (take (fromIntegral (R.limitHoldRegions (R.modelLimits (stateModel st))) + 1) regions) > fromIntegral (R.limitHoldRegions (R.modelLimits (stateModel st))) →
            -- Refused before any region is enumerated or restricted.
            pure (Left (RefusedInvalid "a borrow names more regions than a hold may"))
        | otherwise → case (Map.lookup (leaseArena ls) (stateArenas st), allocate (stateNextHold st)) of
            (Nothing, _) → pure (Left RefusedAuthority)
            (_, Left refused) → pure (Left refused)
            (Just arena, Right hid) → do
              let snapshot =
                    Snapshot
                      { snapArena = leaseArena ls
                      , snapRevision = arenaRevision arena
                      , snapGeneration = arenaGeneration arena
                      , snapRegions = regions
                      , snapPalette = arenaPalette arena
                      , snapResident = restrictResident regions (arenaResident arena)
                      }
                  stats = residentStats (snapResident snapshot)
                  backing = fromIntegral (statPayloadBytes stats + statMetadataBytes stats) ∷ Word64
                  outstanding = retainedBankUse (serviceConfig svc) st
              -- Backing is charged conservatively per snapshot (a version two
              -- snapshots share is counted for each) and refused, before the model
              -- is touched, when the snapshot bank cannot hold it.
              if backing > configRetainedBytes (serviceConfig svc) - min (configRetainedBytes (serviceConfig svc)) outstanding
                then pure (Left (RefusedBusy BusyRetained))
                else do
                  outcome <- applyEvent svc (R.AcquireHold (HoldId hid) (leaseArena ls) R.Borrow regions)
                  case outcome of
                    Left refusal → pure (Left (either id (const RefusedAuthority) (case busyWhy refusal of ShortRefused r → Left r; _ → Right ())))
                    Right _ → do
                      modifySt svc $ \cur →
                        cur
                          { stateNextHold = hid + 1
                          , stateBorrowers = stateBorrowers cur + 1
                          , stateSnapshots = Map.insert (HoldId hid) backing (stateSnapshots cur)
                          , -- what the snapshot handed out covers, for inspection
                            stateWork = (stateWork cur) {rwHolds = Map.insert (HoldId hid) (fromIntegral (Set.size (Set.fromList (snapRegions snapshot))), snapshotBacking snapshot) (rwHolds (stateWork cur))}
                          }
                      pure (Right (HoldId hid, snapshot))

-- | The accounted bytes a snapshot backs, measured on the snapshot value that was handed out:
-- the payload and segment metadata and column index entries of the resident detail it keeps
-- alive. Read from what the snapshot holds, never from the retained-bank ledger.
snapshotBacking ∷ Snapshot → Word64
snapshotBacking snapshot =
  let stats = residentStats (snapResident snapshot)
   in fromIntegral (statPayloadBytes stats) + fromIntegral (statMetadataBytes stats)

-- | Return a borrow. Idempotent.
releaseSnapshotSTM ∷ Service → HoldId → STM ()
releaseSnapshotSTM svc hid =
  applyEvent svc (R.ReleaseHold hid) >>= \case
    Right _ → modifySt svc (\st → st {stateBorrowers = stateBorrowers st - 1, stateSnapshots = Map.delete hid (stateSnapshots st), stateWork = (stateWork st) {rwHolds = Map.delete hid (rwHolds (stateWork st))}})
    Left _ → pure ()

-- ---------------------------------------------------------------------------
-- Invariants

-- | Every structural rule that ties the request table, leases, names, arenas
-- and holds to the accounting model. An empty list means the state is coherent.
-- | The records a cancelled edited read still owes the retained bank, from what holds them and not from what was charged: each
-- outstanding build of regions whose request has left the table owes the record of the regions it was asked about, and each
-- delivery of such a request, which carries the number of regions whose flags the owner holds, owes the record of that many; each a
-- unit more when its host prepares its settlement.
editedRecordsOwed ∷ St → Map.Map RequestId Word64
editedRecordsOwed = Map.map (\(regions, prepares) → editedRecordBytes (editedUnits prepares regions)) . editedOutstanding

-- | The cancelled edited reads whose build or delivery is still outstanding, each with the regions its record is charged for and
-- whether its host prepares its settlement: what 'editedRecordsOwed' charges, and what the census reports. Both counts are strict
-- figures kept with the read (its gather, its delivery), so reading them walks no build and no flags.
editedOutstanding ∷ St → Map.Map RequestId (Int, Bool)
editedOutstanding st =
  Map.union
    ( Map.fromList
        [ (rid, (gatherRegions task, gatherPrepares task))
        | (GatherRequest rid, task) ← Map.toList (stateGathers st)
        , RegionalRead b ← [gatherRun task]
        , buildProbing b
        , not (Map.member rid (stateRequests st))
        ]
    )
    ( Map.fromList
        [ (rid, (regions, prepares))
        | (rid, DeliversEdited regions prepares) ← Map.toList (stateDelivering st)
        , not (Map.member rid (stateRequests st))
        ]
    )

-- | Whether the records held for cancelled edited reads are exactly the ones their builds and deliveries owe.
editedHeldAgrees ∷ St → Map.Map RequestId Word64 → Bool
editedHeldAgrees st owed = stateEditedHeld st == owed

invariants ∷ Config → St → [String]
invariants config st =
  map ("model: " <>) (R.modelInvariants model)
    <> map (("charge: " <>) . show) (R.chargeCheck model)
    <> [ "request " <> show rid <> " claims a model record the model lacks"
       | (rid, req) <- Map.toList (stateRequests st) <> Map.toList (stateGhosts st)
       , reqModel req
       , rid `notElem` modelIds
       ]
    <> [ "model request " <> show rid <> " has no table entry holding it"
       | rid <- modelIds
       , maybe True (not . reqModel) (Map.lookup rid (stateRequests st) <|> Map.lookup rid (stateGhosts st))
       ]
    <> [ "the request " <> show rid <> " is being prepared but the model no longer holds its credits"
       | Just (rid, _) <- [stateRunning st]
       , maybe True reqModel (Map.lookup rid (stateRequests st) <|> Map.lookup rid (stateGhosts st))
       , rid `notElem` modelIds
       ]
    <> [ "a ghost or a deferred retirement exists while no preparation is running"
       | stateRunning st == Nothing
       , not (Map.null (stateGhosts st)) || not (Set.null (stateDeferredRetire st))
       ]
    <> [ "the records held for cancelled edited reads are " <> show (Map.toList (stateEditedHeld st)) <> ", those their outstanding builds and deliveries owe are " <> show (Map.toList owed)
       | let owed = editedRecordsOwed st
       , not (editedHeldAgrees st owed)
       ]
    <> [ "lease " <> show lid <> " is live but its arena is not"
       | (lid, ls) <- Map.toList (stateLeases st)
       , leaseLive ls
       , not (maybe False (Set.member lid . arenaLeases) (Map.lookup (leaseArena ls) (stateArenas st)))
       ]
    <> [ "name " <> Text.unpack name <> " claims a missing arena"
       | (name, ClaimLive aid) <- Map.toList (stateNames st)
       , not (Map.member aid (stateArenas st))
       ]
    <> [ "name " <> Text.unpack name <> " claims a missing open"
       | (name, ClaimPending rid) <- Map.toList (stateNames st)
       , maybe True (not . isOpenCmd) (Map.lookup rid (stateRequests st))
       ]
    <> [ "arena " <> show aid <> " is both live and retiring"
       | aid <- Map.keys (stateArenas st)
       , Map.member aid (stateRetiring st)
       ]
    <> [ "snapshot ledger " <> show (Map.keys (stateSnapshots st)) <> " disagrees with the model's borrows"
       | Set.fromList (Map.keys (stateSnapshots st)) /= Set.fromList [h | (h, _, R.Borrow, _) <- R.modelHolds model]
       ]
    <> [ "command slots " <> show (R.slotInUse model R.CommandSlot) <> " + " <> show (slotsHeldHere st) <> " beyond the limit"
       | fromIntegral (R.slotInUse model R.CommandSlot) + slotsHeldHere st > fromIntegral (R.limitSlot (R.modelLimits model) R.CommandSlot ∷ Word64)
       ]
    <> [ "retained bank holds " <> show (retainedBankUse config st) <> " beyond its limit " <> show snapshotBank
       | retainedBankUse config st > snapshotBank
       ]
    <> [ "limit " <> limitRowName row' <> ": admission counts " <> show (limitRowCounted row') <> " but the entities holding it number " <> show (limitRowHeld row')
       | row' <- limitRows config st
       , limitRowCounted row' /= limitRowHeld row'
       ]
    <> [ "limit " <> limitRowName row' <> " is exceeded: " <> show (limitRowCounted row') <> " > " <> show (limitRowMax row')
       | row' <- limitRows config st
       , limitRowCounted row' > limitRowMax row'
       ]
    <> [ "borrowers " <> show (stateBorrowers st) <> " but the model holds " <> show borrows
       | stateBorrowers st /= borrows
       ]
    <> [ "view " <> show vid <> "'s tracked demand over " <> show (trackedArena t) <> " records failed regions " <> show (Map.keys (trackedFailures t)) <> " but the model's view has " <> maybe "no demand" (\info → show (R.viewArena info) <> ", failed " <> show (R.viewFailed info)) (Map.lookup vid modelViews)
       | (vid, rec) <- Map.toList (stateViews st)
       , Just t <- [viewTracked rec]
       , not (Map.member (trackedArena t) (stateArenas st))
           || maybe True (\info → R.viewArena info /= trackedArena t || Map.keys (trackedFailures t) /= R.viewFailed info) (Map.lookup vid modelViews)
       ]
    <> [ "a tracked view demand's identity " <> show (trackedIdentity t) <> " is not below the next one " <> show (stateNextDemand st)
       | rec <- Map.elems (stateViews st)
       , Just t <- [viewTracked rec]
       , trackedIdentity t >= stateNextDemand st
       ]
    <> [ "regional ledger " <> show (Map.keys (stateRegional st)) <> " disagrees with the model's copied borrows"
       | Set.fromList (Map.keys (stateRegional st)) /= Set.fromList [h | (h, _, R.Copied, _) <- R.modelHolds model]
       ]
    <> [ "regional borrow " <> show hid <> " is charged its footprint " <> show fp <> " beyond its reservation " <> show (regionalReserved rec)
       | (hid, rec) <- Map.toList (stateRegional st)
       , Just fp <- [regionalFootprint rec]
       , fp > regionalReserved rec
       ]
    <> [ "regional borrow " <> show hid <> " names a request that does not hold it: " <> show (regionalOwner rec)
       | (hid, rec) <- Map.toList (stateRegional st)
       , case regionalOwner rec of
           OwnedByRequest rid → maybe True (\req → case reqCmd req of CRegions _ h → h /= hid; _ → True) (Map.lookup rid (stateRequests st))
           Orphaned rid → Map.member rid (stateRequests st) || not (Map.member (GatherRequest rid) (stateGathers st) || Map.member rid (stateDelivering st))
           OwnedByHolder → isNothing (regionalFootprint rec)
       ]
  where
    snapshotBank = configRetainedBytes config
    model = stateModel st
    modelIds = [R.requestId info | info <- R.modelRequests model]
    modelViews = Map.fromList [(R.viewId info, info) | info <- R.modelViews model]
    borrows = length [() | (_, _, kind, _) <- R.modelHolds model, kind == R.Borrow || kind == R.Copied]

-- | THE charge of what a compiled arena keeps for its life in the compile account (owner decision
-- 2026-11-13, option B): its compiled connectivity's result bytes and #661's ordered member index
-- over its nodes ('D.envSharedBytes' charges an environment exactly this; an open checks the two
-- agree). One function: the account's size and the per-arena bound are this charge at the
-- compiler's limits, and a real arena is charged this at its own figures.
sharedCharge ∷ Integer → Integer → Word64
sharedCharge resultBytes nodes = fromInteger (resultBytes + memberIndexBytesPerNode * nodes)

-- | #661's per-node charge for the ordered member index ('D.envSharedBytes').
memberIndexBytesPerNode ∷ Integer
memberIndexBytesPerNode = 32

-- | The per-arena bound: 'sharedCharge' at the compiler's result and node limits.
perArenaShared ∷ C.ConnectivityLimits → Word64
perArenaShared limits = sharedCharge (toInteger (C.limitResultBytes limits)) (toInteger (C.limitNodes limits))

-- | The compile account's size: every other arena that may be open at once at its per-arena bound,
-- and the one compilation active in the session at its peak (which includes its result).
compileBankFor ∷ Int → C.ConnectivityLimits → Word64
compileBankFor arenas limits = fromIntegral (max 0 (arenas - 1)) * perArenaShared limits + fromIntegral (C.limitPeakBytes limits)

-- | The compile account, checked: it must hold every arena the cap admits at its per-arena bound
-- (a compilation's peak includes its result, so the active one never needs more than its peak;
-- an open arena keeps its share), and be representable. Computed in 'Integer' first.
compileBankChecked ∷ Int → C.ConnectivityLimits → Either ConfigError Word64
compileBankChecked arenas limits
  | needed > account || account > toInteger (maxBound ∷ Word64) = Left (ConfigCompileBank needed account)
  | otherwise = Right (fromInteger account)
  where
    bound = toInteger (C.limitResultBytes limits) + memberIndexBytesPerNode * toInteger (C.limitNodes limits)
    needed = toInteger (max 0 arenas) * bound
    account = toInteger (max 0 (arenas - 1)) * bound + toInteger (C.limitPeakBytes limits)

-- | The accounting model's limits, checked: the compile account must leave the resident
-- bank something, and the model's own minimum budgets must hold.
--
-- A service that funds exact corner contents sets aside what arenas that hold them take as well ('R.fundExactCorners'), and one whose
-- banks cannot is refused here, before anything starts.
modelLimitsChecked ∷ Config → Either ConfigError R.Limits
modelLimitsChecked config = either (Left . ConfigError) Right (modelLimitsFor config >>= if configFundExactCorners config then R.fundExactCorners else Right)

-- | The accounting model's limits: the configured profile with the snapshot bank taken out
-- of its staging bank and the compile account (every arena's compiled connectivity and the
-- one active compilation's peak, P-15) out of its resident bank, so the two can never overbook
-- the approved banks. The model's edit bank is NOT a second edit bank: it is sized so that every
-- command slot can hold one edit's reservation (three cells) and never refuse one, clamped to the
-- largest figure a limit may have (a clamped bank still never refuses: every edit cell also holds
-- 'R.removalStagingBytes' of the staging bank, itself at most that figure and more per cell than the
-- retained figure, so staging runs out first), and its retained
-- balance is zero at every step (a backed removal commits with nothing retained in RAM; the
-- 64 MiB edit bank is the store's, 'Hetoimasia.Terrain.Runtime.Store.Admission'). Rebuilt
-- through the validating constructor, so a carve-out that leaves a bank below the minimum
-- budgets is a typed configuration error.
modelLimitsFor ∷ Config → Either R.LimitError R.Limits
modelLimitsFor config =
  R.mkLimits
    R.LimitsSpec
      -- the compile account is its own, beside the three banks (owner decision 2026-11-13, option B)
      { R.specResidentBytes = bytes R.ResidentBank
      -- every command slot can hold an edit of three cells, a removal's retained figure for each
      , R.specEditBytes = min R.limitCeiling (slot R.CommandSlot * toInteger maxReceiptEntries * toInteger R.removalRetainedBytes)
      -- and the chains' analysed chunks and the knowledge read in hand's, reserved from staging at construction
      , R.specStagingBytes = bytes R.StagingBank - toInteger (configRetainedBytes config) - toInteger (analysisReservation limits) - toInteger (readAnalysisReservation limits)
      , R.specLoadJobs = slot R.LoadJobSlot
      , R.specQueuedCommands = slot R.CommandSlot
      , R.specPinsPerView = slot R.ViewPinSlot
      , R.specAgingQuanta = toInteger (R.limitAgingQuanta limits)
      , R.specQueryRegions = toInteger (R.limitQueryRegions limits)
      , R.specExtentX = toInteger ex
      , R.specExtentY = toInteger ey
      , R.specExtentZ = toInteger ez
      , R.specHoldRegions = toInteger (R.limitHoldRegions limits)
      , R.specCameraRegions = toInteger (R.limitCameraRegions limits)
      , -- the chunk figure as configured: zero leaves the service serving recipes only, and refusing an open over a function
        R.specChunkBytes = toInteger (R.limitChunkBytes limits)
      }
  where
    limits = configLimits config
    bytes = toInteger . R.limitBytes limits
    slot = toInteger . R.limitSlot limits
    (ex, ey, ez) = R.limitExtent limits

-- | Whether an arena takes a replacement of three cells: one over a function, opened to accept exact corner contents.
takesThree ∷ Arena → Bool
takesThree arena = functionArena arena && arenaExactCorners arena == AcceptExactCorners

-- | Whether the configured retained bank can hold a replacement of three cells with nothing else in it: its arena's receipt table, its
-- record and what its receipt is charged beside the table. In a smaller one none could ever be admitted.
fundsThree ∷ Config → Bool
fundsThree config = configRetainedBytes config >= receiptTableBytes + replacementRecordBytes + receiptExtensionBytes

-- | The most cells one replacement of an arena may name, under the limits the service runs with.
data ReplacementCeilings = ReplacementCeilings
  { ceilingCells ∷ !Word64
  -- ^ Whatever it asks for: three at the most over a function arena opened to accept exact corner contents, two over any other.
  , ceilingChunkCells ∷ !Word64
  -- ^ Of a replacement with a cell between the stated levels of a function arena, which asks for its region's chunk: it may name the
  -- smaller of the two. None over a recipe, no cell of which asks for one.
  }
  deriving stock (Eq, Show)

-- | The ceilings admission holds an arena's replacements to: the model's, for the figures of the arena's cells, and those of what else a third
-- cell needs ('takesThree', 'fundsThree').
replacementCeilingsOf ∷ Config → R.Limits → Arena → ReplacementCeilings
replacementCeilingsOf config limits arena = ReplacementCeilings (within cells) (if functionArena arena then within chunkCells else 0)
  where
    within = if takesThree arena && fundsThree config then id else min (fromIntegral receiptSlotEntries)
    (cells, chunkCells) = case arenaExactCorners arena of
      AcceptExactCorners → (R.limitExactEditCells limits, R.limitExactEditChunkCells limits)
      RefuseExactCorners → (R.limitEditCells limits, R.limitEditChunkCells limits)

-- | The next residency generation. It saturates rather than wraps: a generation is
-- only compared for change, and two states are never confused by its end.
bumpGeneration ∷ Word64 → Word64
bumpGeneration g = if g == maxBound then g else g + 1

-- | Retire everything in flight, at the owner's terminal safe point and whatever
-- ended it: acknowledge each cancelling load and finish each committed victim's
-- release. (A backed commit retains nothing and confirms its zero-byte handoff in the
-- decision itself, so no transfer is ever outstanding here.) Non-blocking bookkeeping, safe under
-- the uninterruptible mask. Idempotent. A hold that is still outstanding keeps its
-- arena retiring until its borrower releases it.
retireInFlightSTM ∷ Service → STM ()
retireInFlightSTM svc = do
  victims <- stateVictims <$> readSt svc
  forM_ victims (releaseVictimSTM svc)
  modifySt svc (\cur → cur {stateVictims = Seq.empty})
  after <- readSt svc
  -- a job that waits for a call a worker has claimed keeps its credits until that worker lets go of the call
  let claimed = Set.unions [callWaiting call | call <- Map.elems (stateCalls after), CallClaimed _ <- [callPhase call]]
  forM_ [R.jobId j | j <- R.modelJobs (stateModel after), R.jobPhase j == R.JobCancellingPhase, not (Set.member (R.jobId j) claimed)] $ \jid → do
    void (applyEvent svc (R.JobAcknowledged jid))
    endJob svc jid
  -- A job the model no longer holds has ended.
  final <- readSt svc
  let liveJobs = Set.fromList [R.jobId j | j <- R.modelJobs (stateModel final)]
  modifySt svc (\cur → cur {stateWork = (stateWork cur) {rwJobs = Map.filterWithKey (\jid _ → Set.member jid liveJobs) (rwJobs (stateWork cur))}})
  markFreed svc

-- | Release a committed victim: a region taken whole loses its detail and its chunk, a chunk taken alone only the chunk (the
-- detail stays resident and charged); the model is told. Nothing of a chunk is written anywhere: one needed again is generated
-- again.
releaseVictimSTM ∷ Service → (R.RegionKey, Bool) → STM ()
releaseVictimSTM svc ((aid, region), whole) = do
  st <- readSt svc
  when whole $
    modifySt svc $ \cur →
      cur
        { stateArenas = Map.adjust discardOf aid (stateArenas cur)
        , stateRetiring = Map.adjust discardOf aid (stateRetiring cur)
        }
  forM_ ((Map.lookup aid (stateArenas st) <|> Map.lookup aid (stateRetiring st)) >>= arenaGenerator) $ \(GenSource _ _ chunks) →
    modifyTVar' chunks (\c → c {genHeld = dropChunk region (genHeld c)})
  chainChunkLeft svc aid region
  void (applyEvent svc (R.VictimReleased aid region))
  where
    discardOf a = a {arenaResident = discardRegion region (arenaResident a), arenaShrunk = Map.delete region (arenaShrunk a), arenaGeneration = bumpGeneration (arenaGeneration a)}

-- | Admit a request's demand to the model again, at the arena's current revision: the
-- request's record is withdrawn and a fresh one made in the same transaction. If the model
-- is busy the request waits, holding nothing, until capacity frees; it is never failed for
-- capacity. Its staging is dropped: it is read again at the new revision.
readmitSTM ∷ Service → RequestId → STM ()
readmitSTM svc rid = do
  st <- readSt svc
  forM_ (Map.lookup rid (stateRequests st)) $ \req →
    forM_ (reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) $ \(aid, arena) →
     -- a narrowing whose precondition the arena has moved past can only settle stale_view: nothing of it is gathered, planned or
     -- written. (A removal or a replacement keeps its turn: a cancellation
     -- may still win until its host is eligible.)
     case reqCmd req of
      CNarrow _ _ _ (Just (Precondition pa pr)) | pa /= aid || pr /= arenaRevision arena → terminate svc rid (Failed StaleView)
      -- an overtaken replacement can only settle stale_view too, but through its host's arbitration: its reservations return,
      -- nothing of it is read again, and the owner stages the outcome ('overtaken')
      CReplace request | preconditionStale aid arena (Just (replacePrecondition request)) → overtakeSTM svc rid req
      -- already overtaken: later commits change nothing of it
      cmd | isOvertaken cmd → pure ()
      -- a surface with no demand has nothing in the model to admit again
      cmd | demandlessCmd cmd → pure ()
      _ → do
        -- a knowledge read in hand is not ready until it is admitted again; an edit in hand keeps it, and its analysed chunk, which
        -- depend on the chunk alone: it is staged again
        unless (isEdit req) (endReadHand svc rid)
        when (reqModel req) (withdrawRecord svc rid req)
        case demandsOf (arenaGround arena) (reqCmd req) of
          Left why → terminate svc rid (Failed (SourceFailure (Text.pack why)))
          Right demands → do
            let demands' = case reqCmd req of
                  -- a surface is admitted again with the demand its gather found, a fresh gather corrects it: the one it keeps while it
                  -- waits to be admitted, or, of one whose answer was staged, the tile at the level of the top that answer found. Over
                  -- a function its command names its demand ('functionDemands').
                  CSurface column
                    | not (null (reqDemand req)) → reqDemand req
                    | Just level ← stagedSurfaceLevel (reqPhase req) → either (const demands) id (demandAtLevel column level)
                  -- an edit's record keeps none: its event names it, and what waits for it makes it again ('awaitedDemand')
                  _ | isEdit req → []
                  _ → demands
                event = case reqCmd req of
                  CRemove tile _ → R.SubmitRemoval rid aid (arenaRevision arena) tile (editAsksChunk arena tile)
                  CNarrow tile _ _ _ → R.SubmitRemoval rid aid (arenaRevision arena) tile (editAsksChunk arena tile)
                  CReplace request → R.SubmitReplacement rid aid (arenaRevision arena) (replacementAsks arena (packedTiles request))
                  _ → R.SubmitQuery rid aid (arenaRevision arena) demands'
            outcome <- applyEvent svc event
            either (const (pure ())) (noteJobSkies svc (reqCmd req)) outcome
            let admitted = either (const False) (const True) outcome
            modifySt svc $ \s →
              s {stateRequests = Map.insert rid req {reqModel = admitted, reqDemand = demands', reqPhase = Waiting} (stateRequests s)}
            either (refusedDemand svc rid) (const (pure ())) outcome

-- | What the model's refusal of an admitted request's demand comes to. Every refusal is either temporary pressure, which keeps the
-- request waiting (charged) to be admitted again, or permanent, which ends it with a typed failure; nothing can wait on a refusal
-- that will not clear.
refusedDemand ∷ Service → RequestId → R.Refusal → STM ()
refusedDemand svc rid = \case
  R.Busy _ → pure ()
  R.RetainedEditsExhausted {} → do
    recordDefect svc (AccountingDefect "the model's edit reservation refused a removal: it is sized never to")
    terminate svc rid (Failed (HostFailure "the model's edit reservation refused a removal"))
  R.Invalid reason → terminate svc rid (Failed (Superseded (Text.pack ("no longer admissible: " <> show reason))))
  R.Stale _ → terminate svc rid (Failed ArenaClosed)
  R.ContractFailure why → do
    recordDefect svc (AccountingDefect (Text.pack (show why)))
    terminate svc rid (Failed (HostFailure (Text.pack ("resubmission: " <> show why))))

-- ---------------------------------------------------------------------------
-- A regional copy's asks

-- | THE ASK A COPY OF A FUNCTION ARENA MAKES FOR ONE PART of a region's work: an explicit query for the part's chunks and no cell, in
-- place of the one before it, which ends in the same transaction. Refused for room it holds nothing and is made again when room is
-- freed ('copyAskWaits'); a request is never refused or failed for it. No region ends the ask and makes none.
askCopySTM ∷ Service → RequestId → [RegionCoord] → STM ()
askCopySTM svc rid regions = do
  st ← readSt svc
  forM_ (Map.lookup rid (stateRequests st)) $ \req →
    forM_ (reqArena req >>= \aid → (,) aid <$> Map.lookup aid (stateArenas st)) $ \(aid, arena) → do
      when (reqModel req) (withdrawRecord svc rid req)
      let demands = [R.RegionDemand region noCell True | region ← regions]
      outcome ← if null regions then pure Nothing else Just <$> applyEvent svc (R.SubmitQuery rid aid (arenaRevision arena) demands)
      let admitted = maybe False (either (const False) (const True)) outcome
      modifySt svc (\s → s {stateRequests = Map.insert rid req {reqModel = admitted, reqDemand = demands} (stateRequests s)})
      forM_ outcome (either (refusedDemand svc rid) (const (pure ())))
  where
    noCell = let one = either (error . show) R.coverageTile (mkLocalCoord 0 0 0) in R.coverageDifference one one

-- | Whether a request is a copy whose ask for its part's chunks was refused for room: it is made again when room is freed.
copyAskWaits ∷ Req → Bool
copyAskWaits req = case reqCmd req of
  CRegions {} → not (reqModel req) && not (null (reqDemand req))
  _ → False

-- | Make a copy's ask again, as it stands.
askCopyAgainSTM ∷ Service → RequestId → STM ()
askCopyAgainSTM svc rid = do
  st ← readSt svc
  forM_ (Map.lookup rid (stateRequests st)) $ \req → askCopySTM svc rid (map R.demandRegion (reqDemand req))

-- | A copy's build is over, whatever ended it: its ask ends, and the hand if it has it.
endCopyAskSTM ∷ Service → RequestId → STM ()
endCopyAskSTM svc rid = do
  st ← readSt svc
  forM_ (Map.lookup rid (stateRequests st)) $ \req → unless (null (reqDemand req)) (askCopySTM svc rid [])
  endReadHand svc rid

-- | THE ASK AND THE HAND FOLLOW THE BUILD, in the transaction that keeps its new state: the ask is for the chunks of the part it is in
-- now ('buildAsk'); and the hand, if the copy has it, goes from one part to the next, every chunk of which is in memory, with the
-- analysed chunks the two parts share, the others released in this step, and ends with the region's last part, or where the next
-- part's chunks are not all in memory.
followCopySTM ∷ Service → RequestId → Build → STM ()
followCopySTM svc rid b = do
  before ← readSt svc
  forM_ (Map.lookup rid (stateRequests before)) $ \req →
    when (map R.demandRegion (reqDemand req) /= buildAsk b) (askCopySTM svc rid (buildAsk b))
  st ← readSt svc
  forM_ (stateReadHand st) $ \hand → when (handRequest hand == rid) $ do
    let wanted = buildInHand b
        served = maybe False reqModel (Map.lookup rid (stateRequests st)) && all (chunkHeld st (handArena hand)) wanted
    if null wanted || not served
      then endReadHand svc rid
      else when (handChunks hand /= wanted) (keepInHand hand wanted)
  where
    keepInHand hand@ReadHand {handGround = PieceGround _ _ analysedVar} wanted = do
      modifyTVar' analysedVar (Map.filterWithKey (\region _ → region `elem` wanted))
      modifySt svc $ \s →
        s
          { stateReadHand = Just hand {handChunks = wanted}
          , stateReadAnalyses = Map.filterWithKey (\(_, region) rec → analysisAttempt rec /= handAttempt hand || region `elem` wanted) (stateReadAnalyses s)
          }

-- | Give a grant back: its staging and control, and its cache entries (unpinned, then dropped).
releaseCredit ∷ Grant → Admission → Admission
releaseCredit g adm0 = foldr dropOne (A.release g adm0) (A.grantEntries g)
  where
    dropOne entry adm = either (const (A.unpinEntry entry adm)) id (A.dropEntry entry (A.unpinEntry entry adm))

