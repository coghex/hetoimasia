-- | What the multi-capability pass repeats, in ONE place, and why each example is in it or out of it (#685, narrowed by #975).
--
-- THE SET. Every module that runs after the parallel group is an entry of 'entries', and every example runs once, in its place in
-- the sequential order, on one capability, where its gated orders are what the existing evidence rests on. An example runs once
-- more, last, in the multi-capability pass ("Test.TerrainRuntime.Isolation", the pass's capability count in
-- "Test.TerrainRuntime.Capabilities") when its guarantee depends on two threads executing at the same instant: independent
-- progress, contention, an in-flight state, overlapping authority or lifetimes, thread ownership, scheduling, a held gate,
-- cancellation, a fault or a race of cleanups. It is the very same example, under the label 'passLabel', beside nothing else and
-- after every other example. A check of a completed value, a stable refusal, a delivered footprint or the state after everything
-- is at rest runs in the first pass only, though it may drive the real service and its workers: what is given up is the
-- incidental stress of repeating it.
--
-- THE SELECTION is made by construction. A module is whole in the pass ('Concurrent') or whole out of it ('Settled', 'Alone'), or
-- it is 'Split': it exports named fragments, each is declared 'Repeated' or 'FirstPassOnly' here, and both selections are composed
-- from that one list, in the module's own order and groups. Nothing is selected by a name's text, a position, a time or a number
-- of examples. "Test.TerrainRuntime.Pass" checks the membership.
--
-- THE RULE. Nothing that reads a statistic of the process may join the pass: a live-heap, allocation or runtime-statistic reading
-- is valid on one capability only (it needs @-T@ and one capability), the examples that compile an external client run the
-- compiler and measure nothing of the runtime but belong to no concurrency, and a pure example starts no thread. The measurements
-- assert it themselves ('Test.TerrainRuntime.Isolation.assertSequential' fails on more than one capability), so a measurement
-- placed in the pass fails it; the pure families are #681's parallel group ("Test.TerrainRuntime.Parallel") and never run here.
module Test.TerrainRuntime.Concurrent
  ( Disposition (..)
  , Part (..)
  , Entry (..)
  , entryModule
  , entries
  , sequentialSpec
  , passSpec
  , passLabel
  ) where

import Control.Monad (forM_)
import Test.Hspec (Spec, around_, beforeAll_, describe)
import Test.TerrainRuntime.Capabilities (PassSetting, enterPass, inPass, passLine)
import qualified Test.TerrainRuntime.Isolation as Isolation
import Test.TerrainRuntime.Output (printLine)
import qualified Test.TerrainRuntime.OutputSpec as OutputSpec
import qualified Test.TerrainRuntime.Basic as Basic
import qualified Test.TerrainRuntime.Budgets as Budgets
import qualified Test.TerrainRuntime.ViewChunks as ViewChunks
import qualified Test.TerrainRuntime.FunctionArena as FunctionArena
import qualified Test.TerrainRuntime.FunctionGround as FunctionGround
import qualified Test.TerrainRuntime.FunctionEdits as FunctionEdits
import qualified Test.TerrainRuntime.FunctionRegional as FunctionRegional
import qualified Test.TerrainRuntime.FunctionReplacements as FunctionReplacements
import qualified Test.TerrainRuntime.FunctionKnowledge as FunctionKnowledge
import qualified Test.TerrainRuntime.RevealChain as RevealChain
import qualified Test.TerrainRuntime.ClientBatchSpec as ClientBatchSpec
import qualified Test.TerrainRuntime.Closure as Closure
import qualified Test.TerrainRuntime.Credits as Credits
import qualified Test.TerrainRuntime.Hardening as Hardening
import qualified Test.TerrainRuntime.HeapSpec as HeapSpec
import qualified Test.TerrainRuntime.Interleaving as Interleaving
import qualified Test.TerrainRuntime.HostPublished as HostPublished
import qualified Test.TerrainRuntime.Lifecycle as Lifecycle
import qualified Test.TerrainRuntime.Limits as Limits
import qualified Test.TerrainRuntime.Narrowing as Narrowing
import qualified Test.TerrainRuntime.Offload as Offload
import qualified Test.TerrainRuntime.Opacity as Opacity
import qualified Test.TerrainRuntime.Oracle as Oracle
import qualified Test.TerrainRuntime.Races as Races
import qualified Test.TerrainRuntime.Preparation as Preparation
import qualified Test.TerrainRuntime.Edited as Edited
import qualified Test.TerrainRuntime.ReadFootprint as ReadFootprint
import qualified Test.TerrainRuntime.WaitingFootprint as WaitingFootprint
import qualified Test.TerrainRuntime.ReceiptFootprint as ReceiptFootprint
import qualified Test.TerrainRuntime.Receipts as Receipts
import qualified Test.TerrainRuntime.RecordCharge as RecordCharge
import qualified Test.TerrainRuntime.ColumnCharge as ColumnCharge
import qualified Test.TerrainRuntime.Regional as Regional
import qualified Test.TerrainRuntime.StagedReads as StagedReads
import qualified Test.TerrainRuntime.Replacements as Replacements
import qualified Test.TerrainRuntime.Revalidation as Revalidation
import qualified Test.TerrainRuntime.Storage.Classes as StorageClasses
import qualified Test.TerrainRuntime.Storage.Growth as StorageGrowth
import qualified Test.TerrainRuntime.Storage.Io as StorageIo
import qualified Test.TerrainRuntime.Storage.Lifecycle as StorageLifecycle
import qualified Test.TerrainRuntime.Storage.Lifetime as StorageLifetime
import qualified Test.TerrainRuntime.Storage.Boundary as StorageBoundary
import qualified Test.TerrainRuntime.Storage.Memory as StorageMemory
import qualified Test.TerrainRuntime.Storage.Opacity as StorageOpacity
import qualified Test.TerrainRuntime.Storage.Open as StorageOpen
import qualified Test.TerrainRuntime.Backed.Discovery as BackedDiscovery
import qualified Test.TerrainRuntime.Backed.Creator as BackedCreator
import qualified Test.TerrainRuntime.Backed.Fairness as BackedFairness
import qualified Test.TerrainRuntime.Backed.Pressure as BackedPressure
import qualified Test.TerrainRuntime.Backed.Held as BackedHeld
import qualified Test.TerrainRuntime.Backed.Loop as BackedLoop
import qualified Test.TerrainRuntime.Backed.Recovery as BackedRecovery
import qualified Test.TerrainRuntime.Backed.Ranges as BackedRanges
import qualified Test.TerrainRuntime.Store.WriteProbe as StoreWriteProbe
import qualified Test.TerrainRuntime.Storage.Filesystem as StorageFilesystem
import qualified Test.TerrainRuntime.Backed.Outcomes as BackedOutcomes
import qualified Test.TerrainRuntime.Backed.Pause as BackedPause
import qualified Test.TerrainRuntime.Backed.Service as BackedService
import qualified Test.TerrainRuntime.Backed.Sweep as BackedSweep
import qualified Test.TerrainRuntime.Backed.Txn as BackedTxn
import qualified Test.TerrainRuntime.Store.Boundary as StoreBoundary
import qualified Test.TerrainRuntime.Store.Bounds as StoreBounds
import qualified Test.TerrainRuntime.Store.Codec as StoreCodec
import qualified Test.TerrainRuntime.Store.Depth as StoreDepth
import qualified Test.TerrainRuntime.Store.Evidence as StoreEvidence
import qualified Test.TerrainRuntime.Store.Keys as StoreKeys
import qualified Test.TerrainRuntime.Store.Regions as StoreRegions
import qualified Test.TerrainRuntime.Store.Memory as StoreMemory
import qualified Test.TerrainRuntime.Store.Identity as StoreIdentity
import qualified Test.TerrainRuntime.Store.Replay as StoreReplay
import qualified Test.TerrainRuntime.Store.Placement as StorePlacement
import qualified Test.TerrainRuntime.ExactRegional as ExactRegional
import qualified Test.TerrainRuntime.OverlayMemory as OverlayMemory

-- | Whether a whole module's examples run in the multi-capability pass.
data Disposition
  = -- | In the pass, for this reason.
    Concurrent String
  | -- | Out of the pass, for this reason, though its examples drive the service or the storage workers: each guarantee is about a
    -- settled result.
    Settled String
  | -- | Out of the pass, for this reason: it measures the process, or no thread or gate of the service is its subject.
    Alone String
  deriving (Eq, Show)

-- | A part of a module whose examples are not all of one kind.
data Part
  = -- | A fragment that runs in both passes.
    Repeated Spec
  | -- | A fragment that runs in the first pass only.
    FirstPassOnly Spec
  | -- | Parts inside one group of the module.
    Within (Spec → Spec) [Part]

-- | A module of the sequential order.
data Entry
  = -- | A module of one disposition, and its examples.
    Entry String Disposition Spec
  | -- | A module of both kinds: why its repeated parts are in the pass, why the others are not, and its parts in their order.
    Split String String String [Part]

entryModule ∷ Entry → String
entryModule (Entry name _ _) = name
entryModule (Split name _ _ _) = name

-- | Every module that runs after the parallel group, in the order it runs.
entries ∷ [Entry]
entries =
  [ Entry "Isolation" (Alone "the harness's own examples: they set the capability count to prove their guards") Isolation.spec
  , Entry "OutputSpec" (Alone "the oracle of the printed lines runs nested runners at their own job counts") OutputSpec.spec
  , Entry "ClientBatch" (Alone "the client batch's own examples: nested runners over synthetic clients") ClientBatchSpec.spec
  , Entry "Basic" (Settled "reads, removals and the run limit, each answered before the next is asked") Basic.spec
  , Entry "Races" (Concurrent "cancellation and closure against the owner, ordered by gates") Races.spec
  , Entry "Budgets" (Concurrent "concurrent admissions and credits on owned threads") Budgets.spec
  , Entry "Offload" (Settled "what eviction and reload reconstruct, read at rest after each removal") Offload.spec
  , Split "Narrowing"
      "conditional corner edits through the owner, overtaken, withheld, cancelled and failed, ordered by gates and grants"
      "edits, refusals, a reload and a copy's tagged runs read once settled, and the pure packing of a region"
      [ Within Narrowing.family
          [ FirstPassOnly Narrowing.settledEdits
          , Repeated Narrowing.racing
          , FirstPassOnly Narrowing.reloaded
          , Repeated Narrowing.failedStaging
          , FirstPassOnly Narrowing.taggedRuns
          ]
      ]
  , Entry "Receipts" (Concurrent "the arena's receipt table through the owner: settlement, replay and acknowledgment, ordered by gates and grants") Receipts.spec
  , Entry "Edited" (Concurrent "whether regions were edited, read from the store's marks through the owner at one committed version, across eviction") Edited.spec
  , Split "Replacements"
      "conditional replacements through the owner, ordered by gates and grants, and across eviction and reopening"
      "stale observations and revisions refused on an idle service"
      [ Within Replacements.family
          [ Repeated Replacements.besideHeldRead
          , FirstPassOnly Replacements.settledStale
          , Repeated Replacements.contending
          ]
      ]
  , Entry "ReceiptFootprint" (Alone "measures the heap a full table keeps, which is valid on one capability only") ReceiptFootprint.spec
  , Entry "ReadFootprint" (Alone "measures the heap a settled read's record keeps, which is valid on one capability only") ReadFootprint.spec
  , Entry "WaitingFootprint" (Alone "measures the heap a staged read's record keeps while it waits for its grant, which is valid on one capability only") WaitingFootprint.spec
  , Entry "Revalidation" (Concurrent "staged work revalidated by the owner after a committed edit") Revalidation.spec
  , Entry "StagedReads" (Concurrent "staged reads computed again, settled and cancelled through the owner while their hosts withhold the grant, ordered by grants and gates") StagedReads.spec
  , Entry "RecordCharge" (Concurrent "a read's record charged through the owner from admission to settlement, and returned on cancellation at the owner's safe point, ordered by gates and grants") RecordCharge.spec
  , Entry "ColumnCharge" (Concurrent "a column read's record charged through the owner for the runs its answer can hold, the same from admission to settlement and while a stale answer is read again, and returned on failure and cancellation, ordered by gates and grants") ColumnCharge.spec
  , Entry "Preparation" (Concurrent "an open's palette and an answer's settlement prepared on the owner before staging, and the arbitration's races around it, ordered by eligibility and gates") Preparation.spec
  , Entry "Opacity" (Alone "compiles an external client with ghc; measures and races nothing") Opacity.spec
  , Entry "Lifecycle" (Concurrent "startup, body cancellation and an unexpected owner exit, on owned threads") Lifecycle.spec
  , Entry "Hardening" (Concurrent "forged and released authority, and closure under load, on owned threads and gates") Hardening.spec
  , Entry "Credits" (Concurrent "credits returned at the owner's acknowledgement") Credits.spec
  , Entry "Limits" (Concurrent "the service's limits reached through the owner") Limits.spec
  , Entry "ViewChunks" (Concurrent "view demands through the owner, gated") ViewChunks.spec
  , Split "FunctionArena"
      "an arena over the game's generator: the owner, the generation workers and callers' threads, ordered by held calls and gates"
      "a refusal before admission: nothing is created and nothing called"
      [ Within FunctionArena.family
          [ Repeated FunctionArena.opening
          , FirstPassOnly FunctionArena.zeroProvision
          , Repeated FunctionArena.running
          ]
      ]
  , Split "FunctionGround"
      "surface reads, views and snapshots over the game's generator: the owner, the generation workers and callers' threads, ordered by held calls"
      "refusals of a surface outside the extent or the limits, before any call"
      [ Within FunctionGround.family
          [ Repeated FunctionGround.surfaces
          , FirstPassOnly FunctionGround.refusedSurfaces
          , Repeated FunctionGround.failedSurface
          , Repeated FunctionGround.views
          , Repeated FunctionGround.snapshots
          ]
      ]
  , Split "RevealChain"
      "a function arena's reveal chain: the owner, the generation workers' packing and analyses, and callers' threads, observed at rest"
      "the size of one chunk analysed by itself, with no service"
      [ Within RevealChain.family
          [ Repeated RevealChain.revealing
          , FirstPassOnly RevealChain.analysedSize
          ]
      ]
  , Entry "FunctionKnowledge" (Concurrent "knowledge reads over the game's generator: the owner, the generation workers' packing and analyses, and callers' threads, observed at rest") FunctionKnowledge.spec
  , Split "FunctionEdits"
      "removal and narrowing over the game's generator: the owner, the generation workers' packing and analyses, and callers' threads, ordered by held calls and observed at rest"
      "the sky, a pocket, the ground under the lowest level and a reloaded region, read once each edit has settled"
      [ Within FunctionEdits.family
          [ Repeated FunctionEdits.callingThreads
          , FirstPassOnly FunctionEdits.settledReads
          , Repeated FunctionEdits.hands
          , FirstPassOnly FunctionEdits.committedReads
          ]
      ]
  , Split "FunctionReplacements"
      "replacements over the game's generator: the owner, the generation workers' packing and analyses, and callers' threads, observed at rest"
      "what placed solids leave in the reads and the knowledge, read once each replacement has settled"
      [ Within FunctionReplacements.family
          [ Repeated FunctionReplacements.callingThreads
          , FirstPassOnly FunctionReplacements.settledPlacements
          , Repeated FunctionReplacements.heldAndOvertaken
          , FirstPassOnly FunctionReplacements.settledKnowledge
          , FirstPassOnly FunctionReplacements.threeSettled
          , Repeated FunctionReplacements.threeInterrupted
          ]
      ]
  , Split "FunctionRegional"
      "regional snapshots over the game's generator: the owner, the generation workers' packing and analyses, and callers' threads, ordered by held calls and observed at rest; its heap walk reads one settled copy's own value"
      "delivered copies compared with the settled service, and requests refused before admission"
      [ Within FunctionRegional.family
          [ FirstPassOnly FunctionRegional.settledCopies
          , FirstPassOnly FunctionRegional.exactCopies
          , Repeated FunctionRegional.building
          , FirstPassOnly FunctionRegional.settledLimits
          , Repeated FunctionRegional.interrupted
          ]
      ]
  , Entry "Oracle" (Concurrent "the service against an independent model, through the owner") Oracle.spec
  , Entry "Interleaving" (Concurrent "orders of the owner's work, ordered by gates") Interleaving.spec
  , Entry "Closure" (Concurrent "closure against pending work, ordered by gates") Closure.spec
  , Entry "HostPublished" (Concurrent "an attachment issued through a creator lease, against closure and cancellation, ordered by a host that is not yet eligible") HostPublished.spec
  , Entry "HeapSpec" (Alone "the oracle of the heap walk: values of its own; no thread, clock or gate") HeapSpec.spec
  , Entry "HeapSpec (gated)" (Concurrent "a walk of thunks a gated, owned thread holds under evaluation") HeapSpec.gatedSpec
  , Entry "Store.Codec" (Alone pureStore) StoreCodec.spec
  , Entry "Store.Replay" (Alone pureStore) StoreReplay.spec
  , Entry "Store.Placement" (Alone pureStore) StorePlacement.spec
  , Entry "Store.Identity" (Alone pureStore) StoreIdentity.spec
  , Entry "Store.WriteProbe" (Alone pureStore) StoreWriteProbe.spec
  , Entry "Storage.Filesystem" (Alone "one thread: a file profile through a recording seam; no worker and no gate") StorageFilesystem.spec
  , Entry "Backed.Outcomes" (Alone "the owner's decisions of the storage and store outcomes: pure, no STM, thread or I/O") BackedOutcomes.spec
  , Entry "Backed.Pause" (Concurrent "the backed service pausing an arena, on the owner and the workers") BackedPause.spec
  , Entry "Backed.Discovery" (Concurrent "discovery drained through the decision on the owner") BackedDiscovery.spec
  , Entry "Backed.Fairness" (Concurrent "fair scheduling of the owner's and the workers' work, gated") BackedFairness.spec
  , Entry "Backed.Creator" (Concurrent "creator-only growth and retry on the owner, gated") BackedCreator.spec
  , Entry "Backed.Pressure" (Concurrent "admission under pressure, with the workers held") BackedPressure.spec
  , Entry "Backed.Held" (Concurrent "closes that wait for held native calls") BackedHeld.spec
  , Entry "Backed.Loop" (Concurrent "the owner's loop on owned threads") BackedLoop.spec
  , Entry "Backed.Recovery" (Concurrent "recovery after a failure at each step, on the owner and the workers") BackedRecovery.spec
  , Entry "Backed.Ranges" (Concurrent "range reads through the backend, gated") BackedRanges.spec
  , Entry "Backed.Service" (Concurrent "the backed service end to end: owner, workers and gates") BackedService.spec
  , Entry "Backed.Sweep" (Concurrent "a physical-truth sweep after every step of a removal, on the service") BackedSweep.spec
  , Entry "Backed.Txn" (Concurrent "the session's one mutating transaction, on the service") BackedTxn.spec
  , Entry "Regional exact" (Settled "the answers, packing and sizes of completed builds and reads over a written store, one request at a time") ExactRegional.spec
  , Split "Regional"
      "regional snapshots admitted, built, settled, taken and delivered through the owner and the workers, ordered by gates; its retention examples walk a build's own value, not the process's heap"
      "the answers, refusals, compression and footprint of copies already delivered"
      [ Within Regional.family
          [ FirstPassOnly Regional.deliveredSpec
          , Repeated Regional.buildingSpec
          , Within Regional.retentionFamily
              [ Repeated Regional.betweenRegionsSpec
              , FirstPassOnly Regional.fullExactSpec
              , FirstPassOnly Regional.deliveredFootprintSpec
              , Repeated Regional.replacedWindowSpec
              ]
          , Repeated Regional.settlingSpec
          ]
      ]
  , Entry "Store.Keys" (Alone pureStore) StoreKeys.spec
  , Entry "Store.Regions" (Alone pureStore) StoreRegions.spec
  , Entry "Store.Memory" (Alone measures) StoreMemory.spec
  , Entry "OverlayMemory" (Alone measures) OverlayMemory.spec
  , Entry "Store.Depth" (Alone measures) StoreDepth.spec
  , Entry "Store.Evidence (measured part)" (Alone measures) StoreEvidence.measuredSpec
  , Entry "Store.Bounds" (Alone measures) StoreBounds.spec
  , Entry "Store.Boundary" (Alone "compiles an external client with ghc; the store beneath it is pure") StoreBoundary.spec
  , Entry "Storage.Open" (Concurrent "opens real files through the production adapter, with the descriptor kept from a child process") StorageOpen.spec
  , Entry "Storage.Io" (Concurrent "transfers on the two workers") StorageIo.spec
  , Entry "Storage.Lifetime" (Concurrent "handles outliving their borrowers, on the workers") StorageLifetime.spec
  , Entry "Storage.Growth" (Concurrent "checked growth prepared and committed through the workers") StorageGrowth.spec
  , Entry "Storage.Memory (floor, rules, spec, spec2-4)" (Alone measures) (StorageMemory.floorSpec >> StorageMemory.rulesSpec >> StorageMemory.spec >> StorageMemory.spec2 >> StorageMemory.spec3 >> StorageMemory.spec4)
  , Entry "Storage.Boundary" (Concurrent "the bounded queue and the saturated workers") StorageBoundary.spec
  , Entry "Storage.Classes" (Concurrent "explicit-before-camera and fair scheduling on the workers") StorageClasses.spec
  , Entry "Storage.Lifecycle" (Concurrent "close, cancellation and held calls on the workers") StorageLifecycle.spec
  , Entry "Storage.Opacity" (Alone "compiles an external client with ghc; measures and races nothing") StorageOpacity.spec
  ]
  where
    pureStore = "a pure model: no thread, file, clock or gate"
    measures = "measures the process (a live heap or allocated bytes): valid on one capability, beside nothing"

-- | Every example of a module: its part of the sequential order.
everyExample ∷ Entry → Spec
everyExample (Entry _ _ examples) = examples
everyExample (Split _ _ _ parts) = mapM_ every parts
  where
    every (Repeated examples) = examples
    every (FirstPassOnly examples) = examples
    every (Within family inner) = family (mapM_ every inner)

-- | The examples of a module the multi-capability pass repeats.
repeatedExamples ∷ Entry → Spec
repeatedExamples (Entry _ (Concurrent _) examples) = examples
repeatedExamples (Entry _ (Settled _) _) = pure ()
repeatedExamples (Entry _ (Alone _) _) = pure ()
repeatedExamples (Split _ _ _ parts) = mapM_ again parts
  where
    again (Repeated examples) = examples
    again (FirstPassOnly _) = pure ()
    again (Within family inner) = family (mapM_ again inner)

-- | The sequential order: every module, one example at a time, each on one capability behind the isolation guard.
sequentialSpec ∷ Spec
sequentialSpec = forM_ entries everyExample

-- | The label of the pass: a fixed text, so that an example's identity is the same at every capability count.
passLabel ∷ String
passLabel = "The multi-capability pass"

-- | The repeated examples once more, last: before the first example the pass sets and prints its count; around each example it
-- sets the count, fails if a parallel example is running or the runtime does not report the count, and checks it again at the end.
passSpec ∷ PassSetting → Spec
passSpec setting =
  describe passLabel
    $ beforeAll_ (enterPass setting >> passLine setting >>= printLine)
    $ around_ (\example → Isolation.passGuard setting >> inPass setting example)
    $ forM_ entries repeatedExamples
