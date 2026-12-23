{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE ViewPatterns #-}

-- | The service's types: authorities, requests, the settlement seam, the
-- configuration and the one state record the transactions share.
--
-- == State, owner and thread
--
-- Every piece of mutable state lives in the single 'St' behind one 'TVar'.
-- Writers are named per field in "Hetoimasia.Terrain.Runtime.Internal.Core":
-- the public port writes the admission bookkeeping (the accounting model, the
-- request table, the leases and names), and /only the owner thread/ writes the
-- contents of an arena (its resident detail, palette, retained changes, content
-- revision and residency generation). One transaction decides each
-- cancellation, admission and settlement race, so there is no second slot that
-- can win independently.
module Hetoimasia.Terrain.Runtime.Internal.Types
  ( -- * Authorities
    Client (..)
  , ArenaLease (..)
  , Request (..)
  , View (..)
  , ViewDemand (..)

    -- * Settlement seam
  , Endpoint (..)
  , PreparedSettlement (..)
  , preparedSettle
  , OpenOptions (..)
  , defaultOpenOptions
  , Settlement (..)
  , Answer (..)
  , GrowAnswer (..)
  , KnowledgeAnswer (..)
  , EditedAnswer (..)
  , EditedDelivery (..)
  , EditedFlags (..)
  , editedAnswer
  , editedRegions
  , RetryAnswer (..)
  , CellAnswer (..)
  , ColumnAnswer (..)
  , SurfaceAnswer (..)
  , RemoveAnswer (..)
  , ReplaceAnswer (..)
  , RegionBorrow (..)
  , Failure (..)
  , GeneratorFailure (..)
  , Refused (..)
  , BusyWhy (..)
  , CancelResult (..)
  , Precondition (..)

    -- * Configuration and ports
  , Config (..)
  , ConfigError (..)
  , SessionAdmission (..)
  , Supervisor (..)
  , OwnerControl (..)
  , Probe (ProbeWith, Probe, probePoint, probeInterning, probeAnswer)
  , Point (..)
  , noProbe
  , Defect (..)
  , DefectRecord (..)

    -- * Service
  , Service (..)

    -- * Commands and requests
  , Cmd (.., CColumn)
  , Staged (..)
  , CreatorBasis (..)
  , creatorBasisOf
  , retryBasisOf
  , basisFresh
  , creatorFresh
  , isCreatorCommand
  , StagedWork (..)
  , recordBytesOf
  , editedRecordBytes
  , editedUnits
  , replacementRecordBytes
  , readRecordBytes
  , columnRunsCharged
  , columnRecordBytes
  , columnRunBytes
  , ReqPhase (..)
  , StagedRead (..)
  , stagedReadOf
  , stagedReadPhase
  , surfaceLevel
  , stagedSurfaceLevel
  , Req (..)
  , Ident (..)
  , identOf
  , reqLease
  , reqArena

    -- * Inspection records (read-only, for verification)
  , RunningWork (..)
  , noRunningWork
  , JobWork (..)
  , jobWorkJob
  , jobWorkArena
  , jobWorkRegion
  , jobWorkGrantedResident
  , jobWorkGrantedScratch
  , jobWorkResident
  , jobWorkScratch
  , jobWorkSlots
  , PreparationWork (..)
  , preparationRequest
  , preparationArena
  , preparationRemoval
  , preparationRecordBytes
  , preparationResident
  , preparationStaging
  , preparationEdit
  , runningJobs
  , runningPreparation
  , runningHolds
  , runningViews
  , runningRegional
  , Census (..)
  , ArenaCensus (..)
  , RequestCensus (..)
  , censusArenas
  , censusRequests
  , censusBorrows
  , censusRunning
  , censusArena
  , censusRetiring
  , censusRegionBytes
  , censusRetainedBytes
  , censusWideReceipts
  , censusRegions
  , censusRemoval
  , censusCells
  , censusKind
  , censusOpenings
  , RecordKind (..)
  , censusModelRecord
  , censusSettled
  , censusGhost

    -- * State
  , Arena (..)
  , ArenaGround (..)
  , arenaRecipe
  , arenaGenerator
  , arenaExactCorners
  , keepCredit
  , Generator (..)
  , GenChunks (..)
  , noGenChunks
  , ReadSky (..)
  , KnowledgeSkies (..)
  , ReadHand (..)
  , CallRec (..)
  , CallPhase (..)
  , AnalysisRec (..)
  , AnalysisPhase (..)
  , AnalysisResult (..)
  , Chain (..)
  , newChain
  , Pass (..)
  , newPass
  , WantPage (..)
  , WantRead (..)
  , ChainTarget (..)
  , Piece (..)
  , PieceEnd (..)
  , PieceGround (..)
  , LineHead (..)
  , Closure (..)
  , arenaAuthority
  , arenaRevision
  , FaultRecord (..)
  , FaultEntry (..)
  , FaultOp (..)
  , faultPagesKept
  , Wake (..)
  , PressureMark (..)
  , OpenTask (..)
  , OpenPhase (..)
  , GatherFor (..)
  , ReadKey (..)
  , GatherTask (..)
  , ReadRun (..)
  , RegionalRec (..)
  , RegionalOwner (..)
  , SlotWork (..)
  , SlotTask (..)
  , SlotRun (..)
  , Closing' (..)
  , LeaseRec (..)
  , ClientRec (..)
  , ViewRec (..)
  , TrackedDemand (..)
  , NameClaim (..)
  , Phase (..)
  , Turn (..)
  , OwnerPhase (..)
  , St (..)
  , Delivery (..)
  , initialState
  ) where

import Control.Concurrent.STM (STM, TVar)
import Control.Exception (Exception)
import Data.ByteString (ByteString)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Sequence (Seq)
import qualified Data.Sequence as Seq
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import Data.Unique (Unique)
import Data.Int (Int64)
import Data.Word (Word64)
import Hetoimasia.Foundation.Log (Logger)
import Hetoimasia.Foundation.Worker (WorkerDefinition)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord, axisValue)
import Hetoimasia.Terrain.Generated (ChunkFailure, Chunks, GeneratedError, GeneratedSource, PackedChunk, noChunks)
import Hetoimasia.Terrain.Palette (Palette, PaletteError)
import Hetoimasia.Terrain.Query (Occupied, occupiedLevel, QueryError, QueryLimits (limitReturnedRuns), Run, returnedExactRunBytes, returnedRunBytes)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Residency
  ( ArenaId (..)
  , Coverage
  , BusyReason
  , commandRecordBytes
  , HoldId
  , JobId
  , LimitError
  , Limits
  , Model
  , RegionDemand
  , RegionKey
  , RequestId (..)
  , Revision (..)
  , ViewId (..)
  , newModel
  )
import Hetoimasia.Terrain.Resident (Resident)
import qualified Hetoimasia.Terrain.Connectivity as C
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Runtime.Backed.Fault (StorageFault)
import Hetoimasia.Terrain.Runtime.Backed.Gather (Gather)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionSnapshot)
import Hetoimasia.Terrain.Runtime.Backed.Regional (Build)
import qualified Hetoimasia.Terrain.Runtime.Backed.Probe as Probe
import qualified Hetoimasia.Terrain.Runtime.Backed.Query as Query
import qualified Hetoimasia.Terrain.Runtime.Backed.Growth as Growth
import qualified Hetoimasia.Terrain.Runtime.Backed.Txn as Txn
import qualified Hetoimasia.Terrain.Runtime.Backed.WriteProbe as WriteProbe
import Hetoimasia.Terrain.Runtime.Internal.Content (EditVerdict, ReplaceVerdict)
import Hetoimasia.Terrain.Runtime.Internal.Receipts (ObservedCell, PackedRequest, ReceiptTable)
import Hetoimasia.Terrain.Runtime.Receipt (OperationId)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (Backing, StorageService, Ticket)
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Admission, EditBankError, EditBankSpec, Grant)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..), PageNo, StoreIdentity (siExactCorners))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition, GrowthProposal, GrowthView, Store, growthView, storeConfig, storeIdentity, storeHeader)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (CapacityWhy)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreConfig, StoreSpec)
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.State as StoreState
import Hetoimasia.Terrain.Source (Source, SourceError, SourceLimits)

-- ---------------------------------------------------------------------------
-- Authorities

-- | One client of the service, for example one Lua instance. It owns the
-- leases and views made with it. The constructor is private: only the service
-- issues one, and a value made for another service is refused.
data Client = Client !Unique !Word64

instance Eq Client where
  Client a n == Client b m = a == b && n == m

instance Show Client where
  show (Client _ n) = "Client#" <> show n

-- | A client's authority over one arena incarnation. Releasing it, or the
-- arena's closure, revokes it; it is never reused.
data ArenaLease = ArenaLease !Unique !Word64

instance Eq ArenaLease where
  ArenaLease a n == ArenaLease b m = a == b && n == m

instance Show ArenaLease where
  show (ArenaLease _ n) = "ArenaLease#" <> show n

-- | An accepted request. It names a request and carries no authority to settle
-- it: the service alone settles.
data Request = Request !Unique !RequestId

instance Eq Request where
  Request a n == Request b m = a == b && n == m

instance Show Request where
  show (Request _ (RequestId n)) = "Request#" <> show n

-- | A registered view demand producer. Registration creates no window, view or
-- GPU resource.
data View = View !Unique !ViewId

instance Eq View where
  View a n == View b m = a == b && n == m

instance Show View where
  show (View _ (ViewId n)) = "View#" <> show n

-- | One successful tracked replacement of a view's demand (#982): the service it was made by, the view and the identity that
-- replacement installed. It holds no service state: what it observes is read from the view's registration, and only while
-- that registration still carries this identity.
data ViewDemand = ViewDemand !Unique !ViewId !Word64

instance Eq ViewDemand where
  ViewDemand a v n == ViewDemand b w m = a == b && v == w && n == m

instance Show ViewDemand where
  show (ViewDemand _ (ViewId v) n) = "ViewDemand#" <> show v <> "." <> show n

-- ---------------------------------------------------------------------------
-- The settlement seam

-- | What a host supplies to take part in the service's arbitration.
--
-- The three operations are distinct. 'endpointReady' announces that work is
-- staged and could be committed; 'endpointEligible' is the host's grant that
-- it may be; 'endpointSettle' delivers the terminal outcome. The service calls
-- 'endpointSettle' inside the transaction that decides the race, so a
-- settlement is atomic with the content change that accompanies it and with
-- any cancellation: there is no second slot that can win. None of the three may
-- block or 'Control.Concurrent.STM.retry'. A host callback that throws is a
-- provider defect: the transaction is abandoned with nothing committed, the
-- request is failed, and the defect reaches supervision.
--
-- A host may prepare a read's success ('endpointPrepare'): the owner then
-- evaluates the host's preparation of the answer outside every transaction,
-- when it stages the answer, and runs only the prepared settlement in the
-- arbitration, so the host's pure work on a large answer (its conversion, its
-- judgement) is never redone by a commit attempt. Without one, the answer is
-- settled by 'endpointSettle' in the arbitration.
data Endpoint = Endpoint
  { endpointReady ∷ STM ()
  , endpointEligible ∷ STM Bool
  , endpointSettle ∷ Settlement → STM ()
  , endpointPrepare ∷ Maybe (Answer → PreparedSettlement)
  -- ^ The success settlement of a staged answer, prepared; 'Nothing' settles it with 'endpointSettle' in
  -- the arbitration. A prepared settlement settles exactly as 'endpointSettle' of the answer's success
  -- would. THE PREPARED VALUE DEPENDS ONLY ON THE ANSWER AND ON WHAT THE HOST FIXED WHEN IT ADMITTED THE
  -- REQUEST (its limits, its schema): never on state that can change before the commit, which the prepared
  -- settlement reads in the arbitration itself. Evaluating the result to weak head normal form does all of
  -- the host's pure work; the owner does that outside any transaction. It runs no IO and never blocks.
  }

-- | A host's settlement of an answer, prepared outside any transaction ('endpointPrepare'): what the host
-- prepared, held in a strict field, and the transaction the arbitration runs with it, in place of
-- 'endpointSettle' with the answer's success. Evaluating a 'PreparedSettlement' evaluates what was
-- prepared to weak head normal form. The prepared work is a value, never an 'STM' action of its own:
-- the compiler may move work bound outside a function into its body, so a settlement whose
-- preparation is only forced around the action can find it done in the transaction after all.
data PreparedSettlement = ∀ p. PreparedSettlement !p (p → STM ())

-- | The transaction the arbitration runs: the settlement, with what was prepared.
preparedSettle ∷ PreparedSettlement → STM ()
preparedSettle (PreparedSettlement prepared settle) = settle prepared

-- | The one terminal outcome of an accepted request.
data Settlement
  = Succeeded !Answer
  | Failed !Failure
  | Cancelled
  deriving stock (Eq, Show)

-- | What an open may name beyond its name and its source.
newtype OpenOptions = OpenOptions
  { openAllowanceBytes ∷ Maybe Integer
  -- ^ The arena's allowance in bytes; 'Nothing' is the service's own ('configStore', 1 GiB by default).
  }
  deriving stock (Eq, Show)

-- | No option: the service's own allowance.
defaultOpenOptions ∷ OpenOptions
defaultOpenOptions = OpenOptions Nothing

