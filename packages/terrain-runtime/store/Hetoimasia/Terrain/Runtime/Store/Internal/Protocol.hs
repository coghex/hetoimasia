-- | The caller protocol of the temporary store's planner (#662), as one resumable
-- driver every consumer in this package shares.
--
-- A plan reads through a 'Window', and the window is the only state a caller carries
-- from one call to the next. This module is that caller, as a pure state machine so the
-- terrain owner can run it a step at a time between waits: it never reads a page, it
-- /asks/ for one ('NeedPages', 'NeedProbes') and is /given/ it ('supplyPage',
-- 'supplyProbe'), so the owner never blocks inside a quantum and the page reads are the
-- storage backend's jobs.
--
-- == Every outcome of the planner has a handler
--
-- +-----------------------------------------+--------------------------------------------------+
-- | Planner outcome                         | What the driver does                             |
-- +=========================================+==================================================+
-- | @Planned plan@                          | 'Ready': the caller admits and writes it         |
-- | @NoWork@                                | 'NothingToDo': nothing is appended               |
-- | @BlockedByReader v o@                   | 'WaitsForReader': a reader's release unblocks it |
-- | @Pending p@                             | 'NeedPages': read it, 'supplyPage', plan again   |
-- | @PendingProbes ps@                      | 'NeedProbes': classify each, 'supplyProbe'       |
-- | @Checkpoint facts@                      | 'Continue': a fresh window of the same version   |
-- |                                         | keeps the facts ('windowCheckpoint'); no I/O     |
-- | @Refused (Capacity window-bound)@       | 'Continue' with a fresh window, half the work    |
-- |                                         | ('reduceWork'), and a fresh checkpoint count     |
-- | @Refused (Capacity LooseExceeded)@      | the same; at the smallest unit 'NeedMaintenance' |
-- | @Refused (Stale _)@                     | 'Replan': the candidate is the caller's to remake|
-- | @Refused other@ (each constructor named) | 'Refuse', classified by 'classifyPlan'           |
-- | @ChunkNeeded region@                    | 'Stuck' ('ChunkUnsupplied'): the chunk is not    |
-- |                                         | the driver's to supply; a reveal chain's plan, or|
-- |                                         | a three-cell build's, ends and is planned again  |
-- |                                         | with it in a fresh driver                        |
-- +-----------------------------------------+--------------------------------------------------+
--
-- A driver that follows this protocol never ends in an @Invalid@, @Integrity@ or @Stale@
-- refusal on valid input, and always makes progress at its smallest step (the property
-- of @Test.TerrainRuntime.Store.Protocol@, here exercised over every limit). When it
-- cannot make progress it says so as a 'Stall', which is a defect of the caller or the
-- planner, never a domain outcome and never an @Invalid@.
--
-- == State, owner, thread, lifetime
--
-- A 'Driver' is an immutable value held by the one terrain owner for the length of one
-- planning attempt. It owns no resource: the pages it holds in its window are copies
-- the window made, and the window is dropped with the driver.
module Hetoimasia.Terrain.Runtime.Store.Internal.Protocol
  ( -- * The planner a driver runs
    Planner
  , removalPlanner
  , narrowingPlanner
  , replacementPlanner
  , closurePlanner
  , buildPlanner
  , functionPlanner
  , functionBuildPlanner
  , functionRoomPlanner
  , abandonPlanner
  , discoveryPlanner
  , maintenancePlanner
  , writeProbePlanner

    -- * The driver
  , Driver
  , newDriver
  , newDriverIn
  , Step (..)
  , Stall (..)
  , Supply (..)
  , advance
  , supplyPage
  , supplyProbe
  , driverStore
  , driverWindow
  , driverWindowWork
  , driverCheckpoints
  , driverWindowCheckpoints
  , driverReductions
  , driverReadPeak
  , driverFactPeak
  , maxCheckpoints
  ) where

