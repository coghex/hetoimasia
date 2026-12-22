-- | What a staged read keeps on the heap while its answer waits for its host's grant, beside what that state is charged.
-- Suite-local and sequential: a heap reading is valid on one capability only.
--
-- The sample is taken once the host has been told the answer is ready ('endpointReady', in the transaction that stages it), while
-- its eligibility is withheld, and once the service is at rest ('backedAtRestSTM'): the read's delivery has ended and the reader
-- credit that covered it is returned, so what is left is what can wait for the grant indefinitely.
--
-- WHAT IS COUNTED IS ENGINE-OWNED DATA: the service's record of the request and what that record alone keeps alive, in ONE walk, so a
-- closure two fields share is counted once: the request record, its staged phase, its command and its one form of delivery. For a host
-- that settles directly the delivery is the answer; for one that prepares it is the prepared settlement's wrapper and, since this
-- fixture's prepared value is the engine's answer itself, that answer too, so the bound for a preparing host covers the most an
-- engine-owned record can keep. Left out: the host's endpoint, its callbacks and what they close over; the constants every record
-- shares; a regional snapshot's backing, which its own reservation covers; and the arena's palette, whose material names an answer
-- refers to. What the record shares with the model's own charged records (its hold of a snapshot's regions, its interests) the
-- record no longer keeps while it waits.
--
-- Each example asserts the record's size against the staged-read design's bound for it, and apart from its size what it keeps: one
-- form of delivery, the one its host selected; no demand, and no region demand or coverage map reachable from it; for a regional
-- snapshot, a command that names no region; and the engine's answer reached once. The service reserves 384 bytes in the retained bank
-- for its own record of the read, and for a column 96 more for each level its range asks for, at most the returned-run limit. Every
-- example asserts that the record keeps no more than that charge, the model's own charge not counted: the model's command record, 128
-- bytes and 32 for each region the read demands, pays for the model's record of the request.
module Test.TerrainRuntime.WaitingFootprint (spec) where

import Control.Concurrent.STM
import Control.Exception (evaluate, finally)
import Control.Monad (forM_)
import Data.IORef (newIORef)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), cellOccupant, mkMaterialId, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Query (Run (..), occupiedOccupant)
import Hetoimasia.Terrain.Residency (RequestInfo (..), commandRecordBytes, limitHoldRegions, modelRequests)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (fourCorners, fundedPort, marker, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedDataBeside)
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Preparation (preparedHost)
import Test.TerrainRuntime.Usage (usageSTM)

