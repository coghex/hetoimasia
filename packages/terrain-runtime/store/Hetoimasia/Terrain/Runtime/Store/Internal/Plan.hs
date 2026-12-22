-- | Staged transaction planning: from the committed roots and a window of validated
-- pages to a complete, bounded candidate of new pages, or a typed result that
-- explains why there is none.
--
-- A plan is pure. It reads pages only through the supplied window (a missing page
-- is the pending result 'Pending', never an empty index), takes its new page
-- numbers from the allocator's supply, writes nothing and publishes nothing. Its
-- 'Plan' value names the base it was made against; a plan whose base is no longer
-- the committed root is refused when it is admitted and re-planned, never
-- relabelled.
--
-- = A candidate
--
-- A #661 candidate is one delta: the canonical removal together with its minimum
-- connection obligation, or one discovery batch's knowledge, exposed-boundary
-- records and remaining obligations. The plan applies all of its record writes to
-- the three record trees and carries the candidate's next control header; it is one
-- plan, so an edit never reaches the pages without its continuation, and new
-- knowledge never without the work it leaves. Writes that change nothing are
-- dropped; a candidate that then changes no page and no header is 'NoWork', and a
-- no-op appends no history.
--
-- = Page accounting
--
-- A plan writes, and counts against the 256-page (1 MiB) bound,
--
-- * the new record-tree pages (a copy of each changed path, splits, a new root);
-- * one retirement list page naming every committed record-tree page it replaced;
-- * the retirement tree pages that insert that entry's key; and
-- * the allocator tree pages that remove the pages the plan took.
--
-- It takes @d + 1 + 'bookkeepingReserve'@ pages from the supply (loose pages first,
-- then free extents lowest first, then the untouched tail), writes the pages it
-- needs and returns the rest as loose pages; so the allocator's own updates never
-- need a fixed point and never overwrite a page of the committed roots. The
-- committed bookkeeping pages it replaced become loose; the committed record pages
-- it replaced are retired.
--
-- = Memory accounting
--
-- The RAM a plan reserves (at most 'txnRamLimit', 'ramTotal') is the memory it really holds,
-- by component. The window keeps validated page /buffers/ (4 KiB and a small header
-- each, at most 'maxWindowBytes'): entries are parsed from a buffer when a
-- node is visited, never held as lists. The new pages a plan builds are held packed
-- (their entries as one byte string, at most 'overlayBudgetRecord' and
-- 'overlayBudgetBookkeeping' while it works, at most 256 pages' worth when it ends)
-- except for a few recently used nodes kept parsed (at most 'hotNodes' at a time, each
-- accounted at 'hotNodeBytes'). The encoded output is 4 KiB a written page. The
-- control header is charged at its fixed record size: the discovery header's byte
-- total counts the retained /history/, which lives in pages, and is not resident
-- transaction memory.
--
-- = Reclamation
--
-- 'planReclaim' frees the pages of the oldest retirement entry once every reader
-- pinned before the entry's version has released, in chunks of at most
-- 'maxReclaimPages', under the same bounds. It is a maintenance transaction: it
-- may spend the protected reserve.
--
-- State, ownership and lifetime: none. Pure functions over immutable values.
module Hetoimasia.Terrain.Runtime.Store.Internal.Plan
  ( -- * Results
    TxClass (..)
  , PlanKind (..)
  , PlanIdentity (..)
  , Effects (..)
  , RamCharge (..)
  , ramTotal
  , Measure (..)
  , Plan (..)
  , Planned (..)
  , PlanRefusal (..)
  , StaleWhy (..)
  , InvalidWhy (..)
  , CapacityWhy (..)
  , IntegrityWhy (..)
  , shrinkable
  , fingerprintOf
  , windowFull
  , windowShort
  , providerFacts
  , worstChargeWith
  , worstPlanCharge

    -- * Planning
  , Bounds (..)
  , standardBounds
  , Delta (..)
  , deltaOf
  , planDelta
  , planDeltaWith
  , planDeltaPinned
  , planDeltaMarking
  , planReclaimWith
  , planReclaimPinned
  , planMaintenancePinned
  , Duty (..)
  , maintenanceDuties
  , Preparation (..)
  , CandidateStep (..)
  , planPreparation
  , planDiscard
  , planSwitch
  , workFor
  , missingWork
  , candidateHeld
  , readView
  , stateView
  , whyMissing
  , planWriteProbe
  , writeProbePattern
  , planReclaim
  , freePool
  , availablePages

    -- * Reads through the window
  , providerFor
  , missingPage
  , areaProgress
  , lookupRecord
  , regionMarked
  , floorRun
  , RangeStart (..)
  , rangeRecords
  , rangeFold
  , recordAllowed
  , refusalToPlan

    -- * For the plans of work over function ground ("Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild")
  , planReading
  , nextAuthority
  ) where

import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString, fromShort)
import qualified Data.ByteString as BS
import Control.Monad (filterM, foldM, join, mfilter)
import Data.Int (Int64)
import Data.List (nub, sort)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word16, Word32, Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column)
import Hetoimasia.Terrain.Connectivity (Axis)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord (..), axisValue)
import qualified Hetoimasia.Terrain.Discovery as Discovery (entryBytes)
import Hetoimasia.Terrain.Discovery
  ( Area (..)
  , Authority (..)
  , Boundary
  , Candidate
  , WorkFetch (..)
  , WorkKey (..)
  , WorkLookup (..)
  , WorkProvider (..)
  , WorkRecord
  , Fetch (..)
  , Header (..)
  , Lookup (..)
  , Node (..)
  , headerBytes
  , Integrity
  , Link (..)
  , Own (..)
  , chunkTodoPlausible
  , Provider (..)
  , Record (..)
  , RecordKey (..)
  , Refusal (..)
  , Report (..)
  , candidateBase
  , candidateKnowledge
  , candidateNext
  , candidateReport
  , candidateTerrain
  , candidateWrites
  , certificateScratchBytes
  , recordBounds
  , Ring (..)
  , RunBody (..)
  , RunValue (..)
  , Todo (..)
  , maxBatchUpdates
  , plainFloor
  , recordRun
  , touchingRunsJoin
  )
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Page
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Encoding (..), Field (..), heldAt, within)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (PrivatePage (..), decodeWork, decodeWorkKey, encodeWorkKey, privatePageKey, privatePageMark, privatePageOf, progressKeys)

-- ---------------------------------------------------------------------------
-- Results

-- | Who a transaction is. An ordinary transaction (an edit or a discovery batch)
-- cannot spend the protected reserve; maintenance (reclamation) can.
data TxClass = Ordinary | Maintenance
  deriving stock (Eq, Show)

data PlanKind
  = KindCandidate
  | KindReclaim
  | -- | An explicit retry's write probe: it writes 'writeProbePattern' to pages the committed roots
    -- hold free and is never published (see 'planWriteProbe').
    KindWriteProbe
  deriving stock (Eq, Show)

-- | What a plan was made against: the store, the committed version and the
-- authority the discovery header named. Publication requires exactly this.
data PlanIdentity = PlanIdentity
  { pidStore ∷ !StoreIdentity
  , pidBaseVersion ∷ !Word64
  , pidBase ∷ !Authority
  }
  deriving stock (Eq, Show)

-- | What publishing the plan changes for the later owner: terrain (the content
-- revision), knowledge (the knowledge revision), or frontier or maintenance only
-- (the store revision), with the authority once published.
data Effects = Effects
  { effTerrain ∷ !Bool
  , effKnowledge ∷ !Bool
  , effFrontier ∷ !Bool
  , effAuthority ∷ !Authority
  , effVersion ∷ !Word64
  }
  deriving stock (Eq, Show)

-- | The RAM one transaction reserves, by component. Every buffer, window page, new page held packed, key,
-- scratch, page pin, root or control record and retained continuation is counted.
data RamCharge = RamCharge
  { ramIoBuffers ∷ !Int
  , ramDecodedCopies ∷ !Int
  , ramKeys ∷ !Int
  , ramScratch ∷ !Int
  , ramPagePins ∷ !Int
  , ramRootControl ∷ !Int
  , ramContinuation ∷ !Int
  }
  deriving stock (Eq, Show)

ramTotal ∷ RamCharge → Int
ramTotal r = ramIoBuffers r + ramDecodedCopies r + ramKeys r + ramScratch r + ramPagePins r + ramRootControl r + ramContinuation r

-- | What a plan measured: the evidence of the bounds.
data Measure = Measure
  { mPagesWritten ∷ !Int
  , mRecordPages ∷ !Int
  , mBookkeepingPages ∷ !Int
  , mListPages ∷ !Int
  , mReplacedRecord ∷ !Int
  , mReplacedBookkeeping ∷ !Int
  , mSlack ∷ !Int
  , mClaimed ∷ !Int
  , mLooseTaken ∷ !Int
  , mReadSteps ∷ !Int
  , mWindowPages ∷ !Int
  , mRam ∷ !RamCharge
  , mUpdates ∷ !Int
  , mRecordWrites ∷ !Int
  , mFreed ∷ !Int
  , mFactBytes ∷ !Int
  -- ^ the facts the plan held when it ended, from the ledger ('editHeldFactBytes'): what its charge carries for them
  , mOverlayBytes ∷ !Int
  -- ^ the new pages it held, packed: the rest of what its charge carries as decoded copies, beside its window
  }
  deriving stock (Eq, Show)

-- | A complete candidate transaction.
data Plan = Plan
  { plIdentity ∷ !PlanIdentity
  , plClass ∷ !TxClass
  , plKind ∷ !PlanKind
  , plPages ∷ [(PageNo, ByteString)]
  , plNext ∷ !Roots
  , plEffects ∷ !Effects
  , plMeasure ∷ !Measure
  , -- | Wanted records the plan writes less those it deletes. A want is written only where none is ('wantChunk') and deleted only
    -- where one is (a chunk's staging), so this is the change of how many the store holds. Zero for any plan but discovery's.
    -- Internal: the public facade keeps 'Plan' opaque and 'Effects' as it was.
    plWanted ∷ !Int
  }
  deriving stock (Eq, Show)

-- | The result of planning.
data Planned
  = Planned !Plan
  | -- | Nothing to do: the candidate changes no page and no header, or there is
    -- nothing to reclaim.
    NoWork
  | -- | The oldest retirement entry is still held by a reader: its version and the
    -- oldest pinned version.
    BlockedByReader !Word64 !Word64
  | -- | A page the plan needs is not in the window: fetch it, add it and plan
    -- again from the same window.
    Pending !PageNo
  | -- | Pages the plan has to classify are not in the window: read each, 'windowProbe' it
    -- (never 'windowInsert': it may not be a page at all) and plan again from the same
    -- window. The plan is about to overwrite or free these pages and must first prove that
    -- no owner but the allocator claims them. All of the missing ones are named at once, so
    -- the plan is not rerun for each.
    PendingProbes ![PageNo]
  | -- | The plan's window filled while it was proving that the pages it is about to overwrite or free are
    -- owned by nobody but the allocator: the proofs made so far are read-only facts about the committed
    -- and pinned state. Build a fresh window of the same version with 'windowCheckpoint' (it keeps the
    -- facts, the work limit and the trust, and drops the pages and probes) and plan again: the plan does
    -- not repeat a proof it carries a fact for. A checkpoint always carries at least one new fact; a window
    -- that cannot hold the plan's edit and one proof is the typed 'WindowExceeded', never a checkpoint.
    Checkpoint !Facts
  | -- | The plan reached a chunk of a function source's ground the environment was not given: supply that region's chunk
    -- ('Hetoimasia.Terrain.Discovery.withChunk') and plan again, with every chunk an earlier answer named beside it. Nothing was planned
    -- or claimed, and the store and the window are as they were. Every planner answers so where the model suspends on a chunk, whatever the plan.
    ChunkNeeded !RegionCoord
  | Refused !PlanRefusal
  deriving stock (Eq, Show)

data PlanRefusal
  = Stale !StaleWhy
  | Invalid !InvalidWhy
  | Capacity !CapacityWhy
  | Integrity !IntegrityWhy
  deriving stock (Eq, Show)

data StaleWhy
  = -- | The window was filled for another version: the window's, the committed one.
    StaleWindow !Word64 !Word64
  | -- | The window was made for another store (another arena or source).
    ForeignWindow
  | -- | The candidate was prepared against another authority: the candidate's, the
    -- store's.
    StaleAuthority !Authority !Authority
  deriving stock (Eq, Show)

data InvalidWhy
  = ForeignArena
  | InconsistentRevisions
  | RevisionArithmetic
  | TooManyUpdates !Int
  | -- | The candidate of an explicit edit changes more cells than one transaction's figures are reckoned for ('maxPlannedCells'): how
    -- many it changes. The staging of a function source makes such candidates. Nothing was planned.
    TooManyCells !Int
  | MalformedWrite !RecordKey
  | VersionArithmetic
  | -- | The candidate holds a record this arena's pages cannot encode: an exact cell of a material the arena's palette does not
    -- assign, air, or exact corner contents in a store that refuses them ('ExactCorners') or in a build's private records. Nothing was planned.
    UnsupportedRecordKind
  | -- | A chunk was asked to be planned over a recipe's environment, which has no chunks. Nothing was planned.
    ChunkOverRecipe
  | -- | #661's operation refused the request (a capacity or an authority overflow).
    DiscoveryRefusal !Refusal
  deriving stock (Eq, Show)

data CapacityWhy
  = -- | Not enough free allowance: pages needed, pages available and pages protected
    -- for reclamation.
    DiskFull !Word64 !Word64 !Word64
  | -- | The pages a transaction would write, and how many it may.
    TxnPagesExceeded !Int !Int
  | -- | The accounted bytes a plan would hold, in all or of one kind, and how many it may.
    TxnRamExceeded !Int !Int
  | -- | The pages a window would hold, and how many it may.
    WindowExceeded !Int !Int
  | -- | The accounted bytes a window would hold, and how many it may.
    WindowBytesExceeded !Int !Int
  | -- | The pages a plan would make, and how many it may hold.
    OverlayExceeded !Int !Int
  | TreeTooTall !TreeId
  | -- | The pages a transaction would retire, and how many its list may hold.
    ListTooLarge !Int !Int
  | -- | The page probes a window would hold, and how many it may.
    ProbesExceeded !Int !Int
  | -- | Too much retirement is outstanding to prove a supply against it, or to add to:
    -- the entries and the retired pages they hold. A reader's pin holds them; a release
    -- and a maintenance transaction lower them.
    RetirementBacklog !Int !Int
  | -- | The allocator and retirement trees would need more pages than a plan may take for them: how
    -- many, and how many it may. Every replaced record page is indexed in the retirement tree, so a batch that replaces
    -- many dispersed pages needs more; a smaller batch replaces fewer ('shrinkable').
    BookkeepingExceeded !Int !Int
  | -- | The loose list would outgrow its cap ('looseCap'): the length it would have, and the cap. A smaller unit of work
    -- replaces fewer bookkeeping pages, and a maintenance transaction hands a few loose pages on to the allocator tree.
    LooseExceeded !Int !Int
  | -- | The boundary changes no maintenance transaction has folded would outgrow their leaf: the number they would be, and the number it holds. A smaller unit of
    -- work makes fewer, and a maintenance transaction folds some into the boundary order.
    UpkeepExceeded !Int !Int
  | -- | A closure cannot begin yet: the boundary changes held leave no room for the edit that may end it, or the last build's records are not
    -- all given back. A maintenance transaction makes room.
    MaintenanceDue
  | -- | A closure is being prepared, and there is one at a time.
    BuildActive
  deriving stock (Eq, Show)

-- | Whether a refusal says the batch was too big, so that a plan of a smaller batch can get past it: the
-- bounds on the pages, the RAM, the retired pages one transaction lists, the overlay, the window and the
-- probes, and the bookkeeping those need. Everything else (a full disk, a backlog that waits for a reader,
-- a tree too tall) a smaller batch does not change. An integrity result is never shrinkable.
shrinkable ∷ PlanRefusal → Bool
shrinkable (Capacity c) = case c of
  TxnPagesExceeded _ _ → True
  TxnRamExceeded _ _ → True
  ListTooLarge _ _ → True
  OverlayExceeded _ _ → True
  WindowExceeded _ _ → True
  WindowBytesExceeded _ _ → True
  ProbesExceeded _ _ → True
  BookkeepingExceeded _ _ → True
  LooseExceeded _ _ → True
  UpkeepExceeded _ _ → True
  _ → False
shrinkable _ = False

data IntegrityWhy
  = BadPage !PageError !PageNo
  | BrokenInvariant !TreeId
  | -- | Records of a tree contradict the history that holds them or one another, across pages: no page is named.
    RecordsContradict !TreeId
  | CorruptCounters
  | DoubleFree !PageNo
  | -- | A retirement entry names a page a committed or pinned tree still reaches, a list
    -- page, a bookkeeping page or a page outside the used space.
    RetiredPageLive !PageNo
  | -- | A page the allocator supplied for a write is reachable from a committed or a
    -- pinned root, or the allocator's records contradict each other: writing it would
    -- destroy a page a reader can still read, so nothing is written.
    SuppliedPageLive !PageNo
  | -- | A page the allocator supplied for a write is still owned by an outstanding
    -- retirement entry (the version of the entry): no root reaches it, but its retirement
    -- obligation has not been consumed.
    SuppliedPageRetired !PageNo !Word64
  | -- | A page taken from the loose list is also a free extent: it would have two owners.
    SuppliedPageDoubleOwned !PageNo
  | -- | A retirement entry frees a page its index does not record under the entry's version.
    RetiredIndexMismatch !PageNo
  | MalformedRetirement
  | -- | #661's records are not a legitimate state.
    DiscoveryCorrupt !Integrity
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Bounds

-- | The bounds of one transaction: the pages it writes, the RAM it reserves and the
-- validated page bytes its continuation holds. The format fixes 'standardBounds'; the suite
-- plans under tighter ones to reach the refusals and the shrinking of a batch that
-- the standard ones allow only at a scale no routine test reaches.
data Bounds = Bounds
  { bdPages ∷ !Int
  , bdRamBytes ∷ !Int
  , bdWindowPages ∷ !Int
  , bdWindowBytes ∷ !Int
  , bdReserve ∷ !Int
  -- ^ the bookkeeping pages a candidate plan first asks for ('bookkeepingReserve' in production)
  , bdReserveMax ∷ !Int
  -- ^ the most it may ask for after counting ('maxBookkeepingPages' in production)
  , bdWorst ∷ !RamCharge
  -- ^ the worst charge a plan may carry ('worstPlanCharge' in production): a plan charged more in any component is refused. The suite
  -- lifts it to measure the page bound with more record writes than the admission is sized for.
  , bdMaxReads ∷ !Int
  -- ^ the most records a read phase may read ('maxTypedReads' in production): #661 holds them typed while it reads, so this is what
  -- bounds that memory. A discovery batch that would read more ends early as progress.
  , bdReadResidue ∷ !Int
  -- ^ the read pages a window may still hold when a read phase ends and the edit begins ('readResiduePages' in production): more
  -- are handed on as facts through a checkpoint. The suite raises it to run the same plan with no read-phase checkpoint.
  , bdMemoBytes ∷ !Int
  -- ^ the accounted bytes of memos a plan may hold ('maxMemoBytes' in production): past it a plan stops as the shrinkable 'TxnRamExceeded'.
  }
  deriving stock (Eq, Show)

-- | The bounds of production.
standardBounds ∷ Bounds
standardBounds = Bounds maxTxnPages txnRamLimit maxWindowPages maxWindowBytes bookkeepingReserve maxBookkeepingPages worstPlanCharge maxTypedReads readResiduePages maxMemoBytes

-- ---------------------------------------------------------------------------
-- The planning monad

-- | A page the plan needs, and the facts it had established when it needed it (an edit's memos and proofs: what a checkpoint carries
-- when the window cannot take the page).
data Out = OutNeed !PageNo ![Fact] | OutProbes ![PageNo] | OutRefuse !PlanRefusal | OutMoreBookkeeping !Int !Int | OutCheckpoint !Facts

type P a = Either Out a

-- | A plan's edit: its own page budget, and the memos it may hold ('bdMemoBytes').
planEdit ∷ Bounds → Int → Window → Edit
planEdit bounds budget win = withMemoCap (bdMemoBytes bounds) (newEdit budget win)

phase ∷ Edit → M a → P (a, Edit)
phase e m = case runMKeep m e of
  (Left (Need p), e') → Left (OutNeed p (editFacts e'))
  (Left (Bad err p), _) → Left (OutRefuse (Integrity (BadPage err p)))
  (Left (TooTall t), _) → Left (OutRefuse (Capacity (TreeTooTall t)))
  (Left (Over n cap), _) → Left (OutRefuse (Capacity (OverlayExceeded n cap)))
  (Left (MemoOver n cap), _) → Left (OutRefuse (Capacity (TxnRamExceeded n cap)))
  (Left (Invariant t), _) → Left (OutRefuse (Integrity (BrokenInvariant t)))
  (Left (Contradiction t), _) → Left (OutRefuse (Integrity (RecordsContradict t)))
  (Right r, e') → Right (r, e')