import Data.ByteString (ByteString)
import Data.Word (Word64)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord)
import Hetoimasia.Terrain.Discovery (Authority (..), Env)
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Failure, classifyPlan)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageError, PageNo, maxLevel, maxTxnPages)
import Hetoimasia.Terrain.Changes (CellReplacement)
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild (planFunction, planFunctionStep)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (BuildStep (..), Placed (..), Store, planAbandon, planBuildStep, planClosure, planDiscovery, planFunctionRoom, planMaintenance, planNarrowing, planRemoval, planReplacement, planWriteProbeFor, storeConfig, storeWindow)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (CapacityWhy (..), Effects (..), InvalidWhy (..), Plan (..), PlanRefusal (..), Planned (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.State (cfgTotalPages, maxEditReads, maxEditWrites, maxMemoBytes, maxReaders, maxReclaimPages, worstReplacedPerWrite)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Facts, Window, memoBaseBytes, reduceWork, windowCheckpoint, windowInsert, windowPageNumbers, windowProbe, windowReadFactCount, windowSize, windowWork)

-- | One planning call through a window. The production planners are the three below;
-- a suite that plans under tighter bounds supplies its own, so the protocol it checks
-- is this driver's, never a copy of it.
type Planner = Window → Planned

-- | A removal of one cell, prepared against a discovery environment.
removalPlanner ∷ Env → Store → TileCoord → Planner
removalPlanner env store tile window = planRemoval env store window tile

-- | The narrowing of one cell to a corner mask, prepared against a discovery environment.
narrowingPlanner ∷ Env → Store → TileCoord → CornerMask → Planner
narrowingPlanner env store tile target window = planNarrowing env store window tile target

-- | A replacement of one or two observed cells, prepared against a discovery environment. A caller plans it only for a
-- request it has judged to advance the revision; should the committed records now answer otherwise (stale, refused by the
-- detour test, invalid) nothing is planned, and the caller reads and judges again.
replacementPlanner ∷ Env → Store → [CellReplacement] → Planner
replacementPlanner env store entries window = judged (planReplacement env store window entries)

-- | The plan of a request its caller has judged to advance the revision: any other answer plans nothing.
judged ∷ Placed → Planned
judged = \case
  PlacedBy planned → planned
  PlacedMaySeal → NoWork
  PlacedStale → NoWork
  PlacedInvalid → NoWork

-- | The first step of a replacement the detour test does not certify: it begins the build of its closure. Planned only
-- while the store is ready for a build ('Hetoimasia.Terrain.Runtime.Store.Internal.Model.buildReady'); a request the
-- committed records certify after all is planned as 'replacementPlanner' plans it.
closurePlanner ∷ Env → Store → [CellReplacement] → Planner
closurePlanner env store entries window = keepingAnEnd store (judged (planClosure env store window entries))

-- | The next step of the live build: private records, or the switch. A build that ended is 'NoWork', and the caller
-- compares its request again. A backing that cannot hold the build is its capacity refusal: nothing is planned, and the
-- caller ends the build ('abandonPlanner') once the request has settled. The store's answer passes through the function
-- given first: 'id', except where a test substitutes the answer of a backing it cannot build.
buildPlanner ∷ (BuildStep → BuildStep) → Env → Store → Planner
buildPlanner through env store window = stepped store (through (planBuildStep env store window))

stepped ∷ Store → BuildStep → Planned
stepped store = \case
  BuildBy planned → keepingAnEnd store planned
  BuildEnded → NoWork
  BuildExhausted why _ → Refused (Capacity why)

-- | The first step of a replacement of three cells of function ground, judged like any other. It is planned while the store is ready for it
-- ('Hetoimasia.Terrain.Runtime.Store.Internal.Model.functionReady'), which 'functionRoomPlanner' makes it. The
-- service plans it for a replacement of three cells, with the chunk of every one that asks for one.
functionPlanner ∷ Env → Store → [CellReplacement] → Planner
functionPlanner env store entries window = keepingAnEnd store (judged (planFunction env store window entries))

-- | The next step of a build 'functionPlanner' began, answered as 'buildPlanner' answers a closure's. A backing that cannot hold it is the final
-- answer to its request: the caller ends the build ('abandonPlanner') and does not begin it again by itself. A build that ended was
-- overtaken, and 'Hetoimasia.Terrain.Runtime.Store.Internal.Model.contentSince' says whether by a change of content.
functionBuildPlanner ∷ Env → Store → Planner
functionBuildPlanner env store window = stepped store (planFunctionStep env store window)

-- | The maintenance three waiting cells need: it leaves fewer held boundary changes than 'maintenancePlanner' does.
functionRoomPlanner ∷ Store → Planner
functionRoomPlanner store window = planFunctionRoom store window

-- | A private step publishes records that only later publications give back: the end of its build and the maintenance that
-- follows, each a store revision and a version, and never more of them than the backing has pages. A step that would leave
-- fewer is refused as exhaustion before it is published, so a published build can always be ended and its pages reclaimed.
-- A switch is not private.
keepingAnEnd ∷ Store → Planned → Planned
keepingAnEnd store = \case
  Planned plan
    | effects ← plEffects plan
    , not (effTerrain effects)
    , authStore (effAuthority effects) > Revision (maxBound - reserve) || effVersion effects > maxBound - reserve →
        Refused (Invalid RevisionArithmetic)
  other → other
  where
    reserve = fromIntegral (cfgTotalPages (storeConfig store))

-- | The end of the live build without its candidate.
abandonPlanner ∷ Store → Planner
abandonPlanner store window = planAbandon store window

-- | One discovery batch.
discoveryPlanner ∷ Env → Store → Planner
discoveryPlanner env store window = planDiscovery env store window

-- | One reclamation transaction.
maintenancePlanner ∷ Store → Planner
maintenancePlanner store window = planMaintenance store window

-- | An explicit retry's write probe of the pages whose write failed (never published).
writeProbePlanner ∷ Store → [PageNo] → Planner
writeProbePlanner store pages window = planWriteProbeFor store pages window

-- | One planning attempt against one committed version of one store.
data Driver = Driver
  { dvStore ∷ !Store
  , dvPlanner ∷ !Planner
  , dvWindow ∷ !Window
  , dvCheckpoints ∷ !Int
  -- ^ in the CURRENT window: a reduction starts a fresh window and a fresh count
  , dvTotalCheckpoints ∷ !Int
  , dvReductions ∷ !Int
  , dvReadPeak ∷ !Int
  -- ^ the most pages a window held when a checkpoint was taken from it
  , dvFactPeak ∷ !Int
  -- ^ the most read facts a window carried at a checkpoint
  , dvAsked ∷ ![PageNo]
  -- ^ what the last 'Step' asked for and has not yet been given: a plan is only run
  -- again once every page it named is in the window
  , dvProbing ∷ !Bool
  }

-- | Where a driver stopped, and what the caller does next.
--
-- 'advance' runs the planner EXACTLY ONCE. A step is therefore bounded by one planner run
-- (the planner's own bounds: at most 4 MiB of RAM, at most 'maxEditReads' records read, at most
-- 256 pages written), and the owner serves its cancellation, closure and other arenas between
-- steps. A checkpoint and a window reduction cost no I/O but are steps of their own ('Continue').
data Step
  = -- | The planner ran, and a checkpoint or a window reduction gave a fresh window: call
    -- 'advance' again. No I/O is owed.
    Continue
  | -- | Pages the plan needs (the first of them; the plan is run again once given). The
    -- caller reads each from the backing and calls 'supplyPage'.
    NeedPages ![PageNo]
  | -- | Pages the plan must classify before it overwrites or frees them. The caller
    -- reads each (a page never written is nothing, not an error) and calls 'supplyProbe'.
    NeedProbes ![PageNo]
  | -- | The plan, complete. It is admitted, written and published by the owner.
    Ready !Plan
  | -- | The candidate changes no page and no header, or there is nothing to reclaim.
    NothingToDo
  | -- | The oldest retirement entry is still held: its version and the oldest pinned
    -- version. A reader's release and a maintenance transaction unblock it.
    WaitsForReader !Word64 !Word64
  | -- | The loose list would outgrow its cap at the smallest unit of work: run
    -- maintenance (which hands loose pages on to the allocator) and plan again.
    NeedMaintenance
  | -- | The candidate was prepared against another authority or version than the
    -- store's: the caller remakes it against the current store and plans again.
    Replan
  | -- | A refusal the driver cannot resolve, and its class. 'FailDisk' is the pause
    -- @storage_full@, 'FailIntegrity' @storage_integrity@; only 'FailBusy' is worth asking again unchanged, later.
    Refuse !PlanRefusal !Failure
  | -- | The protocol could not make progress. A defect, never a domain outcome.
    Stuck !Stall

-- | Why a driver could not make progress: the protocol's OWN errors, the caller's or the planner's
-- defects. A page the backing returned that the window refuses is not one of them ('Supply').
data Stall
  = -- | A refusal that the window is too small, at a window already at its smallest unit
    -- of work: the unit must fit, so this is a defect of the planner or of the bounds.
    UnitDidNotFit !CapacityWhy
  | -- | The plan named a page the window already holds.
    PageAlreadyHeld !PageNo
  | -- | The plan was run again before every page it named was supplied.
    PlanRunBeforeSupply ![PageNo]
  | -- | A page the plan did not ask for was supplied.
    UnaskedPage !PageNo
  | -- | More checkpoints in ONE window than a plan can take: the bound is 'maxCheckpoints'. A
    -- reduction starts a fresh window and a fresh count (the facts are gone with the window).
    TooManyCheckpoints !Int
  | -- | The plan suspended on a chunk of a function source's ground ('ChunkNeeded'): the chunk it needs and was not given. It
    -- is not the driver's to supply. Two callers end with it and plan again in a fresh driver with the chunk: a reveal chain's plan, and
    -- three cells' build ('functionPlanner', 'functionBuildPlanner'), whose committed progress stays and whose next call is given every
    -- chunk its request asked for together, three at most. For any other planner it is a defect, the planner's or its caller's, as a record that cannot be encoded is.
    ChunkUnsupplied !RegionCoord
  deriving stock (Show)

-- | Why a page could not be given to the driver. The two kinds are never confused: a page that
-- is not the authoritative page it should be is the BACKING's integrity failure (the arena
-- pauses for @storage_integrity@, never absent history, air or the source), and a protocol
-- error is a defect of the caller.
data Supply
  = -- | The window refused the page the backing returned (checksum, format, identity, place).
    -- The backend validates every page it reads against the same store, so it refuses it first
    -- and this is reached only if the two validations ever disagree; either way it is the
    -- same classification.
    PageRefusedByWindow !PageNo !PageError
  | ProtocolError !Stall
  deriving stock (Show)