-- | One read at one size: what it asks, of which definition, how many regions it demands of the model (none for a regional
-- snapshot), and what its answer must reach for the example to have measured that size.
data Case = Case
  { caseName ∷ String
  , caseGround ∷ GeneratorSpec Ground
  , caseSubmit ∷ Service → Endpoint → ArenaLease → IO (Either Refused Request)
  , caseDemanded ∷ Int
  , caseSnapshot ∷ Int
  -- ^ The regions a regional snapshot holds, none for another read.
  , caseAnswer ∷ [(String, Int)]
  -- ^ The constructors of the staged answer the walk must reach, and how many of each: the answer's own once, a cell's solid value
  -- (which the arena's source may hold too), and a column's runs.
  , caseReached ∷ Answer → Expectation
  , caseBound ∷ Word64
  -- ^ The most the record keeps for a host that settles directly, by the staged-read design; a preparing host's is 24 bytes more
  -- (its prepared settlement's wrapper), and a surface's 32 (and the level of its top).
  , caseRunsCharged ∷ Word64
  -- ^ The runs the service's record is charged for: for a column the levels its range asks for, at most the returned-run limit;
  -- none for another read.
  , caseWritten ∷ [((Integer, Integer, Integer), Int)]
  -- ^ The cells of four materials written before the read, by number ('fourCorners'), over solid soil or the air above it: with any, the
  -- service funds exact corner contents and the arena may hold them.
  }

-- | A case of an ordinary arena, over which nothing is written.
ordinary ∷ String → GeneratorSpec Ground → (Service → Endpoint → ArenaLease → IO (Either Refused Request)) → Int → Int → [(String, Int)] → (Answer → Expectation) → Word64 → Word64 → Case
ordinary name source submit demanded regions answer reached bound runs = Case name source submit demanded regions answer reached bound runs []

spec ∷ Spec
spec = describe "A staged read's record, waiting for its host's grant" $
  forM_ cases $ \c → forM_ [False, True] $ \preparing →
    it ("keeps no more than its bound, one delivery and no demand, beside its charge: " <> caseName c <> ", " <> hostOf preparing) $
      measured preparing c
  where
    hostOf preparing = if preparing then "its host preparing the settlement" else "its host settling directly"

-- | The reads the service stages: a column at its smallest request and at its largest admitted one, a regional snapshot of one region
-- and of 'manyRegions', a sample and not the most one can name. A cell, a surface and what is known of a cell have one size.
cases ∷ [Case]
cases =
  [ ordinary "a cell" groundSpec (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) 1 0 [("ACell", 1), ("CornerSolid", 1)] (\case ACell _ → pure (); other → unexpected other) 256 0
  , ordinary "a surface" groundSpec (\svc ep lease → surfaceWith svc ep lease (column 3 3)) 1 0 [("ASurface", 1)] (\case ASurface _ → pure (); other → unexpected other) 312 0
  , ordinary "what is known of a cell" groundSpec (\svc ep lease → knowledgeWith svc ep lease (tile 3 3 1)) 1 0 [("AKnowledge", 1)] (\case AKnowledge _ → pure (); other → unexpected other) 296 0
  , ordinary "a column of one level" groundSpec (\svc ep lease → columnWith svc ep lease (column 3 3) (range 0 1)) 1 0 [("AColumn", 1), ("Run", 1)] (columnReached (0, 1) 1) (columnBound 1) 1
  , ordinary "a column of 8,192 levels over 257 regions answering 1,024 runs" alternating (\svc ep lease → columnWith svc ep lease (column 0 0) (range 16 8208)) 257 0 [("AColumn", 1), ("Run", 1024)] (columnReached (16, 8208) 1024) (columnBound 1024) 1024
  , snapshot [region 0 0 0]
  , -- wholly below the lowest level the ground states, and their face neighbours too: no copy of them asks for a chunk
    snapshot (regions manyRegions)
  , -- the same reads where each cell holds four materials at four fills, nothing of one shared with another
    (ordinary "a cell of four materials" groundSpec (\svc ep lease → cellWith svc ep lease (tile 3 3 0)) 1 0 [("ACell", 1), ("CornerExact", 1)] (\case ACell a → cellValue a `shouldBe` fourCorners 1; other → unexpected other) 280 0) {caseWritten = [((3, 3, 0), 1)]}
  , (ordinary "a surface of four materials" groundSpec (\svc ep lease → surfaceWith svc ep lease (column 3 3)) 1 0 [("ASurface", 1)] (\case ASurface a → fmap occupiedOccupant (surfaceTop a) `shouldBe` fmap fst (cellOccupant (fourCorners 2)); other → unexpected other) 336 0) {caseWritten = [((3, 3, 40), 2)]}
  , (ordinary "a column of 16 runs of four materials each" groundSpec (\svc ep lease → columnWith svc ep lease (column 3 3) (range 0 16)) 1 0 [("AColumn", 1), ("Run", 16), ("CornerExact", 16)] (columnReached (0, 16) 16) (256 + 120 * 16) 16) {caseWritten = [((3, 3, z), 1 + fromInteger z `mod` 2) | z ← [0 .. 15]]}
  ]
  where
    regions n = [region (toInteger i) 0 (-3) | i ← [0 .. n - 1]] ∷ [RegionCoord]
    -- stone over the 8,192 levels from 16, a region's half above a region boundary, so the levels span 257 regions, with air in the
    -- lower half of every 16 levels: 1,024 runs, the run limit
    alternating =
      groundSpec
        { genLowest = 16
        , genHighest = 8208
        , genSkyLevel = const 8208
        , genChunk = \(RegionCoord rx ry rz) lx ly →
            let halves n = concat (replicate n (if (rx, ry, lx, ly) == (0, 0, 0, 0) then [AirStretch 8, SolidStretch 8 Stone FullBlock] else [SolidStretch 16 Stone FullBlock]))
             in case rz of
                  0 → SolidStretch 16 Stone FullBlock : halves 1
                  256 → halves 1
                  _ | rz < 0 → [SolidStretch 32 Stone FullBlock]
                    | rz < 256 → halves 2
                    | otherwise → []
        }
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
      ordinary
        ("a regional snapshot of " <> show (length named) <> (if length named == 1 then " region" else " regions"))
        groundSpec
        (\svc ep lease → regionsWith svc ep lease named)
        0
        (length named)
        [("ARegions", 1), ("RegionBorrow", 1)]
        ( \case
            ARegions borrow → regionSnapshotRegions (regionBorrowSnapshot borrow) `shouldBe` sort named
            other → unexpected other
        )
        232
        0
    -- a column's record and answer apart from its runs, and 96 bytes for each run answered (the kernel's 'returnedRunBytes')
    columnBound runs = 256 + 96 * runs
    unexpected other = expectationFailure ("an answer of another kind: " <> show other)

-- | The distinct regions the larger regional snapshot names.
manyRegions ∷ Int
manyRegions = 16

-- | The service's record of a read, reserved in the retained bank until its answer is settled: 128 bytes and two 128-byte units,
-- and for each run a column's is charged for ('caseRunsCharged') 96, or 120 in an arena whose cells may hold exact corner contents.
serviceRecordBytes ∷ Case → Word64
serviceRecordBytes c = 128 + 2 * 128 + (if null (caseWritten c) then 96 else 120) * caseRunsCharged c

-- | What a walk of a waiting record leaves out: the endpoint, the constants every record shares (a nullary constructor is one static
-- closure, an air cell's and what is known of a cell's included), and a regional snapshot's backing, which its own reservation covers.
skipped ∷ [String]
skipped =
  ["Endpoint", "Done", "False", "True", "[]", "Nothing", "GeneratedSnapshot", "Air"]
    <> ["NoSolid", "SolidKnown", "SolidUnknown", "NoVoidHere", "VoidKnown", "VoidUnknown", "RefuseExactCorners", "AcceptExactCorners"]

-- | A string's characters: a material's name is the palette's, and the walk of a record that reaches none counts no name bytes.
nameBytes ∷ [String]
nameBytes = ["C#"]

-- | What the record no longer keeps while it waits, which its walk must not reach: a region's demand and a coverage map (a map's node).
dropped ∷ [String]
dropped = ["RegionDemand", "Bin"]

