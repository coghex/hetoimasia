-- | What a staged read keeps on the heap while its answer waits for its host's grant, beside what that state is charged.
-- Suite-local and sequential: a heap reading is valid on one capability only.
--
-- The sample is taken once the host has been told the answer is ready ('endpointReady', in the transaction that stages it), while
-- its eligibility is withheld, and once the service is at rest ('backedAtRestSTM'): the read's delivery has ended and the reader
-- credit that covered it is returned, so what is left is what can wait for the grant indefinitely. What is walked is the service's record of the request together with the engine-created answer
-- it keeps alive, through the host's prepared value or directly, in ONE walk, so a closure the two share is counted once. The
-- host's endpoint, its callbacks and what they close over are the host's and are left out, and so are the constants every record
-- shares. A regional snapshot's backing is covered by its own reservation and is left out too: what is measured of it is the
-- record and the answer's wrapper.
--
-- The charge that covers a model-backed read while it waits is the model's command record, 128 bytes and 32 for each region the
-- read demands, together with the 160 bytes the service reserves in the retained bank for its own record of the request. A
-- regional snapshot demands nothing of the model: its record is covered by the service's 160 bytes alone. Both are read from the
-- model's and the retained bank's own ledgers, in the transaction that reads the record.
--
-- THESE EXAMPLES REPORT; THEY DO NOT ASSERT A FIT. Every read measured here keeps more while it waits than that charge, and how to
-- cover it is the owner's decision. Each example asserts what was sampled (the answer staged and not settled, nothing unevaluated, one
-- form of a preparing host's settlement, the regions the model counts, the size the answer reached) and prints its figure against its
-- charge; a remedy turns the printed comparison into an assertion.
module Test.TerrainRuntime.WaitingFootprint (spec) where

import Control.Concurrent.STM
import Control.Exception (evaluate, finally)
import Control.Monad (forM_)
import Data.IORef (newIORef)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Query (Run (..))
import Hetoimasia.Terrain.Residency (RequestInfo (..), commandRecordBytes, limitHoldRegions, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Source (CellSpec (..), PatchSpec (..), SourceSpec)
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedData)
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Preparation (preparedHost)
import Test.TerrainRuntime.Usage (usageSTM)

-- | One read at one size: what it asks, of which definition, how many regions it demands of the model (none for a regional
-- snapshot), and what its answer must reach for the example to have measured that size.
data Case = Case
  { caseName ∷ String
  , caseSource ∷ SourceSpec
  , caseSubmit ∷ Service → Endpoint → ArenaLease → IO (Either Refused Request)
  , caseDemanded ∷ Int
  , caseSnapshot ∷ Int
  -- ^ The regions a regional snapshot holds, none for another read.
  , caseAnswer ∷ [(String, Int)]
  -- ^ The constructors of the staged answer the walk must reach, and how many of each: the answer's own once, and a column's runs.
  , caseReached ∷ Answer → Expectation
  }

spec ∷ Spec
spec = describe "A staged read's record, waiting for its host's grant" $
  forM_ cases $ \c → forM_ [False, True] $ \preparing →
    it ("measures what it keeps on the heap against its charge: " <> caseName c <> ", " <> hostOf preparing) $
      measured preparing c
  where
    hostOf preparing = if preparing then "its host preparing the settlement" else "its host settling directly"

-- | The reads the service stages, each at its smallest request and at its largest admitted one. A cell, a surface and what is
-- known of a cell have one size.
cases ∷ [Case]
cases =
  [ Case "a cell" soilOverStone (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) 1 0 [("ACell", 1)] (\case ACell _ → pure (); other → unexpected other)
  , Case "a surface" soilOverStone (\svc ep lease → surfaceWith svc ep lease (column 3 3)) 1 0 [("ASurface", 1)] (\case ASurface _ → pure (); other → unexpected other)
  , Case "what is known of a cell" soilOverStone (\svc ep lease → knowledgeWith svc ep lease (tile 3 3 0)) 1 0 [("AKnowledge", 1)] (\case AKnowledge _ → pure (); other → unexpected other)
  , Case "a column of one level" soilOverStone (\svc ep lease → columnWith svc ep lease (column 3 3) (range 0 1)) 1 0 [("AColumn", 1), ("Run", 1)] (columnReached (0, 1) 1)
  , Case "a column of 8,192 levels over 257 regions answering 1,024 runs" alternating (\svc ep lease → columnWith svc ep lease (column 0 0) (range 16 8208)) 257 0 [("AColumn", 1), ("Run", 1024)] (columnReached (16, 8208) 1024)
  , snapshot [region 0 0 0]
  , snapshot (regions cap)
  ]
  where
    cap = limitHoldRegions (configLimits defaultConfig)
    regions n = [region (toInteger i) 0 0 | i ← [0 .. n - 1]] ∷ [RegionCoord]
    -- stone over the 8,192 levels from 16, a region's half above a region boundary, so the levels span 257 regions, with air in the
    -- lower half of every 16 levels: 1,024 runs, the run limit
    alternating = layered [(Just 16, Just 8208, "stone", 15)] [PatchSpec 0 0 (16 + 16 * k) (16 + 16 * k + 8) SpecAir | k ← [0 .. 511]]
    columnReached (lo, hi) runs = \case
      AColumn answer → do
        let found = columnAnswerRuns answer
        length found `shouldBe` runs
        -- the runs answered cover the levels asked, from the first to the last, each meeting the next exactly
        (map (zRangeLo . runRange) (take 1 found), map (zRangeHi . runRange) (drop (runs - 1) found)) `shouldBe` ([lo], [hi])
        [(zRangeHi (runRange a), zRangeLo (runRange b)) | (a, b) ← zip found (drop 1 found), zRangeHi (runRange a) /= zRangeLo (runRange b)] `shouldBe` []
      other → unexpected other
    -- a snapshot of these regions: granted, it holds every region named and no other
    snapshot named =
      Case
        ("a regional snapshot of " <> show (length named) <> (if length named == 1 then " region" else " regions"))
        soilOverStone
        (\svc ep lease → regionsWith svc ep lease named)
        0
        (length named)
        [("ARegions", 1), ("RegionBorrow", 1)]
        ( \case
            ARegions borrow → regionSnapshotRegions (regionBorrowSnapshot borrow) `shouldBe` sort named
            other → unexpected other
        )
    unexpected other = expectationFailure ("an answer of another kind: " <> show other)