-- | The checkpoints ONE window can take. A checkpoint always carries a new fact, so a plan takes at most as many as the facts it can make:
-- the proofs of each page it writes (unreachable from the committed root and from each reader pinned, each a fact of its own; not retired;
-- not free), the proof of each number it retires (absent from the index), the memos of its edit's lookups (each at least 'memoBaseBytes',
-- the most 'maxMemoBytes' hold), the pages a reclamation chunk consumes, and a read phase one for each record it reads.
maxCheckpoints ∷ Int
maxCheckpoints =
  maxTxnPages * (maxReaders + 1 + 2)
    + (maxEditWrites * worstReplacedPerWrite (maxLevel + 1) + 1)
    + maxMemoBytes `div` memoBaseBytes
    + maxReclaimPages
    + maxEditReads

-- | Begin planning against a store through a fresh window.
newDriver ∷ Store → Planner → Driver
newDriver store planner = newDriverIn store (storeWindow store) planner

-- | Begin planning through a given window of the store's committed version (one that may
-- carry a work limit or facts). A window of another version is refused by the planner.
newDriverIn ∷ Store → Window → Planner → Driver
newDriverIn store window planner = Driver store planner window 0 0 0 0 0 [] False

driverStore ∷ Driver → Store
driverStore = dvStore

