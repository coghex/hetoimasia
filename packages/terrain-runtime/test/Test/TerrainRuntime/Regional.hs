-- | Regional terrain-and-knowledge snapshots (#690) through the real service, store and storage
-- backend, over grounds stated by a function.
--
-- A snapshot's every cell is compared with the service's existing reads ('cellAt' and 'knowledgeAt' at
-- the snapshot's revisions) and with this suite's own independent expectations, which share no code
-- with the library: what the fixture states for terrain ('terrainOf'), and for knowledge a flood of the empty cells from
-- the sky ('expectedKnowledge', below). The accounting is read from the service's own figures and
-- checked by its invariants after every example. Every wait is a causal gate or a bounded wait for
-- state; nothing sleeps; every thread is owned; every example builds its own service.
module Test.TerrainRuntime.Regional
  ( family
  , deliveredSpec
  , buildingSpec
  , retentionFamily
  , betweenRegionsSpec
  , fullExactSpec
  , deliveredFootprintSpec
  , replacedWindowSpec
  , settlingSpec
  , fullSpec
  , directStore

    -- * Shared with the copies of a function arena
  , Borrows
  , borrowService
  , guarded
  , keep
  , borrowOf
  , settlementOf
  , borrowIn
  , cellsOf
  , accountsOf
  ) where

import Control.Concurrent.MVar
import Control.Concurrent.STM
import Control.DeepSeq (NFData)
import Control.Exception (ErrorCall (..), evaluate, finally, throwIO, try)
import Control.Monad (foldM, forM, forM_, when)
import Data.IORef
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column (..), mkMaterialId)
import Hetoimasia.Terrain.Changes (ChangeLimits (..), ChangeRun (..), Replacement (..), changesFromRuns)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisValue)
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), maxPackedChunkBytes)
import Hetoimasia.Terrain.Palette (emptyPalette, internMaterial)
import Hetoimasia.Terrain.Residency (BusyReason (..), LimitsSpec (..), Revision (..), Slot (..), modelHolds, modelJobs, modelRegions, regionCoord, regionLastUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.State (minAllowanceBytes)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy (..))
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (generatedReservation, regionEntryBytes, shortBytes, unpackTerrain, worstExactRegionBytes, worstGeneratedRegionBytes)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), Build, buildCopies, buildDraining, buildRegionsDone, buildVersion, endBuild, startBuild, startBuildWith, stepBuild)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Planned (..), TxClass (..))
import qualified Data.ByteString.Short as SBS
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedEach, walkOf)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import qualified Hetoimasia.Terrain.Runtime.Storage.Internal.Service as Storage
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Store)
import Test.Hspec hiding (after, before, pending)
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThread)
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.ExactRegional (commitRecords)
import Test.TerrainRuntime.Fixtures hiding (Ground (..))
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Usage (usageSTM)
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.GroundBuild (finishOver, startOver, stepOver)
import Test.TerrainRuntime.Store.Harness (H (..), deltaFor, fillPlan, newH, runKey, runPlanned, runRec, smallSpec)
import Test.TerrainRuntime.Store.Scenes (Rock (..))
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Regional snapshots"

-- | What a delivered copy answers, refuses and holds, read once it is delivered: a representative oracle over the one region that
-- holds every fixture's shape side by side, the extent, a consumer's own answers, and the compression.
deliveredSpec ∷ Spec
deliveredSpec = do
  oracleSpec
  reducedExtentSpec
  convertibilitySpec
  compressionSpec

-- | Copies while they build: one pinned version beside commits, quanta, pages that have not arrived, and pressure.
buildingSpec ∷ Spec
buildingSpec = do
  coherenceSpec
  fairnessSpec
  pendingSpec
  pressureSpec
  buildPressureSpec

-- | Results nobody took, slots, takes, deliveries and failures against cancellation and closure, and who owns a result.
settlingSpec ∷ Spec
settlingSpec = do
  settlementChargeSpec
  slotSpec
  takeSpec
  deliverySpec
  failureSpec
  ownershipSpec
  admissionSpec

-- ---------------------------------------------------------------------------
-- Fixtures: each a ground stated by a function, the cells removed from it and the regions held

type Cell3 = (Integer, Integer, Integer)

-- | The cells a ground states apart from stone below a sky at level 8: a shape of a material, or air.
type Stated = [(Cell3, Maybe (Rock, GeneratedShape))]

data Fixture = Fixture
  { fxName ∷ String
  , fxStated ∷ Stated
  , fxRemoved ∷ [Cell3]
  , fxHeld ∷ [RegionCoord]
  }

-- | Stone up to a sky at level 8, air above, but for the cells stated. Where none is, level 8 is both the lowest and the highest stated level,
-- and the ground has no chunk.
ground ∷ Stated → GeneratorSpec Rock
ground = \case
  [] → (Scenes.stoneBut 8 []) {genLowest = 8}
  stated → Scenes.stoneBut 8 stated

caveRow ∷ Integer → Integer → Integer → Integer → Stated
caveRow y z x0 x1 = [((x, y, z), Nothing) | x ← [x0 .. x1]]

cavity, roof, ramp, shaft, buried, twoOpenings ∷ Fixture
cavity = Fixture "a cavity opened to the sky" (caveRow 0 5 2 6) [(2, 0, 7), (2, 0, 6)] [region 0 0 0]
-- A cell removed under the cave's roof joins the cave; a shaft elsewhere opens the cave to the sky, so the
-- gap is known and the roof over it is seen from below.
roof = Fixture "a roof over a removed gap" (caveRow 0 5 2 8) [(4, 0, 6), (8, 1, 7), (8, 1, 6), (8, 1, 5)] [region 0 0 0]
-- A known corridor beside a ramp (mask 12) whose empty side is unknown, and a sealed cavity across the Y seam.
ramp =
  Fixture
    "a ramp beside an undiscovered void"
    (caveRow 1 5 1 7 <> [((4, 0, 5), Just (Slab, RampS)), ((4, 0, 6), Just (Stone, FullBlock)), ((2, -3, 5), Nothing), ((2, -2, 5), Nothing)])
    [(1, 1, 7), (1, 1, 6), (1, 1, 5)]
    [region 0 0 0, region 0 (-1) 0]
shaft = Fixture "a deep shaft across a region seam" [] [(2, 1, z) | z ← [7, 6 .. -20]] [region 0 0 0, region 0 0 (-1)]
buried = Fixture "buried removals" [] [(3, 1, -2), (3, 1, -3), (4, 1, -3), (5, 2, 1)] [region 0 0 0, region 0 0 (-1)]
twoOpenings =
  Fixture
    "a two-opening reveal"
    (caveRow 0 5 2 8 <> [((5, y, 5), Nothing) | y ← [1 .. 3]])
    (openingA <> openingB)
    [region 0 0 0]

openingA, openingB ∷ [Cell3]
openingA = [(1, 0, z) | z ← [5 .. 7]]
openingB = [(9, 0, z) | z ← [5 .. 7]]

-- | A shaft from the sky just beside the region's west edge: the region's knowledge at its seam depends on
-- a column of the region beside it, read as a dependency and not held.
seam ∷ Fixture
seam = Fixture "a shaft beside the region's seam, which its knowledge depends on" [] [(-1, 1, z) | z ← [7, 6 .. 2]] [region 0 0 0]

fixtures ∷ [Fixture]
fixtures = [cavity, roof, ramp, shaft, buried, twoOpenings, seam]

-- | Every fixture's shape side by side in one region: the cavity, the roof over a removed gap, the ramp
-- beside an undiscovered void (its corridor opened, a sealed cavity apart), the deep shaft (it crosses the
-- region's floor into the region below, which is not held), the buried removals and the two-opening reveal,
-- each on rows of its own with stone between, so no two interact; and the seam's shaft just beside the
-- region's west edge. The region's knowledge depends on the regions beside it and below it, read as
-- dependencies and not held.
sideBySide ∷ Fixture
sideBySide =
  Fixture
    "every fixture's shape side by side"
    ( caveRow 0 5 2 6
        <> caveRow 3 5 2 8
        <> caveRow 7 5 1 7
        <> [((4, 6, 5), Just (Slab, RampS)), ((12, 9, 5), Nothing), ((12, 10, 5), Nothing)]
        <> caveRow 12 5 2 8
        <> [((5, y, 5), Nothing) | y ← [13 .. 15]]
    )
    sideBySideRemovals
    [region 0 0 0]

sideBySideRemovals ∷ [Cell3]
sideBySideRemovals =
  [(2, 0, 7), (2, 0, 6)]
    <> [(4, 3, 6), (8, 4, 7), (8, 4, 6), (8, 4, 5)]
    <> [(1, 7, 7), (1, 7, 6), (1, 7, 5)]
    <> [(1, 12, z) | z ← [5 .. 7]]
    <> [(9, 12, z) | z ← [5 .. 7]]
    <> [(10, 10, 3), (10, 10, 2), (11, 10, 2), (12, 11, 1)]
    <> [(14, 14, z) | z ← [7, 6 .. -20]]
    <> [(-1, 1, z) | z ← [7, 6 .. 2]]

-- | Open a function arena over a ground, remove cells and let the arena's work run out.
openWith ∷ (Bounded m, Enum m, NFData m) ⇒ Service → GeneratorSpec m → [Cell3] → IO (Client, ArenaLease)
openWith svc over removed = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client "regional" over) >>= await svc >>= expectSuccess
  forM_ removed $ \(x, y, z) → removeCell' svc lease (tile x y z)
  settled svc lease
  pure (client, lease)

prepared ∷ Service → Fixture → IO ArenaLease
prepared svc fx = snd <$> openWith svc (ground (fxStated fx)) (fxRemoved fx)

-- | Wait until the arena's reveal chain and reclamation have drained, with no chunk asked for or being made, and the owner is quiescent.
settled ∷ Service → ArenaLease → IO ()
settled svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= \st →
    check (statusDiscovery st == DiscoveryIdle && statusPendingReclaimBytes st == 0)
  inspectModelSTM svc >>= check . null . modelJobs
  backedQuiescentSTM svc >>= check

