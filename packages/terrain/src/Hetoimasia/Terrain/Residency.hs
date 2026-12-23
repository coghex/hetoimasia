-- | The pure residency and admission model of the terrain arena arc (TRA-3).
--
-- The model decides; it performs nothing. 'step' takes a 'Model' and an
-- 'Event' and returns the next model with either a 'Refusal' or a 'Report'.
-- A refusal returns the model it was given, byte for byte. There is no worker,
-- no mutable registry, no STM or IO and no Lua or graphics dependency, and the
-- model is not a second authority for terrain contents: it tracks which regions
-- are known, what they cost and who needs them, and the data layer
-- ("Hetoimasia.Terrain.Resident", "Hetoimasia.Terrain.Changes") stays the only
-- place terrain values live.
--
-- == State, ownership and lifetime
--
-- A 'Model' is an immutable value. The later terrain service (TRA-4) owns the
-- one current value on its single owner thread, feeds it events in the order it
-- performs the corresponding effects, and carries out each decision: it
-- discards the detail of every victim a decision names and then reports
-- 'VictimReleased', runs the job a 'Dispatched' decision names and reports
-- 'JobCompleted' with the cost it actually stored, and so on. Arena
-- incarnations, content revisions, request, view and hold identities are
-- supplied by that owner and never reused; the model allocates only job
-- numbers (checked, never wrapped). Time is logical: an event counter orders
-- least-recently-used choices and aging, and no deadline or clock is read.
--
-- == Banks, slots and who is charged
--
-- Three byte banks and three counted slots are service-wide, never multiplied
-- per arena, and configurable through 'mkLimits' ('defaultLimits' gives the
-- sizes below). Every cost category belongs to exactly one:
--
-- * 'ResidentBank' (256 MiB): region metadata (256 bytes for each resident
--   region, however little of it is known), segment metadata (32 bytes each),
--   sparse column indexes (48 bytes each), packed payload, and each held
--   generated chunk at the packed bytes reported for it, beside its region's
--   detail ('limitChunkBytes' is the most a chunk may be; a job that loads one
--   reserves that figure here and in staging).
-- * 'EditBank' (64 MiB): retained session edits, as @changesBytes@ of
--   "Hetoimasia.Terrain.Changes" accounts them (each column entry at
--   @changeColumnBytes@, each air run at @changeIntervalBytes@ and each mask or
--   exact run at @replacementRunBytes@), reserved before a removal and kept for
--   the arena's life. A backed arena holds no retained edit bytes for cells it
--   has committed to its file (\"Offload and reload\" in
--   @packages\/terrain-runtime\/README.md@).
-- * 'StagingBank' (128 MiB): load scratch, interest and hold records, accepted
--   command records, the pending latest-value camera description of each view,
--   removal staging and the temporary duplicate of a handoff.
-- * 'LoadJobSlot' (128), 'CommandSlot' (256 accepted, unsettled commands) and
--   'ViewPinSlot' (2 pinned view revisions per view).
--
-- Each bank reports separate occupied and reserved bytes ('bankLedger'):
-- occupied bytes are physically held, reserved bytes are promised to accepted
-- work. Their sum never exceeds the limit. The ledgers are derived from the
-- model's records, so a credit cannot be freed twice or underflow.
--
-- == Admission
--
-- Admission is the only point where work answers busy. An explicit request is
-- one atomic unit over all of its regions; a camera demand is one unit per
-- region job. A unit is funded in full at that moment, from free capacity plus
-- an eviction set chosen and committed in the same step; it is never refused
-- afterwards, and a unit that is not admitted holds nothing. A job funded by
-- committed victims waits for those victims' 'VictimReleased' events
-- ('JobWaiting'), then becomes queued; a reservation the model returns to it (its
-- region's record, its chunk figure) comes off the bytes it awaits first, so it can
-- also be queued before a victim reports. A victim cannot regain an interest.
-- Admission reserves the byte credits a job needs but takes no load-job slot: a
-- queued job waits for dispatch capacity, and a 'LoadJobSlot' is held from
-- 'Dispatch' until the owner reports the job's completion ('JobCompleted'),
-- failure ('JobFailed') or cancellation acknowledgement ('JobAcknowledged'). A
-- full set of slots is not a refusal: 'Dispatch' answers 'NothingToDispatch' and
-- the job stays queued.
-- Checks run in a fixed order and the first failure is reported: permanently
-- invalid ('Invalid', decided from the request alone: a malformed demand, more
-- regions than the cap, a cell outside the configured extent), then exhausted
-- retained edits, then busy for the command slot, the staging bank,
-- the edit bank and last the resident bank with its eviction set.
--
-- Capacity is guaranteed by configuration, not decided per request: 'mkLimits'
-- refuses a configuration whose banks cannot hold the worst-case footprint of
-- the largest admissible request ('minimumBytes'), so a request within its caps
-- is never invalid for lack of capacity and every shortage is busy.
--
-- Reads of a hold, a handoff duplicate or a pin also admit small staging
-- records; they answer busy for the same reasons and start nothing when they do.
--
-- Work is shared by arena incarnation, content revision and region. A later
-- caller whose coverage is already resident or already being loaded only gains
-- an interest; if some of its cells are not, a job covers exactly those cells,
-- so no cell is loaded twice and the cells between disjoint demands are never
-- filled. Canceling an interest cancels a job only when no other interest
-- intersects it; a running job that nobody needs is marked cancelling, and its
-- result is dropped. Its slot, its scratch and the rest of its resident reservation
-- stay charged until its completion or acknowledgement is reported; two reservations
-- can return earlier, each if it holds it: the region's record when the region gets
-- its first detail, and the chunk figure when the chunk is held.
--
-- A job that loads cells into a region with no detail reserves the region's record
-- (256 bytes) with them. The record is charged once: the completion that gives the
-- region its first detail returns every other job's reservation for it there.
--
-- A demand may ask for its region's generated chunk ('demandChunk'), an entry of
-- a camera description included, except under limits whose chunk figure is zero,
-- where it is invalid ('ChunksDisabled'; a camera description as submitted, before
-- it is merged or clipped, so nothing of it is admitted). A job created for such a
-- demand while the chunk is not held loads it, and a demand with no cell left to
-- load gets a job for the chunk alone when nothing loads it. The first used
-- completion makes the chunk held; the other jobs' resident chunk reservations then
-- return. A held chunk is kept by an interest that asked for it and by a live job
-- created for one, and goes as a victim with its region or alone
-- ('admissionChunkVictims'); while it goes, a demand that asks for it is busy
-- ('ChunkEvicting'). A view's interest keeps a chunk against camera work only: an
-- explicit admission takes it, drops the interest and leaves the view's demand
-- pending, and reports the jobs that leaves unneeded ('admissionDropped',
-- 'admissionCancelling'). For its chunk, as for its cells, a view's interest waits
-- only on camera work.
--
-- An arena incarnation's reveal chain is a third owner of interests ('OwnerChain'),
-- asking for chunks nobody else asked for. 'AskChunk' is one admission unit, decided at
-- once, as a view's demand for the region would be whose cells are all resident and
-- which asks for the chunk: it gains its interest (no cell, the chunk), and no job is
-- created, where the chunk is held or a live job loads it. A live loader it shares
-- becomes camera work if it was not already, charged to the camera's shares from then
-- until it ends, as a view's demand shares one. Only where the chunk is absent and no
-- live job loads it does the ask get a job that loads the chunk and no cell, at that
-- job's existing charges. Its interest record is charged 64 bytes of staging.
-- Every rule treats the chain's interest as a view's: camera work, the camera's share of
-- the resident and staging banks, which victims it may take and dispatch order. It stores
-- nothing pending and no description: an ask that does not fit now is busy and changes
-- nothing. Asking again while the chain holds the ask, and releasing one it does not
-- hold, change nothing but the event clock. The chain holds an ask exactly while the
-- chunk is held and not being released, or live camera work loads it; every step that
-- drops one otherwise (an explicit admission taking the chunk, alone or with its region,
-- a failure, a commit) lists it in 'reportChainDropped'. 'ReleaseChunkAsk' drops it and
-- reports the jobs that leaves unneeded; 'RetireArena' withdraws the arena's asks with
-- its other demand. Neither is listed.
--
-- == Content revisions
--
-- A request names the arena's current content revision or is stale; the model
-- never merges work across incarnations or revisions. Revisions change only at
-- 'RemovalCommitted' and 'ReplacementCommitted'. A committed removal changes
-- exactly one region (a removal reshapes no neighbour); a replacement changes the
-- one to three regions its cells lie in, together, at one revision. Both are
-- admitted for all of their regions or for none. 'SubmitReplacement' reserves a
-- removal's figures for each cell, and two or three cells are admitted only under limits
-- whose edit bank and explicit reserve, without the chunk figure, hold them all ('limitEditCells'), whatever
-- the query cap; other limits refuse them ('EditTooLarge'). An edit may ask for the generated chunks of its
-- cells' regions. It is then admitted with those chunks or not at all, its interest keeps them as a query's
-- does, and its commit needs every chunk it asked for held, as it needs its cells resident
-- ('EditBeforeResident'). Such an edit meets a second ceiling, reckoned with the chunk figure
-- ('limitEditChunkCells', zero when that figure is), and may write the smaller of the two; an edit that asks
-- for nothing meets no new check. An arena whose cells may hold exact corner contents reserves 'exactRemovalStagingBytes'
-- of staging and 'exactEditResidentGrowthBytes' of resident growth a cell and has ceilings of its own ('limitExactEditCells', 'limitExactEditChunkCells'). Work for every
-- other region of the arena carries over to the new revision; queued work for a changed region is
-- dropped, running work for it is marked stale and its result is discarded, and
-- the owners whose demand lost work are reported so that a camera demand can be
-- re-admitted by the next 'Service' and an explicit caller can resubmit.
--
-- == Eviction, holds and handoffs
--
-- A resident region is a victim candidate only when it has no hold (borrower
-- or publication pin), no job, no pending changes, no handoff in flight, no
-- eviction already committed and no interest that the request may not displace.
-- An explicit request may take a region that only camera views have an interest
-- in (camera work is best effort and yields; the view's interest is dropped and
-- the region is pending again); an owner-requested interest protects the region
-- from every request, and camera work never takes a region anyone has an
-- interest in. A copied borrow ('Copied': data copied out of the store)
-- needs no region resident, protects none and never touches recency; it keeps
-- its arena retiring until released, like any hold. Candidates are taken in least-recently-used order of the
-- logical clock, ties by arena and region. Retained edits are never a victim.
-- A removal's committed changes stay protected ('regionDirty') until a handoff
-- transfers them: the transfer reserves its temporary duplicate in staging,
-- and a confirmed transfer needs no new edit allocation (the retained bytes
-- were funded at the removal) while a failed one keeps the changes and the
-- protection and is not retried by the model.
--
-- == Scheduling
--
-- 'Dispatch' picks one queued job: foreground work (any explicit interest)
-- and any job already passed over for 'limitAgingQuanta' dispatches first, then
-- the job whose interests arrived or were served longest ago, then the lowest
-- job number. Progress assumption: required victims are released, required
-- holds are eventually released and dispatched finite work reports completion.
-- Superseded camera work need not finish solely for an obsolete view.
--
-- == What this model does not do
--
-- It is not a process-RSS or speed claim. The byte figures are conservative
-- accounting. The owner supplies identities, performs the effects, commits the
-- revision and settles the real edit; the Lua mapping of a refusal and every
-- GPU limit belong to later slices.
module Hetoimasia.Terrain.Residency
  ( -- * Limits
    Bank (..)
  , Slot (..)
  , allBanks
  , allSlots
  , LimitsSpec (..)
  , LimitField (..)
  , LimitError (..)
  , Limits
  , mkLimits
  , defaultLimits
  , limitCeiling
  , limitBytes
  , limitSlot
  , limitQueryRegions
  , limitExtent
  , limitExplicitStagingBytes
  , limitEditCells
  , limitEditChunkCells
  , limitExactEditCells
  , limitExactEditChunkCells
  , limitCameraRegionStagingBytes
  , limitExplicitResidentBytes
  , limitHoldRegions
  , limitCameraRegions
  , limitRegionStoredBytes
  , limitExactRegionStoredBytes
  , fundExactCorners
  , limitsFundExactCorners
  , limitAgingQuanta
  , limitChunkBytes
  , minimumBytes
  , explicitMinimumBytes

    -- * Coverage and charges
  , Coverage
  , CoverageError (..)
  , coverageBox
  , coverageTile
  , coverageUnion
  , coverageDifference
  , coverageIntersects
  , coverageSubset
  , coverageIsEmpty
  , coverageCells
  , coverageColumns
  , coverageSegments
  , coverageIntervals
  , Cost (..)
  , costBytes
  , reserveCost
  , exactReserveCost
  , regionMetadataBytes
  , interestRecordBytes
  , holdRecordBytes
  , commandRecordBytes
  , descriptionBytes
  , scratchBytes
  , exactScratchBytes
  , removalRetainedBytes
  , removalStagingBytes
  , exactRemovalStagingBytes
  , exactEditResidentGrowthBytes

    -- * The model
  , ArenaId (..)
  , Revision (..)
  , RequestId (..)
  , ViewId (..)
  , HoldId (..)
  , JobId (..)
  , RegionKey
  , Owner (..)
  , HoldKind (..)
  , RegionDemand (..)
  , Event (..)
  , Refusal (..)
  , BusyReason (..)
  , Blockers (..)
  , InvalidReason (..)
  , StaleReason (..)
  , ContractReason (..)
  , ChargeViolation (..)
  , chargeCheck
  , Report (..)
  , Decision (..)
  , Admission (..)
  , Model
  , newModel
  , step

    -- * Observation
  , Ledger (..)
  , bankLedger
  , slotInUse
  , loadSlotFree
  , viewPins
  , modelLimits
  , modelClock
  , ArenaPhase (..)
  , ArenaInfo (..)
  , modelArenas
  , RegionInfo (..)
  , modelRegions
  , modelRegion
  , JobPhase (..)
  , JobInfo (..)
  , modelJobs
  , noteJobSky
  , jobSky
  , InterestInfo (..)
  , modelInterests
  , ViewInfo (..)
  , modelViews
  , RequestInfo (..)
  , modelRequests
  , modelRequestRecord
  , modelHolds
  , CameraCount (..)
  , modelCameraCount
  , modelInvariants
  ) where

import Hetoimasia.Terrain.Internal.Residency.Coverage
import Hetoimasia.Terrain.Internal.Residency.Limits
import Hetoimasia.Terrain.Internal.Residency.Model