-- | The service's record of a request, reserved in the retained bank: a one-region command record.
serviceRecordBytes ∷ Word64
serviceRecordBytes = commandRecordBytes 1

-- | What a walk of a waiting record leaves out: the endpoint, the constants every record shares, and a regional snapshot's
-- backing, which its own reservation covers.
skipped ∷ [String]
skipped = ["Endpoint", "Done", "False", "True", "[]", "Nothing", "RegionSnapshot"]

-- | Sample the waiting record with the answer it keeps alive, print its bytes against the bytes that state is charged, then grant
-- the read and take its answer.
measured ∷ Bool → Case → IO ()
measured preparing c = withServiceUsing funded alwaysAdmitting noProbe $ \svc → do
  client ← okOf (registerClient svc)
  lease ← okOf (openArena svc client "main" (caseSource c)) >>= await svc >>= expectSuccess
  host ← newHost False
  counter ← newIORef 0
  runs ← newTVarIO 0
  let endpoint = if preparing then preparedHost svc host counter runs else hostEndpoint svc Nothing host
  -- what the retained bank held before the request
  (base, _) ← atomically (inspectRetainedChargesSTM svc)
  request ← okOf (caseSubmit c svc endpoint lease)
  -- staged and its host told it is ready, the grant withheld, and the read's delivery over, so the reader credit that covered it is
  -- returned and what is left is the state that can wait for the grant indefinitely: the record and every ledger read in one
  -- transaction
  (found, census, model, (retained, _), regional, disagreed) ← waitFor $ do
    readTVar (hostReady host) >>= check . (>= 1)
    backedAtRestSTM svc >>= check
    (,,,,,) <$> inspectRequestSTM svc request <*> inspectCensusSTM svc <*> inspectModelSTM svc <*> inspectRetainedChargesSTM svc
      <*> inspectRegionalSTM svc <*> usageSTM svc
  settledOf host >>= (`shouldBe` [])
  record ← maybe (fail (caseName c <> ": no record while it waits")) (evaluate . snd) found
  walked ← retainedData skipped (["PreparedSettlement", "StagedAnswer"] <> map fst (caseAnswer c)) record
  retThunks walked `shouldBe` 0
  -- the walk reached the staged answer, at the size claimed, once: one form of the host's settlement is held for a preparing host
  -- and none for one that settles directly, and the answer it keeps alive is the staged one
  retConstructors walked `shouldBe` Map.fromList ([("PreparedSettlement", 1) | preparing] <> [("StagedAnswer", 1)] <> caseAnswer c)
  -- the service's record and the model's agree: the model holds the request's record, for the regions it demands, exactly when the
  -- read is model-backed, and every ledger charges at least what the service holds
  [(censusRegions r, censusSettled r, censusModelRecord r) | r ← censusRequests census] `shouldBe` [(caseDemanded c, False, caseDemanded c > 0)]
  disagreed `shouldBe` []
  let demanded = [length (requestRegions r) | r ← modelRequests model]
  demanded `shouldBe` [caseDemanded c | caseDemanded c > 0]
  -- a regional snapshot's backing is reserved apart, for the regions it names, and charged to the retained bank beside the record:
  -- the whole reservation, until the settlement replaces it with the footprint
  [(regionalChargeRegions r, regionalChargeReserved r, regionalChargeFootprint r) | r ← regional]
    `shouldBe` [(caseSnapshot c, regionSnapshotReservation (caseSnapshot c), Nothing) | caseSnapshot c > 0]
  let backing = sum (map regionalChargeReserved regional)
      modelCharge = sum [commandRecordBytes (fromIntegral n) | n ← demanded]
      serviceCharge = retained - base - backing
      charged = modelCharge + serviceCharge
  -- the retained bank holds the service's record of the request, one command record, beside the backing
  serviceCharge `shouldBe` serviceRecordBytes
  printLine
    ( caseName c <> ", " <> (if preparing then "preparing" else "direct") <> ": waiting record and answer " <> show (retBytes walked)
        <> " B against " <> show charged <> " B charged (model " <> show modelCharge <> " B for " <> show (sum demanded)
        <> " regions, service record " <> show serviceCharge <> " B)"
    )
  -- granted, the read settles with the answer that waited, at the size measured, and is taken
  grant host
  _ ← waitFor (readTVar (hostSettled host) >>= check . not . null)
  settledOf host >>= \case
    [Succeeded answer] → do
      caseReached c answer
      let takes = atomically (takeSTM svc request) >>= (`shouldBe` Taken)
      case answer of
        ARegions borrow → takes `finally` releaseRegionBorrow svc borrow
        _ → takes
    other → expectationFailure (caseName c <> " settled as " <> show other)
  settleChecks svc
  where
    -- the default bank cannot reserve a snapshot of the default cap's regions: this one can
    funded = defaultConfig {configRetainedBytes = configRetainedBytes defaultConfig + regionSnapshotReservation (fromIntegral (limitHoldRegions (configLimits defaultConfig)))}