-- | The borrows an example has taken: each is released when the example exits, however it exits (a
-- release is idempotent), so a failed expectation fails its example instead of leaving a borrow that
-- keeps its service's drain waiting. Each example has its own.
data Borrows = Borrows !Service !(IORef [RegionBorrow])

borrowService ∷ Borrows → Service
borrowService (Borrows svc _) = svc

guarded ∷ Service → (Borrows → IO a) → IO a
guarded svc body = do
  ref ← newIORef []
  body (Borrows svc ref) `finally` (readIORef ref >>= mapM_ (releaseRegionBorrow svc))

-- | Record a borrow the example has taken.
keep ∷ Borrows → RegionBorrow → IO RegionBorrow
keep (Borrows _ ref) borrow = borrow <$ atomicModifyIORef' ref (\bs → (borrow : bs, ()))

-- | Request a snapshot, wait for it and take its borrow.
borrowOf ∷ Borrows → ArenaLease → [RegionCoord] → IO RegionBorrow
borrowOf taken@(Borrows svc _) lease regions = okOf (requestRegionSnapshot svc lease regions) >>= await svc >>= expectSuccess >>= keep taken

-- | Bring in the chunks a copy of these regions reads: they are copied once and the copy let go, and what loading them teaches the arena is
-- published before this returns. A copy taken next, and reads of its cells, are of one settled version.
bringIn ∷ Service → ArenaLease → [RegionCoord] → IO ()
bringIn svc lease regions = do
  withRegionSnapshot svc lease regions (either (fail . show) (const (pure ()))) >>= either (fail . show) pure
  settled svc lease

-- | A host's one settlement, once it has one.
settlementOf ∷ Host → IO Settlement
settlementOf host = waitFor $ readTVar (hostSettled host) >>= \case
  [] → retry
  s : _ → pure s

borrowIn ∷ Settlement → IO RegionBorrow
borrowIn = \case
  Succeeded (ARegions borrow) → pure borrow
  other → expectationFailure ("expected a regional snapshot, got " <> show other) >> fail "unreachable"

isStep ∷ Point → Bool
isStep = \case PointRegionStep {} → True; _ → False

isRead, isWrite ∷ NativeOp → Bool
isRead = \case OpReadAt {} → True; _ → False
isWrite = \case OpWriteAt {} → True; _ → False

-- | Every cell of a region.
cellsOf ∷ RegionCoord → [Cell3]
cellsOf (RegionCoord rx ry rz) =
  [ (x, y, z)
  | x ← [16 * toInteger rx .. 16 * toInteger rx + 15]
  , y ← [16 * toInteger ry .. 16 * toInteger ry + 15]
  , z ← [32 * toInteger rz .. 32 * toInteger rz + 31]
  ]

-- | Every answer a snapshot gives for its regions' cells.
answersOf ∷ RegionSnapshot → [(Cell3, RegionPart (Maybe (String, Int)), RegionPart D.CellKnowledge)]
answersOf snapshot =
  [ (c, fmap cellMaterial (regionCell snapshot (tile x y z)), regionCellKnowledge snapshot (tile x y z))
  | r ← regionSnapshotRegions snapshot
  , c@(x, y, z) ← cellsOf r
  ]

-- | What the retained bank holds, the regional charges, the model's holds and every service-wide limit.
accountsOf ∷ Service → IO (Word64, [RegionalCharge], [(String, Word64, Word64)], Int)
accountsOf svc = do
  (use, _) ← atomically (inspectRetainedChargesSTM svc)
  regional ← atomically (inspectRegionalSTM svc)
  limits ← inspectLimits svc
  model ← inspectModel svc
  pure (use, regional, [(limitRowName r, limitRowCounted r, limitRowHeld r) | r ← limits], length (modelHolds model))

-- | The arena's revisions and generation, and the residency the model records (region and recency).
residencyOf ∷ Service → ArenaLease → IO ((Revision, Revision, Revision, Word), [(RegionCoord, Word64)])
residencyOf svc lease = do
  view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
  model ← inspectModel svc
  pure ((viewRevision view, viewKnowledgeRevision view, viewStoreRevision view, viewGeneration view), sort [(regionCoord r, regionLastUse r) | r ← modelRegions model])

-- | The structural work of a region's build: columns and runs read, classes, pieces, evaluations and
-- per-level evaluations.
workOf ∷ RegionWork → (Int, Int, Int, Int, Int, Int)
workOf w = (workColumnsRead w, workRunsRead w, workClasses w, workPieces w, workEvaluations w, workPerLevelEvaluations w)

-- ---------------------------------------------------------------------------
-- The independent expectation

-- | What each cell holds, its material and corner mask, or 'Nothing' for air.
type Terrain = Cell3 → Maybe (String, Int)

-- | The terrain of a ground with cells removed, worked out from what the fixture states alone: nothing here is read from the function or
-- the shape catalog.
terrainOf ∷ Stated → [Cell3] → Terrain
terrainOf stated removed = \c@(_, _, z) →
  if Set.member c gone || z >= 8 then Nothing else maybe (Just ("stone", 15)) (fmap said) (Map.lookup c cells)
  where
    cells = Map.fromList stated
    gone = Set.fromList removed
    said (rock, shape) = (case rock of Stone → "stone"; Slab → "slab", case shape of FullBlock → 15; RampS → 12; other → error ("no fixture states a " <> show other))

data Content = CAir | CBlock | CShape
  deriving stock (Eq, Show)

-- | Air is an absent cell, a full block has every corner, and only a partial mask is a shape.
contentOf ∷ Terrain → Cell3 → Content
contentOf terrain c = case terrain c of
  Nothing → CAir
  Just (_, 15) → CBlock
  Just _ → CShape

-- | The cells the flood covers: each region held and one cell around it.
windowOf ∷ [RegionCoord] → Cell3 → Bool
windowOf regions (x, y, z) = any inBox regions
  where
    inBox (RegionCoord rx ry rz) =
      let x0 = 16 * toInteger rx; y0 = 16 * toInteger ry; z0 = 32 * toInteger rz
       in x >= x0 - 1 && x <= x0 + 16 && y >= y0 - 1 && y <= y0 + 16 && z >= z0 - 1 && z <= z0 + 32

-- | The empty cells known: every empty cell joined face to face to the open sky (the air at level 8,
-- above the ground). Shaped cells are left out of the flood: no fixture joins anything through one.
knownAir ∷ Terrain → [RegionCoord] → Set Cell3
knownAir terrain regions = go Set.empty seeds
  where
    inWindow = windowOf regions
    seeds =
      [ c
      | RegionCoord rx ry _ ← regions
      , x ← [16 * toInteger rx - 1 .. 16 * toInteger rx + 16]
      , y ← [16 * toInteger ry - 1 .. 16 * toInteger ry + 16]
      , let c = (x, y, 8)
      , inWindow c
      , contentOf terrain c == CAir
      ]
    go seen [] = seen
    go seen (c : rest)
      | Set.member c seen = go seen rest
      | otherwise = go (Set.insert c seen) ([n | n ← faces c, inWindow n, not (Set.member n seen), contentOf terrain n == CAir] <> rest)

faces ∷ Cell3 → [Cell3]
faces (x, y, z) = [(x + 1, y, z), (x - 1, y, z), (x, y + 1, z), (x, y - 1, z), (x, y, z + 1), (x, y, z - 1)]

-- | What a cell's knowledge should be: an empty cell's void is known when it is joined to the sky; a
-- full block's solid is known when one of its faces meets a known empty cell. 'Nothing' for a cell that
-- is shaped or beside a shaped cell, which this expectation does not model.
expectedKnowledge ∷ Terrain → Set Cell3 → Cell3 → Maybe D.CellKnowledge
expectedKnowledge terrain known c
  | any ((== CShape) . contentOf terrain) (c : faces c) = Nothing
  | otherwise = Just $ case contentOf terrain c of
      CAir → D.CellKnowledge D.NoSolid (if Set.member c known then D.VoidKnown else D.VoidUnknown)
      _ → D.CellKnowledge (if any (`Set.member` known) (faces c) then D.SolidKnown else D.SolidUnknown) D.NoVoidHere

-- | Where a snapshot's cells differ from the independent expectation for a terrain: the material and mask at every cell held, and the
-- knowledge at every one the expectation models.
expectationMismatches ∷ Terrain → RegionSnapshot → [String]
expectationMismatches terrain snapshot =
  take 10 $
    [ show c <> ": terrain " <> show got <> ", expected " <> show want
    | r ← regions
    , c@(x, y, z) ← cellsOf r
    , let got = fmap cellMaterial (regionCell snapshot (tile x y z))
          want = PartReady (terrain c)
    , got /= want
    ]
      <> [ show c <> ": knowledge " <> show got <> ", expected " <> show want
         | r ← regions
         , c@(x, y, z) ← cellsOf r
         , Just want ← [expectedKnowledge terrain known c]
         , let got = regionCellKnowledge snapshot (tile x y z)
         , got /= PartReady want
         ]
  where
    regions = regionSnapshotRegions snapshot
    known = knownAir terrain regions

-- | Where a snapshot's cells differ from the service's own reads of them, or the reads' revisions from
-- the snapshot's. The reads of 32 cells are asked for together.
readMismatches ∷ Service → ArenaLease → RegionSnapshot → [Cell3] → IO [String]
readMismatches svc lease snapshot cells = fmap (take 10 . concat) . forM (batches cells) $ \batch → do
  asked ← forM batch $ \c@(x, y, z) → (c,,) <$> okOf (cellAt svc lease (tile x y z)) <*> okOf (knowledgeAt svc lease (tile x y z))
  fmap concat . forM asked $ \(c@(x, y, z), pendingCell, pendingKnowledge) → do
    cell ← await svc pendingCell >>= expectSuccess
    knowledge ← await svc pendingKnowledge >>= expectSuccess
    let revisions = (cellRevision cell, knowledgeContent knowledge, knowledgeRevision knowledge)
        expected = (regionSnapshotContentRevision snapshot, regionSnapshotContentRevision snapshot, regionSnapshotKnowledgeRevision snapshot)
        at = tile x y z
    pure $
      [show c <> ": read at " <> show revisions <> ", snapshot at " <> show expected | revisions /= expected]
        <> [show c <> ": cellAt " <> show (cellValue cell) <> ", snapshot " <> show (regionCell snapshot at) | PartReady (cellValue cell) /= regionCell snapshot at]
        <> [ show c <> ": knowledgeAt " <> show (knowledgeValue knowledge) <> ", snapshot " <> show (regionCellKnowledge snapshot at)
           | PartReady (knowledgeValue knowledge) /= regionCellKnowledge snapshot at
           ]
  where
    batches = \case
      [] → []
      some → let (now, later) = splitAt 32 some in now : batches later