-- | What a read of the committed roots gives, or the plan that asks for the page it stops at, or that refuses it. The window is checked
-- first, as every plan checks its own: one of another store or version, or past its bounds, is refused before a page of it is looked for.
planReading ∷ Bounds → StoreIdentity → Roots → [Pins] → Window → M a → Either Planned a
planReading bounds ident roots pins win m = case checkWindow bounds ident roots view >> phase (planEdit bounds overlayBudgetRecord view) m of
  Left out → Left (settleAt bounds (fingerprintOf ident roots pins) view (Left out))
  Right (a, _) → Right a
  where
    view = stateView ident roots pins win

refuse ∷ PlanRefusal → P a
refuse = Left . OutRefuse

settle ∷ P (Maybe Plan) → Planned
settle (Right (Just p)) = Planned p
settle (Right Nothing) = NoWork
settle (Left (OutNeed p _)) = Pending p
settle (Left (OutProbes ps)) = PendingProbes ps
settle (Left (OutRefuse r)) = Refused r
settle (Left (OutMoreBookkeeping n most)) = Refused (Capacity (BookkeepingExceeded n most))
settle (Left (OutCheckpoint f)) = Checkpoint f

-- | 'settle' of a plan that can checkpoint where it stops for a page: when the window cannot take the page, what the plan established (a
-- memo of a neighbouring chain, a proof) is handed on as the facts of a fresh window, and the plan runs again from the start without
-- reading what they stand for. With none (a window that cannot hold the edit and ONE step) it is the typed window result of the driver.
settleAt ∷ Bounds → Fingerprint → Window → P (Maybe Plan) → Planned
settleAt bounds fp win (Left (OutNeed p fs)) = needed bounds fp win p fs
settleAt _ _ _ r = settle r

-- | A page the plan needs: asked for, or, when the window is full, a checkpoint of the facts it made (the memos of an edit are RAM the plan
-- carries, and the plan stops with the shrinkable 'TxnRamExceeded' as it makes one past 'bdMemoBytes', before a checkpoint ever holds more).
needed ∷ Bounds → Fingerprint → Window → PageNo → [Fact] → Planned
needed bounds fp win p fs
  -- I1: a window that is full never requests, and so never receives, another page: it hands on what is new, or, with nothing new, it is
  -- the typed window result of the driver
  | windowFull bounds win =
      if any (\f → not (windowKnows f win)) fs
        then Checkpoint (Facts fp fs noReadFacts)
        else Refused (Capacity (windowShort bounds win))
  | otherwise = Pending p

-- ---------------------------------------------------------------------------
-- Capacity

-- | Free pages the allocator can hand out: the free extents and the untouched
-- tail (loose pages, held by the root set, are counted separately).
freePool ∷ StoreConfig → Roots → Word64
freePool cfg r = rFreePages r + (cfgUsablePages cfg - min (cfgUsablePages cfg) (rHw r))

-- | The pages an ordinary plan may take: the free pool less the protected reserve.
availablePages ∷ StoreConfig → TxClass → Roots → Word64
availablePages cfg Ordinary r = let p = freePool cfg r in if p > reservePages then p - reservePages else 0
availablePages cfg Maintenance r = freePool cfg r

-- ---------------------------------------------------------------------------
-- The supply

data Take = Take
  { tkPages ∷ [PageNo]
  , tkLoose ∷ !Int
  , tkExtents ∷ [(Word64, Word64, Word64)]
  , tkBump ∷ !Word64
  }

-- | The first @m@ pages the allocator hands out: loose pages, then free extents
-- lowest first (a bounded number of extent reads, each at most one per page
-- taken), then the untouched tail. 'Nothing' when the supply is short.
takeSupply ∷ StoreConfig → Roots → Int → M (Maybe Take)
takeSupply cfg roots m = do
  let loose = take m (rLoose roots)
      nl = length loose
      needFree = m - nl
  -- every loose page this supply takes lies inside the used page space, as every page the
  -- store ever numbered does, and none is listed twice: a page further down the list is
  -- checked when it reaches the front, so what is read is bounded by the supply, not by the
  -- list
  let looseSet = Set.fromList loose
  if any (\(PageNo p) → p >= rHw roots) loose || Set.size looseSet /= length loose then failInvariant TreeFree else pure ()
  (extents, got) ← if needFree <= 0 then pure ([], 0) else readExtents (fmap Disk (rFree roots)) needFree
  let remaining = needFree - fromIntegral got
      tailPages = cfgUsablePages cfg - min (cfgUsablePages cfg) (rHw roots)
  if remaining > 0 && fromIntegral remaining > tailPages
    then pure Nothing
    else do
      let bump = fromIntegral (max 0 remaining) ∷ Word64
          freePagesList = concat [[PageNo (s + i) | i ← [0 .. t - 1]] | (s, _, t) ← extents]
          tailList = [PageNo (rHw roots + i) | bump > 0, i ← [0 .. bump - 1]]
          supply = loose ++ freePagesList ++ tailList
      -- no page may be handed out twice: free extents never overlap each other, the loose
      -- list or the untouched tail, whatever the pages they were read from claim
      if Set.size (Set.fromList supply) /= length supply then failInvariant TreeFree else pure ()
      -- nor is a free page also loose, whether or not the loose page is in this supply
      if any (`Set.member` looseSet) freePagesList then failInvariant TreeFree else pure ()
      pure (Just (Take supply nl extents bump))
  where
    readExtents root need = go root need (BS.empty, False) 0 []
    -- Each extent lies inside the used page space and past the end of the one before.
    go root need (from, strict) prevEnd acc
      | need <= 0 = pure (reverse acc, sum [t | (_, _, t) ← acc])
      | otherwise = do
          r ← ceilKeyWith True TreeFree strict root from
          case r of
            Nothing → pure (reverse acc, sum [t | (_, _, t) ← acc])
            Just (k, v) → case decodeFree maxBound k v of
              Nothing → failInvariant TreeFree
              Just (s, l)
                | s < prevEnd || s + l > rHw roots → failInvariant TreeFree
                | otherwise →
                    let t = min l (fromIntegral need)
                     in go root (need - fromIntegral t) (k, True) (s + l) ((s, l, t) : acc)

-- | Remove the taken pages from the allocator tree: a whole extent is deleted, the
-- last one is shortened.
consume ∷ Maybe Ref → Take → M (Maybe Ref)
consume root0 tk = foldl' step (pure root0) (tkExtents tk)
  where
    step acc (s, l, t) = do
      root ← acc
      let (k, _) = encodeFree s l
      root' ← deleteKey TreeFree root k
      if t == l
        then pure root'
        else let (k', v') = encodeFree (s + t) (l - t) in insertKey TreeFree root' k' v'

-- | Whether any of the freed pages is already accounted for: free in the committed
-- allocator tree, loose, or claimed by this very plan's supply. Freeing such a page
-- would give it two owners.
overlapOf ∷ Maybe Ref → Set.Set PageNo → [PageNo] → M (Maybe PageNo)
overlapOf root taken pages = go (runsOf pages)
  where
    go [] = pure Nothing
    go ((s, n) : rest)
      | any (\i → Set.member (PageNo (s + i)) taken) [0 .. n - 1] = pure (Just (PageNo s))
      | otherwise = do
          before ← floorKeyWith True TreeFree root (be64 s) >>= neighbour
          after ← ceilKeyWith True TreeFree False root (be64 s) >>= neighbour
          case (before, after) of
            (Just (ps, pl), _) | ps + pl > s → pure (Just (PageNo s))
            (_, Just (ns, _)) | ns < s + n → pure (Just (PageNo s))
            _ → go rest

-- | A free extent read as a neighbour: one that does not decode is corruption, never
-- the absence of a neighbour.
neighbour ∷ Maybe (ByteString, ByteString) → M (Maybe (Word64, Word64))
neighbour Nothing = pure Nothing
neighbour (Just (k, v)) = maybe (failInvariant TreeFree) (pure . Just) (decodeFree maxBound k v)

-- | Add freed pages as extents, merging with the neighbours that touch them and
-- refusing a page that is already free.
insertFreed ∷ Word64 → Maybe Ref → [PageNo] → M (Either PageNo (Maybe Ref))
insertFreed hw root0 pages = go root0 (runsOf pages)
  where
    go root [] = pure (Right root)
    go root ((s, n) : rest)
      | s + n > hw = pure (Left (PageNo s))
      | otherwise = do
          before ← floorKeyWith True TreeFree root (be64 s) >>= neighbour
          after ← ceilKeyWith True TreeFree False root (be64 s) >>= neighbour
          case (before, after) of
            (Just (ps, pl), _) | ps + pl > s → pure (Left (PageNo s))
            (_, Just (ns, _)) | ns < s + n → pure (Left (PageNo s))
            (b, a) → do
              let (start, root1m) = case b of
                    Just (ps, pl) | ps + pl == s → (ps, deleteKey TreeFree root (be64 ps))
                    _ → (s, pure root)
              r1 ← root1m
              let (len1, root2m) = case a of
                    Just (ns, nl) | ns == s + n → (n + nl + (s - start), deleteKey TreeFree r1 (be64 ns))
                    _ → (n + (s - start), pure r1)
              r2 ← root2m
              let (k, v) = encodeFree start len1
              r3 ← insertKey TreeFree r2 k v
              go r3 rest

runsOf ∷ [PageNo] → [(Word64, Word64)]
runsOf = foldr add []
  where
    add (PageNo p) ((s, n) : rest) | p + 1 == s = (p, n + 1) : rest
    add (PageNo p) acc = (p, 1) : acc