-- | A successful answer.
data Answer
  = AOpened !ArenaLease
  | AAttached !ArenaLease
  | ACell !CellAnswer
  | AColumn !ColumnAnswer
  | ASurface !SurfaceAnswer
  | ARemoved !RemoveAnswer
  | -- | A conditional corner edit: the same answer as a removal's (incarnation, committed content revision, changed).
    ANarrowed !RemoveAnswer
  | -- | A replacement of one to three observed cells, or the replay of its retained receipt.
    AReplaced !ReplaceAnswer
  | -- | The creator's growth: the allowance now committed, and whether it changed (an
    -- equal size succeeds idempotently with nothing changed).
    AGrown !GrowAnswer
  | -- | The creator's explicit retry: the conditions it verified gone and cleared, and
    -- those that remain (a persistent cause keeps its pause).
    ARetried !RetryAnswer
  | -- | What is known of a cell (#661): its solid and its void, at one content and knowledge revision.
    AKnowledge !KnowledgeAnswer
  | -- | A regional terrain-and-knowledge snapshot (#690), owned by the service until its holder takes
    -- it ('Hetoimasia.Terrain.Runtime.await', 'retire'), then by the holder until it releases it.
    ARegions !RegionBorrow
  | -- | Whether each named region was edited, read from the store's marks at one committed version.
    AEdited !EditedAnswer
  deriving stock (Eq, Show)

-- | A regional snapshot and the identity of the charge its holder releases. It grants no authority:
-- no request, removal, precondition or settlement accepts it. The constructor is private.
data RegionBorrow = RegionBorrow !Unique !HoldId !RegionSnapshot

instance Eq RegionBorrow where
  RegionBorrow a h _ == RegionBorrow b g _ = a == b && h == g

instance Show RegionBorrow where
  show (RegionBorrow _ h _) = "RegionBorrow " <> show h

data KnowledgeAnswer = KnowledgeAnswer
  { knowledgeIncarnation ∷ !ArenaId
  , knowledgeContent ∷ !Revision
  , knowledgeRevision ∷ !Revision
  , knowledgeValue ∷ !D.CellKnowledge
  }
  deriving stock (Eq, Show)

-- | For each region a request named, whether an explicit edit had changed a cell of it, as of one committed version. It holds one
-- entry for each region named, in the order named, and nothing of how it was read.
data EditedAnswer = EditedAnswer
  { editedIncarnation ∷ !ArenaId
  , editedContent ∷ !Revision
  -- ^ The content revision of the committed version the answer was read from.
  , editedFlags ∷ !EditedFlags
  }
  deriving stock (Eq, Show)

-- | The regions of an answer, each with whether it was edited: one constructor of three words for each region, beside its coordinate.
data EditedFlags
  = FlagsEnd
  | FlagEdited !RegionCoord !EditedFlags
  | FlagUnedited !RegionCoord !EditedFlags
  deriving stock (Eq, Show)

-- | The answer of regions, each with whether it was edited, in the order named.
editedAnswer ∷ ArenaId → Revision → [(RegionCoord, Bool)] → EditedAnswer
editedAnswer aid content = EditedAnswer aid content . foldr (\(region, edited) rest → (if edited then FlagEdited else FlagUnedited) region rest) FlagsEnd

-- | The regions an answer names, each with whether it was edited, in the order named.
editedRegions ∷ EditedAnswer → [(RegionCoord, Bool)]
editedRegions = go . editedFlags
  where
    go = \case
      FlagsEnd → []
      FlagEdited region rest → (region, True) : go rest
      FlagUnedited region rest → (region, False) : go rest

data GrowAnswer = GrowAnswer
  { grownIncarnation ∷ !ArenaId
  , grownAllowance ∷ !Word64
  , grownChanged ∷ !Bool
  }
  deriving stock (Eq, Show)

data RetryAnswer = RetryAnswer
  { retriedIncarnation ∷ !ArenaId
  , retriedCleared ∷ ![Condition]
  , retriedRemaining ∷ ![Condition]
  , -- | The remaining conditions no retry can clear: a failure that caused one was not kept (past the
    -- bound of kept failures, or with no page), so it cannot be re-tested. The arena stays paused,
    -- and readable, until it is closed.
    retriedUntilClosed ∷ ![Condition]
  }
  deriving stock (Eq, Show)

-- | A cell: air, or a material and shape, at one revision of one incarnation.
data CellAnswer = CellAnswer
  { cellIncarnation ∷ !ArenaId
  , cellRevision ∷ !Revision
  , cellValue ∷ !Cell
  }
  deriving stock (Eq, Show)

-- | The complete runs of a finite half-open range of one column.
data ColumnAnswer = ColumnAnswer
  { columnIncarnation ∷ !ArenaId
  , columnRevision ∷ !Revision
  , columnAnswerRuns ∷ ![Run]
  }
  deriving stock (Eq, Show)

-- | The highest occupied cell of a column, or an explicit absence.
data SurfaceAnswer = SurfaceAnswer
  { surfaceIncarnation ∷ !ArenaId
  , surfaceRevision ∷ !Revision
  , surfaceTop ∷ !(Maybe Occupied)
  }
  deriving stock (Eq, Show)

-- | A removal's or a narrowing's: whether anything changed and the committed content revision (a narrowing always changes).
data RemoveAnswer = RemoveAnswer
  { removeIncarnation ∷ !ArenaId
  , removeRevision ∷ !Revision
  , removeChangedFlag ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | A replacement's: the operation it answers, the incarnation, the content revision the deciding transaction committed
-- (the arena's own when nothing changed) and whether it changed terrain. A replay delivers the original one.
data ReplaceAnswer = ReplaceAnswer
  { replacedOperation ∷ !OperationId
  , replacedIncarnation ∷ !ArenaId
  , replacedRevision ∷ !Revision
  , replacedChanged ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | The expected domain failures, with bounded attribution.
data Failure
  = NotFound
  | ArenaClosed
  | StaleView
  | -- | The operation identity is held for a different request (settled or not): nothing was changed.
    IdentityConflict
  | -- | What the edit would leave pending does not fit what is left of a discovery limit, named by its resource. Nothing was
    -- changed or kept, and the same edit can be asked again.
    AtCapacity !D.Capacity
  | -- | No longer produced: a replacement the local detour test cannot certify is prepared through the store's build and
    -- commits. The value stays in the vocabulary.
    MaySeal
  | -- | The request was overtaken by a committed edit and can no longer be admitted
    -- (its demand left the configured extent, or the retained edits are full).
    Superseded !Text
  | NameInUse
  | Definition !SourceError
  | TooLarge !QueryError
  | SourceFailure !Text
  | -- | An expected storage outcome (requirement 8): the arena's source is too complex,
    -- its file is unsupported or could not be reserved, or its storage is full, failing
    -- or corrupt, or a growth was not larger. Never air, never the regenerated source.
    StorageFailed !StorageFault
  | -- | An unexpected defect of the host or its accounting; never air.
    HostFailure !Text
  | -- | The game's generator of a function arena ('Hetoimasia.Terrain.Generated') refused or threw: which, and where.
    Generator !GeneratorFailure
  deriving stock (Eq, Show)

-- | What of a function arena's generator failed. An exception's text goes to the log, never into the failure; one in the
-- 'Control.Exception.SomeAsyncException' hierarchy is never one of these: it propagates in the thread it reached.
data GeneratorFailure
  = -- | The specification was refused when the open made it.
    SpecificationRefused !GeneratedError
  | -- | Something of the specification threw while the open made it: the material-name mapping, or another of its values.
    SpecificationThrew
  | -- | The chunk of this region was refused when it was packed. A sky level outside the stated levels in any of the chunk's
    -- columns is one of these ('Hetoimasia.Terrain.Generated.SkyOutsideLevels', naming that column).
    ChunkRefused !RegionCoord !ChunkFailure
  | -- | A function threw while the chunk of this region was packed: the chunk function, or the sky-level function for one of its
    -- columns (packing does not tell the two apart).
    ChunkThrew !RegionCoord
  | -- | The sky level of a read's own column, asked when the read was formed, was outside the stated levels, or the sky-level
    -- function threw for it.
    ColumnSkyFailed !Column
  deriving stock (Eq, Show)

-- | Why the service refused to admit anything. A refusal creates no request,
-- no work and no reservation.
data Refused
  = -- | Temporary pressure, with the model's reason when a bank or slot is full.
    RefusedBusy !BusyWhy
  | -- | Forged, foreign, released or wrong-service authority.
    RefusedAuthority
  | -- | A request that can never succeed.
    RefusedInvalid !Text
  | -- | An identity would wrap.
    RefusedExhausted
  | -- | The service, or the session that admits it, is closed.
    RefusedClosed
  deriving stock (Eq, Show)

-- | What 'Busy' names.
data BusyWhy
  = BusyModel !BusyReason
  | BusyArenas
  | BusyLeases
  | BusyViews
  | BusyClients
  | BusyRetained
  | -- | The arena's receipt table has no slot for a fresh operation identity, or a request for the identity is still in
    -- flight: a retry with the same identity and request is answered by its receipt, or finds a slot, once the
    -- identity is acknowledged or its request ends.
    BusyReceipts
  deriving stock (Eq, Show)

-- | What a cancellation found.
data CancelResult
  = -- | The request was unsettled; cancellation won, nothing was committed.
    CancelWon
  | -- | The request had already reached its terminal outcome.
    AlreadySettled
  | -- | The request belongs to another service.
    CancelForeign
  deriving stock (Eq, Show)

-- | A removal's optional content precondition: the incarnation and the content
-- revision a displayed view was built from.
data Precondition = Precondition !ArenaId !Revision
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Configuration and ports

-- | The service's configuration.
data Config = Config
  { configLimits ∷ !Limits
  , configMaxArenas ∷ !Int
  , configMaxLeases ∷ !Int
  , configMaxViews ∷ !Int
  , -- | Registered clients: a client record is state the service holds, so it is bounded.
    configMaxClients ∷ !Int
  , configSourceLimits ∷ !SourceLimits
  , configQueryLimits ∷ !QueryLimits
  , -- | The first identity every counter issues. The default is zero; a test
    -- raises it to exercise exhaustion without issuing billions.
    configFirstIdentity ∷ !Word64
  , -- | The revision a new arena's content, knowledge and store revisions start at
    -- (zero by default; a test raises it to reach their exhaustion through the service).
    configFirstRevision ∷ !Word64
  , -- | The CPU snapshot backing bank, in accounted bytes, carved out of the
    -- configured staging bank: the accounting model is built with the rest. Every
    -- outstanding snapshot is charged its own restricted backing against it until
    -- its last borrower releases it, so retained old versions of an edited region
    -- stay accounted.
    configRetainedBytes ∷ !Word64
  , -- | A new arena's allowance and the store's overhead (P-15: 1 GiB by default).
    configStore ∷ !StoreSpec
  , -- | The division of the one 64 MiB edit bank (48/8/8).
    configEditBank ∷ !EditBankSpec
  , -- | The source compiler's bounds (#660: 16 MiB result, 48 MiB peak, ...).
    configConnectivity ∷ !C.ConnectivityLimits
  , -- | The discovery model's bounds (#661: at most 64 structural updates a batch).
    configDiscovery ∷ !D.DiscoveryLimits
  , -- | The generation workers, which run the chunk function of every function arena: at least one, two by default. They start
    -- with the service whether or not an arena over a function is ever opened.
    configGenerationWorkers ∷ !Int
  , -- | Whether the service sets aside what function arenas opened to accept exact corner contents take ('AcceptExactCorners'); off by
    -- default. It permits nothing: an arena accepts them only by its own open, which a service without this refuses. What it costs every
    -- arena of the service is the room the larger reserve takes from views and holds: at the default limits 9,079,296 bytes more of the
    -- staging bank kept for explicit requests, so fewer camera loads at once. The limits are checked with it when the service is built.
    configFundExactCorners ∷ !Bool
  }

-- | The configuration cannot be built: the limits, with the snapshot bank taken out of the
-- staging bank and the compile account out of the resident bank, do not satisfy the residency
-- model's minimum budgets; or the store's allowance or the edit bank's division is refused.
data ConfigError
  = ConfigError !LimitError
  | ConfigStore !StoreState.ConfigError
  | ConfigEditBank !EditBankError
  | -- | The compile account cannot hold every arena the cap admits at its per-arena bound (one
    -- compilation's peak is below one arena's share), or its size is not representable: what the
    -- arenas need, and what the account would be.
    ConfigCompileBank !Integer !Integer
  | -- | The edit bank cannot fund one read beside the worst transaction and every reader pin: the
    -- account, what it needs and what it has.
    ConfigEditBankReads !Text !Integer !Integer
  | -- | The staging a removal reserves for its whole life ('R.removalStagingBytes') is less than
    -- its parts ('removalStagingParts'): what they need and what it is.
    ConfigRemovalStaging !Integer !Integer
  | -- | The query limits let a read keep more runs than its pin credit can hold beside the pages one read
    -- step needs: what the worst read keeps, and what the credit leaves for it.
    ConfigQueryKeep !Integer !Integer
  | -- | Fewer than one generation worker ('configGenerationWorkers'): the number asked for.
    ConfigGenerationWorkers !Int
  deriving stock (Show)

instance Exception ConfigError

-- | The parent session's admission, readable inside the arbitration.
newtype SessionAdmission = SessionAdmission
  { sessionOpen ∷ STM Bool
  }

-- | The supervision capability: how the service starts its owner, and the
-- control it gets back. The owner thread never holds either, and in particular
-- never holds the runtime control.
newtype Supervisor = Supervisor
  { superviseOwner ∷ WorkerDefinition () → IO OwnerControl
  }

-- | What the service may do to the owner it started: ask it to stop. The owner
-- stops only when asked, so that its orderly return after the service closed is
-- never mistaken for an unexpected exit of a supervised service.
data OwnerControl = OwnerControl
  { stopOwner ∷ IO ()
  , -- | Succeeds only once the owner's worker has published its terminal
    -- outcome: the proof that nothing of the owner is still running.
    awaitOwnerEnd ∷ STM ()
  }

-- | Controlled gates and fault points on the owner thread, called outside any
-- transaction. The default does nothing. A gate blocks the owner at a point; an
-- exception injected at a point is a failure of the step it names.
--
-- 'probeInterning' is a test seam on an open's preparation: it is applied to the
-- interning of the open's source into its palette, the value the owner evaluates
-- outside every transaction before it stages the open ('PointPrepared'). The
-- default ('Probe') leaves it unchanged; a test observes its evaluation or
-- injects a failure through it. 'probeAnswer' is the same seam on a read's
-- answer: it is applied to the answer the owner stages, before the host's
-- preparation of its settlement is evaluated ('PointPrepared'), so a test can
-- observe how much of the answer that preparation evaluates.
data Probe = ProbeWith
  { probePoint ∷ Point → IO ()
  , probeInterning ∷ Either PaletteError Palette → Either PaletteError Palette
  , probeAnswer ∷ Answer → Answer
  }

-- | A probe of points alone: the interning and the answers are left unchanged.
pattern Probe ∷ (Point → IO ()) → Probe
pattern Probe point ← ProbeWith point _ _
  where
    Probe point = ProbeWith point id id

{-# COMPLETE Probe #-}

noProbe ∷ Probe
noProbe = Probe (\_ → pure ())

-- | The points the owner reports.
data Point
  = -- | A read captured its source and overlay revision.
    PointCaptured !RequestId !ArenaId !Revision
  | -- | Work was staged, before it was published as staged.
    PointStaging !RequestId
  | -- | Staged work is about to be offered to the arbitration.
    PointBeforeCommit !RequestId
  | -- | A request's settlement work (an open's palette, or the settlement its host prepared for a staged
    -- answer) was evaluated, outside every transaction, and is about to be staged.
    PointPrepared !RequestId
  | -- | A commit won and published.
    PointCommitted !RequestId !Revision
  | -- | A private step of a request's closure published: records of its build, which no reader sees.
    PointCheckpointed !RequestId !ArenaId
  | -- | A load job is about to run.
    PointJob !ArenaId !RegionCoord
  | -- | A victim's detail is about to be discarded.
    PointVictim !ArenaId !RegionCoord
  | -- | The session's mutating transaction was granted: to an explicit request (its id) or to
    -- internal work of an arena (discovery or reclamation).
    PointGranted !(Maybe RequestId) !ArenaId
  | -- | An open's compilation was charged its peak to the compile account and is about to run its
    -- first quantum (the session's one compilation).
    PointCompiling !RequestId
  | -- | A request's preparation is about to start (its gather, its staging, an open's task).
    PointPreparing !RequestId
  | -- | A request's pinned read has returned and is about to be given to it.
    PointGathered !RequestId
  | -- | A growth's or a pending extra's release's run in the slot has ended (the slot is free).
    PointGrowthEnded !ArenaId
  | -- | The slot's transaction took a step (named by the phase it is now in) and the owner is about
    -- to record it. Reported under an uninterruptible mask: an exception sent to the owner while a
    -- test holds this point arrives after the point, which is between the step's effect and its record.
    PointSlotStepped !ArenaId !Text
  | -- | The slot was granted to discovery of the arena (reported after its 'PointGranted').
    PointDiscoveryGranted !ArenaId
  | -- | A discovery transaction of the arena published.
    PointDiscoveryCommitted !ArenaId
  | -- | A request's pinned read delivered this many removed runs (what it kept of its columns).
    PointGatheredRuns !RequestId !Int
  | -- | A load job's pinned read of its region returned: the runs it kept and the columns it read.
    PointLoadGathered !ArenaId !RegionCoord !Int !Int
  | -- | A request's pinned read submitted the read of this page of its store.
    PointGatherPage !RequestId !PageNo
  | -- | A request's pinned read ended: the most pages its window held, the pages it may pin, the runs it
    -- kept and the most it could keep (its cap), and the levels it read, @[lo, hi)@ of each column.
    PointGatherWindow !RequestId !Int !Int !Int !Int ![(Int64, Int64)]
  | -- | A regional snapshot's build is about to take a quantum, with the regions it has finished.
    PointRegionStep !RequestId !Int
  | -- | A generation worker (its index) is in its startup, before its guard is registered. Reported on that worker's thread.
    PointGenerationStartup !Int
  | -- | The running jobs that waited for a region's generation call have taken the chunk it gave, which has not been published
    -- yet: none of their reads has started.
    PointChunkTaken !ArenaId !RegionCoord
  deriving stock (Eq, Show)

-- | An unexpected defect, kept with bounded context.
-- | A recorded defect and whether the owner has already reported it to supervision
-- (by ending with it, or by being about to throw it).
data DefectRecord = DefectRecord
  { defectSeq ∷ !Word64
  , defectReported ∷ !Bool
  , defectOf ∷ !Defect
  }

data Defect
  = ProviderDefect !Text
  | AccountingDefect !Text
  | OwnerDefect !Text
  deriving stock (Eq, Show)

instance Exception Defect

-- ---------------------------------------------------------------------------
-- The service

-- | The service handle. Its constructor is private.
data Service = Service
  { serviceTag ∷ !Unique
  , serviceState ∷ !(TVar St)
  , serviceConfig ∷ !Config
  , serviceAdmission ∷ !SessionAdmission
  , serviceLogger ∷ !Logger
  , serviceProbe ∷ !Probe
  , -- | The storage backend (#663) the service runs inside its own scope.
    serviceStorage ∷ !StorageService
  , -- | The ONE 64 MiB edit bank (48/8/8), shared by the owner and the storage backend.
    serviceEditBank ∷ !(TVar Admission)
  , -- | Where the arenas' private files are created.
    serviceDirectory ∷ !ByteString
  , -- | The validated store configuration of a new arena (its allowance).
    serviceStoreConfig ∷ !StoreConfig
  , -- | The compile account: the part of the resident bank carved out for compiled
    -- connectivity (every arena's result and the one active compilation's peak).
    serviceCompileBank ∷ !Word64
  , -- | The port's test refusal of a build step ('Hetoimasia.Terrain.Runtime.Backed.Port.spBuildRefusal').
    serviceBuildRefusal ∷ !(STM (Maybe CapacityWhy))
  , -- | The port's test answer that an edit is planned without its ground ('Hetoimasia.Terrain.Runtime.Backed.Port.spGroundWithheld').
    serviceGroundWithheld ∷ !(STM Bool)
  }

-- ---------------------------------------------------------------------------
-- Commands and requests

-- | A command, with the authority and validated inputs it needs.
data Cmd
  = -- | An open: the name, the validated source, the creating client, and the allowance of the arena's store
    -- (the service's own, or the one the open named, validated by the same rules at admission).
    COpen !Text !ArenaGround !ExactCorners !Word64 !StoreConfig
  | -- | An attach by name for this client.
    CAttach !Text !Word64
  | -- | An attach through a live creator lease (its identity) rather than a name, for this client: it issues a nonowner lease.
    CAttachFrom !Word64 !Word64
  | -- | A cell read, with its column's sky level when it was asked (a read over a function arena that meets the stated levels). The
    -- tile and the sky level are unpacked into the command, so a staged read's record keeps its bound ('ReadSky').
    CCell {-# UNPACK #-} !TileCoord {-# UNPACK #-} !ReadSky
  | -- | A column read ('CColumn'), with its column's sky level as a cell read keeps it, its range and sky level unpacked as a cell
    -- read's are. Which of the two constructors it has tells whether its arena's cells may hold exact corner contents, which its
    -- record's charge follows ('columnRecordBytes'): a field for it would be a word more in the record of every column read.
    COrdinaryColumn !Column {-# UNPACK #-} !ZRange {-# UNPACK #-} !ReadSky
  | CExactColumn !Column {-# UNPACK #-} !ZRange {-# UNPACK #-} !ReadSky
  | CSurface !Column
  | -- | A surface read over a function arena: its column, the levels @[lo, hi)@ its answer can lie in, which are its whole demand
    -- (from the level under the stated lowest, or the stated lowest where the source states air below it or the column has no
    -- level there, up to its column's sky level; empty
    -- when it can find no cell and asks for nothing), and its sky level as a cell read keeps one (none where the stated levels are
    -- equal). Once its walk finds the answer the range is that one tile, the demand it is admitted again with. A constructor of its
    -- own, so a recipe surface's record keeps its bound.
    CGeneratedSurface !Column {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !ReadSky
  | CRemove !TileCoord !(Maybe Precondition)
  | -- | A conditional narrowing: the cell the caller observed, by the arena's palette ('ObservedCell'), the corners it keeps, and its
    -- precondition.
    CNarrow !TileCoord !ObservedCell !CornerMask !(Maybe Precondition)
  | -- | A replacement of one to three observed cells, as its receipt slot holds the request: the incarnation and revision the
    -- caller observed (its precondition) and the entries in the order of their positions. Its operation identity is the
    -- request's ('reqReceipt').
    CReplace !PackedRequest
  | -- | A replacement that has settled with its answer and waits to be taken. Nothing of the request's entries or demand is
    -- kept, and the constructor allocates nothing, so the whole record the service holds fits its charge.
    CSettledReplace
  | -- | A removal or a narrowing that has settled with its answer and waits to be taken: nothing of its cell, what it observed, its
    -- precondition or its demand is kept, and the constructor allocates nothing.
    CSettledEdit
  | -- | A read of the model that has settled with its answer and waits to be taken: nothing of its command or demand is kept,
    -- only how many regions it demands, which the model still charges it for until then.
    CSettledRead !Int
  | -- | A replacement a content commit overtook ('overtakeSTM'): it can only settle @stale_view@. Nothing of its entries, demand
    -- or reservations is kept (its receipt slot, reserved under its request, is released with it), and the constructor
    -- allocates nothing.
    COvertaken
  | -- | A replayed answer that has been delivered and waits to be taken: the answer was its host's.
    CAnswered
  | -- | What is known of a cell.
    CKnowledge !TileCoord
  | -- | What is known of a cell of a function arena: the tile, the sky levels its caller asked, from which its demand follows, and how
    -- many regions that demand names. All are unpacked, and the constructor is its own, so a recipe's record keeps its bound.
    CGeneratedKnowledge {-# UNPACK #-} !TileCoord {-# UNPACK #-} !KnowledgeSkies {-# UNPACK #-} !Int
  | -- | A regional snapshot of these regions, charged to this hold from admission to release. Settled, it names no region: the
    -- record keeps only the hold, to hand over or release.
    CRegions ![RegionCoord] !HoldId
  | -- | A read of whether each of these regions was edited: the units its record is charged ('editedUnits'), counted once at
    -- admission, and the regions. It holds no hold, no reservation and no residency demand. The units are what its record is charged
    -- for in every state, so no state walks a list.
    CEdited {-# UNPACK #-} !Int ![RegionCoord]
  | -- | Its answer, read: the outcome is decided, its host is told it is ready ('Announced') and the arbitration settles it, as a
    -- replay's. The record holds its units, from the regions its build counted, and the one form its delivery takes, so it fits its
    -- charge while the answer waits for its host and nothing walks the flags to settle it.
    CEditedRead {-# UNPACK #-} !Int {-# UNPACK #-} !EditedDelivery
  | -- | Settled: the answer is its host's, and the record keeps only its units, which it is charged for until it is taken.
    CEditedSettled {-# UNPACK #-} !Int
  | -- | The creator's growth to an allowance (bytes, validated at admission).
    CGrow !Word64
  | -- | The creator's explicit retry of a paused arena.
    CRetry
  | -- | A replay of a receipt, fixed at its admission: the receipt's four fields and nothing else, so the record the service
    -- holds fits its charge while it waits for its host.
    CReplayed !OperationId !ArenaId !Revision !Bool
  | -- | An identity conflict, fixed at its admission.
    CConflicted

-- | A column read: its column, range and sky level, and whether its arena's cells may hold exact corner contents.
pattern CColumn ∷ Column → ZRange → ReadSky → ExactCorners → Cmd
pattern CColumn column range sky exact ← (columnRead → Just (column, range, sky, exact))
  where
    CColumn column range sky = \case
      RefuseExactCorners → COrdinaryColumn column range sky
      AcceptExactCorners → CExactColumn column range sky

{-# COMPLETE COpen, CAttach, CAttachFrom, CCell, CGeneratedSurface, CNarrow, CReplace, CSettledReplace, CSettledEdit, CSettledRead, COvertaken, CAnswered, CKnowledge, CGeneratedKnowledge, CRegions, CEdited, CEditedRead, CEditedSettled, CGrow, CRetry, CReplayed, CConflicted, CSurface, CRemove, CColumn #-}

columnRead ∷ Cmd → Maybe (Column, ZRange, ReadSky, ExactCorners)
columnRead = \case
  COrdinaryColumn column range sky → Just (column, range, sky, RefuseExactCorners)
  CExactColumn column range sky → Just (column, range, sky, AcceptExactCorners)
  _ → Nothing

-- | The accounted bytes the service's own record of a request holds, charged to the retained bank until it is taken, discarded
-- or cancelled: a read's record ('readRecordBytes') for a cell, surface, knowledge or regional snapshot read until its answer is
-- settled, a column read's, which also covers the runs its answer can hold ('columnRecordBytes', under the service's query
-- limits), a one-region command record for every other request (for a request whether regions were edited, one that
-- grows with the regions it names, 'editedRecordBytes'), and the two-region one for every request about a replacement (of one cell
-- or two, in every state, its replay and its identity conflict), so that whatever the bank admits to commit it can admit to replay.
-- A settled read keeps no command ('CSettledRead'), and a settled regional snapshot's record, which keeps only its hold, is charged
-- the one-region record by the request's phase, not here.
recordBytesOf ∷ QueryLimits → Cmd → Word64
recordBytesOf limits = \case
  CCell {} → readRecordBytes
  CColumn _ range _ exact → columnRecordBytes exact limits range
  CSurface {} → readRecordBytes
  CGeneratedSurface {} → readRecordBytes
  CKnowledge {} → readRecordBytes
  CGeneratedKnowledge {} → readRecordBytes
  CRegions {} → readRecordBytes
  CReplace {} → replacementRecordBytes
  CSettledReplace → replacementRecordBytes
  CSettledEdit → commandRecordBytes 1
  COvertaken → replacementRecordBytes
  CReplayed {} → replacementRecordBytes
  CConflicted → replacementRecordBytes
  CAnswered → replacementRecordBytes
  -- the regions it names, then the answer for each, are kept until the answer is taken
  CEdited units _ → editedRecordBytes units
  CEditedRead units _ → editedRecordBytes units
  CEditedSettled units → editedRecordBytes units
  _ → commandRecordBytes 1

-- | The 128-byte units a request whether regions were edited is charged beyond its record's own 128 bytes, from its admission until its
-- answer is taken: one for each region it names, and one more when its host prepares its settlement ('endpointPrepare'). What it holds
-- for a region is at most a coordinate and a list cell, then the coordinate and the cell of its answer ('EditedFlags'); its own record
-- holds one form of the answer's delivery ('CEditedRead') and no staged record, so a request of one region fits. A preparing host's
-- value keeps the boxed answer the engine handed it alive while the request waits for its grant, which the further unit covers; the
-- host's callback and its own state are the host's, as its endpoint is.
editedUnits ∷ Bool → Int → Int
editedUnits prepares regions = regions + fromEnum prepares

-- | The record of a request whether regions were edited, charged so many units ('editedUnits'): 128 bytes and 128 for each.

-- | How a read answer waiting for its host is delivered: the answer itself, settled through the endpoint when the host grants it, or
-- the host's own settlement of it, prepared outside every transaction before the host was told it is ready ('endpointPrepare'). The
-- record keeps one or the other, never both.
data EditedDelivery
  = DeliverAnswer {-# UNPACK #-} !EditedAnswer
  | DeliverPrepared !PreparedSettlement
editedRecordBytes ∷ Int → Word64
editedRecordBytes units = commandRecordBytes (4 * fromIntegral units)

-- | The record of a request about a replacement, the largest a replay needs.
replacementRecordBytes ∷ Word64
replacementRecordBytes = commandRecordBytes 2

-- | The record of a cell, column, surface, knowledge or regional snapshot read, from its admission until its answer is settled:
-- 128 bytes and two of the edited read's 128-byte units ('editedRecordBytes'), 384, whether its host settles directly or prepares.
readRecordBytes ∷ Word64
readRecordBytes = editedRecordBytes 2

-- | The runs a column read's record is charged for: the levels its range asks for, at most the returned-run limit, a limit below
-- zero counting as zero. A range of that many levels holds no more runs, and an answer past the limit fails ('TooManyRuns'), so
-- the charge covers every answer the read can stage. Computed from the range and the limits in constant time; nothing is kept for it.
columnRunsCharged ∷ QueryLimits → ZRange → Int
columnRunsCharged limits range = fromInteger (min (zRangeLevels range) (toInteger (max 0 (limitReturnedRuns limits))))

-- | The record of a column read, from its admission until its answer is settled: a read's record ('readRecordBytes') and
-- 'returnedRunBytes' for each run it is charged for ('columnRunsCharged'), or 'returnedExactRunBytes' over an arena whose cells may hold
-- exact corner contents, whose answer keeps them compactly in every run. It is the same in every state the read passes through,
-- staged with its grant withheld and read again when stale included, so a column never asks the retained bank for more after it is
-- admitted.
columnRecordBytes ∷ ExactCorners → QueryLimits → ZRange → Word64
columnRecordBytes exact limits range = readRecordBytes + fromIntegral (columnRunBytes exact) * fromIntegral (columnRunsCharged limits range)

-- | The most bytes one run of a column's answer holds, by whether the arena's cells may hold exact corner contents.
columnRunBytes ∷ ExactCorners → Int
columnRunBytes = \case
  RefuseExactCorners → returnedRunBytes
  AcceptExactCorners → returnedExactRunBytes

-- | Prepared work, tagged with the incarnation and revision it was built for. A read's staged answer is not kept here: it is kept in
-- its request's phase ('ReqPhase').
data Staged = Staged
  { stagedArena ∷ !(Maybe ArenaId)
  , stagedRevision ∷ !Revision
  , -- | For a creator command (growth, retry): the arena's allowance and growth state it was
    -- prepared against. It is stale once either moves, and prepared again.
    stagedBasis ∷ !(Maybe CreatorBasis)
  , stagedWork ∷ !StagedWork
  , -- | For a staged answer whose host prepares its settlement ('endpointPrepare'): that settlement,
    -- evaluated before it was staged. The arbitration runs it; nothing else of it is computed there.
    stagedSettlement ∷ !(Maybe PreparedSettlement)
  }

-- | What a creator command's preparation reads of its arena's store: the allowance and the
-- growth state. A growth's commit, its abandonment and a pending extra's release move it; a
-- removal, discovery or reclamation does not.
-- | What a creator command's preparation read of its arena: the allowance, the growth state, each
-- recorded fault's generation (a failure that added evidence since makes the work stale), and, for
-- a retry's certification only, each condition's count of failure events.
data CreatorBasis = CreatorBasis !Word64 !GrowthView ![(Condition, Word64)] !(Maybe [(Condition, Word64)])
  deriving stock (Eq, Show)

-- | The basis of a growth, a release, or a retry's release of a pending extra: a repeat failure on a
-- page already recorded does not move it, so a stream of such failures cannot keep it stale.
creatorBasisOf ∷ Arena → CreatorBasis
creatorBasisOf arena =
  CreatorBasis
    (StoreState.cfgAllowanceBytes (storeConfig (arenaStore arena)))
    (growthView (arenaStore arena))
    [(c, faultGeneration r) | (c, r) ← Map.toList (arenaFaults arena)]
    Nothing

-- | THE BASIS OF A RETRY'S CERTIFICATION (its write probe's result, its re-read, its staged answer):
-- 'creatorBasisOf' and every condition's count of failure events, so EVERY failure recorded since,
-- a repeat on a page already recorded included, makes what certifies its condition stale.
retryBasisOf ∷ Arena → CreatorBasis
retryBasisOf arena = case creatorBasisOf arena of
  CreatorBasis allowance growth generations _ → CreatorBasis allowance growth generations (Just [(c, faultEvents r) | (c, r) ← Map.toList (arenaFaults arena)])

-- | Whether a basis still holds: compared with the arena's own basis of the same kind.
basisFresh ∷ Arena → CreatorBasis → Bool
basisFresh arena basis@(CreatorBasis _ _ _ certification) =
  basis == maybe (creatorBasisOf arena) (const (retryBasisOf arena)) certification

-- | A creator command: a growth or an explicit retry of the creator's arena.
isCreatorCommand ∷ Req → Bool
isCreatorCommand req = case reqCmd req of CGrow {} → True; CRetry → True; _ → False

-- | Whether staged work still stands on what its arena's store holds now (always, for work that
-- is not a creator command's).
creatorFresh ∷ Arena → Staged → Bool
creatorFresh arena sg = maybe True (basisFresh arena) (stagedBasis sg)

data StagedWork
  = StagedAnswer !Answer
  | -- | What a whole-cell removal or a narrowing found when its cell was read: the verdict alone, like a replacement's.
    StagedEdit !EditVerdict
  | -- | What a replacement found when its cells were read: the verdict, and the store version they were read at. A version published
    -- since, whether it changed content or not, stages the replacement again.
    StagedReplacement !ReplaceVerdict !Word64
  | -- | An attach, decided in the arbitration itself.
    StagedControl
  | -- | An open, decided in the arbitration itself, with its source interned into the arena's palette:
    -- computed and evaluated before it was staged, so no transaction interns.
    StagedOpen !(Either PaletteError Palette)
  | -- | A creator's growth to a larger allowance, validated by the store's proposal: it takes
    -- the session's slot when its host is eligible.
    StagedGrowth !GrowthProposal
  | -- | An explicit retry of an arena whose earlier growth left an extra pending: the release takes
    -- the session's slot (it is a mutation of the backing) when its host is eligible, then the retry
    -- goes on.
    StagedRelease
  | -- | An explicit retry whose probe certified these conditions gone: its arbitration clears them
    -- (and the capacity pause, when the next transaction fits) in the transaction that settles it,
    -- with the host's eligibility, so a retry that is cancelled, not eligible or whose settlement
    -- fails clears nothing.
    StagedRetry ![Condition]
  | -- | An explicit retry whose recorded failures include writes: its write probe of those pages takes
    -- the session's slot (it is a transaction, never published) when its host is eligible; the retry
    -- is prepared again on the probe's result.
    StagedWriteProbe ![PageNo]

-- | Where a request stands.
--
-- A READ'S ANSWER, ONCE STAGED, IS KEPT IN THE PHASE ITSELF, as one constructor of a cell, surface, knowledge, column or regional
-- snapshot read ('stagedReadOf'): the content and knowledge revisions it was read at and ONE form of its delivery, the answer for a
-- host that settles directly or the prepared settlement for one that prepares ('endpointPrepare'), never both. The request keeps no
-- demand while it waits and a regional snapshot's command names no region; the command is kept, so a stale answer is computed again
-- from it. A preparing host's surface keeps beside its settlement the level of the top its answer found, from which a stale one is
-- admitted again with the demand its gather had found ('Hetoimasia.Terrain.Runtime.Internal.Core.demandAtLevel'). A regional
-- snapshot, never computed again, keeps no revision and keeps its footprint, evaluated when it was staged, which its charge becomes
-- at settlement.
data ReqPhase
  = Waiting
  | StagedPhase !Staged
  | -- | A read's answer, staged for a host that settles it directly: the content and knowledge revisions it was read at, and the answer.
    ReadStaged {-# UNPACK #-} !Revision {-# UNPACK #-} !Revision !Answer
  | -- | A read's answer, staged for a host that prepares its settlement: the revisions, and the prepared settlement.
    ReadPrepared {-# UNPACK #-} !Revision {-# UNPACK #-} !Revision !PreparedSettlement
  | -- | A surface's answer, staged for a host that prepares its settlement: the revisions, the prepared settlement, and the level of
    -- the top its answer found (level 0 for a column with none).
    SurfacePrepared {-# UNPACK #-} !Revision {-# UNPACK #-} !Revision !PreparedSettlement {-# UNPACK #-} !Int64
  | -- | A regional snapshot, staged for a host that settles it directly: the answer and its footprint.
    RegionalStaged !Answer {-# UNPACK #-} !Word64
  | -- | A regional snapshot, staged for a host that prepares its settlement: the prepared settlement and the snapshot's footprint.
    RegionalPrepared !PreparedSettlement {-# UNPACK #-} !Word64
  | -- | The host of a request whose command already decides its outcome (a replay, an identity conflict, an overtaken
    -- replacement) has been told that outcome is ready: nothing is staged for it, and the arbitration settles it whatever
    -- has been published since.
    Announced
  | -- | Settled, but its accepted result stays charged until retired.
    Done

-- | A staged read, as the owner judges and settles it: the revisions it was read at (none for a regional snapshot), its one delivery,
-- and the footprint a regional snapshot settles with. A view, built when it is read; the phase is what is kept.
data StagedRead = StagedRead
  { readRevisions ∷ !(Maybe (Revision, Revision))
  , readDelivery ∷ !(Either PreparedSettlement Answer)
  , readFootprint ∷ !(Maybe Word64)
  }

-- | The staged read a phase holds, if it holds one.
stagedReadOf ∷ ReqPhase → Maybe StagedRead
stagedReadOf = \case
  ReadStaged content knowledge answer → Just (StagedRead (Just (content, knowledge)) (Right answer) Nothing)
  ReadPrepared content knowledge prepared → Just (StagedRead (Just (content, knowledge)) (Left prepared) Nothing)
  SurfacePrepared content knowledge prepared _ → Just (StagedRead (Just (content, knowledge)) (Left prepared) Nothing)
  RegionalStaged answer footprint → Just (StagedRead Nothing (Right answer) (Just footprint))
  RegionalPrepared prepared footprint → Just (StagedRead Nothing (Left prepared) (Just footprint))
  _ → Nothing

-- | The phase of a read's staged answer, from what was read and what its host prepared ('ReqPhase'): a regional snapshot's with its
-- footprint, a surface's with the level of the top it found when its host prepares.
stagedReadPhase ∷ Revision → Revision → Answer → Maybe PreparedSettlement → Maybe Word64 → ReqPhase
stagedReadPhase content knowledge answer prepared footprint = case (footprint, prepared) of
  (Just bytes, Nothing) → RegionalStaged answer bytes
  (Just bytes, Just settlement) → RegionalPrepared settlement bytes
  (Nothing, Nothing) → ReadStaged content knowledge answer
  (Nothing, Just settlement) → case answer of
    ASurface found → SurfacePrepared content knowledge settlement (surfaceLevel found)
    _ → ReadPrepared content knowledge settlement

-- | The level of the top a surface's answer found, level 0 for a column with none: what its demand is made from.
surfaceLevel ∷ SurfaceAnswer → Int64
surfaceLevel = maybe 0 (axisValue . occupiedLevel) . surfaceTop

-- | The level of the top a staged surface's answer found, from the phase that keeps it.
stagedSurfaceLevel ∷ ReqPhase → Maybe Int64
stagedSurfaceLevel = \case
  ReadStaged _ _ (ASurface found) → Just (surfaceLevel found)
  SurfacePrepared _ _ _ level → Just level
  _ → Nothing

-- | An accepted request.
-- | What the owner holds for a request while it delivers the result of a build. The number of regions an edited read answers for is
-- strict: it is what the request's record in the retained bank is charged for, and a lazy count would keep the whole list of flags alive.
data Delivery
  = -- | A regional snapshot's copies.
    DeliversRegions
  | -- | An edited read's flags, with the regions its record is charged for and whether its host prepares its settlement
    -- ('editedUnits').
    DeliversEdited !Int !Bool
  deriving stock (Eq, Show)

data Req = Req
  { reqSeq ∷ !Word64
  , reqCmd ∷ !Cmd
  , reqEndpoint ∷ !Endpoint
  , -- | The lease and arena are unpacked into the record, their identities with them and not boxed beside it ('reqLease',
    -- 'reqArena'): a settled read's record fits its charge, and a staged read's its bound.
    reqLeaseId ∷ {-# UNPACK #-} !Ident
  , reqClient ∷ !Word64
  , reqArenaId ∷ {-# UNPACK #-} !Ident
  , reqPhase ∷ !ReqPhase
  , -- | Whether the accounting model holds this request's record and credits.
    reqModel ∷ !Bool
  , -- | What was demanded of the model, to detect a demand a newer revision changed. An edit's record keeps none in any state: what
    -- needs it makes it from the command ('Hetoimasia.Terrain.Runtime.Internal.Core.awaitedDemand').
    reqDemand ∷ ![RegionDemand]
  , -- | The operation this request reserved a receipt slot for, if it carries one. Only the identity: the exact request is held
    -- in the arena's slot, and nothing of it stays reachable from a request that outlives its slot.
    reqReceipt ∷ !(Maybe OperationId)
  }

-- | An identity a request may name, held in the request's record itself: unpacked, a field of this type takes a tag and the identity,
-- with nothing boxed beside it (an unpacked 'Maybe' keeps a pointer to its boxed value).
data Ident = NoIdent | Ident {-# UNPACK #-} !Word64

-- | The identity, if there is one.
identOf ∷ Maybe Word64 → Ident
identOf = maybe NoIdent Ident

-- | The lease a request was made through, if any.
reqLease ∷ Req → Maybe Word64
reqLease req = case reqLeaseId req of
  Ident n → Just n
  NoIdent → Nothing

-- | The arena a request is about, if any.
reqArena ∷ Req → Maybe ArenaId
reqArena req = case reqArenaId req of
  Ident n → Just (ArenaId n)
  NoIdent → Nothing

-- ---------------------------------------------------------------------------
-- Inspection records
--
-- Everything in this section is a read-only observation, kept for verification.
-- No production decision reads it: not admission, not scheduling, not accounting.
-- The types are abstract outside the package (positional constructors that
-- "Hetoimasia.Terrain.Runtime" does not export, and accessors that are ordinary
-- functions, never field labels), so a client cannot construct, forge or update
-- one, and none carries an authority, a handle or a snapshot.

-- | What the service is running or holding, recorded where that work starts and where it
-- ends, and compared by a test with what the accounting model charges for it.
--
-- Every accepted load job is recorded, from its admission to its report: the reservation
-- and scratch the model granted it at that moment (so a later reduction while the work
-- still holds them is seen), and the least its coverage can hold, worked out from the data
-- layer's own sizes and not from the model's cost functions (so a grant that was too
-- small is seen). The owner marks a job it is running (it holds a load-job slot) and
-- ends it with its report. The rest is the owner's running preparation, each handoff
-- duplicate between the transfer's admission and its outcome, the regions each
-- outstanding borrow covers (from the snapshot handed out) and the regions each view's
-- latest accepted demand describes (from the receipt).
--
-- Writers: the owner thread (running marks, preparation, handoffs, job ends) and the port
-- transactions that admit the work (a job's grant, a borrow, a view's demand), each in
-- the transaction of the model event it mirrors. Readers: the inspection function only.
-- Bounded by what the model bounds (jobs, holds, views) plus one preparation and one
-- duplicate per changed region; every entry ends with the work it describes, and the
-- owner's terminal step empties the owner's.
data RunningWork = RunningWork
  { rwJobs ∷ !(Map JobId JobWork)
  , rwPreparation ∷ !(Maybe PreparationWork)
  , -- | Each outstanding borrow: the regions its snapshot covers and the accounted bytes
    -- the snapshot backs (its payload, its segment metadata and its column index entries),
    -- both read from the snapshot value handed out, at hand-out.
    rwHolds ∷ !(Map HoldId (Word64, Word64))
  , -- | The regions each registered view's latest accepted demand describes, from the
    -- receipt the service gave for it.
    rwViews ∷ !(Map ViewId Word64)
  , -- | Each regional snapshot's borrow: the regions it names and what it holds, the bytes its
    -- admission reserved while it is built, then the footprint measured on the snapshot value it settled
    -- with, until it is released.
    rwRegional ∷ !(Map HoldId (Word64, Word64))
  }

noRunningWork ∷ RunningWork
noRunningWork = RunningWork Map.empty Nothing Map.empty Map.empty Map.empty

-- | An accepted load job: its identity, where, the resident bytes and the scratch the
-- model granted it at admission, the least the job holds once the owner runs it, from the
-- coverage it loads (resident: 48 bytes a column index and 32 plus 2 a segment; scratch: a
-- 256-byte frame and two bytes a cell; both 0 while it waits: a waiting job holds only a
-- promise), and the load-job slot it holds (1 while the owner runs it, 0 while it is queued
-- or waiting for victims).
data JobWork = JobWork !JobId !ArenaId !RegionCoord !Word64 !Word64 !Word64 !Word64 !Word64
  deriving stock (Eq, Show)

jobWorkJob ∷ JobWork → JobId
jobWorkJob (JobWork j _ _ _ _ _ _ _) = j

jobWorkArena ∷ JobWork → ArenaId
jobWorkArena (JobWork _ a _ _ _ _ _ _) = a

jobWorkRegion ∷ JobWork → RegionCoord
jobWorkRegion (JobWork _ _ r _ _ _ _ _) = r

jobWorkGrantedResident ∷ JobWork → Word64
jobWorkGrantedResident (JobWork _ _ _ n _ _ _ _) = n

jobWorkGrantedScratch ∷ JobWork → Word64
jobWorkGrantedScratch (JobWork _ _ _ _ n _ _ _) = n

jobWorkResident ∷ JobWork → Word64
jobWorkResident (JobWork _ _ _ _ _ n _ _) = n

jobWorkScratch ∷ JobWork → Word64
jobWorkScratch (JobWork _ _ _ _ _ _ n _) = n

jobWorkSlots ∷ JobWork → Word64
jobWorkSlots (JobWork _ _ _ _ _ _ _ n) = n

-- | A preparation the owner is running for a request: the request, its arena, whether it
-- is a removal, the command record it reads under, and, for a removal, the resident
-- growth, staging and retained-edit bytes its buffers and result can hold.
data PreparationWork = PreparationWork !RequestId !(Maybe ArenaId) !Bool !Word64 !Word64 !Word64 !Word64
  deriving stock (Eq, Show)

preparationRequest ∷ PreparationWork → RequestId
preparationRequest (PreparationWork r _ _ _ _ _ _) = r

preparationArena ∷ PreparationWork → Maybe ArenaId
preparationArena (PreparationWork _ a _ _ _ _ _) = a

preparationRemoval ∷ PreparationWork → Bool
preparationRemoval (PreparationWork _ _ r _ _ _ _) = r

preparationRecordBytes ∷ PreparationWork → Word64
preparationRecordBytes (PreparationWork _ _ _ n _ _ _) = n

preparationResident ∷ PreparationWork → Word64
preparationResident (PreparationWork _ _ _ _ n _ _) = n

preparationStaging ∷ PreparationWork → Word64
preparationStaging (PreparationWork _ _ _ _ _ n _) = n

preparationEdit ∷ PreparationWork → Word64
preparationEdit (PreparationWork _ _ _ _ _ _ n) = n

-- | The jobs and the preparation of a record, oldest first.
runningJobs ∷ RunningWork → [JobWork]
runningJobs = Map.elems . rwJobs

runningPreparation ∷ RunningWork → Maybe PreparationWork
runningPreparation = rwPreparation

-- | Each outstanding borrow, how many regions its snapshot covers and how many accounted
-- bytes the snapshot backs.
runningHolds ∷ RunningWork → [(HoldId, Word64, Word64)]
runningHolds work = [(hid, regions, bytes) | (hid, (regions, bytes)) ← Map.toList (rwHolds work)]

-- | Each view with an accepted demand and how many regions that demand describes.
runningViews ∷ RunningWork → [(ViewId, Word64)]
runningViews = Map.toList . rwViews

-- | Each regional snapshot's borrow: its hold, the regions it names, and what it holds (its reservation
-- while it is built, then the footprint of the snapshot it settled with).
runningRegional ∷ RunningWork → [(HoldId, Word64, Word64)]
runningRegional work = [(hid, regions, bytes) | (hid, (regions, bytes)) ← Map.toList (rwRegional work)]

-- | One arena as the service holds it: whether it is retiring, the accounted bytes its
-- resident detail holds in each vertical region (from the detail itself), and the
-- bytes of its retained changes.
data ArenaCensus = ArenaCensus !ArenaId !Bool !(Map RegionCoord Word64) !Word64 !Int
  deriving stock (Eq, Show)

censusArena ∷ ArenaCensus → ArenaId
censusArena (ArenaCensus a _ _ _ _) = a

censusRetiring ∷ ArenaCensus → Bool
censusRetiring (ArenaCensus _ r _ _ _) = r

censusRegionBytes ∷ ArenaCensus → Map RegionCoord Word64
censusRegionBytes (ArenaCensus _ _ m _ _) = m

censusRetainedBytes ∷ ArenaCensus → Word64
censusRetainedBytes (ArenaCensus _ _ _ n _) = n

-- | The requests of three entries the arena's receipt table holds, reserved or settled; none of an arena that retires.
censusWideReceipts ∷ ArenaCensus → Int
censusWideReceipts (ArenaCensus _ _ _ _ n) = n

-- | One request as the service holds it: the regions it demands, whether it is a
-- removal, whether the model still holds its record and credits, whether it has
-- settled (its result waiting to be taken), and whether it was withdrawn behind a
-- running preparation and is still charged; and the cells an edit writes (none
-- for any other request, and for an edit that has settled or been overtaken, which keeps no cell), and
-- the kind of its record.
data RequestCensus = RequestCensus !Int !Bool !Bool !Bool !Bool !Int !RecordKind
  deriving stock (Eq, Show)

-- | What kind of record the service holds for a request: about a replacement (pending, overtaken or settled), a receipt's
-- replay or an identity conflict still waiting, a delivered replay not yet taken, a read of whether regions were edited (the
-- regions it is charged for, and whether its host prepares its settlement: its charge's inputs), a column read not yet settled
-- (the runs it is charged for, 'columnRunsCharged'; one over an arena whose cells may hold exact corner contents apart, for its runs
-- are charged more), a cell, surface, knowledge or regional snapshot read (pending, staged or
-- settled) or a settled column, or any other.
data RecordKind = RecordOther | RecordReplacement | RecordReplay | RecordConflict | RecordDelivered | RecordEdited !Int !Bool | RecordRead | RecordColumn !Int | RecordExactColumn !Int
  deriving stock (Eq, Show)

censusRegions ∷ RequestCensus → Int
censusRegions (RequestCensus n _ _ _ _ _ _) = n

censusRemoval ∷ RequestCensus → Bool
censusRemoval (RequestCensus _ r _ _ _ _ _) = r

censusModelRecord ∷ RequestCensus → Bool
censusModelRecord (RequestCensus _ _ m _ _ _ _) = m

censusSettled ∷ RequestCensus → Bool
censusSettled (RequestCensus _ _ _ s _ _ _) = s

censusGhost ∷ RequestCensus → Bool
censusGhost (RequestCensus _ _ _ _ g _ _) = g

censusCells ∷ RequestCensus → Int
censusCells (RequestCensus _ _ _ _ _ c _) = c

censusKind ∷ RequestCensus → RecordKind
censusKind (RequestCensus _ _ _ _ _ _ k) = k

-- | What the service itself holds, read from its own data structures and not from
-- the accounting model: its arenas (live, and retiring while a borrowed snapshot or an
-- unfinished release keeps one), its requests, the number of outstanding snapshots, the
-- record of the work its owner is running, and the opens that hold a receipt table for an
-- arena not made yet (pending, or ended while their task still drains).
data Census = Census ![ArenaCensus] ![RequestCensus] !Int !RunningWork !Int

censusArenas ∷ Census → [ArenaCensus]
censusArenas (Census a _ _ _ _) = a

censusRequests ∷ Census → [RequestCensus]
censusRequests (Census _ r _ _ _) = r

censusBorrows ∷ Census → Int
censusBorrows (Census _ _ b _ _) = b

censusRunning ∷ Census → RunningWork
censusRunning (Census _ _ _ w _) = w

censusOpenings ∷ Census → Int
censusOpenings (Census _ _ _ _ n) = n

-- ---------------------------------------------------------------------------
-- State

-- | One live arena incarnation. The contents (the resident detail, palette, the
-- committed store and generation) are written by the owner only; the leases by the
-- port.
--
-- Every removal this arena has acknowledged is in its STORE (TRA-22): the committed
-- roots of its reserved private file. Nothing here keeps history in RAM: the store
-- value holds only the root record, the reader pins, the active transaction's claim
-- and the pause conditions, and its pages are on the backing. The revisions are read
-- from the committed header ('arenaRevision', 'arenaAuthority'): there is no second
-- revision field to disagree with them.
data Arena = Arena
  { arenaName ∷ !Text
  , -- | Its untouched ground: a recipe, or the game's function with the chunks the arena holds.
    arenaGround ∷ !ArenaGround
  , arenaPalette ∷ !Palette
  , arenaResident ∷ !Resident
  , -- | For each resident region edits have shrunk, or loads that may keep exact corner contents, the bytes its model charge has beyond
    -- its detail ('chargeEdit'): written by the publication decision of an edit and a load's completion ('keepCredit'), dropped with the region's detail.
    arenaShrunk ∷ !(Map RegionCoord Word64)
  , -- | The committed store: roots, header (the authority), reader pins, the one
    -- active transaction's claim and the pause conditions. Written by the owner only:
    -- by the publication decision, by a gather's pin and release, by an admission or
    -- an abort of the arena's transaction and by a recorded pause.
    arenaStore ∷ !Store
  , -- | The reserved private file (#663), resolved by the storage service.
    arenaBacking ∷ !Backing
  , -- | The compiled source connectivity with the discovery limits (#660, #661).
    arenaEnv ∷ !D.Env
  , -- | The bytes this arena's compiled connectivity holds in the compile account,
    -- charged from its preparation to the arena's retirement.
    arenaShared ∷ !Word64
  , -- | Why new history is paused, with the failing operation recorded for an
    -- explicit retry (one record per condition the store holds).
    arenaFaults ∷ !(Map Condition FaultRecord)
  , arenaGeneration ∷ !Word64
  , arenaCreator ∷ !Word64
  , arenaLeases ∷ !(Set Word64)
  , -- | The arena's receipt table: a fixed number of slots, charged up front, written by the transactions that admit, settle,
    -- end and acknowledge requests; it lives and ends with the arena.
    arenaReceipts ∷ !ReceiptTable
  , -- | Whose closure the store's build is, from the publication of its first step until an edit commits. It says nothing
    -- of whether the build is still live: the store does ('buildLive').
    arenaClosure ∷ !(Maybe Closure)
  , -- | The replacements of three cells a discovery batch has published past since they were staged, which may have cost them their
    -- build or the room to begin one. While any of them is pending with an eligible host the arena's discovery waits, so it passes each
    -- once. Written by the batch's publication and emptied by an edit's; one that has ended is ignored.
    arenaPassed ∷ !(Set RequestId)
  }

-- | An arena's untouched ground, as its open named it.
data ArenaGround
  = RecipeSource !Source
  | FunctionSource !Generator

-- | The recipe of an arena over one.
arenaRecipe ∷ Arena → Maybe Source
arenaRecipe arena = case arenaGround arena of
  RecipeSource source → Just source
  FunctionSource _ → Nothing

-- | Whether an arena's cells may hold exact corner contents: what its store's identity says, fixed at its open.
arenaExactCorners ∷ Arena → ExactCorners
arenaExactCorners = siExactCorners . storeIdentity . arenaStore

-- | A region's credit as 'arenaShrunk' holds it: none is no entry.
keepCredit ∷ RegionCoord → Word64 → Map RegionCoord Word64 → Map RegionCoord Word64
keepCredit region credit = if credit == 0 then Map.delete region else Map.insert region credit

-- | The generator of an arena over a function.
arenaGenerator ∷ Arena → Maybe Generator
arenaGenerator arena = case arenaGround arena of
  RecipeSource _ → Nothing
  FunctionSource generator → Just generator

-- | A function arena's source, the game's sky-level function (the one its specification gave, which a read's caller asks for its own
-- column), and its chunks, under the source's one brand, so a chunk packed from the source can be held only by
-- its own arena. The chunks are a variable of their own, beside the service's state, because the service's state cannot name the
-- brand: a generation worker that packed a chunk writes it there under the brand it read the source with.
--
-- State table row (see the package README): owner, the arena; writers, the owner thread (a published chunk, a victim's release, a
-- discarded arrival) and a generation worker's report (an arrived chunk), each in one transaction with the service's state;
-- readers, the owner thread (a read's answer and a load) and the service's invariant check; lifetime, the arena's, until its
-- retirement completes, when nothing of it stays reachable.
data Generator = ∀ s. GenSource !(GeneratedSource s) (Column → Integer) !(TVar (GenChunks s))

-- | A function arena's chunks: those it holds, which the accounting model charges, and those a generation call has made and no
-- completion has yet published, each paid for by the chunk reservations of the jobs that have it ('stateTakers').
data GenChunks s = GenChunks
  { genHeld ∷ !(Chunks s)
  , genArrived ∷ !(Map RegionCoord (PackedChunk s))
  }

-- | No chunk held or arrived.
noGenChunks ∷ GenChunks s
noGenChunks = GenChunks noChunks Map.empty

-- | The sky level a read is evaluated with: over a function arena, for a read whose answer can depend on it, its own column's,
-- asked once on its caller's thread; 'SkyNotNeeded' for every other read, no level of which depends on it. A read whose level has
-- not been asked is never a request (an 'Hetoimasia.Terrain.Runtime.Internal.Core.AskedSky' of its submission). Unpacked into the
-- read's command with the coordinate it is read at, so the record that keeps it is no larger than a read's record without one.
data ReadSky = SkyNotNeeded | SkyAt {-# UNPACK #-} !Int64
  deriving stock (Eq, Show)

-- | The sky levels a knowledge read over a function arena is evaluated with, each asked once on its caller's thread before its
-- admission: its tile's column's, then those of the four columns beside it. 'minBound', below every level a source can state, stands
-- for none: a column outside the supported coordinates, or a read no level of which depends on the sky.
data KnowledgeSkies = KnowledgeSkies {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64 {-# UNPACK #-} !Int64
  deriving stock (Eq, Show)

-- | A generation call: one at a time for a region of a function arena, from the dispatch that creates it until its result is
-- taken. Its generator, its phase, the dispatched jobs that wait for its result, and its creation serial: workers claim unclaimed
-- calls in creation order, so no call waits behind calls created after it.
data CallRec = CallRec
  { callGenerator ∷ !Generator
  , callPhase ∷ !CallPhase
  , callWaiting ∷ !(Set JobId)
  , callSerial ∷ {-# UNPACK #-} !Word64
  }

-- | Where a call is: waiting for a worker, packing on a worker (its index), or ended with its result for the owner to give the
-- jobs that wait (the chunk, written to the arena's arrivals, or the failure).
data CallPhase
  = CallUnclaimed
  | CallClaimed !Int
  | CallEnded !(Maybe GeneratorFailure)
  deriving stock (Eq, Show)

-- | The ground of the piece of chain work in hand: its arena's source and chunks, and the analysed chunks it holds, each a
-- held chunk with its pockets, under the source's one brand. The chunks are a variable of their own because the service's state
-- cannot name the brand: a generation worker that analysed a chunk writes it there under the brand it read the source with. The
-- piece's record is the only holder of its analysed chunks ('pieceGround'), and the piece's end empties it; the generator keeps
-- none.
data PieceGround = ∀ s. PieceGround !(GeneratedSource s) !(TVar (GenChunks s)) !(TVar (Map RegionCoord (D.GroundChunk s)))

-- | An analysis of one held chunk of a function arena for the piece of chain work in hand: the pockets of the chunk, worked
-- out on a generation worker whole before it reports, as a chunk is packed. At most two exist in the service at any time, one
-- being made counted ('analysedChunkLimit'); their memory is reserved from the staging bank at construction. Each belongs to the
-- piece that named its chunk and goes at that piece's end: the owner removes one that is not claimed, and a worker's report
-- removes one claimed whose piece has ended, as a claimed packing call ends; no later piece takes it over.
--
-- State table row (see the package README): owner, the service; writers, the owner thread (created, ended with its piece) and a
-- generation worker (claimed, reported, let go of by its guard), each in one transaction with the service's state; readers, the
-- owner thread, the workers and the invariant check; lifetime, from the piece's request to the piece's end, or the worker's
-- report after that.
--
-- The record names no chunk and holds none of the arena's: a worker is handed, at its claim, only the one packed chunk it
-- analyses, the source and where the result goes, so an arena that retires while a worker is held in the sky-level function
-- keeps nothing else alive. That one packed input (the chunk figure at most) is held by the worker until it reports, within the
-- analysis's reservation ('analysedChunkBytes').
data AnalysisRec = AnalysisRec
  { analysisPhase ∷ !AnalysisPhase
  , -- | Its creation serial, from the one counter of generation calls ('stateNextCall'): workers take calls and analyses
    -- in creation order.
    analysisSerial ∷ {-# UNPACK #-} !Word64
  , -- | The piece it was made for ('pieceAttempt'): its result is kept only while that piece is in hand.
    analysisAttempt ∷ {-# UNPACK #-} !Word64
  }

-- | Where an analysis is: waiting for a worker, being made on one (its index), or ended with its result.
data AnalysisPhase
  = AnalysisUnclaimed
  | AnalysisClaimed !Int
  | AnalysisEnded !AnalysisResult
  deriving stock (Eq, Show)

-- | How an analysis ended: made (the analysed chunk is in its piece's ground), failed as a packing call fails (the sky-level
-- function threw, or answered outside the stated levels), or the chunk had left memory before a worker took it.
data AnalysisResult
  = AnalysisMade
  | AnalysisFailed !GeneratorFailure
  | AnalysisNoChunk
  deriving stock (Eq, Show)

-- | THE REQUEST IN HAND: the one knowledge read, edit or regional copy over a function arena that may hold analysed
-- chunks, its arena, the chunks it reads (at most four; a copy's those of the part its build is in), its attempt (a serial from
-- 'stateNextCall', which its analyses carry) and its ground, which is the only holder of its analysed chunks: a pinned read is given them for each of its steps and keeps none.
--
-- State table row (see the package README): owner, the service; writers, the owner thread (a request's preparation takes the hand) and
-- any transaction that ends the request, admits a read again, ends an edit's plan or follows a copy's build ('Hetoimasia.Terrain.Runtime.Internal.Core.endReadHand'); readers, the owner
-- thread, the generation workers' claims and reports and the invariant check; lifetime, from the request's taking it to a
-- read's staged answer, an edit's decided plan, a copied region's end or the request's end, which releases every analysed chunk in one step.
data ReadHand = ReadHand
  { handRequest ∷ !RequestId
  , handArena ∷ !ArenaId
  , handChunks ∷ ![RegionCoord]
  , handAttempt ∷ {-# UNPACK #-} !Word64
  , handGround ∷ !PieceGround
  }

-- | A function arena's reveal chain ("The reveal chain" in the package README): the work it owes, read from the arena's own state, and its pass through that
-- work.
--
-- It owes three kinds of work: the staging of a held chunk that has not been staged since it arrived ('chainUnstaged'), the
-- staging of a chunk the store records as wanted ('chainWantedCount' of them, read a page at a time), and the batches of an
-- obligation the store queues (its header's count). What it keeps is bounded by the arena's held chunks and one page of wanted
-- chunks: nothing is kept per wanted chunk.
--
-- State table row (see the package README): owner, the arena; writers, the owner thread (its step, the slot's end, a chunk's
-- arrival or release, a publication, a pause) and the port and closing transactions that end the arena (a lease's release, a
-- client's end, the service's close, a worker's guard: 'endChainOf', 'leaveLine'); readers, the owner thread, status and the
-- invariant check; lifetime, the arena's, ended with its close or retirement.
data Chain = Chain
  { -- | The held chunks not staged since they arrived. A chunk that leaves memory before it was staged leaves this set.
    chainUnstaged ∷ !(Set RegionCoord)
  , -- | How many wanted records the store holds. A function arena's store is new at its open, with none, and every commit adds
    -- its plan's net change of wanted records ('plWanted'), in the publication's transaction: the figure is the store's.
    chainWantedCount ∷ !Int
  , chainPass ∷ !Pass
  , -- | The arena's pause has been seen: its pass starts afresh when the pause ends, whatever ended it.
    chainPauseSeen ∷ !Bool
  , -- | The read of a page of wanted chunks in flight.
    chainReadFrom ∷ !(Maybe WantRead)
  }

-- | A function arena's chain at its open: nothing held, nothing wanted (a new store records no want), a pass at version 0.
newChain ∷ Chain
newChain = Chain Set.empty 0 (newPass 0) False Nothing

-- | AN ARENA'S PASS through what its chain owes, in one fixed order: the batch, the held chunks owed their staging, and the
-- store's wanted chunks in the store's order, read a page at a time. In a pass each piece is tried at most once. What a refusal
-- leaves is not a record per piece but the pass's witnesses: the store version it started at and the oldest reader pin at its
-- first plan a reader blocked.
data Pass = Pass
  { passVersion ∷ !Word64
  , -- | The oldest reader pin at the pass's first plan that a reader blocked ('Nothing': no reader blocked one).
    passPin ∷ !(Maybe (Maybe Word64))
  , passBatchTried ∷ !Bool
  , -- | The held chunks the pass has tried, as a staging or as a want: ONE MARK PER CHUNK for both, so a held chunk is tried at
    -- most once in a pass whichever way it is reached. A mark goes when its chunk leaves memory ('chainChunkLeft'), so the marks
    -- are bounded by the held chunks; a want tried is past the pass's place in the wanted chunks ('passLastWant'), with no mark.
    passTried ∷ !(Set RegionCoord)
  , -- | The page of wanted chunks last read, less those tried. It counts only at the store version it was read at.
    passPage ∷ !(Maybe WantPage)
  , -- | The last wanted chunk the pass tried: it reads on after it ('Nothing': from the first).
    passLastWant ∷ !(Maybe RegionCoord)
  , -- | The store version at which the pass's wanted chunks ended, its read refused: they are tried again in the next pass.
    passWantsEnd ∷ !(Maybe Word64)
  }

-- | A pass at a store version, with nothing tried.
newPass ∷ Word64 → Pass
newPass version = Pass version Nothing False Set.empty Nothing Nothing Nothing

-- | WHAT THE STORE RECORDS OF THE WANTED CHUNKS at one version from one place: a page, less those the pass has tried. It counts
-- only while the store is at that version.
data WantPage = WantPage
  { pageVersion ∷ !Word64
  , pageChunks ∷ ![RegionCoord]
  , -- | The read reached the store's last wanted chunk.
    pageLast ∷ !Bool
  }

-- | A read of the wanted chunks in flight: the store version it pinned, the region it reads after ('Nothing': from the first),
-- and how many wanted chunks the store held at that version. Its result is current only while the store is at that version and
-- the pass reads on from that place.
data WantRead = WantRead
  { readVersion ∷ !Word64
  , readFrom ∷ !(Maybe RegionCoord)
  , readCounted ∷ !Int
  }

data ChainTarget
  = -- | A held chunk not staged since it arrived.
    ChainStage !RegionCoord
  | -- | A chunk the store records as wanted, staged from the held chunk once it is held.
    ChainWant !RegionCoord
  | -- | The next batch of the queued obligations.
    ChainBatch
  deriving stock (Eq, Ord, Show)

-- | THE ONE PIECE OF CHAIN WORK IN HAND in the service, from its choice to its end: its arena and target, the chunks its
-- plan named in order (at most two, each with an analysis), whether its batch is planned as one structural update, its asks in
-- the order it made them (at most three: the wanted chunk and the two the plan named), what ended it where that was recorded
-- outside its own step (a dropped ask or a failed load, in the transaction that reported it), its attempt (a serial from
-- 'stateNextCall', which its analyses carry), whether it is the head of the line tried when the line moved, and its ground.
--
-- State table row (see the package README): owner, the service; writers, the owner thread (its step, the slot's end, its
-- publication, its arena's pause) and any transaction that applies a model event or ends its arena: a port's admission or view
-- demand whose model report drops its ask or fails its load ('applyEvent'), and the port and closing transactions that end the
-- arena ('endChainOf'); readers, the owner thread, the generation
-- workers' reports and the invariant check; lifetime, from its choice to its end, which releases its asks and analysed chunks in
-- one step.
data Piece = Piece
  { pieceArena ∷ !ArenaId
  , pieceTarget ∷ !ChainTarget
  , pieceNamed ∷ ![RegionCoord]
  , pieceSingle ∷ !Bool
  , pieceAsks ∷ ![RegionCoord]
  , pieceEnd ∷ !(Maybe PieceEnd)
  , pieceAttempt ∷ !Word64
  , pieceHeadTry ∷ !Bool
  , pieceGround ∷ !PieceGround
  }

-- | Why a piece ended.
data PieceEnd
  = -- | Its own publication committed, or its staging found the chunk staged already.
    EndDone
  | -- | Refused for room: an ask was busy, or the model dropped one with no failure of its load. Its asks in the order made, the
    -- refused one last.
    EndRoom ![RegionCoord]
  | -- | It would have had to load a chunk while another piece is the head of the line.
    EndHeldBack
  | -- | A load or an analysis of a chunk it named failed.
    EndFailed
  | -- | A reader blocked its plan: the oldest pin then.
    EndReader !(Maybe Word64)
  | -- | The store refused its plan (a limit, nothing to do, any other refusal).
    EndRefused
  | -- | The chunk it stages left memory.
    EndLeft
  | -- | Its arena paused, closed or retired: the service's gate, not a refusal.
    EndGate
  deriving stock (Eq, Show)

-- | THE HEAD OF THE LINE FOR ROOM: the first piece refused for room, in whichever arena, and its asks in order. While there is a
-- head no chain makes an ask that would have to load a chunk. The line keeps nothing but its head.
data LineHead = LineHead
  { headArena ∷ !ArenaId
  , headTarget ∷ !ChainTarget
  , headAsks ∷ ![RegionCoord]
  }
  deriving stock (Eq, Show)

-- | The request the store's build is for, a sealing replacement's closure or three cells of function ground, and whether a discovery batch
-- has ended one of its builds: then the arena's discovery waits while the request's next build is live and its host eligible. (What holds
-- it for three cells reaches further: 'arenaPassed'.)
data Closure = Closure
  { closureOwner ∷ !RequestId
  , closureOvertaken ∷ !Bool
  , -- | Of three cells: the build's next step needs the ground of the chunks its request asked for. Written when a step given none
    -- names one, and gone with the next step that publishes: the steps before the switch read no ground, and take no hand.
    closureGround ∷ !Bool
  }

-- | The committed authority of an arena: its incarnation and its content, knowledge and
-- store revisions, from the store's committed header.
arenaAuthority ∷ Arena → D.Authority
arenaAuthority = D.hAuthority . storeHeader . arenaStore

-- | The committed content revision.
arenaRevision ∷ Arena → Revision
arenaRevision = D.authContent . arenaAuthority

-- | The operation that failed at a page.
data FaultOp = FaultRead | FaultWrite
  deriving stock (Eq, Ord, Show)

-- | One failure kept for an explicit retry: what failed, and where.
data FaultEntry = FaultEntry !FaultOp !PageNo
  deriving stock (Eq, Ord, Show)

-- | What a condition's pause recorded, for every failure that caused it while it holds:
--
-- * 'faultOf': the first fault, what a mutation of the paused arena settles with;
-- * 'faultEntries': every failing operation and page, each once, at most 'faultPagesKept';
-- * 'faultIncomplete': a failure was not kept (past the bound, or with no page): the condition
--   can never be certified gone by a probe, and stays;
-- * 'faultGeneration': the service's fault epoch at the last failure that added to the record. A
--   creator command's basis carries it, so a failure that added evidence while its work was
--   prepared makes that work stale. A failure already recorded adds nothing and moves it not.
-- * 'faultEvents': how many failures were recorded, every one counted, a repeat on a page already
--   recorded included. Only a retry's certification carries it ('retryBasisOf'): any failure
--   recorded after a retry certified its condition makes that certification stale, while a growth or
--   a release is not kept stale by a stream of repeat failures.
--
-- Owned and written by the terrain owner ('pauseArena' adds, the retry's arbitration deletes);
-- read by the owner. Lives as long as the condition pauses the arena.
data FaultRecord = FaultRecord
  { faultOf ∷ !StorageFault
  , faultEntries ∷ ![FaultEntry]
  , faultIncomplete ∷ !Bool
  , faultGeneration ∷ !Word64
  , faultEvents ∷ !Word64
  , faultSetAside ∷ ![SlotWork]
  -- ^ The internal work of the arena whose own run met the I/O failure (kept on the record of 'CondIo' only): not
  -- offered while the record lives, whatever versions and pins do. It goes with the record, at the retry that clears
  -- the pause or with the arena.
  }
  deriving stock (Eq, Show)

-- | The failing pages a pause keeps for a retry to read again: a bound, so a fault
-- record is a small fixed cost whatever the job that failed.
faultPagesKept ∷ Int
faultPagesKept = 8

-- ---------------------------------------------------------------------------
-- The owner's backed work (TRA-22)
--
-- Everything the owner drives that waits on the storage backend lives HERE, in the one
-- state record, never in a value only the owner thread holds: the decision that publishes
-- a transaction consumes its slot in the same transaction, and whatever ends the owner (an
-- exception included) leaves a state the terminal step and the drain can read.

-- | What a task waits for before its next step: nothing (it can step now), or one job
-- of the storage backend (the transaction is satisfied when the job has finished). The
-- owner composes every such wait with its other sources in ONE blocking transaction.
data Wake
  = WakeNow
  | WakeOn !(STM ())

-- | What the storage service and the edit bank held when a caller was refused for temporary
-- pressure: the queue's length, every job's identity and phase, and the edit bank's three accounts.
-- Job identities are never reused, so the mark changes whenever any capacity is taken or returned.
newtype PressureMark = PressureMark [Word64]
  deriving stock (Eq, Show)

-- | An open being prepared: the arena incarnation it will publish (allocated when the
-- reservation is asked for, so the reserved file's pages carry it) and its phase.
data OpenTask = OpenTask
  { openGround ∷ !ArenaGround
  , -- | Whether its cells may hold exact corner contents: what its store's identity is made with.
    openExact ∷ !ExactCorners
  , -- | The arena's store configuration: what its reservation asks for and its first store is built with.
    openStore ∷ !StoreConfig
  , openPhase ∷ !OpenPhase
  }

data OpenPhase
  = -- | Waiting for the session's one compilation (P-15: one active per session).
    OpenQueued
  | -- | Compiling, at most one quantum per step; the account holds the peak (the charge).
    OpenCompiling !C.Preparation !Word64
  | -- | Compiled; the reservation job is to be submitted. The incarnation and store identity are
    -- allocated (the identity holds the arena's palette, interned from the source, as prepared here), and the compilation's peak is still held. A submission refused for the storage
    -- service's temporary pressure waits here (its wake) for that service's capacity to change.
    OpenSubmitting !ArenaId !StoreIdentity !(Either PaletteError Palette) !D.Env !Word64 !Word64 !Wake
  | -- | Compiled; the reservation job runs. The incarnation and store identity were
    -- allocated for it (they are never reused), and the account holds the arena's share.
    OpenReserving !ArenaId !StoreIdentity !(Either PaletteError Palette) !D.Env !Word64 !Ticket !Wake
  | -- | Reserved: the file and the store are ready, and the open waits for its publication
    -- (the host's eligibility and the order of opens).
    OpenPublishable !ArenaId !D.Env !Word64 !Backing !Store
  | -- | The request ended while a job of the open was in flight: the job is drained, and a
    -- backing it opened anyway is closed, before the task ends. Nothing is published.
    OpenUnwinding !Word64 !(Maybe Ticket) !Wake

-- | Whose a gather is: a request's staging (a read's answer or a removal's preparation),
-- or a load job's detail.
-- | A pinned read waiting in the line of reads (requirement 6 of #905, "Reads start first come, first served"): a request's read,
-- the next load's read at its dispatch (one place for every load not yet dispatched, since the model says which is next), a
-- dispatched load's read started later, or a chain's read of its arena's wanted chunks.
data ReadKey
  = ReadOfRequest !RequestId
  | ReadOfLoads
  | ReadOfJob !JobId
  | ReadOfChain !ArenaId
  deriving stock (Eq, Ord, Show)

data GatherFor
  = GatherRequest !RequestId
  | GatherJob !JobId
  | -- | A function arena's chain's read of the chunks its store records as wanted.
    GatherChain !ArenaId
  deriving stock (Eq, Ord, Show)

-- | A pinned read of removed runs (see "Hetoimasia.Terrain.Runtime.Backed.Gather"): its arena,
-- the cache credit its pin holds (secured before the pin was taken), and its wait.
data GatherTask = GatherTask
  { gatherArena ∷ !ArenaId
  , gatherRun ∷ !ReadRun
  , gatherGrant ∷ !Grant
  , -- | The committed content revision of the version the gather pinned: what its runs are
    -- the removals of.
    gatherRevision ∷ !Revision
  , gatherKnowledge ∷ !Revision
  , -- | The arena's residency generation, read in the transaction that took the pin.
    gatherGeneration ∷ !Word64
  , -- | The arena's store version when the pin was taken.
    gatherStore ∷ !Word64
  , gatherWake ∷ !Wake
  , -- | For a read of whether regions were edited: how many regions it was asked about, counted at admission, so nothing walks
    -- its build to charge it; 0 for every other read.
    gatherRegions ∷ !Int
  , -- | For a read of whether regions were edited: whether its host prepares its settlement, which its record is charged a unit
    -- more for ('editedUnits'). False for every other read.
    gatherPrepares ∷ !Bool
  }

-- | A pinned read: the removed runs of some columns, or a knowledge query of one cell.
data ReadRun
  = RunsRead !Gather
  | KnowledgeRead !(Query.Query D.CellKnowledge)
  | -- | An explicit retry's re-read of the pages a pause recorded, with the conditions it would clear.
    ProbeRead !Probe.PageProbe ![Condition] !CreatorBasis
  | -- | A regional snapshot's build, on one pin.
    RegionalRead !Build
  | -- | A chain's read of the first chunks its store records as wanted.
    WantedRead !(Query.Query D.WantedPage)

-- | What the service holds for a regional snapshot's borrow, from its admission to its release.
data RegionalRec = RegionalRec
  { regionalArena ∷ !ArenaId
  , regionalRegions ∷ !Int
  , -- | What admission reserved: the most the result can hold, and one region's build scratch.
    regionalReserved ∷ !Word64
  , -- | The settled snapshot's footprint, measured on the value: once known, the charge.
    regionalFootprint ∷ !(Maybe Word64)
  , regionalOwner ∷ !RegionalOwner
  }

-- | Who releases a regional borrow.
data RegionalOwner
  = -- | Its request: an untaken result is the service's, released on the request's end.
    OwnedByRequest !RequestId
  | -- | Its holder, who took it: released only by the holder (or its scope's exit).
    OwnedByHolder
  | -- | Its request ended while its build still holds what it read: released when the build drains.
    Orphaned !RequestId
  deriving stock (Eq, Show)
-- | What the session's one mutating transaction is for.
data SlotWork
  = SlotRemoval !RequestId
  | SlotDiscovery
  | SlotReclaim
  | -- | Maintenance a replacement of three cells waits for before it begins its build: it leaves fewer held boundary changes than
    -- 'SlotReclaim' does, so it is work of its own, idle at a state of its own.
    SlotRoom
  | -- | The end of a build its request no longer wants: reclamation in everything but readiness, since it frees no page
    -- and so no reader holds it back.
    SlotAbandon
  | SlotGrowth !RequestId
  | -- | A retry's release of a pending extra.
    SlotRelease !RequestId
  | -- | A retry's write probe of the pages whose write failed (a probe-only transaction, never published).
    SlotWriteProbe !RequestId
  deriving stock (Eq, Ord, Show)

-- | What runs in the slot: a store transaction, or a creator's growth (serialised with mutation).
data SlotRun
  = SlotTxn !Txn.Run
  | SlotGrow !Growth.GrowthRun
  | SlotProbe !WriteProbe.WriteRun

-- | The session's ONE mutating store transaction (P-15): its arena, what it is for, the run
-- that drives it, the edit-bank credits of its RAM (taken at the grant from the plan's own
-- charge, released by the decision or once the run has drained) and its wait.
data SlotTask = SlotTask
  { slotArena ∷ !ArenaId
  , slotWork ∷ !SlotWork
  , slotRun ∷ !SlotRun
  , slotCredit ∷ !(Maybe Grant)
  , slotWake ∷ !Wake
  , -- | The decision found the host not eligible, or the staging moved: the transaction is
    -- aborted (no write) and the slot given up; the request waits again.
    slotYield ∷ !Bool
  , -- | The committed version and the oldest reader pin of the arena's store at the grant: the store
    -- the run plans against. Internal work that ends finding nothing it could do is marked idle at
    -- this, never at the store's state when it ends: a pin released while the plan ran is a change
    -- the plan did not see, so the work is offered again ('stateInternalIdle').
    slotBasis ∷ !(Word64, Maybe Word64)
  , -- | The run is a reveal chain's plan (discovery over a function arena), recorded at the grant: what the run means is the
    -- chain's even once the arena is gone.
    slotChain ∷ !Bool
  , -- | The chunks the run was planned without and may name: those a step of a three-cell build asked for, when it was given no ground.
    -- Such a step ends with its build as it was, and is planned again with every one of them. A run that names any other is a defect; of
    -- every other work there is none it may name.
    slotUngrounded ∷ ![RegionCoord]
  }

-- | A closed arena's backing, kept until everything of it has drained and its file has
-- been closed: the store (its pins and claim) and the backing.
data Closing' = Closing'
  { closingStore ∷ !Store
  , closingBacking ∷ !Backing
  }

data LeaseRec = LeaseRec
  { leaseClient ∷ !Word64
  , leaseArena ∷ !ArenaId
  , leaseOwner ∷ !Bool
  , leaseLive ∷ !Bool
  }

data ClientRec = ClientRec
  { clientLeases ∷ !(Set Word64)
  , clientViews ∷ !(Set ViewId)
  }

data ViewRec = ViewRec
  { viewClient ∷ !Word64
  , -- | The tracked demand the view's latest successful replacement installed ('setViewDemandTracked'), if it was tracked and
    -- the model stored a description; nothing otherwise.
    viewTracked ∷ !(Maybe TrackedDemand)
  }

-- | A TRACKED VIEW DEMAND'S REGISTRATION (#982). Owner: the view's registration ('ViewRec'). Writers: the transaction that admits
-- a tracked replacement installs it, fresh and empty; every transaction that ends the demand drops it (a successful
-- replacement through either setter, a clear, the view's close, its client's end, its arena's close, the service's close); the
-- owner, in the transaction that applies a model report failing a job, adds a failure for exactly the views the report names.
-- Readers: 'viewLoadFailuresSTM' and the invariant check, which never write it. Bound: one entry per region of the stored
-- description, so at most the model's camera regions ('R.limitCameraRegions') per view, and one registration per view. It keeps
-- values only: no job, chunk, exception, callback or history.
data TrackedDemand = TrackedDemand
  { -- | The identity its handle names; never reused in the service's life.
    trackedIdentity ∷ !Word64
  , -- | The arena incarnation the demand was set over.
    trackedArena ∷ !ArenaId
  , -- | Each failed region of the demand: the content revision its job loaded at and the failure as typed. The first cause is
    -- kept until the demand ends.
    trackedFailures ∷ !(Map RegionCoord (Revision, Failure))
  }

data NameClaim = ClaimPending !RequestId | ClaimLive !ArenaId

-- | The six kinds of owner work that take turns: staging, commits, retries, load
-- dispatches, the backed steps and the reveal chains' own steps. When two or more are
-- ready they are served in rotation, so a continuous supply of any one cannot starve
-- another; within commits the per-arena admission order is kept.
data Turn = TurnPrepare | TurnCommit | TurnRetry | TurnDispatch | TurnBacked | TurnChain
  deriving stock (Eq, Show)

data Phase = Running | Closing
  deriving stock (Eq, Show)

data OwnerPhase = OwnerStarting | OwnerRunning | OwnerStopped
  deriving stock (Eq, Show)

-- | The whole mutable state.
data St = St
  { statePhase ∷ !Phase
  , stateOwner ∷ !OwnerPhase
  , stateModel ∷ !Model
  , stateNextClient ∷ !Word64
  , stateNextLease ∷ !Word64
  , stateNextRequest ∷ !Word64
  , stateNextArena ∷ !Word64
  , stateNextView ∷ !Word64
  , -- | The next tracked view demand's identity ('trackedIdentity').
    stateNextDemand ∷ !Word64
  , stateNextHold ∷ !Word64
  , stateNextSeq ∷ !Word64
  , stateClients ∷ !(Map Word64 ClientRec)
  , stateLeases ∷ !(Map Word64 LeaseRec)
  , stateArenas ∷ !(Map ArenaId Arena)
  , stateRetiring ∷ !(Map ArenaId Arena)
  , stateNames ∷ !(Map Text NameClaim)
  , stateRequests ∷ !(Map RequestId Req)
  , -- | The victims the model committed, in order, each with whether it is taken whole (its detail and its chunk) or only its
    -- chunk goes.
    stateVictims ∷ !(Seq (RegionKey, Bool))
  , stateViews ∷ !(Map ViewId ViewRec)
  , stateBorrowers ∷ !Int
  , -- | The accounted backing bytes each outstanding snapshot holds.
    stateSnapshots ∷ !(Map HoldId Word64)
  , -- | Each regional snapshot's borrow (#690), from its admission to its release.
    stateRegional ∷ !(Map HoldId RegionalRec)
  , -- | The regional requests whose copies the owner is turning into a snapshot: from the transaction that
    -- ends the build to the end of its delivery (the snapshot staged or dropped). Written by the owner
    -- thread only; read by whatever ends the request (cancellation, retirement, a client's end, a
    -- closure), which leaves the borrow to the owner while it is here. Emptied when the owner ends.
    stateDelivering ∷ !(Map RequestId Delivery)
  , -- | The pin credits of reads whose runs are being delivered: a read's credit is held until its delivery ends, after the gather itself is gone. Owner thread
    -- only; every one is released by the 'finally' that ends its delivery. Emptied when the owner ends.
    stateDeliveryGrants ∷ !Int
  , -- | Something that may free capacity happened since the last retry pass.
    stateFreed ∷ !Bool
  , -- | A dispatch found nothing to run since the last time capacity freed.
    stateDispatchIdle ∷ !Bool
  , stateDefects ∷ ![DefectRecord]
  , stateDefectCount ∷ !Word64
  , -- | Whose quantum is next when several kinds of work are ready.
    stateTurn ∷ !Turn
  , -- | The request whose preparation the owner is running, with its arena. While
    -- it runs, the credits it holds (and its arena's) are not released: a release
    -- that would touch them waits for the owner's safe point.
    stateRunning ∷ !(Maybe (RequestId, Maybe ArenaId))
  , -- | Requests that ended while their preparation was running: the table no
    -- longer has them, but the model still holds their record and every credit it
    -- owns, and the service still holds their reserved record, until the safe point.
    stateGhosts ∷ !(Map RequestId Req)
  , -- | The record bytes of a request whether regions hold a change that ended while its build or its delivery still holds what
    -- it read (the regions it names and the flags it has found): charged in the retained bank until the build has drained and
    -- its delivery has ended, the owner's safe point for it ('releaseOrphanedSTM').
    stateEditedHeld ∷ !(Map RequestId Word64)
  , -- | Arenas closed while a preparation of theirs was running: the model retires
    -- them at the safe point.
    stateDeferredRetire ∷ !(Set ArenaId)
  , -- | The read-only record of the work the owner is running (see 'RunningWork'):
    -- written by the owner where that work starts and ends, read by no decision.
    stateWork ∷ !RunningWork
  , -- | Opens being prepared, by request. A task outlives its request when the request
    -- ended while a job of it was in flight (it unwinds).
    stateOpens ∷ !(Map RequestId OpenTask)
  , -- | The open holding the session's one compilation.
    stateCompiling ∷ !(Maybe RequestId)
  , -- | The compile account's use (P-15: carved out of the resident bank).
    stateCompileUse ∷ !Word64
  , -- | Pinned reads in flight. A request's gather outlives the request until it drains.
    stateGathers ∷ !(Map GatherFor GatherTask)
  , -- | The session's one mutating transaction.
    stateSlot ∷ !(Maybe SlotTask)
  , -- | Explicit grants since the last grant to internal work (discovery, reclamation):
    -- the fairness rule gives internal work one grant in every 'internalTurn'.
    stateExplicitRun ∷ !Int
  , -- | Set by the owner when a caller of the storage service (a pinned read, a load, a retry's
    -- probe, the slot's transaction, a growth or release, an open) is refused for temporary
    -- pressure: while the service and the edit bank still hold exactly this, no new storage work
    -- starts (no read, no load, no grant). Read by the owner's selection only; replaced at the next
    -- refusal and never reset (a stale mark no longer matches). Lives with the service.
    stateStoragePressure ∷ !(Maybe PressureMark)
  , -- | The pinned read stepped last: ready reads are stepped in turn after it, so no arena's reads
    -- (or a load's) are passed over by another's.
    stateGatherCursor ∷ !(Maybe GatherFor)
  , -- | Internal work (keyed by arena and kind of slot work) that found nothing it
    -- could do, at the committed version and the oldest pinned version it found it at: not
    -- offered again until either moves (a commit, or a reader's release), so it never spins.
    stateInternalIdle ∷ !(Map (ArenaId, SlotWork) (Word64, Maybe Word64))
  , -- | The internal work granted last, as its place in the internal rotation (its arena, and 0
    -- for reclamation or 1 for discovery): the next internal turn goes to the first wanted pair
    -- after it, so kinds alternate within an arena and every arena with internal work gets a turn
    -- within one rotation. Written by the owner at each internal grant; read by the contenders;
    -- one value, never reset (a closed arena's place only orders the rotation).
    stateInternalLast ∷ !(Maybe (ArenaId, Int))
  , -- | Arenas whose work answered that maintenance must run first ('MaintenanceFirst',
    -- 'HandleWaitReclaim'): nothing else of the arena takes the slot until a maintenance transaction
    -- of it has published. Set by the owner when such an answer ends a transaction; cleared by that
    -- publication, and when the arena closes.
    stateNeedsMaintenance ∷ !(Set ArenaId)
  , -- | The owner's work that was chosen again, with nothing performed between, after a step of it
    -- that changed nothing (at most eight, newest first). The chooser offers work only when its step
    -- would change something, so the suite's oracle requires this to stay empty. Written by the owner
    -- loop only; never reset.
    stateIdleRepeats ∷ ![Text]
  , -- | Each explicit retry's write-probe result, with the basis it was prepared on: True when every
    -- page it probed took the write. Written by the owner when the probe ends; read (and only while the
    -- basis still holds) when the retry is prepared again; deleted when the retry finishes.
    stateWriteProbed ∷ !(Map RequestId (CreatorBasis, Bool))
  , -- | A surface read's window, @[lo, hi)@, with the content revision its predecessor was read at, once the levels it had read held no
    -- occupied cell (the next read is the window below, and starts over at another revision). Written and deleted by the owner's staging of the read.
    stateSurfaceWindow ∷ !(Map RequestId (Revision, (Int64, Int64)))
  , -- | The fault epoch: moved by every failure a pause adds to its record ('faultGeneration').
    -- Written by the owner only; never reset.
    stateFaultEpoch ∷ !Word64
  , -- | Closed arenas whose backing is still draining or closing.
    stateClosing ∷ !(Map ArenaId Closing')
  , -- | The region and coverage of each load job the owner is running (its gather reads the
    -- region's columns; the job's work runs when they have been read).
    stateLoadJobs ∷ !(Map JobId (ArenaId, RegionCoord, Coverage))
  , -- | The generation calls, one at most for a region of a function arena. Created by the owner's dispatch, claimed and let go of
    -- by a generation worker, removed by the owner when it gives a result to the jobs that wait, or by the closing transaction
    -- (an unclaimed or ended call). A claimed call stays until its worker lets go of it, by its report or its guard.
    stateCalls ∷ !(Map RegionKey CallRec)
  , -- | The analyses of held chunks for the reveal chains, at most 'analysedChunkLimit' (two), by the arena and region of the
    -- chunk. See 'AnalysisRec'.
    stateAnalyses ∷ !(Map RegionKey AnalysisRec)
  , -- | The analyses of held chunks for the request in hand, at most 'Hetoimasia.Terrain.Runtime.Internal.Core.readAnalysedChunkLimit'
    -- (four), one being made counted, apart from the chains'. See 'AnalysisRec'.
    stateReadAnalyses ∷ !(Map RegionKey AnalysisRec)
  , -- | The one request that holds analysed chunks. See 'ReadHand'.
    stateReadHand ∷ !(Maybe ReadHand)
  , -- | The place of each knowledge read that is ready and waits for the hand, from the counter of the line of reads
    -- ('stateNextPlace'). Written by the owner's choice; a read that ends or is admitted again leaves it in that transaction.
    stateHandLine ∷ !(Map RequestId Word64)
  , -- | Each function arena's reveal chain.
    stateChains ∷ !(Map ArenaId Chain)
  , -- | The one piece of chain work in hand in the service. See 'Piece'.
    statePiece ∷ !(Maybe Piece)
  , -- | The head of the chains' one line for room. See 'LineHead'.
    stateLineHead ∷ !(Maybe LineHead)
  , -- | The arena whose piece ended last: another arena with work ready goes before it goes again.
    stateChainLast ∷ !(Maybe ArenaId)
  , -- | THE LINE OF READS: the place of each pinned read the owner found unable to start, kept until it starts or is no longer
    -- wanted. Written by the owner thread, and by the port and closing transactions that end an arena's chain ('leaveLine'); one
    -- number for each waiting read, so bounded by the requests, loads and arenas.
    stateReadLine ∷ !(Map ReadKey Word64)
  , -- | The next place in the line of reads.
    stateNextPlace ∷ !Word64
  , -- | For each region whose chunk has arrived and is not yet published, the dispatched jobs that have taken it. Written by the
    -- owner (a job takes the chunk, or ends) and by the transaction that lets go of a call after the close; the chunk is discarded
    -- when the last of them ends without publishing it.
    stateTakers ∷ !(Map RegionKey (Set JobId))
  , -- | The next store-identity source serial (one per open: a page of an older
    -- incarnation can never be read as a page of a newer one).
    stateNextSource ∷ !Word64
  , -- | The next generation call's creation serial ('callSerial'). Written by the owner's dispatch only; never reset.
    stateNextCall ∷ !Word64
  }

initialState ∷ Config → Limits → St
initialState config limits =
  St
    { statePhase = Running
    , stateOwner = OwnerStarting
    , stateModel = newModel limits
    , stateNextClient = first
    , stateNextLease = first
    , stateNextRequest = first
    , stateNextArena = first
    , stateNextView = first
    , stateNextDemand = first
    , stateNextHold = first
    , stateNextSeq = 0
    , stateClients = Map.empty
    , stateLeases = Map.empty
    , stateArenas = Map.empty
    , stateRetiring = Map.empty
    , stateNames = Map.empty
    , stateRequests = Map.empty
    , stateVictims = Seq.empty
    , stateViews = Map.empty
    , stateBorrowers = 0
    , stateSnapshots = Map.empty
    , stateRegional = Map.empty
    , stateDelivering = Map.empty
    , stateDeliveryGrants = 0
    , stateFreed = False
    , stateDispatchIdle = False
    , stateDefects = []
    , stateDefectCount = 0
    , stateTurn = TurnPrepare
    , stateRunning = Nothing
    , stateGhosts = Map.empty
    , stateEditedHeld = Map.empty
    , stateDeferredRetire = Set.empty
    , stateWork = noRunningWork
    , stateOpens = Map.empty
    , stateCompiling = Nothing
    , stateCompileUse = 0
    , stateGathers = Map.empty
    , stateSlot = Nothing
    , stateExplicitRun = 0
    , stateGatherCursor = Nothing
    , stateStoragePressure = Nothing
    , stateInternalIdle = Map.empty
    , stateInternalLast = Nothing
    , stateNeedsMaintenance = Set.empty
    , stateIdleRepeats = []
    , stateFaultEpoch = 0
    , stateWriteProbed = Map.empty
    , stateSurfaceWindow = Map.empty
    , stateClosing = Map.empty
    , stateLoadJobs = Map.empty
    , stateCalls = Map.empty
    , stateAnalyses = Map.empty
    , stateReadAnalyses = Map.empty
    , stateReadHand = Nothing
    , stateHandLine = Map.empty
    , stateChains = Map.empty
    , statePiece = Nothing
    , stateLineHead = Nothing
    , stateChainLast = Nothing
    , stateReadLine = Map.empty
    , stateNextPlace = 0
    , stateTakers = Map.empty
    , stateNextSource = 1
    , stateNextCall = 0
    }
  where
    first = configFirstIdentity config