-- ---------------------------------------------------------------------------
-- The oracle

oracleSpec ∷ Spec
oracleSpec =
  it "answers every cell of the region holding every fixture's shape as the independent expectation says, and each shape's cells, the cells beside them and a plain column as cellAt and knowledgeAt do at its revisions" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      lease ← prepared svc sideBySide
      bringIn svc lease (fxHeld sideBySide)
      borrow ← borrowOf taken lease (fxHeld sideBySide)
      let snapshot = regionBorrowSnapshot borrow
      regionSnapshotRegions snapshot `shouldBe` sort (fxHeld sideBySide)
      expectationMismatches (terrainOf (fxStated sideBySide) (fxRemoved sideBySide)) snapshot `shouldBe` []
      readMismatches svc lease snapshot (comparedLive sideBySide) >>= (`shouldBe` [])
      -- the seams: the solid beside the shaft at x = -1 is known from a column of the region beside it, and
      -- the shaft's lowest held cell sits on the shaft's part in the region below; neither is held
      (regionCellKnowledge snapshot (tile 0 1 4), regionCell snapshot (tile (-1) 1 4)) `shouldBe` (PartReady (D.CellKnowledge D.SolidKnown D.NoVoidHere), PartNotHeld)
      (regionCellKnowledge snapshot (tile 14 14 0), regionCell snapshot (tile 14 14 (-1))) `shouldBe` (PartReady (D.CellKnowledge D.NoSolid D.VoidKnown), PartNotHeld)
      releaseRegionBorrow svc borrow
      settleChecks svc

-- | The held cells of a fixture its routine example compares with the live reads: those it states or removes, the cells beside each of them
-- (beside one outside the regions held too), the two cells at the seams, and a column nothing touches.
comparedLive ∷ Fixture → [Cell3]
comparedLive fx = Set.toAscList (Set.filter held (Set.fromList (concatMap (\c → c : faces c) features <> [(0, 1, 4), (14, 14, 0)] <> [(15, 0, z) | z ← [0 .. 31]])))
  where
    features = map fst (fxStated fx) <> fxRemoved fx
    held (x, y, z) = region (x `div` 16) (y `div` 16) (z `div` 32) `elem` fxHeld fx

-- | The full depth (terrain-runtime-full-depth-tests): every fixture on its own, every cell of every region
-- it holds (ten regions in all), compared with cellAt, knowledgeAt and the independent expectation. The
-- routine suite compares one region that holds every fixture's shape side by side, every cell with the expectation and the cells of the
-- shapes with the reads.
fullSpec ∷ Spec
fullSpec = describe "Regional snapshots (full depth): every cell of every region each fixture holds is what cellAt and knowledgeAt answer at its revisions, and what the independent expectation says" $
  forM_ fixtures $ \fx → it (fxName fx) $ withService defaultConfig $ \svc → guarded svc $ \taken → do
    lease ← prepared svc fx
    bringIn svc lease (fxHeld fx)
    borrow ← borrowOf taken lease (fxHeld fx)
    let snapshot = regionBorrowSnapshot borrow
    regionSnapshotRegions snapshot `shouldBe` sort (fxHeld fx)
    expectationMismatches (terrainOf (fxStated fx) (fxRemoved fx)) snapshot `shouldBe` []
    readMismatches svc lease snapshot (concatMap cellsOf (fxHeld fx)) >>= (`shouldBe` [])
    releaseRegionBorrow svc borrow
    settleChecks svc

reducedExtentSpec ∷ Spec
reducedExtentSpec =
  it "refuses a region set under an extent smaller than a region: a copy covers whole regions, beyond what a request may touch, leaving every account as it was" $
    -- the extent covers two columns, one row and two levels of each region
    withService (tightGroundConfig (2, 1, 2) 4 4096) $ \svc → guarded svc $ \_ → do
      (_, lease) ← openWith svc (ground (fxStated cavity)) [(1, 0, 1), (1, 0, 0)]
      before ← accountsOf svc
      forM_ [[region 0 0 0], [region 0 0 0, region 1 0 0]] $ \regions → do
        refused ← requestRegionSnapshot svc lease regions
        case refusedWith refused of
          Just (RefusedInvalid _) → pure ()
          other → expectationFailure (show regions <> ": " <> show other)
        accountsOf svc >>= (`shouldBe` before)
      -- the cells inside the extent are still read as before, and one outside it is refused
      cellIs <$> readCell svc lease (tile 1 0 1) >>= (`shouldBe` True)
      outside ← cellAt svc lease (tile 5 5 5)
      case refusedWith outside of
        Just (RefusedInvalid _) → pure ()
        other → expectationFailure ("a read outside the extent: " <> show other)
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Convertibility: a test-only adapter that builds a consumer's inputs from the snapshot alone, through
-- public interfaces, and compares them with values of the terrain package

-- | A region's knowledge as a consumer keeps it: one summary when it is uniform, else each column's runs.
data Summary = Uniform D.CellKnowledge | Columns (Map.Map (Integer, Integer) [(Integer, Integer, D.CellKnowledge)])
  deriving stock (Eq, Show)

summaryOf ∷ D.RegionKnowledge → Summary
summaryOf rk = case D.regionKnowledgeUniform rk of
  Just k → Uniform k
  Nothing ->
    Columns $
      Map.fromList
        [ ((toInteger (axisValue x), toInteger (axisValue y)), [(toInteger a, toInteger b, k) | (a, b, k) ← runs])
        | c@(Column x y) ← D.regionColumns (D.regionKnowledgeRegion rk)
        , Just runs ← [D.regionKnowledgeColumn rk c]
        ]

summaryAt ∷ Map.Map RegionCoord Summary → Cell3 → Maybe D.CellKnowledge
summaryAt summaries (x, y, z) = case Map.lookup (RegionCoord (fromInteger (x `div` 16)) (fromInteger (y `div` 16)) (fromInteger (z `div` 32))) summaries of
  Just (Uniform k) → Just k
  Just (Columns columns) → listToMaybe [k | (a, b, k) ← Map.findWithDefault [] (x, y) columns, a <= z, z < b]
  Nothing → Nothing