-- | The window the next planner call runs through.
driverWindow ∷ Driver → Window
driverWindow = dvWindow

-- | The work the current window allows.
driverWindowWork ∷ Driver → Int
driverWindowWork = windowWork . dvWindow

-- | Over the driver's whole life (every window it used).
driverCheckpoints, driverWindowCheckpoints, driverReductions, driverReadPeak, driverFactPeak ∷ Driver → Int
driverCheckpoints = dvTotalCheckpoints
driverWindowCheckpoints = dvCheckpoints
driverReductions = dvReductions
driverReadPeak = dvReadPeak
driverFactPeak = dvFactPeak

-- | Run the planner ONCE and say what the caller owes.
advance ∷ Driver → (Driver, Step)
advance d
  | not (null (dvAsked d)) = (d, Stuck (PlanRunBeforeSupply (dvAsked d)))
  | otherwise = case dvPlanner d (dvWindow d) of
      Planned plan → (d, Ready plan)
      NoWork → (d, NothingToDo)
      BlockedByReader version oldest → (d, WaitsForReader version oldest)
      Pending page
        | page `elem` windowPageNumbers (dvWindow d) → (d, Stuck (PageAlreadyHeld page))
        | otherwise → (d {dvAsked = [page], dvProbing = False}, NeedPages [page])
      PendingProbes pages → (d {dvAsked = pages, dvProbing = True}, NeedProbes pages)
      Checkpoint facts → checkpoint facts d
      ChunkNeeded region → (d, Stuck (ChunkUnsupplied region))
      Refused refusal → refused refusal d