-- | Prove that none of the pages is reachable from the committed roots or from any
-- pinned reader's roots, by the one test the store has for it: a page that is
-- reachable at all is on the path of its own first key, so each page is classified
-- from a probe (never swept for) and looked for at the one place it could be.
--
-- * a page that does not decode as a page of this store at that number is reachable
--   from nowhere: it could never have been read;
-- * a tree page is looked for at its level on the path of its first key in the
--   committed tree it belongs to and, for a record tree, in each pinned tree (at most
--   'maxReaders', each at most 'maxLevel' + 1 steps);
-- * a retirement list is looked for under the version it is stamped with in the
--   committed retirement tree.
--
-- A page found is refused with the given constructor, and a page whose probe is not
-- in the window is asked for. The work is bounded by the pages given and the readers.
unreachable ∷ Bounds → Fingerprint → StoreConfig → Roots → [Pins] → (PageNo → IntegrityWhy) → (PageNo → Fact) → (PageNo → [(Owner, Edit → P Edit)]) → Window → [PageNo] → Edit → P Edit
unreachable bounds fp cfg roots pins why mk indexes win pages edit0 =
  case [pg | pg ← pages, not (windowKnows (mk pg) win), isNothing (windowProbeOf pg win)] of
    missing@(_ : _) → Left (OutProbes missing)
    -- a page is proven owner by owner, each a unit of its own and the pages one after another: the window holds ONE landing with the
    -- edit, and a checkpoint carries the pages proven and the owners done of the page it interrupted
    [] → foldM (\e pg → if windowKnows (mk pg) win then Right e else recordProof (mk pg) pg <$> proving bounds fp win (\(owner, r, _) → FactOutOf pg owner r) (\(_, _, prove) → prove) (unitsOf pg) e) edit0 pages
  where
    total = cfgTotalPages cfg
    unitsOf pg = owners pg <> [(owner, PageNo 0, prove) | (owner, prove) ← indexes pg]
    owners pg = case windowProbeOf pg win of
      -- the committed root and every pinned one of the page's tree that is not empty, each once
      Just (ProbeTree tree level key) → [(ByPath, r, viaRoot pg r tree level key) | Just r ← nub (rootOf roots tree : [pinRootOf tree p | p ← pins <> privatePins roots])]
      Just (ProbeList v) → [(ByList, PageNo 0, viaList pg v)]
      _ → []
    viaRoot pg r tree level key edit = do
      (found, edit') ← phase edit (livePageAt tree (Just (Disk r)) (fromShort key) level)
      if found == Just pg then refuse (Integrity (why pg)) else Right edit'
    viaList pg v edit = do
      (mv, edit') ← phase edit (lookupKey TreeRetire (fmap Disk (rRetire roots)) (versionKey v))
      case mv >>= decodeRetire total (versionKey v) of
        Just (_, ret) | retList ret == pg → refuse (Integrity (why pg))
        _ → Right edit'

-- | The indexes that own pages by number, as units of a page's proof: the retirement tree's and the marks a build keeps of the given kinds.
indexed ∷ Roots → (Word64 → IntegrityWhy) → IntegrityWhy → [PrivatePage] → PageNo → [(Owner, Edit → P Edit)]
indexed roots retired why kinds pg = (ByRetired, notHeld TreeRetire (rRetire roots) (retiredKey pg) (\v → retired (heldAt Version Be64 v 0))) : marked roots why kinds pg

-- | The marks of the given kinds, as units of a page's proof.
marked ∷ Roots → IntegrityWhy → [PrivatePage] → PageNo → [(Owner, Edit → P Edit)]
marked roots why kinds pg = [(case kind of PageMade → ByMade; PageReplaced → ByReplaced, notHeld TreeWork (rWork roots) (privatePageKey kind pg) (const why)) | isJust (rWork roots), kind ← kinds]

notHeld ∷ TreeId → Maybe PageNo → ByteString → (ByteString → IntegrityWhy) → Edit → P Edit
notHeld tree root key why edit = do
  (held, edit') ← phase edit (lookupKey tree (fmap Disk root) key)
  maybe (Right edit') (refuse . Integrity . why) held

-- | The marks that own their pages: the others are of pages the committed records answer for, until maintenance deletes them.
owningMarks ∷ Roots → [PrivatePage]
owningMarks roots = case rPrivate roots of
  NoBuild → []
  Building {} → [minBound .. maxBound]
  Discarded → [PageMade]
  Switched _ → [PageReplaced]

-- | The refusal of a read whose page the window cannot take: what it would hold, and what it may.
windowShort ∷ Bounds → Window → CapacityWhy
windowShort bounds win
  | windowSize win + 1 > bdWindowPages bounds = WindowExceeded (windowSize win + 1) (bdWindowPages bounds)
  | otherwise = WindowBytesExceeded (windowBytes win + pageSize + windowPageOverhead) (bdWindowBytes bounds)

-- | What a window must hold to take one more page: it would outgrow its page or byte bound.
windowFull ∷ Bounds → Window → Bool
windowFull bounds win =
  windowSize win + 1 > bdWindowPages bounds || windowBytes win + pageSize + windowPageOverhead > bdWindowBytes bounds

-- | The state facts are proven against: what a window trusts them for (and nothing else).
fingerprintOf ∷ StoreIdentity → Roots → [Pins] → Fingerprint
fingerprintOf ident roots pins = Fingerprint ident (rVersion roots) (rootTrust roots) (sort [(pinVersion p, pinTrust p) | p ← pins])

-- | A window as one root set reads it: bounded by that set's used space, with the checksums its root pages must carry, and holding of what
-- earlier reads were told only what this very root set was. Every provider, and whatever says which page it waits for, reads through this.
readView ∷ Fingerprint → Word64 → [(PageNo, Word32)] → Window → Window
readView fp used trust = windowBelow used . windowTrust trust . windowFactsFor fp

-- | The view of a store's state: its committed roots, the candidate of a live build and the versions readers pin. Every planner reads
-- through this, whatever window the caller gave.
stateView ∷ StoreIdentity → Roots → [Pins] → Window → Window
stateView ident roots pins = readView (fingerprintOf ident roots pins) (rHw roots) (rootTrust roots ++ concatMap pinTrust pins)

-- | The proofs a plan makes about pages, each a unit of its own that becomes a fact once made: a page the
-- window already carries the fact for is skipped, and a proof that needs a page the window can no longer hold
-- ends the call with a 'Checkpoint' of the facts made so far (in this call, across every kind of proof), so
-- that a retry through a fresh window repeats none of them and holds at once only what the plan edits and ONE
-- proof. A proof is a function of the committed and the pinned state alone: every lookup it makes starts from
-- a committed root ('Disk'), never from a root the plan is staging, so it is the same before the plan stages
-- its edits and after. No checkpoint carries no new fact: a window that cannot hold the edit and one proof
-- is the typed window result.
proving ∷ Bounds → Fingerprint → Window → (u → Fact) → (u → Edit → P Edit) → [u] → Edit → P Edit
proving bounds fp win mk prove units edit0 = go edit0 units
  where
    go edit [] = Right edit
    go edit (u : rest)
      | windowKnows (mk u) win = go edit rest
      | otherwise = case prove u edit of
          Right edit' → go (recordFact (mk u) edit') rest
          Left (OutNeed _ _) | windowFull bounds win → checkpoint edit
          Left o → Left o
    -- a checkpoint carries a new fact, and everything the plan made or used that it hands on (a memo it did not use is released)
    checkpoint edit = case [f | f ← editFacts edit, not (windowKnows f win)] of
      [] → Left (OutRefuse (Capacity (windowShort bounds win)))
      _ → Left (OutCheckpoint (Facts fp (editFacts edit) noReadFacts))

-- | The one proof of ownership every page a plan is about to overwrite passes, against
-- every owner there is: the committed trees and every pinned reader's tree and the
-- retirement lists ('unreachable'), the retirement tree's index of retired pages (a page a
-- retirement entry still owns), the marks a build keeps, the free extents (for a page of the loose list)
-- and the supply itself (checked when the supply is taken). A page offered by the allocator
-- is refused unless no owner but the allocator claims it, and nothing is written.
provenFree ∷ Bounds → Fingerprint → StoreConfig → Roots → [Pins] → Window → [PageNo] → Edit → P Edit
provenFree bounds fp cfg roots pins win = unreachable bounds fp cfg roots pins SuppliedPageLive FactUnreachable indexes win
  where
    -- a page a build answers for is the build's until it is given back
    indexes pg = indexed roots (SuppliedPageRetired pg) (SuppliedPageLive pg) (owningMarks roots) pg <> [(ByExtent, looseNotFree pg) | pg `elem` rLoose roots]
    looseNotFree pg@(PageNo n) edit = do
      (mext, edit') ← phase edit (floorKey TreeFree (fmap Disk (rFree roots)) (be64 n) >>= neighbour)
      case mext of
        Just (s, l) | s <= n && n < s + l → refuse (Integrity (SuppliedPageDoubleOwned pg))
        _ → Right edit'

isRecordTree ∷ TreeId → Bool
isRecordTree t = t `elem` recordTrees

-- ---------------------------------------------------------------------------
-- Candidates

-- | What a plan applies: the authority it was prepared against, the control header
-- once applied, which revisions it advances, how many structural updates it holds
-- and its record writes. A #661 candidate is one 'Delta'.
data Delta = Delta
  { dlBase ∷ !Authority
  , dlNext ∷ !Header
  , dlTerrain ∷ !Bool
  , dlKnowledge ∷ !Bool
  , dlUpdates ∷ !Int
  , dlWrites ∷ [(RecordKey, Maybe Record)]
  }
  deriving stock (Eq, Show)

-- | The delta a #661 candidate carries.
deltaOf ∷ Candidate → Delta
deltaOf c =
  Delta
    { dlBase = candidateBase c
    , dlNext = candidateNext c
    , dlTerrain = candidateTerrain c
    , dlKnowledge = candidateKnowledge c
    , dlUpdates = reportUpdates (candidateReport c)
    , dlWrites = candidateWrites c
    }

-- | Plan one delta: the checks of authority and revision arithmetic, the record
-- writes applied to the three record trees, and the retirement and allocator
-- bookkeeping, under every bound. This is the entry the candidate functions share
-- and the one the suite drives with arbitrary writes.
planDelta ∷ StoreConfig → StoreIdentity → Roots → Window → TxClass → Delta → Planned
planDelta = planDeltaWith standardBounds

-- | 'planDelta' under given bounds.
planDeltaWith ∷ Bounds → StoreConfig → StoreIdentity → Roots → Window → TxClass → Delta → Planned
planDeltaWith bounds cfg ident roots = planDeltaPinned bounds cfg ident roots []

-- | 'planDeltaWith' while readers pin older versions: the record roots they pin. A
-- page the plan is about to write is proven unreachable from the committed roots and
-- from every one of these before it is numbered into the plan.
planDeltaPinned ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Window → TxClass → Delta → Planned
planDeltaPinned bounds cfg ident roots pins = planDeltaMarking bounds cfg ident roots pins []

-- | 'planDeltaPinned' of an explicit edit, which also marks the regions of the cells it changes ('markRegions'): one region for each
-- cell, and at most 'maxPlannedCells' of them.
planDeltaMarking ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → [RegionCoord] → Window → TxClass → Delta → Planned
planDeltaMarking bounds cfg ident roots pins marks = planRecords bounds cfg ident roots pins (ApplyWrites marks)

-- | What a plan stages: the committed record trees by a delta's writes, with the marks of the regions an explicit edit changes a cell
-- of, or by folding held boundary changes into the order, or a step of a closure's preparation, which changes no committed record tree.
data Staging = ApplyWrites ![RegionCoord] | FoldPending !Int | Prepare !Preparation

-- | One step of a preparation: what the candidate's record trees take, the entries it writes or deletes in 'TreeWork', what it has then
-- taken of the private records, and the pages an ended build gives back.
data Preparation = Preparation
  { prepCandidate ∷ !CandidateStep
  , prepEntries ∷ [(ByteString, Maybe ByteString)]
  , prepTaken ∷ !(Maybe Taking)
  , prepReleased ∷ [PageNo]
  }

-- | What a step does to the candidate. The first begins it for a request, and writes into the candidate the marks of the regions the
-- request changes a cell of, so that the switch publishes them with its cells and writes no page.
-- What a closure over a recipe makes has 'ordinaryCells', whatever the store takes; work over function ground has the store's, and takes the
-- marks of its regions as it takes its records, and what the roots then keep of the work in place of what they kept ('Building').
data CandidateStep = CandidateBegins ShortByteString ![RegionCoord] | CandidateKept | CandidateTakes RunCells [(RecordKey, Maybe Record)] ![RegionCoord] !(Maybe ShortByteString) | CandidateFolds !Int

-- | The roots a build adds to those a page must not be reachable from.
privatePins ∷ Roots → [Pins]
privatePins roots = case rPrivate roots of
  Building _ next _ → [next]
  _ → []

-- | The roots after a publication that changes what a build is pinned to: the build ends.
endBuild ∷ Roots → Roots
endBuild roots = case rPrivate roots of
  Building {} → roots {rPrivate = Discarded}
  _ → roots

planRecords ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Staging → Window → TxClass → Delta → Planned
planRecords bounds cfg ident roots pins staging win0 cls cand = settleAt bounds fp win $ do
  checkWindow bounds ident roots win
  checkCounters roots
  let base = dlBase cand
      hdr = rHeader roots
      next = dlNext cand
  let cells = storeCells ident
  if authArena base /= siArena ident then refuse (Invalid ForeignArena) else pure ()
  if base /= hAuthority hdr then refuse (Stale (StaleAuthority base (hAuthority hdr))) else pure ()
  -- only a completed closure makes what a closure makes: an edit neither begins nor ends a history that holds one, and passes finished obligations but makes none;
  -- every write is held to the rule its reads hold records to before any value of the delta reaches the encoder ('storableDelta' encodes one)
  if hRebuilt next /= hRebuilt hdr || hConsumed next > hConsumed hdr || any (not . heldBy next) (dlWrites cand) || any (not . storableDelta cells) (dlWrites cand) || any (not . madeHere next) (dlWrites cand) then refuse (Invalid UnsupportedRecordKind) else pure ()
  if dlUpdates cand > maxBatchUpdates then refuse (Invalid (TooManyUpdates (dlUpdates cand))) else pure ()
  -- an explicit edit names the region of each cell it changes, one for each
  case staging of
    ApplyWrites regions | length regions > maxPlannedCells → refuse (Invalid (TooManyCells (length regions)))
    _ → pure ()
  expected ← maybe (refuse (Invalid RevisionArithmetic)) pure (nextAuthority base (dlTerrain cand) (dlKnowledge cand))
  if hAuthority next /= expected then refuse (Invalid InconsistentRevisions) else pure ()
  version' ← maybe (refuse (Invalid VersionArithmetic)) pure (bumpWord (rVersion roots))
  -- The worst-case claim is reserved before any work, so that an edit that cannot
  -- fit is refused before it changes anything, and a build begins with that room. A step of a
  -- live build is held to the pages it claims (below), so that a smaller one fits where a larger does not.
  let worstClaim = fromIntegral maxClaimPages ∷ Word64
  if cls == Ordinary && isNothing candidate && freePool cfg roots < worstClaim + reservePages
    then refuse (Capacity (DiskFull worstClaim (freePool cfg roots) reservePages))
    else pure ()
  writes ← canonicalWrites cells (dlWrites cand)
  -- The record trees.
  let edit0 = planEdit bounds overlayBudgetRecord win
      roots0 = Map.fromList [(t, Disk <$> maybe (rootOf roots t) (pinRootOf t) candidate) | t ← recordTrees]
  (rootsApplied, editA, (finished, grown)) ← case staging of
    ApplyWrites _ → case applyWrites cells (hRebuilt hdr) edit0 roots0 writes of
      -- an admitted edit has room, unless the leaf holds what no edit left there
      Left (OutRefuse (Capacity (UpkeepExceeded _ _))) | rHeld roots <= pendingSoftCap → refuse (Integrity (RecordsContradict TreePending))
      applied → applied
    FoldPending n → unfinished <$> foldPending n edit0 roots0
    Prepare p → case prepCandidate p of
      CandidateBegins _ _ → Right (roots0, edit0, (0, 0))
      CandidateKept → Right (roots0, edit0, (0, 0))
      CandidateTakes made ws _ _ → canonicalWrites made ws >>= applyWrites made True edit0 roots0
      CandidateFolds n → unfinished <$> foldPending n edit0 roots0
  -- the marks of the regions an explicit edit changes a cell of, in the transaction that changes it: the edit's own, or a sealing
  -- replacement's, written into its candidate when the build begins
  (rootsRec, editR, markWrites) ← markRegions marking rootsApplied editA
  finished' ← counted (maybe (rFinished roots) pinFinished candidate) finished
  -- an edit's header counts the finished obligations its writes leave
  if isNothing preparation && hConsumed next /= finished' then refuse (Invalid UnsupportedRecordKind) else pure ()
  -- a preparation changes the candidate's held changes, never the committed ones
  (held', editH) ← if isJust preparation || Map.lookup TreePending rootsRec == Map.lookup TreePending roots0
    then Right (rHeld roots, editR)
    else heldIn (join (Map.lookup TreePending rootsRec)) editR
  let !edit1 = setAside editH
  let staged = [join (Map.lookup t rootsRec) | t ← recordTrees]
      d = freshCount edit1 staged
      replacedAll = Set.toAscList (editReplaced edit1)
      -- a preparation retires nothing: no reader reaches what it made, and what it replaced the committed roots still hold
      replacedRec = if isJust preparation then [] else replacedAll
      listN = length replacedRec
      needRetire = listN > 0
  if listN > maxListPages then refuse (Capacity (ListTooLarge listN maxListPages)) else pure ()
  -- a batch that is too big is refused for that before any page is taken for it, never for the room it would want on the disk
  let recPages = d + (if needRetire then 1 else 0)
      pagesFit pages = if pages > bdPages bounds then refuse (Capacity (TxnPagesExceeded pages (bdPages bounds))) else pure ()
  pagesFit recPages
  -- the backlog of retired pages is bounded: an ordinary plan that would add past it waits
  -- for a reader to release and for maintenance to reclaim
  if (cls == Ordinary || changesOrder) && toInteger (rRetiredPages roots) + toInteger listN > toInteger maxRetiredPages
    then refuse (Capacity (RetirementBacklog (fromIntegral (min (toInteger (maxBound ∷ Int)) (toInteger (rRetiredPages roots)))) listN))
    else pure ()
  if d == 0 && not needRetire && isNothing preparation
    then
      if next == hdr
        then pure Nothing
        else Just <$> headerOnly endBuild bounds ident roots cls cand version' edit1 (length writes)
    else
      let attempt rsv = do
            let m = recPages + rsv
            -- The supply.
            (mtake, bkEdit0) ← phase (carryFacts edit1 (planEdit bounds overlayBudgetBookkeeping win)) (takeSupply cfg roots m)
            tk ← maybe (refuse (Capacity (DiskFull (fromIntegral m) (freePool cfg roots + fromIntegral (length (rLoose roots))) (protectedFor cls)))) pure mtake
            let claim = fromIntegral m - fromIntegral (tkLoose tk) ∷ Word64
            if freePool cfg roots < claim + protectedFor cls
              then refuse (Capacity (DiskFull claim (freePool cfg roots) (protectedFor cls)))
              else pure ()
            let supply = tkPages tk
            (pagesRec, recNos, afterRec) ← assign ident edit1 staged supply
            (listPage, afterList) ← case (needRetire, afterRec) of
              (True, lp : more) → Right (Just lp, more)
              (True, []) → refuse (Integrity CorruptCounters)
              (False, _) → Right (Nothing, afterRec)
            let retireRoot0 = fmap Disk (rRetire roots)
                workRoot0 = fmap Disk (rWork roots)
            -- what a candidate replaces is the build's own page, free at once, or a page of the base, kept until the switch
            (own, bkEditP) ← if isJust preparation then foldM ownedBy ([], bkEdit0) replacedAll else pure ([], bkEdit0)
            let entries = case preparation of
                  Nothing → []
                  Just p →
                    [(privatePageKey PageMade pg, Nothing) | pg ← own]
                      ++ [(privatePageKey PageReplaced pg, Just privatePageMark) | pg ← replacedAll, pg `notElem` own]
                      ++ [(privatePageKey PageMade (PageNo n), Just privatePageMark) | (PageNo n, _) ← pagesRec]
                      ++ prepEntries p
                given = own ++ maybe [] prepReleased preparation
            (workRoot1, bkEditW) ← foldM writeEntry (workRoot0, bkEditP) entries
            (retireRoot1, bkEdit1) ← case listPage of
              Nothing → pure (retireRoot0, bkEditW)
              Just lp → do
                let (k, v) = encodeRetire version' (Retire lp (fromIntegral listN) 0)
                (entryRoot, entryEdit) ← phase bkEditW (insertKey TreeRetire retireRoot0 k v)
                -- every replaced page is indexed by its number under this entry's version; a page
                -- already indexed is owned by two entries
                -- each number is proven absent from the committed index first (a unit of its own: a checkpoint carries the proofs
                -- made), so that its insertion reads no neighbour
                proven ← proving bounds fp win FactNotIndexed notIndexed replacedRec entryEdit
                foldM (indexRetired version') (entryRoot, proven) replacedRec
            (freeRoot1, bkEdit2) ← phase bkEdit1 (consume (fmap Disk (rFree roots)) tk)
            -- the pages the allocator and retirement edit really needs, counted before any is numbered: more
            -- than the supply asks for a larger one (below), never a failed numbering
            let bkNeed = freshCount bkEdit2 [retireRoot1, freeRoot1, workRoot1]
            pagesFit (recPages + bkNeed)
            if bkNeed > length afterList then Left (OutMoreBookkeeping bkNeed (length afterList)) else pure ()
            (pagesBk, bkNos, slack) ← assign ident bkEdit2 [retireRoot1, freeRoot1, workRoot1] afterList
            let bkUsed = length pagesBk
            listPages ← traverse (\lp → encodeOut ident (Page TreeRetire 0 lp (List version' replacedRec))) (maybe [] pure listPage)
            let encoded = pagesRec ++ listPages ++ pagesBk
                written = length encoded
            -- No page may be overwritten that a committed or a pinned root still reaches,
            -- whatever the allocator's records say: the pages below the used space that this
            -- plan writes are each proven unreachable first.
            bkEdit3 ← provenFree bounds fp cfg roots pins win [pg | (pg@(PageNo n), _) ← encoded, n < rHw roots] bkEdit2
            if length recNos == length recordTrees then pure () else refuse (Integrity CorruptCounters)
            (retire', free', work') ← case bkNos of
              [a, b, c] → Right (a, b, c)
              _ → refuse (Integrity CorruptCounters)
            -- a page a build gives back is owned by nothing that outlives the transaction: no tree a reader can reach, no retirement entry, no
            -- other mark and no free extent
            releasedEdit ← case given of
              [] → Right bkEdit3
              _ → do
                mapM_ (\pg@(PageNo n) → if n >= rHw roots then refuse (Integrity (RetiredPageLive pg)) else Right ()) given
                proven ← unreachable bounds fp cfg roots {rPrivate = NoBuild} pins RetiredPageLive FactReleasable (soleMark own) win given bkEdit3
                (overlap, edit) ← phase proven (overlapOf (fmap Disk (rFree roots)) (Set.fromList (tkPages tk ++ rLoose roots)) given)
                maybe (Right edit) (refuse . Integrity . DoubleFree) overlap
            let replBk = Set.toAscList (editReplaced releasedEdit)
                recRoots = zip recordTrees recNos
                used = fromIntegral written ∷ Integer
                live' = toInteger (rLivePages roots) + used - toInteger listN - toInteger (length replBk) - toInteger (length given)
                retired' = toInteger (rRetiredPages roots) + toInteger listN
                freeTaken = sum [t | (_, _, t) ← tkExtents tk]
                free'' = toInteger (rFreePages roots) - toInteger freeTaken
                loose' = drop (tkLoose tk) (rLoose roots) ++ slack ++ replBk ++ given
            if live' < 0 || free'' < 0 then refuse (Integrity CorruptCounters) else pure ()
            if length loose' > looseCap then refuse (Capacity (LooseExceeded (length loose') looseCap)) else pure ()
            let next' =
                  sealRoots roots encoded $ (case preparation of Nothing → endBuild (withRecordRoots recRoots roots); Just p → prepared p finished' grown work' recRoots encoded)
                    { rVersion = version'
                    , rWork = work'
                    , rFree = free'
                    , rRetire = retire'
                    , rHeader = next
                    , rHw = rHw roots + tkBump tk
                    , rFreePages = fromInteger free''
                    , rLivePages = fromInteger live'
                    , rRetiredPages = fromInteger retired'
                    , rHeld = held'
                    , rFinished = if isJust preparation then rFinished roots else finished'
                    , rLoose = loose'
                    }
                windowN = windowSize win
                steps = editSteps edit1 + editSteps releasedEdit
                -- what a build's step stages beside a delta's writes: the outputs its candidate takes
                taken = case prepCandidate <$> preparation of
                  Just (CandidateTakes _ ws _ _) → length ws
                  _ → 0
            ram ← chargeFor bounds windowN (windowBytes win + windowProbesBytes win + editHeldFactBytes releasedEdit) (editFreshBytes edit1 + editFreshBytes releasedEdit) written (length writes + taken + markWrites + length entries) (length replacedAll + length replBk) m (windowReadFactBytes win)
            let measure =
                  Measure
                    { mPagesWritten = written
                    , mRecordPages = length pagesRec
                    , mBookkeepingPages = bkUsed
                    , mListPages = length listPages
                    , mReplacedRecord = listN
                    , mReplacedBookkeeping = length replBk
                    , mSlack = length slack
                    , mClaimed = fromIntegral claim
                    , mLooseTaken = tkLoose tk
                    , mReadSteps = steps
                    , mWindowPages = windowN
                    , mRam = ram
                    , mUpdates = dlUpdates cand
                    , mRecordWrites = length writes + markWrites
                    , mFreed = length given
                    , mFactBytes = editHeldFactBytes releasedEdit
                    , mOverlayBytes = editFreshBytes edit1 + editFreshBytes releasedEdit
                    }
            pure (Just (finishPlan ident cls (case staging of ApplyWrites _ → KindCandidate; _ → KindReclaim) base next' cand encoded measure expected version'))
          -- a short reserve is answered by a larger supply, a bounded number of times, then by a shrinkable
          -- capacity result: a legitimate batch is never reported as corruption
          retry ∷ Int → Int → P (Maybe Plan)
          retry fuel rsv = case attempt rsv of
            Left (OutMoreBookkeeping need had)
              | need > bdReserveMax bounds → refuse (Capacity (BookkeepingExceeded need (bdReserveMax bounds)))
              | fuel > 0 → retry (fuel - 1) (min (bdReserveMax bounds) (need + bookkeepingSlack))
              | otherwise → refuse (Capacity (BookkeepingExceeded need had))
            r → r
       in retry (3 ∷ Int) (bdReserve bounds)
  where
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0
    protectedFor Ordinary = reservePages
    protectedFor Maintenance = 0
    preparation = case staging of Prepare p → Just p; _ → Nothing
    marking = case staging of
      ApplyWrites marks → marks
      Prepare Preparation {prepCandidate = CandidateBegins _ marks} → marks
      Prepare Preparation {prepCandidate = CandidateTakes _ _ marks _} → marks
      _ → []
    changesOrder = case staging of FoldPending _ → True; _ → False
    candidate = case (preparation, rPrivate roots) of
      (Just _, Building _ next _) → Just next
      _ → Nothing
    ownedBy (own, edit) pg = do
      (mark, edit') ← phase edit (lookupKey TreeWork (fmap Disk (rWork roots)) (privatePageKey PageMade pg))
      Right (if isJust mark then pg : own else own, edit')
    -- the mark a page is given back under is the only owner it has left
    soleMark own pg = indexed roots (const (DoubleFree pg)) (DoubleFree pg) [k | k ← [minBound .. maxBound], k /= ownMark] pg
      where
        ownMark = if pg `elem` own then PageMade else fromMaybe PageMade (lookup pg deleted)
        deleted = [(pg', k) | Just p ← [preparation], (key, Nothing) ← prepEntries p, Just (k, pg') ← [privatePageOf (cfgUsablePages cfg) key]]
    writeEntry (root, edit) (key, value) = phase edit (maybe (deleteKey TreeWork root key) (insertKey TreeWork root key) value)
    -- the build after a step: a first one begins it, pinned to the committed roots, and one that empties the tree ends its cleanup
    unfinished (r, e) = (r, e, (0, 0))
    counted before change = case toInteger before + toInteger (change ∷ Int) of
      n | n < 0 → refuse (Integrity (RecordsContradict TreeTodo))
        | otherwise → Right (fromInteger n ∷ Word64)
    prepared p finished' grown work' recRoots encoded = roots
      { rPrivate = case (work', rPrivate roots) of
          (Nothing, _) → NoBuild
          -- a build begins pinned to the committed roots, with the marks its first step wrote into the candidate
          (_, NoBuild) → Building (case prepCandidate p of CandidateBegins request _ → request; _ → mempty) (pinsWith (refOf encoded) recRoots (pinsFrom roots)) Nothing
          (_, Building request next taken) → Building (case prepCandidate p of CandidateTakes _ _ _ (Just kept) → kept; _ → request) (pinsWith (refOf encoded) recRoots next) {pinFinished = finished'} (maybe taken (Just . counting) (prepTaken p))
          (_, ended) → ended
      }
      where
        counting = \case
          Opening → Opening
          Clearing n taken → Clearing (n + grown) taken
          Writing n taken → Writing (n + grown) taken
    refOf encoded page = RootRef page . pageCrcOf <$> lookup page encoded
    -- the number is not in the index the committed roots hold (a page already indexed is owned by two entries); the plan's own earlier
    -- insertions are of other numbers, so it is not in the plan's index either
    notIndexed pg edit = do
      (existing, edit') ← phase edit (lookupKey TreeRetire (fmap Disk (rRetire roots)) (retiredKey pg))
      case existing of
        Just _ → refuse (Integrity (DoubleFree pg))
        Nothing → Right edit'
    indexRetired ver (root, edit) pg = phase edit (insertAbsentKey TreeRetire root (retiredKey pg) (be64 ver))

-- | A plan that writes no page: the next header, and the roots as the change leaves them.
headerOnly ∷ (Roots → Roots) → Bounds → StoreIdentity → Roots → TxClass → Delta → Word64 → Edit → Int → P Plan
headerOnly change bounds ident roots cls cand version' edit writes = do
  let next = dlNext cand
      next' = change roots {rVersion = version', rHeader = next}
      win0 = editWindow edit
  ram ← chargeFor bounds (windowSize win0) (windowBytes win0 + windowProbesBytes win0 + editHeldFactBytes edit) 0 0 writes 0 0 (windowReadFactBytes win0)
  let measure =
        Measure 0 0 0 0 0 0 0 0 0 (editSteps edit) (windowSize win0) ram (dlUpdates cand) writes 0 (editHeldFactBytes edit) 0
  pure (finishPlan ident cls KindCandidate (dlBase cand) next' cand [] measure (hAuthority next) version')

-- | Plan one step of a preparation. It changes no committed record tree.
planPreparation ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → TxClass → Preparation → Window → Planned
planPreparation bounds cfg ident roots pins cls p win = case ownerDelta roots of
  Nothing → Refused (Invalid RevisionArithmetic)
  Just delta → planRecords bounds cfg ident roots pins (Prepare p) win cls delta

-- | The delta of a publication that changes no record: the store revision alone advances.
ownerDelta ∷ Roots → Maybe Delta
ownerDelta roots = do
  let hdr = rHeader roots
  next ← nextAuthority (hAuthority hdr) False False
  Just (Delta (hAuthority hdr) hdr {hAuthority = next} False False 0 [])

-- | Plan the end of a build without its candidate: what it made is given back by maintenance.
planDiscard ∷ Bounds → StoreIdentity → Roots → [Pins] → Window → Planned
planDiscard bounds ident roots pins win0 = settleAt bounds fp win $ do
  checkWindow bounds ident roots win
  version' ← maybe (refuse (Invalid VersionArithmetic)) pure (bumpWord (rVersion roots))
  delta ← maybe (refuse (Invalid RevisionArithmetic)) pure (ownerDelta roots)
  Just <$> headerOnly endBuild bounds ident roots Maintenance delta version' (planEdit bounds overlayBudgetRecord win) 0
  where
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0

-- | The room the boundary changes of a tree of them take.
heldIn ∷ Maybe Ref → Edit → P (Int, Edit)
heldIn root edit = phase edit (heldRoom root (maxPendingEntries + 1))

-- | The same as far as so many changes.
heldRoom ∷ Maybe Ref → Int → M Int
heldRoom root most = foldKeys TreePending root False BS.empty Nothing most (\room _ v → Right (room + maybe 1 (changeRoom . toInteger) (decodeBoundChange v))) 0

-- | Plan the switch to a complete candidate: its record roots and its header are published together, and the pages it replaced are
-- given back once no reader reaches them. The store revision is the committed one's successor, whatever maintenance advanced since.
planSwitch ∷ Bounds → StoreIdentity → Roots → [Pins] → Pins → Int → Header → Window → Planned
planSwitch bounds ident roots pins next grown hdr win0 = settleAt bounds fp win $ do
  checkWindow bounds ident roots win
  let base = hAuthority (rHeader roots)
      knows = authKnowledge (hAuthority hdr) /= authKnowledge base
  version' ← maybe (refuse (Invalid VersionArithmetic)) pure (bumpWord (rVersion roots))
  authority ← maybe (refuse (Invalid RevisionArithmetic)) pure (nextAuthority base True knows)
  -- what the header counts is what the candidate's records hold
  if hConsumed hdr == pinFinished next && toInteger (hBytes hdr) == toInteger (hBytes (rHeader roots)) + toInteger grown then pure () else refuse (Integrity (RecordsContradict TreeWork))
  if (authContent authority, authKnowledge authority) /= (authContent (hAuthority hdr), authKnowledge (hAuthority hdr)) then refuse (Invalid InconsistentRevisions) else pure ()
  let delta = Delta base hdr {hAuthority = authority} True knows 0 []
  (held', edit) ← heldIn (fmap Disk (pinRootOf TreePending next)) (planEdit bounds overlayBudgetRecord win)
  Just <$> headerOnly (switched held') bounds ident roots Ordinary delta version' edit 0
  where
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0
    switched held' r = (rootsFromPins next r) {rPrivate = Switched (rVersion roots), rHeld = held'}

finishPlan ∷ StoreIdentity → TxClass → PlanKind → Authority → Roots → Delta → [(PageNo, ByteString)] → Measure → Authority → Word64 → Plan
finishPlan ident cls kind base next' cand pages measure expected version' =
  Plan
    { plIdentity = PlanIdentity ident (version' - 1) base
    , plClass = cls
    , plKind = kind
    , plPages = pages
    , plNext = next'
    , plEffects =
        Effects
          { effTerrain = dlTerrain cand
          , effKnowledge = dlKnowledge cand
          , effFrontier = not (dlTerrain cand) && not (dlKnowledge cand)
          , effAuthority = expected
          , effVersion = version'
          }
    , plMeasure = measure
    , plWanted = sum (map wantedChange (dlWrites cand))
    }

-- | A write's change of the wanted chunks: one more, one fewer, or none.
wantedChange ∷ (RecordKey, Maybe Record) → Int
wantedChange = \case
  (KeyWanted _, Just _) → 1
  (KeyWanted _, Nothing) → -1
  _ → 0

-- | Number and encode a plan's new pages, one at a time.
assign ∷ StoreIdentity → Edit → [Maybe Ref] → [PageNo] → P ([(PageNo, ByteString)], [Maybe PageNo], [PageNo])
assign ident e roots supply = case assignPages (encodePage ident) e roots supply of
  Left (Invariant t) → refuse (Integrity (BrokenInvariant t))
  Left (Contradiction t) → refuse (Integrity (RecordsContradict t))
  Left (Bad err p) → refuse (Integrity (BadPage err p))
  Left _ → refuse (Integrity CorruptCounters)
  Right r → Right r

encodeOut ∷ StoreIdentity → Page → P (PageNo, ByteString)
encodeOut ident page = case encodePage ident page of
  Left err → refuse (Integrity (BadPage err (pgNo page)))
  Right bs → let PageNo no = pgNo page in no `seq` BS.length bs `seq` Right (PageNo no, bs)

-- | The counters of a root set agree with each other and with what they count, exactly:
-- @hw = live + retired + free + loose@, a tree that has no root holds no page of its kind, and
-- a tree that has one holds at least one. A counter re-sealed to a figure the other three
-- and the loose list contradict is corruption at the next plan, whatever its sign; a
-- consistent forgery across two of them (a transfer between classes) keeps the identity and
-- can only change capacity decisions, never which page is overwritten, which the ownership
-- proof decides from the trees.
checkCounters ∷ Roots → P ()
checkCounters roots = do
  let total = toInteger (rLivePages roots) + toInteger (rRetiredPages roots) + toInteger (rFreePages roots) + toInteger (length (rLoose roots))
  if total /= toInteger (rHw roots) then refuse (Integrity CorruptCounters) else pure ()
  if headerAgrees roots then pure () else refuse (Integrity CorruptCounters)
  if (rFree roots == Nothing) /= (rFreePages roots == 0) then refuse (Integrity CorruptCounters) else pure ()
  if (rRetire roots == Nothing) /= (rRetiredPages roots == 0) then refuse (Integrity CorruptCounters) else pure ()
  -- an ordinary plan refuses to add past the backlog bound and maintenance only lowers it, so a store a plan wrote never
  -- retires more pages than the bound: the size of the retirement tree (and its internal pages) rests on this and on
  -- the minimum fill every page keeps
  if rRetiredPages roots > fromIntegral maxRetiredPages then refuse (Integrity CorruptCounters) else pure ()
  -- the loose list is at most 'looseCap' numbers of the root set: the WHOLE list is validated here, at every plan and every
  -- maintenance transaction, before anything uses a piece of it (the supply takes its front, a spill its back, and the entries
  -- between stay loose and are supplied later): every page inside the used space and no page listed twice
  let loose = rLoose roots
  if length loose > looseCap then refuse (Integrity CorruptCounters) else pure ()
  case [pg | pg@(PageNo n) ← loose, n >= rHw roots] of
    (pg : _) → refuse (Integrity (SuppliedPageLive pg))
    [] → pure ()
  case [pg | (pg, cnt) ← Map.toList (Map.fromListWith (+) [(pg', 1 ∷ Int) | pg' ← loose]), cnt > 1] of
    (pg : _) → refuse (Integrity (SuppliedPageDoubleOwned pg))
    [] → pure ()

-- | The roots a transaction publishes, with the checksum each root page must carry: a root the transaction wrote carries
-- the checksum of the page it just encoded, a root it left alone keeps the one the root record already held.
sealRoots ∷ Roots → [(PageNo, ByteString)] → Roots → Roots
sealRoots before encoded next =
  next
    { rRootCrcs =
        rootCrcs
          [ (t, c)
          | t ← allTrees
          , Just no ← [rootOf next t]
          , Just c ← [maybe (lookup t (crcList (rRootCrcs before))) (Just . pageCrcOf) (lookup no encoded)]
          ]
    }

checkWindow ∷ Bounds → StoreIdentity → Roots → Window → P ()
checkWindow bounds ident roots win = do
  if windowIdentity win /= ident then refuse (Stale ForeignWindow) else pure ()
  if windowVersion win /= rVersion roots then refuse (Stale (StaleWindow (windowVersion win) (rVersion roots))) else pure ()
  if windowSize win > bdWindowPages bounds then refuse (Capacity (WindowExceeded (windowSize win) (bdWindowPages bounds))) else pure ()
  if windowBytes win > bdWindowBytes bounds then refuse (Capacity (WindowBytesExceeded (windowBytes win) (bdWindowBytes bounds))) else pure ()
  if windowProbeCount win > maxWindowProbes then refuse (Capacity (ProbesExceeded (windowProbeCount win) maxWindowProbes)) else pure ()

bumpWord ∷ Word64 → Maybe Word64
bumpWord w = if w == maxBound then Nothing else Just (w + 1)

nextAuthority ∷ Authority → Bool → Bool → Maybe Authority
nextAuthority (Authority arena (Revision c) (Revision k) (Revision s)) terrain knowledge = do
  c' ← if terrain then bumpWord c else Just c
  k' ← if knowledge then bumpWord k else Just k
  s' ← bumpWord s
  Just (Authority arena (Revision c') (Revision k') (Revision s'))

-- | Whether this format can hold one write of a delta: the record it writes has a form in this store ('storableRecord'). Every
-- kind of key has one, and so every deletion.
storableDelta ∷ RunCells → (RecordKey, Maybe Record) → Bool
storableDelta cells (_, mr) = maybe True (storableRecord cells) mr

-- | Whether the version a delta leads to can hold the record one of its writes leaves, whatever its kind, by the rule its reads hold every
-- record to ('recordAllowed'): no plan publishes a record its own reader would refuse, as one naming a void born after the version that
-- holds it, a replacement-only run before the history records a replacement, or a rebuilt node in a history that holds no closure. A
-- deletion leaves nothing to hold.
heldBy ∷ Header → (RecordKey, Maybe Record) → Bool
heldBy next (key, mr) = maybe True (recordAllowed next key) mr

-- | Whether the history a delta leads to can hold what one of its writes names that only a closure makes.
madeHere ∷ Header → (RecordKey, Maybe Record) → Bool
madeHere next (key, mr) = hRebuilt next || not (keyNamed key || maybe False recordNamed mr)
  where
    named = \case RebuiltNode {} → True; _ → False
    keyNamed = \case KeyLink node → named node; KeyArea _ → True; _ → False
    recordNamed = \case
      RecChild node → named node
      RecArea _ _ → True
      RecTodo (Todo _ done) → done == 0
      r → maybe False (maybe False named . rvOrigin . snd) (recordRun r)

-- | The writes of a candidate in key order, the last write of a key winning, each
-- checked to be a record its key can hold.
canonicalWrites ∷ RunCells → [(RecordKey, Maybe Record)] → P [(RecordKey, Maybe Record)]
canonicalWrites cells ws = do
  let m = Map.fromList ws
  mapM_ check (Map.toList m)
  Right (Map.toAscList m)
  where
    -- A write the pages cannot represent (an exact cell the palette does not assign, exact corner contents the store refuses) has no
    -- form, and one its key cannot hold never round-trips through the codec: each is refused here, never written as something else.
    check (k, mr) = do
      case decodeKey (treeOfKey k) (encodeKey k) of
        Just k' | k' == k → Right ()
        _ → refuse (Invalid (MalformedWrite k))
      case mr of
        Just r | not (storableRecord cells r) → refuse (Invalid UnsupportedRecordKind)
        Just r → case decodeValue cells k (encodeValue cells r) of
          Just r' | r' == r → Right ()
          _ → refuse (Invalid (MalformedWrite k))
        Nothing → Right ()

-- | Apply the writes of a delta in key order, and the changes they make to how many records name each boundary. The last part is the change
-- in how many finished obligations there are and, in a history with a closure, in the accounted bytes of the records.
applyWrites ∷ RunCells → Bool → Edit → RecordRoots → [(RecordKey, Maybe Record)] → P (RecordRoots, Edit, (Int, Int))
applyWrites cells rebuilt edit0 roots0 writes = do
  (roots1, edit1, changes, finished) ← foldM one (roots0, edit0, Map.empty, (0, 0)) writes
  (\(roots2, edit2) → (roots2, edit2, finished)) <$> holdChanges (length writes > maxEditWrites) (Map.toAscList (Map.filter (/= 0) changes)) roots1 edit1
  where
    isFinished = \case Just (RecTodo (Todo _ 0)) → 1; _ → 0 ∷ Int
    one (roots, edit, changes, (finished, grown)) (key, mrec) = do
      let tree = treeOfKey key
          root = join (Map.lookup tree roots)
          kb = encodeKey key
      -- an obligation names no boundary, and only a history with a closure finishes one before its turn
      (before, edit1) ← if tree == TreeTodo && not rebuilt then Right (Nothing, edit) else phase edit (lookupKeyWith True tree root kb)
      old ← case before of
        Nothing → Right Nothing
        Just v → maybe (refuse (Integrity (RecordsContradict tree))) (Right . Just) (decodeValue cells key v)
      (root', edit2) ← phase edit1 (if tree == TreeTodo && not rebuilt then maybe (deleteKey tree root kb) (insertKey tree root kb . encodeValue cells) mrec else writeKnown tree root kb before (encodeValue cells <$> mrec)) >>= \(r, e) → case key of
        KeyArea lower → indexArea lower old mrec (r, e)
        _ → Right (r, e)
      let named = maybe [] (recordBounds key)
          count by m (kind, axis, v) = Map.insertWith (+) (encodeBound kind axis v) by m
          changes' = foldl' (count (-1)) (foldl' (count 1) changes (named mrec)) (named old)
          size = maybe 0 (Discovery.entryBytes key)
          totals@(finished', grown') = (finished + isFinished mrec - isFinished old, grown + size mrec - size old)
      foldr seq () changes' `seq` finished' `seq` grown' `seq` Right (Map.insert tree root' roots, edit2, changes', totals)

-- | Mark the regions an explicit edit changes a cell of: each region's mark is looked up, and written where there is none. A mark is
-- never deleted while the arena is open, so a region marked once stays marked. The roots, the edit and how many marks were written.
-- A value under a mark's key that is not a mark's contradicts the records.
markRegions ∷ [RegionCoord] → RecordRoots → Edit → P (RecordRoots, Edit, Int)
markRegions regions roots0 edit0 = foldM mark (roots0, edit0, 0) (Set.toAscList (Set.fromList regions))
  where
    mark (roots, edit, n) region = do
      let root = join (Map.lookup TreeLinks roots)
          kb = markKey region
      (before, edit1) ← phase edit (lookupKeyWith True TreeLinks root kb)
      case before of
        Just v
          | isJust (decodeMarkValue v) → Right (roots, edit1, n)
          | otherwise → refuse (Integrity (RecordsContradict TreeLinks))
        Nothing → do
          (root', edit2) ← phase edit1 (insertAbsentKey TreeLinks root kb markValue)
          Right (Map.insert TreeLinks root' roots, edit2, n + 1)

-- | Move an area's entries in the boundary order to where its new ends put them. Only a closure writes an area.
indexArea ∷ TileCoord → Maybe Record → Maybe Record → (Maybe Ref, Edit) → P (Maybe Ref, Edit)
indexArea lower old new start = case (upperOf old, upperOf new) of
  (before, after) | before == after → Right start
  (before, after) → do
    removed ← foldM (apply False) start (maybe [] entries before)
    foldM (apply True) removed (maybe [] entries after)
  where
    upperOf = \case Just (RecArea upper _) → Just upper; _ → Nothing
    entries upper = let (classKey, cells) = areaEntries lower upper in Left classKey : map Right cells
    apply add (root, edit) = \case
      Right (k, v) → phase edit (if add then insertKey TreeOrder root k v else deleteKey TreeOrder root k)
      Left classKey → do
        (held, edit1) ← phase edit (lookupKeyWith True TreeOrder root classKey)
        count ← countAfter held (if add then 1 else -1)
        phase edit1 (maybe (deleteKey TreeOrder root classKey) (insertKey TreeOrder root classKey) count)

-- | The count the boundary order holds after a change, 'Nothing' for none. A count that cannot take the change is refused.
countAfter ∷ Maybe ByteString → Integer → P (Maybe ByteString)
countAfter held change = do
  count ← maybe (Right 0) (maybe contradiction Right . decodeBoundCount) held
  case toInteger count + change of
    0 → Right Nothing
    now
      | not (within BoundaryCount now) → contradiction
      | otherwise → Right (Just (encodeBoundCount (fromInteger now)))
  where
    contradiction = refuse (Integrity (RecordsContradict TreeOrder))

-- | The record trees' roots while a plan stages them.
type RecordRoots = Map.Map TreeId (Maybe Ref)

-- | Add changes of boundary counts to those held, which are one leaf. An explicit edit that finds no room waits for maintenance. A
-- batch is larger than one, and can shrink: it writes everything held into the boundary order itself.
holdChanges ∷ Bool → [(ByteString, Int)] → RecordRoots → Edit → P (RecordRoots, Edit)
holdChanges _ [] roots edit = Right (roots, edit)
holdChanges batch changes roots edit0 = do
  (held, edit) ← heldChanges roots edit0
  let after = Map.filter (/= 0) (Map.unionWith (+) (Map.fromAscList held) (Map.fromList (map (fmap toInteger) changes)))
      room = sum (map changeRoom (Map.elems after))
  if room <= maxPendingEntries
    then keepChanges (Map.toAscList after) roots edit
    else if batch then foldM foldChange (roots, edit) (Map.toAscList after) >>= uncurry (keepChanges []) else refuse (Capacity (UpkeepExceeded room maxPendingEntries))

-- | Fold the first changes held into the boundary order.
foldPending ∷ Int → Edit → RecordRoots → P (RecordRoots, Edit)
foldPending n edit0 roots0 = do
  (held, edit) ← heldChanges roots0 edit0
  foldM foldChange (roots0, edit) (take n held) >>= uncurry (keepChanges (drop n held))

-- | The changes held, in key order.
heldChanges ∷ RecordRoots → Edit → P ([(ByteString, Integer)], Edit)
heldChanges roots edit0 = do
  (held, edit) ← phase edit0 (foldKeys TreePending (join (Map.lookup TreePending roots)) False BS.empty Nothing (maxPendingEntries + 1) change [])
  Right (reverse held, edit)
  where
    change held k v = case decodeBoundChange v of
      Just n → let !c = toInteger n in Right ((k, c) : held)
      Nothing → Left (Contradiction TreePending)

-- | Hold these changes and no others.
keepChanges ∷ [(ByteString, Integer)] → RecordRoots → Edit → P (RecordRoots, Edit)
keepChanges changes roots edit0 = do
  (root, edit) ← phase edit0 (replaceLeaf TreePending (join (Map.lookup TreePending roots)) (map (fmap (encodeBoundChange . fromInteger)) changes))
  Right (Map.insert TreePending root roots, edit)

-- | Make one change in the boundary order.
foldChange ∷ (RecordRoots, Edit) → (ByteString, Integer) → P (RecordRoots, Edit)
foldChange (roots, edit0) (key, change) = do
  let root = join (Map.lookup TreeOrder roots)
  (before, edit1) ← phase edit0 (lookupKeyWith True TreeOrder root key)
  after ← countAfter before change
  (order, edit2) ← phase edit1 (writeKnown TreeOrder root key before after)
  Right (Map.insert TreeOrder order roots, edit2)

-- | Write a key whose value the plan has just looked up, as 'insertKey' and 'deleteKey' do.
writeKnown ∷ TreeId → Maybe Ref → ByteString → Maybe ByteString → Maybe ByteString → M (Maybe Ref)
writeKnown tree root key before after
  | before == after = pure root
  | otherwise = maybe (deleteKey tree root key) (insertAbsentKey tree root key) after

-- | One thing maintenance has to do.
data Duty
  = -- | More boundary changes are held than leave room for an edit: fold some, under the next authority. Not while a build is prepared: a fold
    -- would change what it is pinned to, and one begins only with room in the changes held for any edit that ends it.
    FoldChanges !Authority
  | -- | The loose list is past its soft cap: hand its excess to the allocator.
    SpillLoose
  | -- | A build ended: give back its pages of this kind.
    GiveBack !PrivatePage
  | -- | What the switch at this version replaced is kept until no reader may reach it.
    AwaitReaders !Word64
  | -- | Retired pages are left to reclaim.
    ReclaimRetired
  deriving stock (Eq, Show)

-- | What maintenance has to do, first things first: the one definition both of whether it is owed and of what it plans next. A loose list past
-- its soft cap is drained before a build's pages are added to it; a fold takes at least what it adds. The first argument is the most boundary
-- changes that may stay held: 'pendingSoftCap', or 'functionHeldCap' where three cells of function ground wait to begin.
maintenanceDuties ∷ Int → Roots → [Pins] → [Duty]
maintenanceDuties most roots pins =
  [FoldChanges next | rHeld roots > most, not building, Just next ← [nextAuthority (hAuthority (rHeader roots)) False False]]
    ++ [SpillLoose | length (rLoose roots) > looseSoftCap]
    ++ case rPrivate roots of
      Discarded → [GiveBack PageMade]
      Switched v
        | all ((> v) . pinVersion) pins → [GiveBack PageReplaced]
        | otherwise → [AwaitReaders v]
      _ → []
    ++ [ReclaimRetired | rRetiredPages roots > 0]
  where
    building = case rPrivate roots of Building {} → True; _ → False

-- | Plan one maintenance transaction: the first duty. A fold the retirement backlog has no room for waits for a reclamation, as an edit does.
-- With no duty the retirement tree is still looked at, so one that holds an entry the roots do not count is found.
planMaintenancePinned ∷ Bounds → Int → StoreConfig → StoreIdentity → Roots → [Pins] → Window → Planned
planMaintenancePinned bounds most cfg ident roots pins win0 = case listToMaybe (maintenanceDuties most roots pins) of
  Just (FoldChanges next) → case smaller (folded next) of
    Refused (Capacity (RetirementBacklog _ _)) → reclaim
    planned → planned
  Just SpillLoose → reclaim
  Just (GiveBack kind) → smaller (drain kind)
  Just (AwaitReaders v) → case reclaim of
    -- a reader is all that keeps the pages a switch replaced
    NoWork → BlockedByReader v (minimum (map pinVersion pins))
    planned → planned
  Just ReclaimRetired → reclaim
  Nothing → reclaim
  where
    reclaim = planReclaimPinned bounds cfg ident roots pins win0
    units = min foldUnitEntries (windowWorkAtLeast 1 win0)
    drain kind = case firstKeys of
      Left out → settleAt bounds fp win (Left out)
      Right keys → planPreparation bounds cfg ident roots pins Maintenance (Preparation CandidateKept [(k, Nothing) | k ← keys] Nothing [pg | k ← keys, Just (kind', pg) ← [privatePageOf (cfgUsablePages cfg) k], kind' == kind]) win0
    firstKeys = do
      checkWindow bounds ident roots win
      fst <$> phase (planEdit bounds overlayBudgetRecord win) (reverse <$> foldKeys TreeWork (fmap Disk (rWork roots)) False BS.empty Nothing units (\keys k _ → Right (k : keys)) [])
    folded next =
      planRecords bounds cfg ident roots pins (FoldPending units) win0 Maintenance $
        Delta (hAuthority (rHeader roots)) (rHeader roots) {hAuthority = next} False False 0 []
    -- a batch past a bound is planned again with half the work
    smaller = \case
      Refused why | shrinkable why, units > 1 → Checkpoint (Facts fp [FactChunk (units `div` 2)] noReadFacts)
      other → other
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0

-- | A plan's RAM charge at its worst, by the SAME builder that charges a real plan ('ramFor') applied to worst-case arguments: the
-- window at its page and byte limits with every probe it may hold, the overlay at its worst, the supply and the lists at theirs,
-- and the given pages written, record writes and read facts (bytes). Every worst case the suite and the admission state (the
-- worst transaction, the minimum removal, the smallest unit of discovery) is this function at its own arguments, never a parallel
-- sum, so a term the charge gains is in every one of them by construction.
worstChargeWith ∷ Int → Int → Int → RamCharge
worstChargeWith written writes factsB =
  ramFor maxWindowPages (maxWindowBytes + worstOwnershipBytes + maxProofFacts * factBytes + maxMemoBytes) (overlayWorstFor written) written writes (maxListPages + bookkeepingReserve) maxClaimPages factsB

-- | The worst charge a plan may carry, the one the admission sizes its accounts from ('Hetoimasia.Terrain.Runtime.Store.Admission'):
-- at the format's bounds, with up to three record writes for each of the 64 updates of a batch and the read facts at their ceiling.
worstPlanCharge ∷ RamCharge
worstPlanCharge = worstChargeWith maxTxnPages (3 * maxBatchUpdates) maxReadFactBytes

-- | Each component of a charge, with the most the bounds allow it. A plan charged more of one is refused ('TxnRamExceeded'): the admission
-- funds exactly what it was sized for, so a plan the configuration could never hold is a typed refusal, never a credit no account can hold.
componentCharges ∷ Bounds → RamCharge → [(Int, Int)]
componentCharges bounds r = [(f r, f (bdWorst bounds)) | f ← [ramIoBuffers, ramDecodedCopies, ramKeys, ramScratch, ramPagePins, ramRootControl, ramContinuation]]

-- | The ONE way a plan gets its RAM charge: made by 'ramFor' and held to the bounds, whatever kind of plan it is (a candidate, a
-- header-only candidate whose writes are all no-ops, a reclamation). It is refused ('TxnRamExceeded') when the total
-- is past 'bdRamBytes' or any component is past 'bdWorst', with the figure that is and its limit. Every site that builds a 'Measure' takes its charge from here, so
-- a new kind of plan cannot reach the admission unchecked.
chargeFor ∷ Bounds → Int → Int → Int → Int → Int → Int → Int → Int → P RamCharge
chargeFor bounds windowN windowB overlayB written writes replaced supplyN factsB
  | (need, limit) : _ ← filter (uncurry (>)) ((ramTotal ram, bdRamBytes bounds) : componentCharges bounds ram) = refuse (Capacity (TxnRamExceeded need limit))
  | otherwise = pure ram
  where
    ram = ramFor windowN windowB overlayB written writes replaced supplyN factsB

-- | The RAM a plan of the given window, overlay, pages, writes, replaced pages, supply and read facts reserves. The scratch term holds,
-- beside the page sets and the lists, the buffers of a certified replacement's two floods ('certificateScratchBytes'): a term of EVERY
-- plan's charge, so the worst charge, the minimum edit's and the accounts the admission sizes from it all hold it by construction.
ramFor ∷ Int → Int → Int → Int → Int → Int → Int → Int → RamCharge
ramFor windowN windowB overlayB written writes replaced supplyN factsB =
  RamCharge
    { ramIoBuffers = written * writtenPageBytes
    , ramDecodedCopies = windowB + overlayB
    , ramKeys = writes * writeRetainedBytes
    , ramScratch = replaced * pageSetElemBytes + supplyN * pageListCellBytes + 4096 + certificateScratchBytes + parsedNodesBytes
    , ramPagePins = windowN * 16
    , ramRootControl = rootRecordBytes + activeRecordBytes + headerBytes
    , ramContinuation = 1024 + fingerprintBytes + windowN * 8 + factsB
    }

-- ---------------------------------------------------------------------------
-- Reclamation

-- | Plan the reclamation of the oldest retirement entry's pages. @oldest@ is the
-- oldest pinned reader version, if any reader is pinned.
planReclaim ∷ StoreConfig → StoreIdentity → Roots → Maybe Word64 → Window → Planned
planReclaim = planReclaimWith standardBounds

-- | 'planReclaim' under given bounds.
planReclaimWith ∷ Bounds → StoreConfig → StoreIdentity → Roots → Maybe Word64 → Window → Planned
planReclaimWith bounds cfg ident roots = reclaimWith bounds cfg ident roots []

-- | 'planReclaimWith' with the readers' pinned roots: the oldest pinned version is
-- theirs, and a page the entry names is also proven unreachable from each of them.
planReclaimPinned ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Window → Planned
planReclaimPinned bounds cfg ident roots pins = reclaimWith bounds cfg ident roots pins (if null pins then Nothing else Just (minimum (map pinVersion pins)))

reclaimWith ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Maybe Word64 → Window → Planned
reclaimWith bounds cfg ident roots pins oldest win0 = case reclaimM of
  Left (OutNeed p fs) → needed bounds fp win p fs
  Left (OutProbes ps) → PendingProbes ps
  Left (OutRefuse r) → Refused r
  Left (OutMoreBookkeeping n most) → Refused (Capacity (BookkeepingExceeded n most))
  Left (OutCheckpoint f) → Checkpoint f
  Right r → r
  where
    total = cfgTotalPages cfg
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0
    reclaimM ∷ P Planned
    reclaimM = do
      checkWindow bounds ident roots win
      checkCounters roots
      version' ← maybe (refuse (Invalid VersionArithmetic)) pure (bumpWord (rVersion roots))
      let retireRoot = fmap Disk (rRetire roots)
      (firstEntry, e0) ← phase (planEdit bounds overlayBudgetBookkeeping win) (ceilKey TreeRetire False retireRoot BS.empty)
      -- a loose list past its soft cap is drained FIRST, whatever else is outstanding (an entry a reader holds, no entry at
      -- all): the transaction only inserts into the allocator tree, so it never answers that the loose list is full and
      -- it always lowers it
      if length (rLoose roots) > looseSoftCap
        then Planned <$> tryChunk Nothing version' (planEdit bounds overlayBudgetBookkeeping win) 0
        else case firstEntry of
        Nothing → pure NoWork
        -- the retired-page index sorts after every entry (its tag is above the entries'): no entry key first means none left
        Just (k, _) | not (isRetireEntryKey k) → pure NoWork
        Just (k, v) → do
          (e, ret) ← maybe (refuse (Integrity MalformedRetirement)) pure (decodeRetire total k v)
          if e > rVersion roots then refuse (Integrity MalformedRetirement) else pure ()
          case oldest of
            Just o | o < e → pure (BlockedByReader e o)
            _ → do
              let PageNo lp0 = retList ret
              -- the list lies inside the used space, like every page the store ever numbered
              if lp0 >= rHw roots then refuse (Integrity MalformedRetirement) else pure ()
              page ← case windowPage (retList ret) win of
                Nothing → Left (OutNeed (PageNo lp0) [])
                Just p → Right p
              -- the list is the one this entry's version stamped, with the pages it counts
              ps ← case pgBody page of
                List stamp xs | pgTree page == TreeRetire && stamp == e && length xs == fromIntegral (retCount ret) → Right xs
                _ → refuse (Integrity MalformedRetirement)
              let (prefix, remaining) = splitAt (fromIntegral (retDone ret)) ps
              attempt e ret prefix remaining version' e0 (chunkSizes (length remaining))
    -- A page a retirement entry names must be a record-tree page no committed or pinned
    -- tree reaches any more: it lies inside the used space, is classified as a record
    -- page (never a list page, a bookkeeping page or nothing) and is not the page the path
    -- of its own first key leads to in any tree that could still be read. A forged entry
    -- naming a live root, a shared live subtree, a bookkeeping page, a list page or a page a
    -- reader still pins (its version lowered past the reader) is corruption.
    notLive pages edit0 = do
      mapM_ (\pg@(PageNo n) → if n >= rHw roots then refuse (Integrity (RetiredPageLive pg)) else Right ()) pages
      let unproven = [pg | pg ← pages, not (windowKnows (FactRetirable pg) win)]
      case [pg | pg ← unproven, isNothing (windowProbeOf pg win)] of
        missing@(_ : _) → Left (OutProbes missing)
        [] → Right ()
      mapM_
        ( \pg → case windowProbeOf pg win of
            Just (ProbeTree t _ _) | isRecordTree t → Right ()
            _ → refuse (Integrity (RetiredPageLive pg))
        )
        unproven
      unreachable bounds fp cfg roots pins RetiredPageLive FactRetirable (\pg → marked roots (RetiredPageLive pg) (owningMarks roots) pg) win pages edit0
    attempt _ _ _ _ _ _ [] = refuse (Integrity MalformedRetirement)
    attempt e ret prefix remaining version' edit (c : cs) = case tryChunk (Just (e, ret, prefix, remaining)) version' edit c of
      Right plan → Right (Planned plan)
      -- ONE RULE for a smaller chunk (a chunk past the memo budget, or any other shrinkable refusal): it is taken through a CHECKPOINT that
      -- publishes the reduced work limit ('FactChunk', applied by 'windowCheckpoint') and releases every memo the window holds, and the next
      -- call starts there, in a fresh window, so the memos a plan holds have one owner and the budget and the charge see all of them
      Left (OutRefuse why) | (c' : _) ← cs, tooBig why → Left (OutCheckpoint (Facts fp [FactChunk c'] noReadFacts))
      Left o → Left o
    -- a page reclaimed already is absent from the index, or was reused since and retired again under
    -- a newer version (its list keeps the number): only an index record under this entry's own version,
    -- or an older one, says the page was skipped
    goneFromIndex ver root pg edit = do
      (mv, edit') ← phase edit (lookupKey TreeRetire root (retiredKey pg))
      case mv of
        Just v | heldAt Version Be64 v 0 <= ver → refuse (Integrity (RetiredIndexMismatch pg))
        _ → Right edit'
    unindexRetired ver (root, edit) pg = do
      (mv, edit1) ← phase edit (lookupKeyWith True TreeRetire root (retiredKey pg))
      if fmap (\v → heldAt Version Be64 v 0) mv /= Just ver then refuse (Integrity (RetiredIndexMismatch pg)) else pure ()
      phase edit1 (deleteKey TreeRetire root (retiredKey pg))
    tooBig = shrinkable
    chunkSizes n = let top = min n (min maxReclaimPages (windowWorkAtLeast maintenanceUnitPages win)) in takeWhile (>= maintenanceUnitPages) (iterate (`div` 2) top)
    -- One maintenance transaction: the first @c@ pages of an entry's list freed, or (no entry) only the loose pages
    -- handed to the allocator tree. The latter strictly lowers the loose list: it only inserts into the allocator tree,
    -- its pages come from the loose list itself, and a transaction without deletes replaces no more pages than it
    -- writes.
    tryChunk mEntry version' edit c = do
      let (e, ret, prefix, remaining) = fromMaybe (0, Retire (PageNo 0) 0 0, [], []) mEntry
          hasEntry = isJust mEntry
          freed = take c remaining
          m = if hasEntry then bdReserve bounds + 4 * c else bdReserveMax bounds
          lp = retList ret
          done' = fromIntegral (retDone ret) + c
          finished = hasEntry && done' == fromIntegral (retCount ret)
      (mtake, bkEdit0) ← phase edit (takeSupply cfg roots m)
      tk ← maybe (refuse (Capacity (DiskFull (fromIntegral m) (freePool cfg roots + fromIntegral (length (rLoose roots))) 0))) pure mtake
      let claim = fromIntegral m - fromIntegral (tkLoose tk) ∷ Word64
      if freePool cfg roots < claim then refuse (Capacity (DiskFull claim (freePool cfg roots) 0)) else pure ()
      -- nothing a plan frees may still be reachable from a committed tree
      bkEditL ← notLive freed bkEdit0
      -- the excess of a long loose list goes to the allocator tree with the pages this transaction frees
      let looseAll = rLoose roots
          excess = min maxSpillPages (max 0 (length looseAll - looseSoftCap))
          spill = drop (length looseAll - excess) looseAll
          looseKept = take (length looseAll - excess) looseAll
      -- nothing a plan frees may already be free, loose or claimed by this plan's own supply
      (overlap, bkEditA) ← phase bkEditL (overlapOf (fmap Disk (rFree roots)) (Set.fromList (tkPages tk ++ rLoose roots)) freed)
      case overlap of
        Just pg → refuse (Integrity (DoubleFree pg))
        Nothing → Right ()
      -- a spilled page is loose, so it is not in the supply (the supply is far shorter than what is kept), and it
      -- must not already be a free extent
      (spillOverlap, bkEditS0) ← phase bkEditA (overlapOf (fmap Disk (rFree roots)) Set.empty spill)
      case spillOverlap of
        Just pg → refuse (Integrity (DoubleFree pg))
        Nothing → Right ()
      -- a page handed to the allocator is proven like a page the plan writes: inside the used space, distinct from the
      -- others and the supply, and unreachable from every committed and pinned tree, not owned by a retirement entry
      -- and not a free extent (a loose entry that names live data publishes it as free otherwise)
      mapM_ (\pg@(PageNo n) → if n >= rHw roots then refuse (Integrity (SuppliedPageLive pg)) else Right ()) spill
      case [pg | (pg, cnt) ← Map.toList (Map.fromListWith (+) [(pg', 1 ∷ Int) | pg' ← spill ++ tkPages tk]), cnt > 1] of
        (pg : _) → refuse (Integrity (SuppliedPageDoubleOwned pg))
        [] → Right ()
      bkEditS ← provenFree bounds fp cfg roots pins win spill bkEditS0
      (freeRoot1, bkEdit1) ← phase bkEditS (consume (fmap Disk (rFree roots)) tk)
      (freed1, bkEdit2) ← phase bkEdit1 (insertFreed (rHw roots) freeRoot1 (freed ++ spill))
      freeRoot2 ← case freed1 of
        Left p → refuse (Integrity (DoubleFree p))
        Right r → Right r
      let retireRoot = fmap Disk (rRetire roots)
      -- every page this entry frees is indexed under this entry's version, and leaves the
      -- index as it leaves the entry: an entry that names a page that is not retired under it
      -- (a forged list or a lowered version) is refused before anything is freed
      (retireRootI, bkEditI0) ← foldM (unindexRetired e) (retireRoot, bkEdit2) freed
      -- the pages the progress field says were reclaimed must be gone from the index, or a forged field would
      -- drop a page from the obligation for good. Every transaction checks the last 'maxReclaimPages' of them,
      -- so its window never depends on how much of the entry was consumed before (a transaction of one page
      -- needs a window bounded by the tree heights, never by the history of the entry): a field forged forward
      -- skips the pages in front of its new value, which lie inside those pages (the skipped pages are all
      -- still indexed when a jump is longer than the span checked, and are all inside it when it is shorter),
      -- so the first transaction after the forgery refuses it; a field forged backward asks for a page that is
      -- no longer indexed under the entry, which unindexing refuses
      bkEditI ← proving bounds fp win (FactGone e) (goneFromIndex e retireRoot) (drop (length prefix - maxReclaimPages) prefix) bkEditI0
      (retireRoot1, bkEdit3) ←
        if not hasEntry
          then pure (retireRootI, bkEditI)
          else
            if finished
              then phase bkEditI (deleteKey TreeRetire retireRootI (versionKey e))
              else
                let (k', v') = encodeRetire e (ret {retDone = fromIntegral done' ∷ Word16})
                 in phase bkEditI (insertKey TreeRetire retireRootI k' v')
      -- counted before any page is numbered: more than the supply holds is a shrinkable capacity result
      -- (a smaller chunk frees fewer pages), never a failed numbering
      let bkNeed = freshCount bkEdit3 [retireRoot1, freeRoot2]
      if bkNeed > length (tkPages tk) then refuse (Capacity (BookkeepingExceeded bkNeed (length (tkPages tk)))) else pure ()
      if bkNeed > bdPages bounds then refuse (Capacity (TxnPagesExceeded bkNeed (bdPages bounds))) else pure ()
      (encoded, bkNos, slack) ← assign ident bkEdit3 [retireRoot1, freeRoot2] (tkPages tk)
      let bkUsed = length encoded
      -- the pages this maintenance writes are as unreachable as any other plan's
      bkEdit4 ← provenFree bounds fp cfg roots pins win [pg | (pg@(PageNo n), _) ← encoded, n < rHw roots] bkEdit3
      (retire', free') ← case bkNos of
        [a, b] → Right (a, b)
        _ → refuse (Integrity CorruptCounters)
      let replBk = Set.toAscList (editReplaced bkEdit4 `Set.union` (if finished then Set.singleton lp else Set.empty))
          written = bkUsed
          freeTaken = sum [t | (_, _, t) ← tkExtents tk]
          live' = toInteger (rLivePages roots) + toInteger written - toInteger (length replBk)
          retired' = toInteger (rRetiredPages roots) - toInteger c
          free'' = toInteger (rFreePages roots) - toInteger freeTaken + toInteger c + toInteger (length spill)
          loose' = drop (tkLoose tk) looseKept ++ slack ++ replBk
      if live' < 0 || retired' < 0 || free'' < 0 then refuse (Integrity CorruptCounters) else pure ()
      if length loose' > looseCap then refuse (Capacity (LooseExceeded (length loose') looseCap)) else pure ()
      let hdr = rHeader roots
          base = hAuthority hdr
      expected ← maybe (refuse (Invalid RevisionArithmetic)) pure (nextAuthority base False False)
      let next' =
            sealRoots roots encoded $ roots
              { rVersion = version'
              , rRetire = retire'
              , rFree = free'
              , rHeader = hdr {hAuthority = expected}
              , rHw = rHw roots + tkBump tk
              , rFreePages = fromInteger free''
              , rLivePages = fromInteger live'
              , rRetiredPages = fromInteger retired'
              , rLoose = loose'
              }
          windowN = windowSize win
      ram ← chargeFor bounds windowN (windowBytes win + windowProbesBytes win + editHeldFactBytes bkEdit4) (editFreshBytes bkEdit4) written 0 (length replBk + c) m (windowReadFactBytes win)
      let measure =
            Measure
              { mPagesWritten = written
              , mRecordPages = 0
              , mBookkeepingPages = bkUsed
              , mListPages = 0
              , mReplacedRecord = 0
              , mReplacedBookkeeping = length replBk
              , mSlack = length slack
              , mClaimed = fromIntegral claim
              , mLooseTaken = tkLoose tk
              , mReadSteps = editSteps bkEdit4
              , mWindowPages = windowN
              , mRam = ram
              , mUpdates = 0
              , mRecordWrites = 0
              , mFreed = c
              , mFactBytes = editHeldFactBytes bkEdit4
              , mOverlayBytes = editFreshBytes bkEdit4
              }
      pure
        Plan
          { plIdentity = PlanIdentity ident (rVersion roots) base
          , plClass = Maintenance
          , plKind = KindReclaim
          , plPages = encoded
          , plNext = next'
          , plEffects = Effects False False True expected version'
          , plMeasure = measure
          , plWanted = 0
          }

-- ---------------------------------------------------------------------------
-- Reads through the window

-- | One lookup of a logical record through a window of the committed or pinned
-- roots: the record, a confirmed absence, or the page it needs.
lookupRecord ∷ Window → Header → (TreeId → Maybe PageNo) → RecordKey → Either Stop (Maybe Record)
lookupRecord win hdr rootFor key = do
  let tree = treeOfKey key
  (mv, _) ← runM (lookupKey tree (fmap Disk (rootFor tree)) (encodeKey key)) (newEdit 0 win)
  case mv of
    Nothing → Right Nothing
    Just v → case decodeValue (windowCells win) key v of
      Just r | recordAllowed hdr key r → do
        -- a run is read beside what surrounds it, as a floor read of it is
        case (key, recordRun r) of
          (KeyRun c lo, Just (hi, run)) → do
            surroundsHold win hdr rootFor c (lo, hi, run)
            followsFit win hdr rootFor c (lo, hi, run)
          _ → Right ()
        Right (Just r)
      _ → Left (Contradiction tree)

-- | Whether a record read from the pages is one the header's history can hold, as 'Hetoimasia.Terrain.Discovery.retainedFromRecords' states
-- it: a run that is an exact cell, only names a void or names a node, and a void born by a replacement, exist only once the header records
-- a replacement, and a void is born no later than the content revision of the version that holds it. Exact corner contents are in no
-- history only a recipe has: one with a closure, or a run that names a compiled component's or a closure's void.
recordAllowed ∷ Header → RecordKey → Record → Bool
recordAllowed hdr key record = keyOk && recordOk
  where
    nodeOk = \case
      -- every void is opened by an edit, which advances the content revision first
      BornNode born _ → hReplaced hdr && generation born
      RebuiltNode made _ _ → hRebuilt hdr && generation made
      _ → True
    keyOk = case key of
      KeyLink node → nodeOk node
      _ → True
    recordOk = case record of
      RecChild node → nodeOk node
      RecRunWith _ run → (hReplaced hdr || isJust (plainFloor run)) && maybe True nodeOk (rvOrigin run) && cornersOk run
      RecArea _ node → nodeOk node && (case node of RebuiltNode {} → True; _ → False)
      -- a closure finishes an obligation and leaves it until the head passes it
      RecTodo (Todo _ 0) → hRebuilt hdr
      -- a function source's records: never a closure's history's, and every void they name born no later than the version
      RecLink link ring → functionOnly && all nodeOk (maybe [] pure (ringNext ring) <> case link of LinkChild parent → [parent]; LinkRoot _ → [])
      RecOwed own first → functionOnly && nodeOk first && (case own of OwnChunk todo → chunkTodoPlausible todo; _ → True)
      RecChunkTodo todo → functionOnly && chunkTodoPlausible todo
      RecProcessed _ → functionOnly
      RecWanted → functionOnly
      _ → True
    functionOnly = not (hRebuilt hdr)
    -- exact corner contents are a function source's: never a closure's history's, nor under a name only a recipe gives
    cornersOk run = case run of
      RunValue (BodyExact (CornerExact _)) origin → functionOnly && (case origin of Just (SrcNode _) → False; Just (RebuiltNode {}) → False; _ → True)
      _ → True
    generation made = made > Revision 0 && made <= authContent (hAuthority hdr)

-- | Whether a region's mark is present, through a window of the committed or pinned roots: a mark, a confirmed absence (no explicit edit
-- has changed a cell of the region), or the page it needs. A lookup that finds none reads the nearest leaf on each side before it says so.
-- A value under a mark's key that is not a mark's contradicts the records.
regionMarked ∷ Window → (TreeId → Maybe PageNo) → RegionCoord → Either Stop Bool
regionMarked win rootFor region = do
  (mv, _) ← runM (lookupKey TreeLinks (fmap Disk (rootFor TreeLinks)) (markKey region)) (newEdit 0 win)
  case mv of
    Nothing → Right False
    Just v → maybe (Left (Contradiction TreeLinks)) (const (Right True)) (decodeMarkValue v)

-- | The replacement run of a column with the greatest lower end at or below a level: its two ends and what it does to its
-- levels. The boundary between its leaf and the leaf before it is read with it ('boundaryHolds'): runs that overlap there, or that touch and are one
-- run left unjoined, are an integrity failure at the read that meets them, never an answer.
floorRun ∷ Window → Header → (TreeId → Maybe PageNo) → Column → Int64 → Either Stop (Maybe (Int64, Int64, RunValue))
floorRun win hdr rootFor col z = do
  -- the lookup and the check of what surrounds its run are one action, so the pages of the descent are parsed once for both
  ((r, around), _) ← runM (floorAround (fmap Disk (rootFor TreeRuns)) (encodeKey (KeyRun col z))) (newEdit 0 win)
  case r of
    Nothing → Right Nothing
    Just (k, v) → case decodeKey TreeRuns k of
      Just key@(KeyRun c lo) | c == col → case decodeValue (windowCells win) key v of
        Just record | recordAllowed hdr key record, Just (hi, run) ← recordRun record → do
          surroundsFit win hdr c (lo, hi, run) around
          followsFit win hdr rootFor c (lo, hi, run)
          Right (Just (lo, hi, run))
        _ → Left (Contradiction TreeRuns)
      Just _ → Right Nothing
      Nothing → Left (Contradiction TreeRuns)
  where
    floorAround root key = do
      -- the landing's neighbours are checked first, as a floor lookup always does; the one descent that follows finds the run and what surrounds it, unless the
      -- floor is the last run of the leaf before (the lookup lies below the first run of its leaf), which is read the long way
      validateLanding TreeRuns root key 0
      single ← floorSurrounded TreeRuns root key
      case single of
        Just (found, Surround prior first before) → pure (found, (before, first, prior))
        Nothing → do
          found ← floorDescentOf root key
          around ← maybe (pure (Nothing, Nothing, Nothing)) (aroundM root . fst) found
          pure (found, around)
    floorDescentOf root key = maybe (pure Nothing) (\r → floorKeyUnchecked TreeRuns (Just r) key) root

-- | What surrounds the run an entry holds, read as far as the descent that found it has already loaded: the last run of the leaf before its leaf and the
-- first run of its leaf (the boundary between two leaves) and the run just before it (which may be in its leaf or the one before).
aroundM ∷ Maybe Ref → ByteString → M (Maybe (ByteString, ByteString), Maybe (ByteString, ByteString), Maybe (ByteString, ByteString))
aroundM root k = do
  (before, first) ← leafBoundary TreeRuns root k
  prior ← case decodeKey TreeRuns k of
    Just (KeyRun c lo) | toInteger lo > levelMin → floorKeyUnchecked TreeRuns root (encodeKey (KeyRun c (lo - 1)))
    _ → pure Nothing
  pure (before, first, prior)

-- | The surroundings of a run keep to the rule of the header: the last run of the leaf before its leaf, which may reach far past the runs between, ends at or
-- before the first run of its leaf starts and is not one with it; and the run just before it, which a leaf check has already held to the runs of its own leaf only
-- when they share one, leaves it room. A leaf is checked by itself when it is decoded and not against its neighbours.
surroundsFit ∷ Window → Header → Column → (Int64, Int64, RunValue) → (Maybe (ByteString, ByteString), Maybe (ByteString, ByteString), Maybe (ByteString, ByteString)) → Either Stop ()
surroundsFit win hdr col run (before, first, prior) = do
  boundaryFits win hdr (before, first)
  priorRun ← traverse (decodeRun win hdr) prior
  case priorRun of
    Just (pc, p) | pc == col, not (runsFit hdr col [p, run]) → Left (Contradiction TreeRuns)
    _ → Right ()

-- | The boundary of a leaf holds: the last run of the leaf before it ends at or before the first run of this leaf starts and is not one with it.
boundaryFits ∷ Window → Header → (Maybe (ByteString, ByteString), Maybe (ByteString, ByteString)) → Either Stop ()
boundaryFits win hdr (before, first) = do
  prior ← traverse (decodeRun win hdr) before
  firstRun ← traverse (decodeRun win hdr) first
  case (prior, firstRun) of
    (Just (pc, p), Just (fc, f)) | pc == fc, not (runsFit hdr pc [p, f]) → Left (Contradiction TreeRuns)
    _ → Right ()

-- | The run after a run, which may be the first of the following leaf, leaves it room and is not one with it: a leaf is checked by itself, so a run that
-- reaches past the start of the next leaf is seen only from outside its leaf. The pages of that leaf's edge are among those a landing's neighbour check
-- reads, so no read needs another landing for it.
followsFit ∷ Window → Header → (TreeId → Maybe PageNo) → Column → (Int64, Int64, RunValue) → Either Stop ()
followsFit win hdr rootFor col run@(lo, _, _) = do
  (after, _) ← runM (foldKeys TreeRuns (fmap Disk (rootFor TreeRuns)) True (encodeKey (KeyRun col lo)) Nothing 1 (\_ k v → Right (Just (k, v))) Nothing) (newEdit 0 win)
  case after of
    Just entry → do
      (nc, n) ← decodeRun win hdr entry
      if nc == col && not (runsFit hdr col [run, n]) then Left (Contradiction TreeRuns) else Right ()
    Nothing → Right ()

-- | 'surroundsFit' of a run read in a range.
surroundsHold ∷ Window → Header → (TreeId → Maybe PageNo) → Column → (Int64, Int64, RunValue) → Either Stop ()
surroundsHold win hdr rootFor col run@(lo, _, _) = do
  (around, _) ← runM (aroundM (fmap Disk (rootFor TreeRuns)) (encodeKey (KeyRun col lo))) (newEdit 0 win)
  surroundsFit win hdr col run around

-- | The run an entry of the runs tree holds, with its column.
decodeRun ∷ Window → Header → (ByteString, ByteString) → Either Stop (Column, (Int64, Int64, RunValue))
decodeRun win hdr (k, v) = case decodeKey TreeRuns k of
  Just key@(KeyRun c lo) → case decodeValue (windowCells win) key v of
    Just record | recordAllowed hdr key record, Just (hi, run) ← recordRun record → Right (c, (lo, hi, run))
    _ → Left (Contradiction TreeRuns)
  _ → Left (Contradiction TreeRuns)

-- | Whether consecutive runs of one column keep to the rule of the header: each ends at or before the next starts, and two that touch are not
-- one run left unjoined ('touchingRunsJoin').
runsFit ∷ Header → Column → [(Int64, Int64, RunValue)] → Bool
runsFit hdr col runs = and (zipWith fits runs (drop 1 runs))
  where
    fits (l1, h1, r1) (l2, _, r2) = h1 <= l2 && not (h1 == l2 && touchingRunsJoin (hReplaced hdr) col l1 r1 l2 r2)

-- | Where a ranged read starts: at a key, strictly after it, or at the greatest key at or below it
-- ('RangeFloor': at the first key above it when there is none), so that a read of a range includes the
-- record that begins below the range and may reach into it.
data RangeStart = RangeFrom !RecordKey | RangeAfter !RecordKey | RangeFloor !RecordKey
  deriving stock (Eq, Show)

-- | Up to @limit@ records of one tree in key order from a start.
rangeRecords ∷ Window → Header → (TreeId → Maybe PageNo) → TreeId → RangeStart → Int → Either Stop [(RecordKey, Record)]
rangeRecords win hdr rootFor tree start limit = reverse <$> rangeFold win hdr rootFor tree start limit (\acc key record → (key, record) : acc) []

-- | 'rangeRecords' as a strict fold: each record is decoded, checked and handed to the step before the next is decoded, so no list of decoded records
-- exists. The runs of a column read in one range, and the run before the first, keep to the rule of the leaf across any boundary between leaves: each is
-- checked against the one before it as it passes, and the first against what surrounds it. A contradiction anywhere ends the read, whatever was folded.
rangeFold ∷ Window → Header → (TreeId → Maybe PageNo) → TreeId → RangeStart → Int → (a → RecordKey → Record → a) → a → Either Stop a
rangeFold win hdr rootFor tree start limit step initial = do
  -- the boundary order also holds what indexes its areas
  let isRecord k = tree /= TreeOrder || isAreaKey k
  (strict, from) ← case start of
    RangeFrom k → pure (False, encodeKey k)
    RangeAfter k → pure (True, encodeKey k)
    RangeFloor k → do
      (floorAt, _) ← runM (floorKey tree (fmap Disk (rootFor tree)) (encodeKey k)) (newEdit 0 win)
      pure (False, maybe (encodeKey k) fst (mfilter (isRecord . fst) floorAt))
  -- one entry past the limit is walked to, for the runs tree: it is only checked against the last record handed to the step
  let wanted = if limit <= 0 then 0 else if tree == TreeRuns then limit + 1 else limit
  -- the links, and the chunks' records after them, end at the first region's mark: the marks are the store's own and no logical record
  (Scan _ _ folded, _) ← runM (foldKeys tree (fmap Disk (rootFor tree)) strict from (if tree == TreeOrder then Just (BS.singleton (areaTag + 1)) else if tree == TreeLinks then Just (BS.singleton markTag) else Nothing) wanted entry (Scan 0 Nothing initial)) (newEdit 0 win)
  Right folded
  where
    entry (Scan n previous acc) k v
      | n == limit = do
          (nc, next) ← decodeRun win hdr (k, v)
          case previous of
            Just (before, prior) | nc == before, not (runsFit hdr nc [prior, next]) → Left (Contradiction TreeRuns)
            _ → Right (Scan (n + 1) previous acc)
      | otherwise = do
          (key, record) ← decodeEntry (k, v)
          current ← case (tree == TreeRuns, key, recordRun record) of
            (True, KeyRun col lo, Just (hi, run)) → do
              let here = (lo, hi, run)
              case previous of
                Nothing → surroundsHold win hdr rootFor col here
                Just (before, prior)
                  | before == col, not (runsFit hdr col [prior, here]) → Left (Contradiction TreeRuns)
                  | otherwise → Right ()
              Right (Just (col, here))
            _ → Right previous
          Right (Scan (n + 1) current (step acc key record))
    decodeEntry (k, v) = case decodeKey tree k of
      Nothing → Left (Bad MalformedKey (PageNo 0))
      Just key → case decodeValue (windowCells win) key v of
        Just r | recordAllowed hdr key r → Right (key, r)
        _ → Left (Contradiction tree)

-- | How many records a range read took, the last run it took and what is folded.
data Scan a = Scan !Int !(Maybe (Column, (Int64, Int64, RunValue))) !a

-- | The provider #661's operations read through: a record the window cannot
-- supply is 'Unavailable', never absent. A page that contradicts its place in the
-- tree is also unavailable here; 'missingPage' tells the two apart.
providerFor ∷ Window → Header → (TreeId → Maybe PageNo) → Provider
providerFor win hdr rootFor =
  Provider
    { fetchRecord = \key → case lookupRecord win hdr rootFor key of
        Right (Just r) → Found r
        Right Nothing → Absent
        Left _ → Unavailable (LookupRecord key)
    , fetchFloorRun = \col z → case floorRun win hdr rootFor col z of
        Right (Just found) → Found found
        Right Nothing → Absent
        Left _ → Unavailable (LookupFloor col z)
    , fetchArea = \tile → answer (LookupArea tile) (areaOf win hdr rootFor tile)
    , fetchNext = \after → answer (LookupNext after) (nextAfter win hdr rootFor after)
    , fetchBound = \kind axis up v → answer (LookupBound kind axis up v) (boundAt win rootFor kind axis up v)
    , providerRebuilt = hRebuilt hdr
    , providerReplaced = hReplaced hdr
    }
  where
    answer asked = either (const (Unavailable asked)) (maybe Absent Found)

-- | The record of the least key above a key. Each kind of record is one span of key bytes of one tree ('kindSpans'); the spans are
-- read in the order of 'RecordKey', so a scan passes from one kind to the next whichever tree holds it.
nextAfter ∷ Window → Header → (TreeId → Maybe PageNo) → Maybe RecordKey → Either Stop (Maybe (RecordKey, Record))
nextAfter win hdr rootFor after = go (maybe (map (False,) kindSpans) (\k → (True, (treeOfKey k, encodeKey k, spanEnd k)) : map (False,) (drop (spanIndex k + 1) kindSpans)) after)
  where
    go [] = Right Nothing
    go ((strict, (tree, from, end)) : rest) = do
      (found, _) ← runM (ceilKey tree strict (fmap Disk (rootFor tree)) from) (newEdit 0 win)
      case found of
        Nothing → go rest
        -- past the span: this kind has no record left
        Just (k, _) | maybe False (k >=) end → go rest
        Just (k, _) → do
          key ← maybe (Left (Contradiction tree)) Right (decodeKey tree k)
          record ← lookupRecord win hdr rootFor key >>= maybe (Left (Contradiction tree)) Right
          Right (Just (key, record))
    spanEnd k = let (_, _, end) = kindSpans !! spanIndex k in end

-- | The span of key bytes each kind of logical record takes, in the order of 'RecordKey': the tree, the least key and the key past the
-- last (none for a tree the kind has alone). The links tree holds the nodes, then the processed chunks, the wanted ones and the regions' marks,
-- which are the store's own; the boundary order holds its areas past every boundary.
kindSpans ∷ [(TreeId, ByteString, Maybe ByteString)]
kindSpans =
  [ (TreeRuns, BS.empty, Nothing)
  , (TreeLinks, BS.empty, Just (BS.singleton processedTag))
  , (TreeTodo, BS.empty, Nothing)
  , (TreeOrder, BS.singleton areaTag, Just (BS.singleton (areaTag + 1)))
  , (TreeLinks, BS.singleton processedTag, Just (BS.singleton wantedTag))
  , (TreeLinks, BS.singleton wantedTag, Just (BS.singleton (wantedTag + 1)))
  ]

-- | The span of a key's kind in 'kindSpans'.
spanIndex ∷ RecordKey → Int
spanIndex = \case
  KeyRun _ _ → 0
  KeyLink _ → 1
  KeyTodo _ → 2
  KeyArea _ → 3
  KeyProcessed _ → 4
  KeyWanted _ → 5

-- | The area that holds a tile. Two that hold it contradict each other.
areaOf ∷ Window → Header → (TreeId → Maybe PageNo) → TileCoord → Either Stop (Maybe Area)
areaOf win hdr rootFor tile = snd (areaWalk win hdr rootFor tile)

-- | How far a lookup of a tile's area got, when it waits for a page: what a window with none of its pages goes on from.
areaProgress ∷ Window → Header → (TreeId → Maybe PageNo) → TileCoord → Maybe ByteString
areaProgress win hdr rootFor tile = fst (areaWalk win hdr rootFor tile)

-- | In the tile's block of each group of size classes some area has, the cell of each class met there is looked in, one class after another.
-- The progress is the last class passed and the area found so far. A window holds only what its own root set was told ('readView'). Each class is one bounded read, so a lookup waits for no more pages at
-- once than that, however many classes there are.
areaWalk ∷ Window → Header → (TreeId → Maybe PageNo) → TileCoord → (Maybe ByteString, Either Stop (Maybe Area))
areaWalk win hdr rootFor tile
  | not (hRebuilt hdr) = (Nothing, Right Nothing)
  | otherwise = overGroups (maybe (BS.empty, Nothing) (\b → (BS.take 6 b, getArea (BS.drop 6 b))) (windowAreaProgress tile win))
  where
    -- the class passed last, in its group
    progress (passed, found) = if BS.null passed then Nothing else Just (passed <> maybe BS.empty putArea found)
    -- the next group some area has: the one of the class passed last, unless it is passed wholly
    overGroups at@(passed, found) = case ceiling' (BS.cons 8 (if BS.drop 3 passed == pastClasses then passed else BS.take 3 passed)) of
      Left stop' → (progress at, Left stop')
      Right (Just k) | BS.take 1 k == BS.singleton 8 → case decodeAreaGroup k of
        Nothing → (progress at, Left (Contradiction TreeOrder))
        Just g → inBlock at g (areaBlock g tile <> (if BS.take 3 passed == groupOf g then BS.drop 3 passed <> BS.replicate 30 0xFF else BS.empty))
      Right _ → (progress at, finish found)
    inBlock at@(_, found) g from = case ceiling' from of
      Left stop' → (progress at, Left stop')
      Right (Just k)
        | areaBlock g tile `BS.isPrefixOf` k → case areaClassAt k of
            Nothing → (progress at, Left (Contradiction TreeOrder))
            Just (classes, past) → case inCell found classes of
              Left stop' → (progress at, Left stop')
              Right found' → inBlock (groupOf g <> BS.pack (map fromIntegral classes), found') g past
      Right _ → overGroups (groupOf g <> pastClasses, found)
    pastClasses = BS.replicate 3 0xFF
    ceiling' from = fmap fst . fst <$> runM (ceilKey TreeOrder False (fmap Disk (rootFor TreeOrder)) from) (newEdit 0 win)
    groupOf = BS.pack . map fromIntegral
    -- the areas of one cell, of which one at most holds the tile; a longer cell is not the order the store keeps
    inCell found classes =
      let (from, to) = areaCellRange classes tile
       in (\(Met _ held, _) → held) <$> runM (foldKeys TreeOrder (fmap Disk (rootFor TreeOrder)) False from (Just to) (maxCellAreas + 1) met (Met 0 found)) (newEdit 0 win)
    met (Met n found) k v = case decodeAreaCell k v of
      Just area
        | n < maxCellAreas, not (holds area) → Right (Met (n + 1) found)
        | n < maxCellAreas, Nothing ← found → Right (Met (n + 1) (Just area))
      _ → Left (Contradiction TreeOrder)
    holds (TileCoord x y z, (x1, y1, z1)) =
      let TileCoord a b c = tile in and [lo <= v && axisValue v < hi | (lo, hi, v) ← [(x, x1, a), (y, y1, b), (z, z1, c)]]
    finish Nothing = Right Nothing
    finish (Just (lower, upper)) =
      lookupRecord win hdr rootFor (KeyArea lower) >>= \case
        Just (RecArea upper' node) | upper' == upper → Right (Just (Area lower upper node))
        _ → Left (Contradiction TreeOrder)
    putArea (lower, (x1, y1, z1)) = tileBytes lower <> BS.concat [biased x1, biased y1, biased z1]
    getArea b
      | BS.null b = Nothing
      | otherwise = (\lower → (lower, (heldAt LevelEnd Biased b 24, heldAt LevelEnd Biased b 32, heldAt LevelEnd Biased b 40))) <$> getTile b 0

-- | How many areas of a cell were met, and the one that holds the tile.
data Met = Met !Int !(Maybe (TileCoord, (Int64, Int64, Int64)))

-- | The nearest boundary at or past a coordinate that some record names: the order's count and the change held for it, together.
boundAt ∷ Window → (TreeId → Maybe PageNo) → Boundary → Axis → Bool → Int64 → Either Stop (Maybe Int64)
boundAt win rootFor kind axis up = go
  where
    go v = do
      order ← nearest TreeOrder (fmap toInteger . decodeBoundCount) v
      held ← nearest TreePending (fmap toInteger . decodeBoundChange) v
      let found = catMaybes [order, held]
      case map fst found of
        [] → Right Nothing
        cs → do
          let c = if up then minimum cs else maximum cs
          case sum [n | (c', n) ← found, c' == c] of
            0 → go (if up then c + 1 else c - 1)
            n | within BoundaryCount n → Right (Just c)
              | otherwise → Left (Contradiction TreeOrder)
    nearest tree decode v = do
      let root = fmap Disk (rootFor tree)
          key = encodeBound kind axis v
      (found, _) ← runM (if up then ceilKey tree False root key else floorKey tree root key) (newEdit 0 win)
      case found of
        Just (k, value) | Just (kind', axis', c) ← decodeBound k, kind' == kind, axis' == axis → maybe (Left (Contradiction tree)) (\n → Right (Just (c, n))) (decode value)
        _ → Right Nothing

-- | The provider a plan's READ phase answers from: what the window carries as read facts first (the records the committed roots
-- answered an earlier run of this plan, kept through a checkpoint after the pages were dropped), then the pages. The caller
-- gives it a window whose facts were checked against the plan's fingerprint ('windowFactsFor'); a fact is never consulted for
-- another state.
providerFacts ∷ Window → Header → (TreeId → Maybe PageNo) → Provider
providerFacts win hdr rootFor =
  paged
    { fetchRecord = \key → known (windowReadRecord key win) (fetchRecord paged key)
    , fetchFloorRun = \col z → known (windowReadFloor (col, z) win) (fetchFloorRun paged col z)
    , fetchArea = \tile → known (windowReadArea tile win) (fetchArea paged tile)
    , fetchNext = \after → known (windowReadNext after win) (fetchNext paged after)
    , fetchBound = \kind axis up v → known (windowReadBound kind axis up v win) (fetchBound paged kind axis up v)
    }
  where
    paged = providerFor win hdr rootFor
    known ∷ Maybe (Maybe a) → Fetch a → Fetch a
    known fact page = maybe page (maybe Absent Found) fact

-- | Why a lookup is unavailable: the page to fetch, or an integrity failure. The lookup is made again
-- as it was asked, so a suspension names the page that lookup waits for.
missingPage ∷ Window → Header → (TreeId → Maybe PageNo) → Lookup → Either IntegrityWhy (Maybe PageNo)
missingPage win hdr rootFor asked = whyMissing attempts
  where
    attempts = case asked of
      LookupRecord key → [() <$ lookupRecord win hdr rootFor key]
      LookupFloor col z → [() <$ floorRun win hdr rootFor col z]
      LookupArea tile → [() <$ areaOf win hdr rootFor tile]
      LookupNext after → [() <$ nextAfter win hdr rootFor after]
      LookupBound kind axis up v → [() <$ boundAt win rootFor kind axis up v]
      -- ground is the caller's, not a page's
      LookupChunk _ → []

-- | The first page a lookup waits for, or why the records it read cannot be what they say.
whyMissing ∷ [Either Stop ()] → Either IntegrityWhy (Maybe PageNo)
whyMissing attempts = case [stop' | Left stop' ← attempts] of
  (Need p : _) → Right (Just p)
  (Bad err p : _) → Left (BadPage err p)
  (TooTall t : _) → Left (BrokenInvariant t)
  (Invariant t : _) → Left (BrokenInvariant t)
  (Contradiction t : _) → Left (RecordsContradict t)
  (Over _ _ : _) → Left CorruptCounters
  -- a read never memoises (only an edit's lookups do): no memo budget is ever passed here
  (MemoOver _ _ : _) → Left CorruptCounters
  [] → Right Nothing

-- | The private records of a build, through a window: one the window cannot supply is unavailable, never absent.
workFor ∷ Window → Roots → WorkProvider
workFor win roots =
  WorkProvider
    { workRecord = \key → either (const (WorkUnavailable (WorkAt key))) (maybe WorkAbsent WorkFound) (workAt win roots key)
    , workAbove = \key → either (const (WorkUnavailable (WorkAfter key))) (maybe WorkAbsent WorkFound) (workAfter win roots key)
    }

workAt ∷ Window → Roots → WorkKey → Either Stop (Maybe WorkRecord)
workAt win roots key = do
  values ← mapM read' (if key == WorkProgress then progressKeys else [encodeWorkKey key])
  case catMaybes values of
    [] → Right Nothing
    found
      | length found == length values, Just record ← decodeWork (windowPalette win) key (BS.concat found) → Right (Just record)
      | otherwise → Left (Contradiction TreeWork)
  where
    read' k = fst <$> runM (lookupKey TreeWork (fmap Disk (rWork roots)) k) (newEdit 0 win)

-- | The private record of the least key above a key.
workAfter ∷ Window → Roots → WorkKey → Either Stop (Maybe (WorkKey, WorkRecord))
workAfter win roots key = do
  (found, _) ← runM (ceilKey TreeWork True (fmap Disk (rWork roots)) (if key == WorkProgress then last progressKeys else encodeWorkKey key)) (newEdit 0 win)
  case found of
    Nothing → Right Nothing
    -- the pages a build answers for are above every private record
    Just (k, _) | k >= privatePageKey PageMade (PageNo 0) → Right Nothing
    Just (k, v) → maybe (Left (Contradiction TreeWork)) (Right . Just) (decodeWorkKey k >>= \above → (above,) <$> decodeWork (windowPalette win) above v)

-- | Why a private lookup is unavailable: the page to fetch, or an integrity failure.
missingWork ∷ Window → Roots → WorkLookup → Either IntegrityWhy (Maybe PageNo)
missingWork win roots = \case
  WorkAt key → whyMissing [() <$ workAt win roots key]
  WorkAfter key → whyMissing [() <$ workAfter win roots key]

-- | How many boundary changes a tree of them holds, as far as one more than a given number.
candidateHeld ∷ Window → Maybe PageNo → Int → Either Stop Int
candidateHeld win root most = fst <$> runM (heldRoom (fmap Disk root) (most + 1)) (newEdit 0 win)

-- | Map a #661 refusal to this plan's vocabulary: an integrity failure of its
-- records is an integrity result, anything else is its capacity or overflow.
refusalToPlan ∷ Refusal → PlanRefusal
refusalToPlan r = case r of
  Corrupt i → Integrity (DiscoveryCorrupt i)
  other → Invalid (DiscoveryRefusal other)

-- ---------------------------------------------------------------------------
-- Write probe

-- | What a write probe writes to a page: a pattern no store page begins with, naming the page, so a
-- read-back proves the page took THIS write.
writeProbePattern ∷ PageNo → ByteString
writeProbePattern (PageNo n) = BS.take pageSize (BS.concat (replicate (pageSize `div` 16 + 1) (BS.append (BS.pack [0x48, 0x54, 0x57, 0x50, 0x52, 0x4f, 0x42, 0x45]) (be64 n))))

-- | Plan an explicit retry's WRITE PROBE of pages whose write failed (requirement 9's "write probe as
-- applicable"): of the pages asked about, those the committed roots still hold FREE (a loose page, a
-- page inside a free extent of the allocator tree, or a page of the untouched tail), proven owned by
-- nobody but the allocator (no pinned version reaches them, none is retired, none is free twice), each
-- written 'writeProbePattern'. A maintenance-class plan (allowed while the arena is paused for I/O),
-- serialized with every mutation by the slot, that the owner reads back and then ABORTS: it is never
-- published, and its pages stay free.
--
-- A page asked about that is no longer free has been claimed and committed since: a write of it
-- succeeded after the failure (a failed one records a new failure, which makes the probe stale), so
-- it needs no probe. 'NoWork' when no page asked about is free.
planWriteProbe ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → [PageNo] → Window → Planned
planWriteProbe bounds cfg ident roots pins pages win0 = settleAt bounds fp win $ do
  checkWindow bounds ident roots win
  checkCounters roots
  let candidates = [pg | pg ← nub pages, not (Set.member pg looseSet), not (inTail pg)]
  (inExtents, _) ← phase (planEdit bounds overlayBudgetBookkeeping win) (filterM inExtent candidates)
  let fromLoose = [pg | pg ← nub pages, Set.member pg looseSet]
      fromExtents = [pg | pg ← candidates, pg `elem` inExtents]
      fromTail = [pg | pg ← nub pages, not (Set.member pg looseSet), inTail pg]
      proven = fromLoose ++ fromExtents
      free = proven ++ fromTail
  if null free
    then pure Nothing
    else do
      -- a tail page was never numbered: no version can reach it
      _ ← if null proven then pure (planEdit bounds overlayBudgetBookkeeping win) else provenFree bounds fp cfg roots pins win proven (planEdit bounds overlayBudgetBookkeeping win)
      let n = length free
          claimed = n - length fromLoose
          measure = Measure n 0 0 0 0 0 0 claimed (length fromLoose) 0 0 (RamCharge 0 0 0 0 0 0 0) 0 0 0 0 0
          authority = hAuthority (rHeader roots)
      pure . Just $
        Plan
          { plIdentity = PlanIdentity ident (rVersion roots) authority
          , plClass = Maintenance
          , plKind = KindWriteProbe
          , plPages = [(pg, writeProbePattern pg) | pg ← free]
          , plNext = roots
          , plEffects = Effects False False False authority (rVersion roots)
          , plMeasure = measure
          , plWanted = 0
          }
  where
    fp = fingerprintOf ident roots pins
    win = stateView ident roots pins win0
    looseSet = Set.fromList (rLoose roots)
    inTail (PageNo n) = n >= rHw roots && n < cfgUsablePages cfg
    inExtent (PageNo n) = do
      ext ← floorKeyWith True TreeFree (fmap Disk (rFree roots)) (be64 n) >>= neighbour
      pure (maybe False (\(st, l) → st <= n && n < st + l) ext)