convertibilitySpec ∷ Spec
convertibilitySpec =
  it "lets a consumer build Changes, readiness and knowledge summaries from the snapshot alone, and they agree with the independent expectation" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      let fx = shaft
          pristine = region 5 5 (-1)
          regions = fxHeld fx <> [pristine]
          terrain = terrainOf (fxStated fx) (fxRemoved fx)
      lease ← prepared svc fx
      borrow ← borrowOf taken lease regions
      let snapshot = regionBorrowSnapshot borrow
          held' = regionSnapshotRegions snapshot
          ready = \case PartReady _ → True; _ → False
          readiness = [(r, ready (regionTerrain snapshot r) && ready (regionKnowledge snapshot r)) | r ← held']
          replacements = [run | r ← held', PartReady runs ← [regionTerrain snapshot r], run ← runs]
          summaries = Map.fromList [(r, summaryOf rk) | r ← held', PartReady rk ← [regionKnowledge snapshot r]]
      readiness `shouldBe` [(r, True) | r ← sort regions]
      changes ← either (fail . show) pure (changesFromRuns (ChangeLimits maxBound) replacements)
      held ← case regionSnapshotGround snapshot of
        RegionHeld held → pure held
        _ → fail "the snapshot holds no ground of a function arena"
      -- every read of the held ground answers: one that lacked a chunk would end this
      cells ← forM (concatMap cellsOf regions) $ \c@(x, y, z) → either (\missing → fail (show c <> ": " <> show missing)) (pure . (c,)) (Q.cellAt held changes (tile x y z))
      take 10 [(c, cellMaterial got, terrain c) | (c, got) ← cells, cellMaterial got /= terrain c] `shouldBe` []
      Map.lookup pristine summaries `shouldBe` Just (Uniform (D.CellKnowledge D.SolidUnknown D.NoVoidHere))
      let known = knownAir terrain regions
      take 10
        [ (c, got, want)
        | r ← regions
        , c ← cellsOf r
        , Just want ← [expectedKnowledge terrain known c]
        , let got = summaryAt summaries c
        , got /= Just want
        ]
        `shouldBe` []
      releaseRegionBorrow svc borrow
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Compression

compressionSpec ∷ Spec
compressionSpec = describe "compression" $ do
  it "holds a pristine region in a constant footprint, a uniformly undiscovered or discovered one as one summary, and changes no residency, recency or revision" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) []
      let below = region 5 5 (-1)
          above = region 5 5 1
      -- a region made resident first, whose recency a snapshot of it must not touch
      _ ← readCell svc lease (tile 80 80 (-32))
      settled svc lease
      before ← residencyOf svc lease
      borrow ← borrowOf taken lease [below, above]
      residencyOf svc lease >>= (`shouldBe` before)
      let snapshot = regionBorrowSnapshot borrow
      -- the record of a copy of a function arena that holds no chunk (144) and, for each region, its entry
      -- (200), an empty terrain part (its boxed array and the array's header: 32) and a knowledge part of one
      -- class of one run (5 bytes: 40)
      regionSnapshotFootprint snapshot `shouldBe` 144 + 2 * (200 + 32 + 40)
      regionTerrain snapshot below `shouldBe` PartReady []
      fmap D.regionKnowledgeUniform (regionKnowledge snapshot below) `shouldBe` PartReady (Just (D.CellKnowledge D.SolidUnknown D.NoVoidHere))
      fmap D.regionKnowledgeUniform (regionKnowledge snapshot above) `shouldBe` PartReady (Just (D.CellKnowledge D.NoSolid D.VoidKnown))
      fmap (length . D.regionKnowledgeClasses) (regionKnowledge snapshot above) `shouldBe` PartReady 1
      -- no run of either region was read
      map (fmap workRunsRead . regionSnapshotWork snapshot) [below, above] `shouldBe` replicate 2 (Just 0)
      releaseRegionBorrow svc borrow
      settleChecks svc

  it "holds one removal in a bounded constant more, absolutely: its interval, and its column's runs beside the one every other column shares" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) []
      let below = region 5 5 (-1)
      pristine ← borrowOf taken lease [below]
      regionSnapshotFootprint (regionBorrowSnapshot pristine) `shouldBe` 144 + 200 + 32 + 40
      _ ← removeCell' svc lease (tile 88 88 (-16))
      settled svc lease
      one ← borrowOf taken lease [below]
      let snapshot = regionBorrowSnapshot one
      -- terrain: one column, one interval (4 bytes: 40); knowledge: two classes (the removed column's three
      -- runs and everyone else's one) and the column map (268 bytes: 304)
      regionSnapshotFootprint snapshot `shouldBe` 144 + 200 + 40 + 304
      regionSnapshotFootprint snapshot - regionSnapshotFootprint (regionBorrowSnapshot pristine) `shouldBe` 272
      regionTerrain snapshot below `shouldBe` PartReady [(column 88 88, range (-16) (-15), Tagged ReplaceAir)]
      fmap (length . D.regionKnowledgeClasses) (regionKnowledge snapshot below) `shouldBe` PartReady 2
      -- its one run was read
      fmap workRunsRead (regionSnapshotWork snapshot below) `shouldBe` Just 1
      expectationMismatches (terrainOf [] [(88, 88, -16)]) snapshot `shouldBe` []
      mapM_ (releaseRegionBorrow svc) [pristine, one]
      settleChecks svc

  it "answers a covered stack of eight ramps, and the cells beside it, as the live reads do, and every other cell as the independent expectation says" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      -- stacked shaped cells never connect between levels
      let stack = [((2, 2, z), Just (Slab, RampS)) | z ← [0 .. 7]]
      (_, lease) ← openWith svc (ground stack) []
      bringIn svc lease [region 0 0 0]
      borrow ← borrowOf taken lease [region 0 0 0]
      let snapshot = regionBorrowSnapshot borrow
      readMismatches svc lease snapshot [(x, y, z) | x ← [1 .. 3], y ← [1 .. 3], z ← [0 .. 9]] >>= (`shouldBe` [])
      expectationMismatches (terrainOf stack []) snapshot `shouldBe` []
      releaseRegionBorrow svc borrow
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Coherence

coherenceSpec ∷ Spec
coherenceSpec = describe "coherence" $ do
  it "is labelled with the one version it pinned while removals and discovery commit between its admission and its settlement, and keeps its every answer through later removals, growth, a storage pause and the arena's closure" $ do
    storage ← H.newProbe
    gate ← newDisarmedGate
    withServiceSeam quiet defaultConfig alwaysAdmitting (gatedProbe isStep gate) (H.seamFor storage) $ \svc → flip finally (openGate gate) . guarded svc $ \taken → do
      let before = openingA
      (_, lease) ← openWith svc (ground (fxStated twoOpenings)) before
      bringIn svc lease [region 0 0 0]
      host ← newHost False
      armGate gate
      request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 0 0 0])
      -- the build has pinned its version and is held before its first quantum
      awaitReached gate
      ((pinnedContent, pinnedKnowledge, _, pinnedGeneration), _) ← residencyOf svc lease
      removals ← forM openingB $ \(x, y, z) → okOf (removeAt svc lease (tile x y z) Nothing)
      disarmGate gate
      openGate gate
      forM_ removals $ \pending → await svc pending >>= expectSuccess
      settled svc lease
      waitFor (readTVar (hostReady host) >>= check . (>= 1))
      ((content, knowledge, _, _), _) ← residencyOf svc lease
      -- the removals and the discovery they started committed after the pin, and before the settlement
      settledOf host >>= (`shouldBe` [])
      (content > pinnedContent, knowledge > pinnedKnowledge) `shouldBe` (True, True)
      grant host
      borrow ← settlementOf host >>= borrowIn >>= keep taken
      atomically (takeSTM svc request) >>= (`shouldBe` Taken)
      let snapshot = regionBorrowSnapshot borrow
      (regionSnapshotContentRevision snapshot, regionSnapshotKnowledgeRevision snapshot, regionSnapshotGeneration snapshot)
        `shouldBe` (pinnedContent, pinnedKnowledge, fromIntegral pinnedGeneration)
      expectationMismatches (terrainOf (fxStated twoOpenings) before) snapshot `shouldBe` []
      let answers = answersOf snapshot
      -- later: a removal and its discovery, a growth, a storage pause and the arena's closure
      _ ← removeCell' svc lease (tile 5 3 6)
      settled svc lease
      _ ← growArena svc lease (toInteger minAllowanceBytes + 1024 * 1024) >>= expectRight >>= await svc >>= expectSuccess
      H.addRule storage 1 isWrite (H.FailWith (Errno 5))
      failed ← okOf (removeAt svc lease (tile 6 3 6) Nothing) >>= await svc
      case failed of
        Left (Failed (StorageFailed _)) → pure ()
        other → expectationFailure ("a removal whose write fails: " <> show other)
      arenaStatus svc lease >>= expectRight >>= \st → statusStorage st `shouldSatisfy` \case StoragePaused _ → True; _ → False
      _ ← releaseLease svc lease
      answersOf snapshot `shouldBe` answers
      releaseRegionBorrow svc borrow
      settleChecks svc

  it "builds each region from a fresh window on the one version it pinned: a removal committed while the second region's first read waits is in neither" $ do
    storage ← H.newProbe
    gate ← newDisarmedGate
    let secondRegion = \case PointRegionStep _ 1 → True; _ → False
    withServiceSeam quiet defaultConfig alwaysAdmitting (gatedProbe secondRegion gate) (H.seamFor storage) $ \svc → flip finally (openGate gate) . guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) [(88, 88, -16)]
      let first = region 5 5 (-1)
          second = region 6 5 (-1)
      armGate gate
      pending ← okOf (requestRegionSnapshot svc lease [first, second])
      -- the first region is copied; the owner is held before the second region's first quantum
      awaitReached gate
      nextRead ← H.addGateOnce storage isRead
      flip finally (H.openGate nextRead) $ do
        disarmGate gate
        openGate gate
        -- the second region's fresh window needs a page of the pinned version: the build waits for it
        H.awaitReached nextRead 1
        -- meanwhile a removal in the second region commits
        removed ← removeCell' svc lease (tile 100 88 (-16))
        removeRevision removed `shouldBe` Revision 2
        H.openGate nextRead
        borrow ← await svc pending >>= expectSuccess >>= keep taken
        let snapshot = regionBorrowSnapshot borrow
        regionSnapshotContentRevision snapshot `shouldBe` Revision 1
        fmap cellMaterial (regionCell snapshot (tile 100 88 (-16))) `shouldBe` PartReady (Just ("stone", 15))
        expectationMismatches (terrainOf [] [(88, 88, -16)]) snapshot `shouldBe` []
        releaseRegionBorrow svc borrow
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Fairness

fairnessSpec ∷ Spec
fairnessSpec =
  it "yields between its quanta: a removal made eligible while the build is held is granted before the build's next quantum, and commits before the snapshot settles" $ do
    logged ← newIORef ([] ∷ [Point])
    gate ← newDisarmedGate
    storage ← H.newProbe
    let gated = gatedProbe isStep gate
        noted = \case
          PointRegionStep {} → True
          PointGranted (Just _) _ → True
          PointCommitted {} → True
          _ → False
        probe = Probe $ \point → do
          if noted point then atomicModifyIORef' logged (\l → (point : l, ())) else pure ()
          probePoint gated point
    withServiceSeam quiet defaultConfig alwaysAdmitting probe (H.seamFor storage) $ \svc → flip finally (openGate gate) . guarded svc $ \taken → do
      -- one removal, so the build has pages to read
      (_, lease) ← openWith svc (ground []) [(88, 88, -16)]
      -- the build's first page read is held in the storage backend: the build waits, the owner does not
      firstRead ← H.addGateOnce storage isRead
      flip finally (H.openGate firstRead) $ do
        snapshotHost ← newHost False
        request ← okOf (regionsWith svc (hostEndpoint svc Nothing snapshotHost) lease [region x 0 (-1) | x ← [0 .. 15]])
        H.awaitReached firstRead 1
        -- meanwhile a removal is prepared and staged, its host not yet eligible
        removalHost ← newHost False
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing removalHost) lease (tile 3 3 7) Nothing)
        waitFor (readTVar (hostReady removalHost) >>= check . (>= 1))
        readTVarIO (hostReady snapshotHost) >>= (`shouldBe` 0)
        -- the build's read returns, and the owner is held at the build's next quantum
        armGate gate
        H.openGate firstRead
        awaitReached gate
        heldAt ← length <$> readIORef logged
        grant removalHost
        disarmGate gate
        openGate gate
        settlementOf removalHost >>= \case
          Succeeded (ARemoved answer) → removeChangedFlag answer `shouldBe` True
          other → expectationFailure ("the removal: " <> show other)
        -- the snapshot's host is eligible only now: the removal committed before it settled
        grant snapshotHost
        borrow ← settlementOf snapshotHost >>= borrowIn >>= keep taken
        atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        points ← reverse <$> readIORef logged
        let afterHeld = drop heldAt points
            isGrant = \case PointGranted (Just _) _ → True; _ → False
        -- after the held quantum, the removal's grant comes before the build takes another
        any isGrant (takeWhile (not . isStep) afterHeld) `shouldBe` True
        -- and the snapshot is of the version it pinned, before the removal
        regionSnapshotContentRevision (regionBorrowSnapshot borrow) `shouldBe` Revision 1
        releaseRegionBorrow svc borrow
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Pending, failure and cancellation through the storage backend