-- | A fresh window of the same version that keeps what the plan proved and read.
checkpoint ∷ Facts → Driver → (Driver, Step)
checkpoint facts d
  | dvCheckpoints d >= maxCheckpoints = (d, Stuck (TooManyCheckpoints (dvCheckpoints d)))
  | otherwise =
      let next = windowCheckpoint facts (dvWindow d)
       in ( d
              { dvWindow = next
              , dvCheckpoints = dvCheckpoints d + 1
              , dvTotalCheckpoints = dvTotalCheckpoints d + 1
              , dvReadPeak = max (dvReadPeak d) (windowSize (dvWindow d))
              , dvFactPeak = max (dvFactPeak d) (windowReadFactCount next)
              }
          , Continue
          )

-- | Every refusal of the planner has a case. A refusal that says the window (or the loose list) was too
-- big for the unit of work it was given is retried through a fresh window of the same version with half
-- the work (the unit, one page or the three writes of one connection, always fits, and the work strictly
-- halves, so there are at most six reductions); the fresh window has no facts, so its checkpoints count
-- afresh. Every other refusal is the caller's to classify.
refused ∷ PlanRefusal → Driver → (Driver, Step)
refused refusal d = case refusal of
  Stale _ → (d, Replan)
  Invalid _ → refuse
  Integrity _ → refuse
  Capacity why → case why of
    WindowExceeded _ _ → shrink why
    WindowBytesExceeded _ _ → shrink why
    ProbesExceeded _ _ → shrink why
    LooseExceeded _ _ → shrink why
    UpkeepExceeded _ _ → shrink why
    MaintenanceDue → (d, NeedMaintenance)
    BuildActive → refuse
    DiskFull {} → refuse
    TxnPagesExceeded _ _ → refuse
    TxnRamExceeded _ _ → refuse
    OverlayExceeded _ _ → refuse
    TreeTooTall _ → refuse
    ListTooLarge _ _ → refuse
    RetirementBacklog _ _ → refuse
    BookkeepingExceeded _ _ → refuse
  where
    refuse = (d, Refuse refusal (classifyPlan refusal))
    shrink why
      | windowWork (dvWindow d) <= 1 = case why of
          LooseExceeded _ _ → (d, NeedMaintenance)
          UpkeepExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          MaintenanceDue → (d, NeedMaintenance)
          BuildActive → (d, Stuck (UnitDidNotFit why))
          WindowExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          WindowBytesExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          ProbesExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          DiskFull {} → (d, Stuck (UnitDidNotFit why))
          TxnPagesExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          TxnRamExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          OverlayExceeded _ _ → (d, Stuck (UnitDidNotFit why))
          TreeTooTall _ → (d, Stuck (UnitDidNotFit why))
          ListTooLarge _ _ → (d, Stuck (UnitDidNotFit why))
          RetirementBacklog _ _ → (d, Stuck (UnitDidNotFit why))
          BookkeepingExceeded _ _ → (d, Stuck (UnitDidNotFit why))
      | otherwise =
          ( d
              { dvWindow = reduceWork (dvWindow d) (storeWindow (dvStore d))
              , dvReductions = dvReductions d + 1
              , dvCheckpoints = 0
              }
          , Continue
          )

-- | Give the driver a page it asked for. The page is validated against the store
-- (arena, source, number, checksum, structure) by the window; a page that fails is the
-- backing's integrity failure, never an empty index.
supplyPage ∷ PageNo → ByteString → Driver → Either Supply Driver
supplyPage page bytes d
  | dvProbing d || page `notElem` dvAsked d = Left (ProtocolError (UnaskedPage page))
  | otherwise = case windowInsert (cfgTotalPages (storeConfig (dvStore d))) page bytes (dvWindow d) of
      Left err → Left (PageRefusedByWindow page err)
      Right w → Right d {dvWindow = w, dvAsked = filter (/= page) (dvAsked d)}

-- | Give the driver the classification of a page it asked to have probed. A buffer
-- that is not a page of this store is recorded as nothing, never refused.
supplyProbe ∷ PageNo → ByteString → Driver → Either Supply Driver
supplyProbe page bytes d
  | not (dvProbing d) || page `notElem` dvAsked d = Left (ProtocolError (UnaskedPage page))
  | otherwise =
      Right
        d
          { dvWindow = windowProbe (cfgTotalPages (storeConfig (dvStore d))) page bytes (dvWindow d)
          , dvAsked = filter (/= page) (dvAsked d)
          }
