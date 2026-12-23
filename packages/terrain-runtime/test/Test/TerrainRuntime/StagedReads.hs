-- | A read whose answer is staged and waits for its host's grant keeps only what it needs to be delivered: what a caller sees of it
-- is unchanged. An answer the arena has moved past is computed again and delivered at the current revisions, for a host that settles
-- directly and one that prepares; a regional snapshot settles at the version it pinned, its charge becoming its footprint; and a
-- waiting read that is cancelled gives everything back.
--
-- Every order here is set by the host's grant, a removal awaited before it, or a gate; how many times a preparing host's preparation
-- ran is an outcome its host observes, and is counted.
module Test.TerrainRuntime.StagedReads
  ( spec

    -- * Shared with the conditional replacements
  , gallery
  ) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM_, void, when)
import Data.IORef (IORef, newIORef, readIORef)
import Data.Text (Text)
import Hetoimasia.Terrain.Cell (Cell (..), zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Query (Run (..), occupiedLevel)
import Hetoimasia.Terrain.Residency
  ( Bank (..)
  , Ledger (..)
  , Revision
  , Slot (..)
  , bankLedger
  , limitHoldRegions
  , modelHolds
  , modelJobs
  , slotInUse
  )
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Preparation (preparedHost)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Usage (usageSTM)

-- | A host of one read, settling directly or preparing its settlement: its grant withheld until the example gives it, how many
-- times its preparation was evaluated, and how many prepared settlements ran.
data Reader = Reader
  { readerHost ∷ Host
  , readerEndpoint ∷ Endpoint
  , readerPrepared ∷ IORef Int
  , readerRan ∷ TVar Int
  , readerPreparing ∷ Bool
  }

reader ∷ Service → Bool → IO Reader
reader svc preparing = do
  host ← newHost False
  prepared ← newIORef 0
  ran ← newTVarIO 0
  pure (Reader host (if preparing then preparedHost svc host prepared ran else hostEndpoint svc Nothing host) prepared ran preparing)

hostOf ∷ Bool → String
hostOf preparing = if preparing then "its host preparing the settlement" else "its host settling directly"

-- | Wait until the read's answer is staged and its host told.
staged ∷ Reader → IO ()
staged r = waitFor (readTVar (hostReady (readerHost r)) >>= check . (>= 1))

-- | Grant the read and take its one settlement.
granted ∷ Reader → IO Settlement
granted r = do
  grant (readerHost r)
  waitFor (readTVar (hostSettled (readerHost r)) >>= \case [] → retry; settled → pure settled) >>= \case
    [one] → pure one
    more → expectationFailure ("settled more than once: " <> show more) >> fail "unreachable"

-- | A preparing host's settlement was prepared once for each time its answer was staged, and run once; nothing was prepared for one
-- that settles directly.
preparedOncePerStaging ∷ Reader → Expectation
preparedOncePerStaging r = do
  stagings ← readTVarIO (hostReady (readerHost r))
  readIORef (readerPrepared r) >>= (`shouldBe` if readerPreparing r then stagings else 0)
  readTVarIO (readerRan r) >>= (`shouldBe` fromEnum (readerPreparing r))

-- | Wait until discovery and reclamation have drained and the owner's backed work is at rest.
drained ∷ Service → ArenaLease → IO ()
drained svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= \st → check (statusDiscovery st == DiscoveryIdle && statusPendingReclaimBytes st == 0)
  backedAtRestSTM svc >>= check

contentOf ∷ Service → ArenaLease → IO (Revision, Revision)
contentOf svc lease = maybe (fail "the arena is gone") (\v → pure (viewRevision v, viewKnowledgeRevision v)) =<< inspectArena svc lease

-- | One kind of read gone stale by content: what it asks, the removal that changes what it reads, and what the answer delivered after
-- that removal must say, given the removal's revision.
data Stale = Stale
  { staleName ∷ String
  , staleSubmit ∷ Service → Endpoint → ArenaLease → IO (Either Refused Request)
  , staleRemoval ∷ TileCoord
  , staleDelivered ∷ Service → ArenaLease → Revision → Answer → Expectation
  }

staleReads ∷ [Stale]
staleReads =
  [ Stale "a cell" (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) (tile 3 3 0) $ \_ _ rev → \case
      ACell a → (cellRevision a, cellValue a) `shouldBe` (rev, Air)
      other → unexpected other
  , Stale "a column" (\svc ep lease → columnWith svc ep lease (column 3 3) (range 0 8)) (tile 3 3 2) $ \_ _ rev → \case
      AColumn a → (columnRevision a, [cell | Run r cell ← columnAnswerRuns a, zRangeLo r <= 2, 2 < zRangeHi r]) `shouldBe` (rev, [Air])
      other → unexpected other
  , -- soil fills every column up to level 40: the top is at 39 until it is removed
    Stale "a surface" (\svc ep lease → surfaceWith svc ep lease (column 3 3)) (tile 3 3 39) $ \_ _ rev → \case
      ASurface a → (surfaceRevision a, fmap (axisValue . occupiedLevel) (surfaceTop a)) `shouldBe` (rev, Just 38)
      other → unexpected other
  , -- what is known of the cell then: the answer a read made now gives
    Stale "what is known of a cell" (\svc ep lease → knowledgeWith svc ep lease (tile 3 3 0)) (tile 3 3 0) $ \svc lease rev → \case
      AKnowledge a → do
        knowledgeContent a `shouldBe` rev
        now ← okOf (knowledgeAt svc lease (tile 3 3 0)) >>= await svc >>= expectSuccess
        a `shouldBe` now
      other → unexpected other
  ]

unexpected ∷ Answer → Expectation
unexpected other = expectationFailure ("an answer of another kind: " <> show other)

-- | Soil up to level 40 with a sealed gallery of air at level 36, from x = 20 to 24: digging down at x 20 opens it,
-- and discovery of it then advances what is known, and nothing else.
gallery ∷ GeneratorSpec Ground
gallery =
  groundSpec
    { genBelow = BelowBlock Soil
    , genLowest = 32
    , genChunk = \(RegionCoord rx ry rz) lx ly → case compare rz 1 of
        LT → [SolidStretch 32 Soil FullBlock]
        EQ
          | (rx, ry, ly) == (1, 0, 0) && lx >= 4 && lx <= 8 → [SolidStretch 4 Soil FullBlock, AirStretch 1, SolidStretch 3 Soil FullBlock]
          | otherwise → [SolidStretch 8 Soil FullBlock]
        GT → []
    }

-- | One kind of waiting read to cancel: what it asks, the regions the model charges it for while it waits (none for a snapshot),
-- how its arena is opened, and what it waits for, beside the drain, before its credits are compared with those before it.
data Waiting = Waiting String (Service → Endpoint → ArenaLease → IO (Either Refused Request)) Int (Service → Text → IO (Client, ArenaLease)) (Service → IO ())

waitingReads ∷ [Waiting]
waitingReads =
  [ Waiting "a cell" (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) 1 openGround nothingMore
  , -- it gave up the loads under the top it found; one a generation worker is making keeps its credits until the worker's call ends
    Waiting "a surface" (\svc ep lease → surfaceWith svc ep lease (column 3 3)) 1 openGround jobless
  , -- a tile inside its chunk, away from its sides: one at a side is charged for the chunk across it too
    Waiting "what is known of a cell" (\svc ep lease → knowledgeWith svc ep lease (tile 3 3 1)) 1 openGround nothingMore
  , Waiting "a column over four regions" (\svc ep lease → columnWith svc ep lease (column 3 3) (range (-40) 40)) 4 openGround nothingMore
  , -- its copy's charge goes with its borrow, and the loads it asked for once their workers report
    Waiting "a regional snapshot" (\svc ep lease → regionsWith svc ep lease [region 0 0 0 ∷ RegionCoord]) 0 openGround (\svc → jobless svc >> waitDrain (inspectRegionalSTM svc >>= check . null))
  ]
  where
    jobless svc = waitDrain (inspectModelSTM svc >>= check . null . modelJobs)
    nothingMore _ = pure ()

spec ∷ Spec
spec = describe "A staged read waiting for its grant" $ forM_ [False, True] $ \preparing → do
  forM_ staleReads $ \s →
    it ("is computed again at the new content when a removal commits before the grant, prepared once for each staging: " <> staleName s <> ", " <> hostOf preparing) $
      withService defaultConfig $ \svc → do
        (_, lease) ← openGround svc "main"
        r ← reader svc preparing
        _ ← okOf (staleSubmit s svc (readerEndpoint r) lease)
        staged r
        removed ← removeCell' svc lease (staleRemoval s)
        drained svc lease
        settled ← granted r
        case settled of
          Succeeded answer → staleDelivered s svc lease (removeRevision removed) answer
          other → expectationFailure ("settled as " <> show other)
        preparedOncePerStaging r
        settleChecks svc

  it ("is computed again at the new knowledge when discovery alone advances before the grant, at the same content: " <> hostOf preparing) $ do
    storage ← H.newProbe
    gate ← newDisarmedGate
    withServiceSeam quiet defaultConfig alwaysAdmitting (gatedProbe (\case PointDiscoveryGranted _ → True; _ → False) gate) (H.seamFor storage) $ \svc → flip finally (openGate gate) $ do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" gallery) >>= await svc >>= expectSuccess
      forM_ [tile 20 0 39, tile 20 0 38] (void . removeCell' svc lease)
      drained svc lease
      armGate gate
      -- digging into the gallery commits content; discovery of the gallery takes the slot, and its write is held at the storage
      opened ← removeCell' svc lease (tile 20 0 37)
      awaitReached gate
      writes ← H.addGate storage (\case OpWriteAt {} → True; _ → False)
      flip finally (H.openGate writes) $ do
        disarmGate gate
        openGate gate
        H.awaitReached writes 1
        r ← reader svc preparing
        let far = tile 24 0 36
        _ ← okOf (knowledgeWith svc (readerEndpoint r) lease far)
        staged r
        (content, knowledge) ← contentOf svc lease
        content `shouldBe` removeRevision opened
        -- discovery publishes what it learnt of the gallery, and no content
        H.openGate writes
        drained svc lease
        (content', knowledge') ← contentOf svc lease
        content' `shouldBe` content
        knowledge' `shouldSatisfy` (> knowledge)
        granted r >>= \case
          Succeeded (AKnowledge a) → (knowledgeContent a, knowledgeRevision a, D.cellVoid (knowledgeValue a)) `shouldBe` (content, knowledge', D.VoidKnown)
          other → expectationFailure ("settled as " <> show other)
        preparedOncePerStaging r
      settleChecks svc

  it ("settles a regional snapshot staged before a commit at the version it pinned, its charge its footprint: " <> hostOf preparing) $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      r ← reader svc preparing
      request ← okOf (regionsWith svc (readerEndpoint r) lease [region 0 0 0])
      staged r
      (pinned, _) ← contentOf svc lease
      removed ← removeCell' svc lease (tile 1 1 1)
      removeRevision removed `shouldSatisfy` (> pinned)
      granted r >>= \case
        Succeeded (ARegions borrow) → flip finally (releaseRegionBorrow svc borrow) $ do
          let snapshot = regionBorrowSnapshot borrow
          regionSnapshotContentRevision snapshot `shouldBe` pinned
          charges ← atomically (inspectRegionalSTM svc)
          map regionalChargeFootprint charges `shouldBe` [Just (regionSnapshotFootprint snapshot)]
          atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        other → expectationFailure ("settled as " <> show other)
      preparedOncePerStaging r
      settleChecks svc

  -- a host whose prepared settlement keeps only the version the snapshot pinned, as a production host's may, and never takes it
  when preparing $
    it "settles a regional snapshot at the footprint its staged read kept, for a host whose preparation keeps only the pinned version, as for one settling directly; retired untaken, it gives every credit back" $
      withService defaultConfig $ \svc → do
        (_, lease) ← openGround svc "main"
        -- the footprint of the same region's snapshot at the same version, settled directly and taken
        direct ← reader svc False
        directRequest ← okOf (regionsWith svc (readerEndpoint direct) lease [region 0 0 0])
        staged direct
        expected ← granted direct >>= \case
          Succeeded (ARegions borrow) → flip finally (releaseRegionBorrow svc borrow) $ do
            atomically (takeSTM svc directRequest) >>= (`shouldBe` Taken)
            pure (regionSnapshotFootprint (regionBorrowSnapshot borrow))
          other → expectationFailure ("settled as " <> show other) >> fail "unreachable"
        drained svc lease
        atStart ← atomically (held svc)
        host ← newHost False
        label ← newTVarIO Nothing
        let labelling =
              (hostEndpoint svc Nothing host)
                { endpointPrepare = Just $ \case
                    ARegions borrow → PreparedSettlement (regionSnapshotContentRevision (regionBorrowSnapshot borrow)) (writeTVar label . Just)
                    other → error ("prepared an answer of another kind: " <> show other)
                }
        request ← okOf (regionsWith svc labelling lease [region 0 0 0])
        waitFor (readTVar (hostReady host) >>= check . (>= 1))
        (pinned, _) ← contentOf svc lease
        grant host
        waitFor (readTVar label >>= maybe retry pure) >>= (`shouldBe` pinned)
        -- settled untaken: its charge is the footprint its staged read kept
        map regionalChargeFootprint <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [Just expected])
        retire svc request
        drained svc lease
        atomically (held svc) >>= (`shouldBe` atStart)
        atomically (usageSTM svc) >>= (`shouldBe` [])
        settleChecks svc

  forM_ waitingReads $ \(Waiting name submit regions open noLoad) →
    it ("gives back every credit, cancelled while it waits, charged meanwhile for its regions: " <> name <> ", " <> hostOf preparing) $
      withServiceUsing funded alwaysAdmitting noProbe $ \svc → do
        (_, lease) ← open svc "main"
        drained svc lease
        atStart ← atomically (held svc)
        r ← reader svc preparing
        request ← okOf (submit svc (readerEndpoint r) lease)
        staged r
        census ← waitFor (backedAtRestSTM svc >>= check >> inspectCensusSTM svc)
        [(censusRegions c, censusSettled c) | c ← censusRequests census] `shouldBe` [(regions, False)]
        cancel svc request >>= (`shouldBe` CancelWon)
        settledOf (readerHost r) >>= (`shouldBe` [Cancelled])
        readTVarIO (readerRan r) >>= (`shouldBe` 0)
        waitDrain (inspectCensusSTM svc >>= check . null . censusRequests)
        drained svc lease
        noLoad svc
        atomically (held svc) >>= (`shouldBe` atStart)
        atomically (usageSTM svc) >>= (`shouldBe` [])
        settleChecks svc
  where
    -- the default bank cannot reserve a snapshot of the default cap's regions: this one can. Beside it half the default allowance,
    -- which leaves the staging bank what the service's own reservations need
    funded = defaultConfig {configRetainedBytes = configRetainedBytes defaultConfig `div` 2 + regionSnapshotReservation (fromIntegral (limitHoldRegions (configLimits defaultConfig)))}
    -- every credit a read can hold: the model's command slots, staging bank and holds, the retained bank, and the regional charges
    held svc = do
      model ← inspectModelSTM svc
      (retained, _) ← inspectRetainedChargesSTM svc
      regional ← inspectRegionalSTM svc
      pure (slotInUse model CommandSlot, ledgerReserved (bankLedger model StagingBank), length (modelHolds model), retained, length regional)