pendingSpec ∷ Spec
pendingSpec = describe "a page that has not arrived" $ do
  it "decides a cancellation at once but keeps what its read in flight uses charged until the read has drained, then returns all of it once" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → guarded svc $ \_ → do
      (_, lease) ← openWith svc (ground []) [(88, 88, -16)]
      (base, _, _, _) ← accountsOf svc
      held' ← H.addGateOnce storage isRead
      flip finally (H.openGate held') $ do
        host ← newHost True
        request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 5 5 (-1)])
        H.awaitReached held' 1
        -- nothing settled, and no footprint: the copy has none before its page arrives
        settledOf host >>= (`shouldBe` [])
        map regionalChargeFootprint <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [Nothing])
        -- in flight: its reservation and its request's record, a read's 384, and the suite's account agrees
        (inFlight, _, _, _) ← accountsOf svc
        inFlight `shouldBe` base + generatedRegionSnapshotReservation 1 + 384
        atomically (usageSTM svc) >>= (`shouldBe` [])
        cancel svc request >>= (`shouldBe` CancelWon)
        settledOf host >>= (`shouldBe` [Cancelled])
        -- the outcome is decided and the record's 384 has returned at once; the build's read is still in flight, so its reservation stays
        (use, regional, _, holds) ← accountsOf svc
        (use, map regionalChargeReserved regional, holds) `shouldBe` (base + generatedRegionSnapshotReservation 1, [generatedRegionSnapshotReservation 1], 1)
        H.openGate held'
        waitDrain (inspectRegionalSTM svc >>= check . null)
        (after, _, _, holds') ← accountsOf svc
        (after, holds') `shouldBe` (base, 0)
        settledOf host >>= (`shouldBe` [Cancelled])
      settleChecks svc

pressureSpec ∷ Spec
pressureSpec =
  it "waits, never refused or settled, while the storage service is full, and completes once it drains" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) [(88, 88, -16)]
      -- every page read is held at the seam; removals elsewhere fill the two workers and the queue's eight
      gate ← H.addGate storage isRead
      fillers ← flip finally (H.openGate gate) $ do
        fillers ← forM [0 .. 13] $ \x → do
          h ← newHost True
          _ ← okOf (removeWith svc (hostEndpoint svc Nothing h) lease (tile x 4 3) Nothing)
          pure h
        waitFor (readTVar (H.gReached gate) >>= check . (>= 2))
        waitFor (inspectStorageQueuedSTM svc >>= check . (>= 8))
        -- admitted at once; its pinned read waits for the storage service to have room
        host ← newHost True
        request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 5 5 (-1)])
        settledOf host >>= (`shouldBe` [])
        map regionalChargeFootprint <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [Nothing])
        inspectDefects svc >>= (`shouldBe` [])
        H.openGate gate
        borrow ← settlementOf host >>= borrowIn >>= keep taken
        atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        expectationMismatches (terrainOf [] [(88, 88, -16)]) (regionBorrowSnapshot borrow) `shouldBe` []
        releaseRegionBorrow svc borrow
        pure fillers
      forM_ fillers $ \h → settlementOf h >>= \case
        Succeeded (ARemoved _) → pure ()
        other → expectationFailure ("a filler: " <> show other)
      settleChecks svc