-- | The bound of a case's record for its host ('caseBound'): a preparing host adds its prepared settlement's wrapper (3 words), and a
-- preparing host's surface the level of its top beside it (one word).
boundFor ∷ Bool → Case → Word64
boundFor preparing c
  | not preparing = caseBound c
  | any ((== "ASurface") . fst) (caseAnswer c) = caseBound c + 32
  | otherwise = caseBound c + 24

-- | Sample the waiting record with the answer it keeps alive, print its bytes against the bytes that state is charged, then grant
-- the read and take its answer.
measured ∷ Bool → Case → IO ()
measured preparing c = withServicePort quiet config alwaysAdmitting noProbe (if null (caseWritten c) then id else fundedPort) $ \svc → do
  client ← okOf (registerClient svc)
  lease ← okOf (if null (caseWritten c) then openGeneratedArena svc client "main" (caseGround c) else openGeneratedArena svc client "main" (withMore (caseGround c))) >>= await svc >>= expectSuccess
  placeCells svc lease 1 [(at, if z < 40 then soil else Air, marker n) | (at@(_, _, z), n) ← caseWritten c]
  -- the pages those edits left to reclaim and what they gave to discover are done with: the read is the service's only work
  waitDrain (backedQuiescentSTM svc >>= check)
  host ← newHost False
  counter ← newIORef 0
  runs ← newTVarIO 0
  let endpoint = if preparing then preparedHost svc host counter runs else hostEndpoint svc Nothing host
  -- what the retained bank held before the request
  (base, _) ← atomically (inspectRetainedChargesSTM svc)
  request ← okOf (caseSubmit c svc endpoint lease)
  -- staged and its host told it is ready, the grant withheld, and the read's delivery over, so the reader credit that covered it is
  -- returned and what is left is the state that can wait for the grant indefinitely: the record and every ledger read in one
  -- transaction. A copy's build goes through every cell of the regions it names, so its wait has no bound
  (found, kept', arena, census, model, (retained, _), regional, disagreed) ← (if caseSnapshot c > 0 then waitDrain else waitFor) $ do
    readTVar (hostReady host) >>= check . (>= 1)
    backedAtRestSTM svc >>= check
    (,,,,,,,) <$> inspectRequestSTM svc request <*> inspectStagedReadSTM svc request <*> inspectArenaSTM svc lease <*> inspectCensusSTM svc
      <*> inspectModelSTM svc <*> inspectRetainedChargesSTM svc <*> inspectRegionalSTM svc <*> usageSTM svc
  settledOf host >>= (`shouldBe` [])
  record ← maybe (fail (caseName c <> ": no record while it waits")) (evaluate . snd) found
  -- the palette itself, evaluated, so that what the walk leaves out is what the palette holds and nothing the arena holds beside it
  palette ← maybe (fail (caseName c <> ": no arena while it waits")) (evaluate . viewPalette) arena
  (walked, references) ← retainedDataBeside skipped (["PreparedSettlement"] <> dropped <> nameBytes <> map fst (caseAnswer c)) palette record
  let demanded = [length (requestRegions r) | r ← modelRequests model]
      backing = sum (map regionalChargeReserved regional)
      modelCharge = sum [commandRecordBytes (fromIntegral n) | n ← demanded]
      serviceCharge = retained - base - backing
      charged = modelCharge + serviceCharge
  -- the measurement, before anything below can fail
  printLine
    ( caseName c <> ", " <> (if preparing then "preparing" else "direct") <> ": waiting record and answer " <> show (retBytes walked)
        <> " B (bound " <> show (boundFor preparing c) <> " B) against " <> show charged <> " B charged (model " <> show modelCharge
        <> " B for " <> show (sum demanded) <> " regions, service record " <> show serviceCharge <> " B)"
    )
  retThunks walked `shouldBe` 0
  -- one delivery, by the record's own references: the answer is referred to once (by the phase, or by the prepared settlement that
  -- holds it), and a prepared settlement once for a preparing host and never otherwise
  let delivery = Set.fromList ("PreparedSettlement" : take 1 (map fst (caseAnswer c)))
  Map.restrictKeys references delivery `shouldBe` Map.fromList ([("PreparedSettlement", 1) | preparing] <> take 1 (map (\(k, _) → (k, 1)) (caseAnswer c)))
  -- the walk reached the staged answer, at the size claimed, once, through the one form of delivery its host selected; it reached no
  -- region demand and no coverage map
  retConstructors walked `shouldBe` Map.fromList ([("PreparedSettlement", 1) | preparing] <> caseAnswer c)
  -- apart from its size, what the record keeps: the delivery its host selected and no other, no demand, and no region named
  kept ← maybe (fail (caseName c <> ": no staged read while it waits")) pure kept'
  (stagedKeptAnswer kept, stagedKeptPrepared kept) `shouldBe` (not preparing, preparing)
  stagedKeptDemands kept `shouldBe` 0
  stagedKeptRegionsNamed kept `shouldBe` 0
  -- and its size: at most the design's bound for it
  fromIntegral (retBytes walked) `shouldSatisfy` (<= boundFor preparing c)
  -- the service's record and the model's agree: the model holds the request's record, for the regions it demands, exactly when the
  -- read is model-backed, and every ledger charges at least what the service holds
  [(censusRegions r, censusSettled r, censusModelRecord r) | r ← censusRequests census] `shouldBe` [(caseDemanded c, False, caseDemanded c > 0)]
  disagreed `shouldBe` []
  demanded `shouldBe` [caseDemanded c | caseDemanded c > 0]
  -- a regional snapshot's backing is reserved apart, for the regions it names, and charged to the retained bank beside the record:
  -- the whole reservation, until the settlement replaces it with the footprint
  [(regionalChargeRegions r, regionalChargeReserved r, regionalChargeFootprint r) | r ← regional]
    `shouldBe` [(caseSnapshot c, generatedRegionSnapshotReservation (caseSnapshot c), Nothing) | caseSnapshot c > 0]
  -- the retained bank holds the service's record of the request, a read's record, beside the backing
  serviceCharge `shouldBe` serviceRecordBytes c
  -- the record fits its service charge, the model's charge not counted
  fromIntegral (retBytes walked) `shouldSatisfy` (<= serviceCharge)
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
    soil = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 15))
    cap = fromIntegral (limitHoldRegions (configLimits defaultConfig))
    config
      | not (null (caseWritten c)) = defaultConfig
      | otherwise = if caseSnapshot c == manyRegions then fundedWith generatedRegionSnapshotReservation else fundedWith regionSnapshotReservation
    -- the larger snapshot's bank could reserve a copy of the default cap's regions, more than the case names. Beside that half the
    -- default allowance, which leaves the staging bank what the service's own reservations need
    fundedWith reservation = defaultConfig {configRetainedBytes = configRetainedBytes defaultConfig `div` 2 + reservation cap}