-- | A build's read refused for pressure in the middle of the build (the storage service's queue full), driven
-- directly: the build is stepped by hand against a real store on a real file, so no storage worker can take a
-- queued job between the moment the queue is full and the build's next read. Through the service a worker
-- that finishes the build's held read takes the next queued job at once, so that moment cannot be held.
buildPressureSpec ∷ Spec
buildPressureSpec =
  it "keeps a build whose read is refused for pressure mid-build on its pin, and resumes it to an uninterrupted build's result once the storage service drains" $
    H.withEnv $ \env → do
      let scene = Scenes.twoOpeningsGround
          h0 = newH smallSpec (Scenes.groundIdent scene)
          cfg = hCfg h0
          begin store = startOver (Scenes.limitsWith 64) scene store [region 0 0 0]
      backing ← H.openBacking env (hIdent h0) cfg
      -- a committed run record in the region's columns, written to the file: a build must read its page
      plan ← either fail pure (H.planFor h0 1)
      store ← H.runTxn env backing (hStore h0) plan >>= H.finishPublish
      let io = Io (H.envSvc env) backing ExplicitWork
          parts copies = [(r, rcTerrain c, rcKnowledge c, rcWork c) | (r, c) ← copies]
      -- the uninterrupted build
      (pinned1, b1, supply1) ← begin store
      uninterrupted ← parts <$> finishOver supply1 io pinned1 b1
      -- the same build, come to its region's first part: it waits for that part's chunks and has read no page
      (pinned2, b2, supply2) ← begin store
      (asking, waits) ← stepOver supply2 io OwnerRunning pinned2 b2
      case waits of
        BWaits → pure ()
        other → expectationFailure ("the build before its first chunks: " <> showProgress other)
      -- every storage worker is held and the queue full before its first read
      held ← H.addGate (H.envProbe env) isRead
      let submit = Storage.submitRead (H.envSvc env) backing ExplicitWork cfg (PageNo 1) 1 Storage.ReadValidated
          fill acc = submit >>= \case
            Right t → fill (t : acc)
            Left _ → pure acc
      -- both workers take a read and are held at the seam; then reads are queued until the queue refuses one
      first ← fmap concat . forM [1, 2 ∷ Int] $ \_ → either (const []) pure <$> submit
      H.awaitReached held 2
      queued ← fill []
      let tickets = first <> queued
      atomically (Storage.snQueued <$> Storage.snapshotOf (H.envSvc env)) >>= (`shouldBe` 8)
      -- given the chunks it asks for, the build goes on to its first read
      (b2', refused) ← stepOver supply2 io OwnerRunning pinned2 asking
      case refused of
        BPressed _ → pure ()
        other → expectationFailure ("the build's read under a full queue: " <> showProgress other)
      -- still on its pin, not draining, nothing copied yet
      (buildVersion b2', buildDraining b2', buildRegionsDone b2') `shouldBe` (buildVersion b2, False, 0)
      H.openGate held
      forM_ tickets $ \t → atomically (Storage.awaitTicket (H.envSvc env) t) >> Storage.discardTicket (H.envSvc env) t
      resumed ← parts <$> finishOver supply2 io pinned2 b2'
      resumed `shouldBe` uninterrupted
  where
    showProgress = \case
      BMore → "more"
      BNoted h → "noted " <> show h
      BBlocked _ → "blocked"
      BPressed b → "pressed " <> show b
      BDone _ → "done"
      BEdited {} → "edited"
      BWaits → "waits"
      BNeedsChunk _ → "needs a chunk"
      BFailed h → "failed " <> show h
      BDrained → "drained"

-- | A store on a real file with these removed cells committed as runs, on the storage harness's service:
-- what a build driven directly reads. The runs are committed in transactions of at most 64 records, each
-- planned against the harness's model of the same store and written through the real backend.
directStore ∷ H.Env → [Cell3] → IO (Store, Io)
directStore env removed = do
  let h0 = H.newStoreH smallSpec
  backing ← H.openBacking env (hIdent h0) (hCfg h0)
  let commit (h, store) records = do
        plan ← case fillPlan h (deltaFor (hStore h) True False 1 records) Ordinary of
          Right (Planned p) → pure p
          other → fail ("the runs were not planned: " <> either id (\case Planned _ → "planned"; o → show o) other)
        txn ← H.runTxn env backing store plan
        store' ← H.finishPublish txn
        h' ← either fail (pure . fst) (runPlanned h (Planned plan))
        pure (h', store')
  (_, store) ← foldM commit (h0, hStore h0) (chunks (runRecords removed))
  pure (store, Io (H.envSvc env) backing ExplicitWork)
  where
    runRecords cells =
      -- a run record names its first level and the level after its last
      [ (runKey x y lo, Just (runRec (hi + 1)))
      | ((x, y), zs) ← Map.toList (Map.fromListWith (<>) [((x, y), [z]) | (x, y, z) ← cells])
      , (lo, hi) ← coalesce (sort zs)
      ]
    coalesce = \case
      [] → []
      z : zs → go z z zs
    go lo hi = \case
      z : zs | z == hi + 1 → go lo z zs
      z : zs → (lo, hi) : go z z zs
      [] → [(lo, hi)]
    chunks = \case
      [] → []
      xs → let (now, later) = splitAt 64 xs in now : chunks later

-- | The environment of 'sideBySide's ground, with every chunk supplied that a copy of its region, the one beside it at x 1 or the one below
-- them reads: theirs and those across their faces, edges and corners. No other layer of regions has a stated level.
besideEnv ∷ D.Env
besideEnv = Scenes.groundEnv (Scenes.limitsWith 64) (Scenes.groundScene "side by side" (ground (fxStated sideBySide)) [(x, y, 0) | x ← [-1 .. 2], y ← [-1 .. 1]])

-- | Step a build to its end, looking at it after every quantum (and whether the quantum ended waiting for a
-- page).
driveBuild ∷ Io → Store → Build → (Bool → Build → IO ()) → IO (Build, Either String [(RegionCoord, RegionCopy)])
driveBuild io st b0 look = go b0
  where
    go b = do
      (b', p) ← stepBuild io OwnerRunning st b
      look (case p of BBlocked _ → True; _ → False) b'
      case p of
        BMore → go b'
        BNoted _ → go b'
        BBlocked wait → atomically wait >> go b'
        BDone copies → pure (b', Right copies)
        BEdited {} → pure (b', Left "an edited probe")
        BWaits → pure (b', Left "a build given its whole environment waited for chunks")
        BNeedsChunk at → pure (b', Left ("a chunk was not supplied: " <> show at))
        BPressed busy → pure (b', Left ("pressed " <> show busy))
        BFailed h → pure (b', Left ("failed " <> show h))
        BDrained → pure (b', Left "drained")

-- | What a build retains, measured on the heap: between regions its packed copies alone, evaluated in full;
-- at any moment never more pages than a reader may pin, whatever window a read starts afresh.
retentionFamily ∷ Spec → Spec
retentionFamily = describe "what a regional build retains"

-- | A build sampled each time it finishes a region.
betweenRegionsSpec ∷ Spec
betweenRegionsSpec =
  it "keeps nothing of a finished region but its evaluated copy: between regions a build retains its packed copies alone" $
    H.withEnv $ \env → do
      -- the complex region of every fixture's shape, the region below it its shaft crosses into, and a
      -- pristine one
      (store, io) ← directStore env (fxRemoved sideBySide)
      let regions = [region 0 0 0, region 0 0 (-1), region 1 0 0]
      (pinned, b) ← either (fail . show) pure (startBuild store besideEnv regions)
      seen ← newIORef []
      (b', done) ← driveBuild io pinned b $ \_ now → do
        before ← length <$> readIORef seen
        when (buildRegionsDone now > before) $ do
          [copies, whole] ← retainedEach [walkOf ["Env"] [] (buildCopies now), walkOf ["Env"] [] now]
          modifyIORef' seen ((buildRegionsDone now, retThunks copies, retThunks whole, retBytes whole, sum [accounted c | (_, c) ← buildCopies now]) :)
      _ ← pure (endBuild pinned b')
      copied ← either fail pure done
      boundaries ← reverse <$> readIORef seen
      sort [(r, isJust (rcTerrain c), isJust (rcKnowledge c)) | (r, c) ← copied] `shouldBe` [(r, True, True) | r ← sort regions]
      -- the first region is the complex one: its plan and answers are what a lazy copy would keep
      fmap (\(_, c) → workOf (rcWork c)) (listToMaybe copied) `shouldSatisfy` maybe False (\(_, _, classes, _, evaluations, _) → classes > 1 && evaluations > 100)
      map (\(n, _, _, _, _) → n) boundaries `shouldBe` [1, 2, 3]
      forM_ boundaries $ \(n, copyThunks, buildThunks, bytes, footprint) → do
        -- nothing unevaluated: no part, counter or plan waits behind a thunk
        (n, copyThunks, buildThunks) `shouldBe` (n, 0, 0)
        -- what the build keeps between regions is its copies' accounted footprint, a list cell and a
        -- coordinate per region, and its own record, pin and remaining regions
        (n, bytes <= fromIntegral footprint + 64 * n + 512) `shouldBe` (n, True)
        (n, fromIntegral bytes <= regionSnapshotReservation (length regions)) `shouldBe` (n, True)

-- | A copied region's accounted footprint.
accounted ∷ RegionCopy → Word64
accounted c = regionEntryBytes + maybe 0 (shortBytes . SBS.length) (rcTerrain c) + maybe 0 (shortBytes . SBS.length) (rcKnowledge c)

-- | A build of the most runs a region can hold, each at its widest, sampled while it runs.
fullExactSpec ∷ Spec
fullExactSpec =
  it "holds a region whose every level of every column is a cell of four materials, unlike the one below it, within its reservation: the build at its peak, and the copy it delivers" $
    H.withEnv $ \env → do
      let h0 = H.newStoreH smallSpec
          palette = foldl' (\p name → either (error . show) snd (either (error . show) (`internMaterial` p) (mkMaterialId name))) emptyPalette ["stone", "slab", "ash", "clay", "slate", "chalk"]
          ident = (hIdent h0) {siPalette = palette, siExactCorners = AcceptExactCorners}
          h = newH smallSpec ident
          home = region 0 0 0
          records = [(D.KeyRun (column x y) z, Just (D.runRecord (z + 1) (D.RunValue (D.BodyExact (fourCorners (1 + fromIntegral z `mod` 2))) Nothing))) | y ← [0 .. 15], x ← [0 .. 15], z ← [0 .. 31]]
          batches xs = case splitAt 60 xs of ([], _) → []; (now, later) → now : batches later
      backing ← H.openBacking env ident (hCfg h)
      (_, store) ← foldM (commitRecords env backing) (h, hStore h) (batches records)
      (pinned, b) ← either (fail . show) pure (startBuild store besideEnv [home])
      quanta ← newIORef (0 ∷ Int)
      peak ← newIORef 0
      (b', done) ← driveBuild (Io (H.envSvc env) backing ExplicitWork) pinned b $ \_ now → do
        n ← atomicModifyIORef' quanta (\q → (q + 1, q))
        when (n `mod` 16 == 0) $ do
          -- the pages a read pins are the reader's credit, not the reservation's
          walked ← retainedBy ["Env", "Palette", "VPage"] [] now
          modifyIORef' peak (max (retBytes walked))
      _ ← pure (endBuild pinned b')
      copied ← either fail pure done
      most ← readIORef peak
      let footprint = sum [accounted c | (_, c) ← copied]
          reservation = generatedReservation AcceptExactCorners 1
      printLine ("REGION of 8,192 runs of four materials: the build held at most " <> show most <> " bytes and its copy is " <> show footprint <> ", within a reservation of " <> show reservation <> " bytes (" <> show (worstGeneratedRegionBytes AcceptExactCorners) <> " a region with its chunk)")
      [(r, SBS.length <$> rcTerrain c, isJust (rcKnowledge c)) | (r, c) ← copied] `shouldBe` [(home, Just (256 * (2 + 11 * 32)), True)]
      [length <$> (rcTerrain c >>= unpackTerrain palette home) | (_, c) ← copied] `shouldBe` [Just 8192]
      footprint `shouldSatisfy` (<= worstExactRegionBytes)
      fromIntegral most + fromIntegral maxPackedChunkBytes `shouldSatisfy` (<= reservation)

-- | Copies walked once they are delivered: no build runs beside the walk.
deliveredFootprintSpec ∷ Spec
deliveredFootprintSpec =
  it "charges a delivered snapshot at least what it retains on the heap, and reserves at least that: one region, four, and a region of many removals and many knowledge classes" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      -- a worn region: shafts from the sky of eight depths in 32 of its columns and a buried removal in 32
      -- others, apart: its terrain is an interval in each of those 64 columns, its knowledge many classes
      -- (each depth of shaft, the columns beside each, the buried and undiscovered)
      let worn = region 0 0 0
          several = [region x 0 z | x ← [2, 3], z ← [-1, 0]]
          shafts = [(x, y, z) | x ← [0, 2 .. 14], y ← [0, 2 .. 14], (x + y) `mod` 4 == 0, z ← [7, 6 .. 7 - (x `div` 2 + y `div` 4) `mod` 8]]
          buried' = [(x, y, 3) | x ← [1, 3 .. 15], y ← [1, 3 .. 15], (x + y) `mod` 4 == 2]
      (_, lease) ← openWith svc (ground []) (shafts <> buried')
      one ← borrowOf taken lease [region 5 5 (-1)]
      many ← borrowOf taken lease several
      worst ← borrowOf taken lease [worn]
      let worstSnapshot = regionBorrowSnapshot worst
      fmap length (regionTerrain worstSnapshot worn) `shouldBe` PartReady 64
      fmap (length . D.regionKnowledgeClasses) (regionKnowledge worstSnapshot worn) `shouldSatisfy` \case
        PartReady classes → classes > 4
        _ → False
      delivered ← forM [("one region" ∷ String, one), ("four regions", many), ("a worn region", worst)] $ \(label, borrow) →
        (label,) <$> evaluate (regionBorrowSnapshot borrow)
      -- each evaluated value as delivered, walked whole but for the incarnation's shared source and palette: a chunk it held would count
      walked ← retainedEach [walkOf ["GeneratedSource", "Palette"] [] snapshot | (_, snapshot) ← delivered]
      let rows =
            [ (label, retThunks retained, fromIntegral (retBytes retained), regionSnapshotFootprint snapshot, generatedRegionSnapshotReservation (length (regionSnapshotRegions snapshot)))
            | ((label, snapshot), retained) ← zip delivered walked
            ]
      -- (label, thunks, bytes retained, footprint, reservation)
      rows `shouldSatisfy` all (\(_, thunks, measured, charged, reserved) → thunks == 0 && measured <= charged && charged <= reserved)
      mapM_ (releaseRegionBorrow svc) [one, many, worst]
      settleChecks svc

-- | A build sampled while it waits for its pages.
replacedWindowSpec ∷ Spec
replacedWindowSpec =
  it "drops the window a read replaces when it starts afresh inside a region: a build never holds more pages than a reader may pin" $
    H.withEnv $ \env → do
      -- runs dense enough that one region's reads need more pages than one window holds
      let dense = [(x, y, z) | x ← [-1 .. 16], y ← [-1 .. 16], z ← [0, 2 .. 32]]
      (store, io) ← directStore env dense
      -- a pin of a few pages, a fraction of what the region's reads touch (the store holds ninety-odd leaves), so that the reads
      -- must start afresh many times; at the reader's whole credit the fixture's tree fits one window and none would
      (pinned, b) ← either (fail . show) pure (startBuildWith smallPin store besideEnv [region 0 0 0])
      waits ← newIORef (0 ∷ Int)
      counts ← newIORef []
      (b', done) ← driveBuild io pinned b $ \waiting now → when waiting $ do
        -- every fortieth page the build waits for (not a multiple of a window's pages, so the samples fall at
        -- every phase of one): a replaced window kept would be held for the whole of the read that replaced
        -- it, many waits long (what holds no page is not entered: the plan's pieces, the answers, the runs'
        -- coordinates)
        n ← atomicModifyIORef' waits (\w → (w + 1, w))
        when (n `mod` 40 == 0) $ do
          r ← retainedBy ["Env", "CellKnowledge", "Span", "Own", "Node", "Column", "I64#", "I#", "Palette", "SBS", "TerrainPacked"] ["VPage"] now
          modifyIORef' counts (Map.findWithDefault 0 "VPage" (retConstructors r) :)
      _ ← pure (endBuild pinned b')
      copied ← either fail pure done
      held ← reverse <$> readIORef counts
      -- windows were started afresh inside the region (the pages held fell while it was read) ...
      or (zipWith (>) held (drop 1 held)) `shouldBe` True
      -- ... and the build never held more pages than one window's, and (the old windows being released) never fewer starts than
      -- the reads that filled one: the pages held fell many times, not once
      maximum held `shouldSatisfy` (<= smallPin)
      length (filter id (zipWith (>) held (drop 1 held))) `shouldSatisfy` (>= 5)
      [(r, isJust (rcTerrain c), isJust (rcKnowledge c)) | (r, c) ← copied] `shouldBe` [(region 0 0 0, True, True)]
  where
    smallPin = 64

failureSpec ∷ Spec
failureSpec =
  it "makes unavailable, at every cell, each part a failed page was needed for, records the failure as any read's, reads that page once, and keeps every region established without it" $ do
    storage ← H.newProbe
    withServiceSeam quiet (accepting defaultConfig) alwaysAdmitting noProbe (H.seamFor storage) $ \svc → guarded svc $ \taken → do
      let surface = [(x, y, 7) | x ← [0 .. 15], y ← [0 .. 3]]
          -- a cell of four materials in each region, in place of the top of the ground there
          mixed = [(8, 8, 7), (24, 8, 7), (-40, 8, 7)]
          damaged = region 0 0 0
          beside = region 1 0 0
          apart = region (-3) 0 0
      -- 64 removals, one run in each of 64 of the region's columns and their discovery: the store spans pages
      -- the region's build reads and a far region's does not
      (_, lease) ← openAccepting svc "regional" (withMore (ground []))
      forM_ surface $ \(x, y, z) → removeCell' svc lease (tile x y z)
      settled svc lease
      was ← forM mixed (\(x, y, z) → cellValue <$> readCell svc lease (tile x y z))
      placeCells svc lease 1 [(at, observed, fourCorners 1) | (at, observed) ← zip mixed was]
      let pagesReadFor regions = do
            settled svc lease
            H.clearEvents storage
            borrow ← borrowOf taken lease regions
            releaseRegionBorrow svc borrow
            settled svc lease
            Set.fromList . mapMaybe (\case OpReadAt o _ → Just o; _ → Nothing) <$> H.events storage
      ofDamaged ← pagesReadFor [damaged]
      ofApart ← pagesReadFor [apart]
      let failing = Set.difference ofDamaged ofApart
      failing `shouldSatisfy` (not . Set.null)
      before ← residencyOf svc lease
      H.clearEvents storage
      H.addRule storage (-1) (\case OpReadAt o _ → Set.member o failing; _ → False) (H.FailWith (Errno 5))
      borrow ← borrowOf taken lease [damaged, beside, apart]
      let snapshot = regionBorrowSnapshot borrow
          unavailable = \case PartUnavailable → True; _ → False
          parts r = (unavailable (regionTerrain snapshot r), unavailable (regionKnowledge snapshot r))
          terrain = terrainOf [] surface
          known = knownAir terrain [damaged, beside, apart]
          cellIn c = if c `elem` mixed then cellMaterial (fourCorners 1) else terrain c
      -- the damaged region lost at least one part
      parts damaged `shouldSatisfy` uncurry (||)
      -- a part that is unavailable is so at every cell, never air, fog or the source; a part that is
      -- ready is right
      take 10
        [ (c, t, k)
        | r ← [damaged, beside, apart]
        , let (noTerrain, noKnowledge) = parts r
        , c@(x, y, z) ← cellsOf r
        , let t = regionCell snapshot (tile x y z)
              k = regionCellKnowledge snapshot (tile x y z)
        , (if noTerrain then t /= PartUnavailable else fmap cellMaterial t /= PartReady (cellIn c))
            || (if noKnowledge then k /= PartUnavailable else maybe False (\want → k /= PartReady want) (expectedKnowledge terrain known c))
        ]
        `shouldBe` []
      -- the region apart needed no failed page: it is whole
      parts apart `shouldBe` (False, False)
      -- each failed page was read once: a later need of it is answered from the build's record of it
      native ← H.events storage
      [o | o ← Set.toList failing, length [() | OpReadAt o' _ ← native, o' == o] > 1] `shouldBe` []
      -- the arena recorded the failure as any failed read: it is paused for I/O
      arenaStatus svc lease >>= expectRight >>= \st → statusStorage st `shouldSatisfy` \case StoragePaused conditions → CondIo `elem` conditions; _ → False
      -- and nothing of the arena's residency, recency or revisions moved
      residencyOf svc lease >>= (`shouldBe` before)
      releaseRegionBorrow svc borrow
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Ownership and release

ownershipSpec ∷ Spec
ownershipSpec = describe "ownership" $ do
  it "returns its charge at its scope's exit, normal or failed, and at nothing before" $
    withService defaultConfig $ \svc → guarded svc $ \_ → do
      (_, lease) ← openWith svc (ground []) []
      (base, _, _, _) ← accountsOf svc
      inside ← withRegionSnapshot svc lease [region 5 5 (-1)] $ \case
        Right snapshot → do
          charges ← atomically (inspectRegionalSTM svc)
          pure [(regionalChargeTaken c, regionalChargeFootprint c == Just (regionSnapshotFootprint snapshot)) | c ← charges]
        Left settlement → fail ("the snapshot ended " <> show settlement)
      inside `shouldBe` Right [(True, True)]
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      failed ← try (withRegionSnapshot svc lease [region 5 5 (-1)] (\_ → throwIO (ErrorCall "the body failed") ∷ IO ()))
      failed `shouldBe` Left (ErrorCall "the body failed")
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      settleChecks svc

  it "releases a result nobody took when its request is cancelled before settlement or retired after it, each once" $
    withService defaultConfig $ \svc → guarded svc $ \_ → do
      (_, lease) ← openWith svc (ground []) []
      (base, _, _, _) ← accountsOf svc
      -- staged, waiting for its host: cancelled
      waiting ← newHost False
      first ← okOf (regionsWith svc (hostEndpoint svc Nothing waiting) lease [region 5 5 (-1)])
      waitFor (readTVar (hostReady waiting) >>= check . (>= 1))
      -- a request the service holds a borrow for, until the borrow is released
      atomically (borrowHeldSTM svc first) >>= (`shouldBe` True)
      cancel svc first >>= (`shouldBe` CancelWon)
      settledOf waiting >>= (`shouldBe` [Cancelled])
      atomically (borrowHeldSTM svc first) >>= (`shouldBe` False)
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      -- settled, never taken: retired
      eligible ← newHost True
      second ← okOf (regionsWith svc (hostEndpoint svc Nothing eligible) lease [region 5 5 (-1)])
      _ ← settlementOf eligible >>= borrowIn
      map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [False])
      atomically (borrowHeldSTM svc second) >>= (`shouldBe` True)
      atomically (retireSTM svc second)
      atomically (borrowHeldSTM svc second) >>= (`shouldBe` False)
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      atomically (retireSTM svc second)
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base
      settleChecks svc

  it "releases a result nobody took at the arena's closure and the client's end, and leaves a taken borrow charged, its arena retiring, until its holder releases it" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      let arenasCounted = (\(_, _, rows, _) → [counted | (name, counted, _) ← rows, name == "arenas"]) <$> accountsOf svc
          untakenOf lease = do
            host ← newHost True
            _ ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 5 5 1])
            _ ← settlementOf host >>= borrowIn
            pure ()
      -- the arena's closure
      (_, closing) ← openWith svc (ground []) []
      kept ← borrowOf taken closing [region 5 5 (-1)]
      untakenOf closing
      map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [True, False])
      _ ← releaseLease svc closing
      map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [True])
      arenasCounted >>= (`shouldBe` [1])
      releaseRegionBorrow svc kept
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      waitDrain (backedAtRestSTM svc >>= check)
      arenasCounted >>= (`shouldBe` [0])
      -- the client's end
      (client, ending) ← openWith svc (ground []) []
      kept' ← borrowOf taken ending [region 5 5 (-1)]
      untakenOf ending
      endClient svc client
      map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [True])
      arenasCounted >>= (`shouldBe` [1])
      releaseRegionBorrow svc kept'
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      settleChecks svc

  it "keeps the service live while a taken borrow is outstanding, then ends in order" $ do
    events ← newMVar ([] ∷ [String])
    let note e = modifyMVar_ events (pure . (e :))
    boxed ← newEmptyMVar
    holding ← newEmptyMVar
    bodyDone ← newEmptyMVar
    release ← newEmptyMVar
    returned ← newEmptyMVar
    let served = do
          withService defaultConfig $ \svc → do
            (_, lease) ← openWith svc (ground []) []
            putMVar boxed (svc, lease)
            bounded (readMVar holding)
            note "body done"
            putMVar bodyDone svc
          note "service returned"
          putMVar returned ()
        borrower = do
          (svc, lease) ← bounded (readMVar boxed)
          _ ← withRegionSnapshot svc lease [region 5 5 (-1)] $ \_ → do
            putMVar holding ()
            readMVar release
            note "borrow finished"
          pure ()
    withOwnedThread served $ \_ waitServed →
      withOwnedThread borrower $ \_ waitBorrower → do
        svc ← bounded (readMVar bodyDone)
        -- the body has finished and the service is closing: admission is closed
        waitFor (serviceAdmitting svc >>= check . not)
        -- closing cannot finish while the borrow is outstanding
        tryReadMVar returned >>= (`shouldBe` Nothing)
        putMVar release ()
        bounded waitBorrower
        bounded waitServed
    chronological ← reverse <$> readMVar events
    chronological `shouldBe` ["body done", "borrow finished", "service returned"]

-- | The charge a settled result holds while nobody has taken it: its exact footprint, apart from its
-- request's record, so the headroom the reservation gave back admits another request at once.
settlementChargeSpec ∷ Spec
settlementChargeSpec =
  it "charges a settled result nobody took its exact footprint and its request's record apart, and the headroom it gave back admits another" $ do
    -- the request's record: a read's while it is pending, then, settled and untaken, the one that keeps only its hold
    let pending = 384
        untaken = 160
        reservation = generatedRegionSnapshotReservation 1
    -- what an arena over the ground holds of the retained bank, measured on a service of its own
    base ← withService defaultConfig $ \svc → do
      _ ← openWith svc (ground []) []
      (\(use, _, _, _) → use) <$> accountsOf svc
    -- room for one reservation and its record beside one settled result, never for two reservations
    withService defaultConfig {configRetainedBytes = base + 2 * (reservation + pending) - 1} $ \svc → guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) []
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base
      -- each request is held built and staged, its reservation charged, until the example lets it settle
      let staged host = waitFor (readTVar (hostReady host) >>= check . (>= 1))
      host ← newHost False
      first ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 5 5 (-1)])
      staged host
      settledOf host >>= (`shouldBe` [])
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base + reservation + pending
      -- while the first holds its reservation, a second does not fit
      refusedWith <$> requestRegionSnapshot svc lease [region 5 5 (-1)] >>= (`shouldBe` Just (RefusedBusy BusyRetained))
      -- settled and NOT taken: its footprint and its request's record, each counted once
      grant host
      borrow ← settlementOf host >>= borrowIn
      let footprint = regionSnapshotFootprint (regionBorrowSnapshot borrow)
      footprint `shouldSatisfy` (< reservation)
      map (\c → (regionalChargeFootprint c, regionalChargeTaken c)) <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [(Just footprint, False)])
      accountsOf svc >>= \(use, _, rows, _) → do
        use `shouldBe` base + footprint + untaken
        [(counted, held') | (name, counted, held') ← rows, name == "retained bank"] `shouldBe` [(use, use)]
      -- the headroom the reservation gave back admits a second request at once, held staged in turn
      host' ← newHost False
      second ← okOf (regionsWith svc (hostEndpoint svc Nothing host') lease [region 5 5 (-1)])
      staged host'
      settledOf host' >>= (`shouldBe` [])
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base + footprint + untaken + reservation + pending
      -- the first is taken: its record returns, its footprint moves to its holder
      atomically (takeSTM svc first) >>= (`shouldBe` Taken)
      -- a taken borrow is its holder's, not held for the request
      atomically (borrowHeldSTM svc first) >>= (`shouldBe` False)
      _ ← keep taken borrow
      map (\c → (regionalChargeFootprint c, regionalChargeTaken c)) . take 1 <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [(Just footprint, True)])
      grant host'
      other ← settlementOf host' >>= borrowIn >>= keep taken
      atomically (takeSTM svc second) >>= (`shouldBe` Taken)
      let footprint' = regionSnapshotFootprint (regionBorrowSnapshot other)
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base + footprint + footprint'
      -- each is released exactly once
      releaseRegionBorrow svc borrow
      releaseRegionBorrow svc borrow
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base + footprint'
      releaseRegionBorrow svc other
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      settleChecks svc

-- | A pending regional request holds one command slot, counted once, from its admission to its settlement.
slotSpec ∷ Spec
slotSpec =
  it "counts a building request's command slot once: the last free slot admits it and the next is refused" $ do
    let slots svc = (\(_, _, rows, _) → [(counted, held') | (name, counted, held') ← rows, name == "command slots"]) <$> accountsOf svc
    -- the slots an open arena's service holds at rest, measured on a service of its own
    atRest ← withService defaultConfig $ \svc → do
      _ ← openWith svc (ground []) []
      slots svc
    rest ← case atRest of
      [(counted, held')] | counted == held' → pure counted
      other → fail ("the command-slot row at rest: " <> show other)
    gate ← newDisarmedGate
    -- room for exactly two pending requests beside what the service holds at rest
    withServiceUsing (groundConfigWith (\s → s {specQueuedCommands = fromIntegral rest + 2})) alwaysAdmitting (gatedProbe isStep gate) $ \svc → flip finally (openGate gate) . guarded svc $ \taken → do
      (_, lease) ← openWith svc (ground []) []
      armGate gate
      first ← okOf (requestRegionSnapshot svc lease [region 5 5 (-1)])
      -- building, not staged: the owner is held at the build's step
      awaitReached gate
      slots svc >>= (`shouldBe` [(rest + 1, rest + 1)])
      inspectInvariants svc >>= (`shouldBe` [])
      -- the last free slot admits a second request, and the next is refused for want of a slot
      second ← okOf (requestRegionSnapshot svc lease [region 5 5 (-1)])
      slots svc >>= (`shouldBe` [(rest + 2, rest + 2)])
      inspectInvariants svc >>= (`shouldBe` [])
      refusedWith <$> requestRegionSnapshot svc lease [region 5 5 (-1)] >>= (`shouldBe` Just (RefusedBusy (BusyModel (SlotFull CommandSlot (fromIntegral rest + 2) (fromIntegral rest + 2) 1))))
      disarmGate gate
      openGate gate
      forM_ [first, second] $ \pending → await svc pending >>= expectSuccess >>= keep taken >>= releaseRegionBorrow svc
      slots svc >>= (`shouldBe` [(rest, rest)])
      settleChecks svc

-- | The take moves a borrow to its holder only while the request owns it, in one transaction.
takeSpec ∷ Spec
takeSpec = describe "the take" $ do
  it "answers Cancelled, never a released borrow, when the result was given up before the take" $
    withService defaultConfig $ \svc → guarded svc $ \_ → do
      let settledUntaken lease = do
            pending ← okOf (requestRegionSnapshot svc lease [region 5 5 (-1)])
            waitFor (map regionalChargeFootprint <$> inspectRegionalSTM svc >>= check . all isJust)
            map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [False])
            pure pending
          givenUp = do
            atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
            accountsOf svc >>= \(_, regional, _, holds) → (regional, holds) `shouldBe` ([], 0)
      -- retired
      (_, lease) ← openWith svc (ground []) []
      retired ← settledUntaken lease
      retire svc (pendingRequest retired)
      givenUp
      await svc retired >>= (`shouldBe` Left Cancelled)
      -- its arena closed (the creator's last lease released)
      closed ← settledUntaken lease
      _ ← releaseLease svc lease
      givenUp
      await svc closed >>= (`shouldBe` Left Cancelled)
      -- its client ended
      (client, lease') ← openWith svc (ground []) []
      ended ← settledUntaken lease'
      endClient svc client
      givenUp
      await svc ended >>= (`shouldBe` Left Cancelled)
      givenUp
      settleChecks svc

  it "takes the borrow or nothing when the arena closes in the take's own transaction" $
    withService defaultConfig $ \svc → guarded svc $ \taken → do
      let settled' lease = do
            host ← newHost True
            request ← okOf (regionsWith svc (hostEndpoint svc Nothing host) lease [region 5 5 (-1)])
            borrow ← settlementOf host >>= borrowIn
            pure (request, borrow)
      -- the closure first: nothing is handed over, and the borrow is released once
      (_, before) ← openWith svc (ground []) []
      (request, _) ← settled' before
      atomically (releaseArenaLeaseSTM svc before >>= either (error . show) pure >> takeSTM svc request) >>= (`shouldBe` TakeReleased)
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      atomically (takeSTM svc request) >>= (`shouldBe` TakeReleased)
      -- the take first: the borrow is the holder's, and the closure in the same transaction leaves it charged
      (_, after) ← openWith svc (ground []) []
      (request', borrow') ← settled' after
      atomically (takeSTM svc request' <* (releaseArenaLeaseSTM svc after >>= either (error . show) pure)) >>= (`shouldBe` Taken)
      _ ← keep taken borrow'
      map regionalChargeTaken <$> atomically (inspectRegionalSTM svc) >>= (`shouldBe` [True])
      releaseRegionBorrow svc borrow'
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      settleChecks svc

-- | A request that ends while the owner turns its build's copies into a snapshot leaves its borrow charged
-- until the owner's safe point.
deliverySpec ∷ Spec
deliverySpec =
  it "keeps the reservation of a request cancelled while its copies are delivered until the delivery ends" $ do
    gate ← newDisarmedGate
    let delivering = \case PointGathered {} → True; _ → False
    withGatedServiceUsing (gatedProbe delivering gate) gate $ \svc → guarded svc $ \_ → do
      (_, lease) ← openWith svc (ground []) []
      (base, _, _, _) ← accountsOf svc
      armGate gate
      pending ← okOf (requestRegionSnapshot svc lease [region 5 5 (-1)])
      -- the build has ended and the owner holds its copies, before it builds the snapshot
      awaitReached gate
      cancelPending svc pending >>= (`shouldBe` CancelWon)
      -- the owner still holds the copies: the reservation stays charged, the request's record does not
      map (\c → (regionalChargeReserved c, regionalChargeFootprint c, regionalChargeTaken c)) <$> atomically (inspectRegionalSTM svc)
        >>= (`shouldBe` [(generatedRegionSnapshotReservation 1, Nothing, False)])
      accountsOf svc >>= \(use, _, _, _) → use `shouldBe` base + generatedRegionSnapshotReservation 1
      inspectInvariants svc >>= (`shouldBe` [])
      disarmGate gate
      openGate gate
      await svc pending >>= (`shouldBe` Left Cancelled)
      -- the delivery has ended: released once, nothing staged for the cancelled request
      waitDrain (null <$> inspectRegionalSTM svc >>= check)
      accountsOf svc >>= \(use, regional, _, holds) → (use, regional, holds) `shouldBe` (base, [], 0)
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Admission

admissionSpec ∷ Spec
admissionSpec =
  it "refuses an empty set, a duplicate region, a region of unsupported coordinates, more regions than a hold may and a released lease, each leaving every account as it was" $
    withService (groundConfigWith (\s → s {specHoldRegions = 2})) $ \svc → guarded svc $ \_ → do
      (client, lease) ← openWith svc (ground []) []
      before ← accountsOf svc
      forM_ [[], [region 0 0 0, region 0 0 0], [RegionCoord maxBound 0 0], [region i 0 0 | i ← [0 .. 2]]] $ \regions → do
        refused ← requestRegionSnapshot svc lease regions
        case refusedWith refused of
          Just (RefusedInvalid _) → pure ()
          other → expectationFailure (show regions <> ": " <> show other)
        accountsOf svc >>= (`shouldBe` before)
      attached ← okOf (attachArena svc client "regional") >>= await svc >>= expectSuccess
      _ ← releaseLease svc attached
      refusedWith <$> requestRegionSnapshot svc attached [region 0 0 0] >>= (`shouldBe` Just RefusedAuthority)
      accountsOf svc >>= (`shouldBe` before)
      settleChecks svc

