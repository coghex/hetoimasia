-- | Whether regions hold a stored change ('editedIn'): the service reads the arena's edit file at one committed
-- version and says, for each region a request names, whether a run there changes a cell.
--
-- Every example asserts outcomes (the answer, the revisions and the residency read before and after, the typed refusal),
-- never an order, a time or a step count. Each builds its own service; nothing sleeps.
module Test.TerrainRuntime.Edited (spec) where

import Control.Concurrent.STM (atomically, check)
import Control.Monad (forM_, void)
import qualified Data.ByteString.Short as SBS
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), MaterialId, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (AxisCoord, RegionCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Discovery (RunBody (..))
import Hetoimasia.Terrain.Residency (LimitsSpec (..), Revision (..), modelRegions, regionCoord, regionGeneration, regionLastUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (packTerrain, runsChangeRegion)
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Shape (ShapeId, mkCornerMask, mkShapeId)
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import qualified Test.TerrainRuntime.Storage.Harness as H

type At = (Integer, Integer, Integer)

spec ∷ Spec
spec = describe "Whether regions hold a stored change" $ do
  unedited
  edits
  boundary
  restored
  voidOnly
  coherence
  retainedBank
  residencyAndRevisions
  refusals
  failure

-- ---------------------------------------------------------------------------
-- Cells and requests

soilCell, stoneCell ∷ Cell
soilCell = Solid (material "soil") (shape 0)
stoneCell = Solid (material "stone") (shape 0)

material ∷ String → MaterialId
material = either (error . show) id . mkMaterialId

shape ∷ Int → ShapeId
shape = either (error . show) id . mkShapeId

op ∷ Integer → OperationId
op n = fromMaybe (error "not an operation identity") (mkOperationId n)

-- | A cell of region (0, 0, 0) that soil fills in 'soilOverStone', the region above it (a vertical neighbour) and one
-- nothing in the example touches.
inside ∷ At
inside = (3, 3, 10)

edited', above, apart ∷ RegionCoord
edited' = region 0 0 0
above = region 0 0 1
apart = region 5 5 0

-- | Ask whether the regions hold a change, and wait for the answer.
ask ∷ Service → ArenaLease → [RegionCoord] → IO EditedAnswer
ask svc lease regions = okOf (editedIn svc lease regions) >>= await svc >>= expectSuccess

-- | What an answer says of the regions asked, in order.
says ∷ EditedAnswer → [RegionCoord] → [Maybe Bool]
says answer = map (regionEdited answer)

removed ∷ Service → ArenaLease → At → IO ()
removed svc lease (x, y, z) = void (removeCell' svc lease (tile x y z))

narrowed ∷ Service → ArenaLease → At → IO ()
narrowed svc lease (x, y, z) = void (okOf (narrowAt svc lease (tile x y z) soilCell (either (error . show) id (mkCornerMask 14)) Nothing) >>= await svc >>= expectSuccess)

replaced ∷ Service → ArenaLease → Integer → At → Cell → Cell → IO ()
replaced svc lease n (x, y, z) observed final = do
  view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
  let request = either (error . show) id (mkReceiptRequest (viewIncarnation view) (viewRevision view) [ReceiptEntry (tile x y z) observed final])
  void (okOf (replaceAt svc lease (op n) request) >>= await svc >>= expectSuccess)

-- | The revisions and the residency the service holds: the arena's two revisions, and each resident region with its
-- generation and recency.
state ∷ Service → ArenaLease → IO ((Revision, Revision, Word), [(RegionCoord, Word64, Word64)])
state svc lease = do
  view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
  model ← inspectModel svc
  pure ((viewRevision view, viewKnowledgeRevision view, viewGeneration view), [(regionCoord r, regionGeneration r, regionLastUse r) | r ← modelRegions model])

-- | Wait until discovery and reclamation have drained, so that the revisions are those every later read sees.
drained ∷ Service → ArenaLease → IO ()
drained svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= \st →
    check (statusDiscovery st == DiscoveryIdle && statusPendingReclaimBytes st == 0)
  backedAtRestSTM svc >>= check

-- | The retained bank's figure.
bankHeld ∷ Service → IO [(String, Integer)]
bankHeld svc = do
  rows ← inspectLimits svc
  pure [(limitRowName r, toInteger (limitRowCounted r)) | r ← rows, limitRowName r == "retained bank"]

-- ---------------------------------------------------------------------------
-- Examples

unedited ∷ Spec
unedited =
  it "answers no for every region of an unedited arena, whether it is resident or was never loaded, and asking loads none" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      _ ← readCell svc lease (tile 3 3 3)
      resident ← map regionCoord . modelRegions <$> inspectModel svc
      resident `shouldSatisfy` elem edited'
      resident `shouldSatisfy` notElem above
      resident `shouldSatisfy` notElem apart
      answer ← ask svc lease [edited', above, apart]
      says answer [edited', above, apart] `shouldBe` [Just False, Just False, Just False]
      editedContent answer `shouldBe` Revision 0
      -- the regions that were never loaded are still not resident
      map regionCoord . modelRegions <$> inspectModel svc >>= (`shouldBe` resident)
      settleChecks svc

edits ∷ Spec
edits = describe "after an edit" $ do
  forM_
    [ ("a removal", \svc lease → removed svc lease inside)
    , ("a narrowing", \svc lease → narrowed svc lease inside)
    , ("a replacement", \svc lease → replaced svc lease 1 inside soilCell stoneCell)
    ]
    $ \(name, edit) →
      it ("answers yes for the region of " <> name <> ", and no for the region above it, which has no change") $
        withService defaultConfig $ \svc → do
          (_, lease) ← openMain svc "main"
          edit svc lease
          view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
          answer ← ask svc lease [edited', above, apart]
          says answer [edited', above, apart] `shouldBe` [Just True, Just False, Just False]
          editedContent answer `shouldBe` viewRevision view
          settleChecks svc
-- | A run belongs to the region whose levels it meets: the top level of one region and the bottom level of the next.
boundary ∷ Spec
boundary =
  it "counts a change at a region's top level for that region only, and one at the floor of the region above for that one only" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (3, 3, 31)
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just True, Just False]
      removed svc lease (7, 7, 32)
      ask svc lease [edited', above] >>= \both → says both [edited', above] `shouldBe` [Just True, Just True]
      settleChecks svc

restored ∷ Spec
restored =
  it "answers no again once every changed cell has been replaced by its source cell" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      ask svc lease [edited'] >>= \answer → says answer [edited'] `shouldBe` [Just True]
      -- the cell goes back to what the source holds there
      replaced svc lease 1 inside Air soilCell
      answer ← ask svc lease [edited']
      says answer [edited'] `shouldBe` [Just False]
      settleChecks svc

voidOnly ∷ Spec
voidOnly = describe "a region whose stored runs only name a void" $ do
  it "is not a change in the rule that decides it, the one a regional snapshot copies by" $ do
    let here = region 0 0 0
        voidRun = [(Column (axis 2) (axis 3), 2, 5, BodySource)]
        airRun = [(Column (axis 2) (axis 3), 2, 5, BodyAir)]
    (runsChangeRegion here voidRun, runsChangeRegion here airRun) `shouldBe` (False, True)
    -- a run past the region's levels, or beside it, changes none of its cells
    runsChangeRegion here [(Column (axis 2) (axis 3), 40, 50, BodyAir), (Column (axis 20) (axis 3), 2, 5, BodyAir)] `shouldBe` False
    -- the copy keeps exactly the runs this rule counts
    forM_ [voidRun, airRun] $ \runs → fmap (not . SBS.null) (packTerrain (error "no palette is read for these bodies") here runs) `shouldBe` Just (runsChangeRegion here runs)

-- | The answer is one committed state: a removal committed while the read is held at its first step is in none of its flags.
coherence ∷ Spec
coherence =
  it "reports the revision it pinned and every flag of that one state, while an edit commits between its admission and its settlement" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointRegionStep {} → True; _ → False) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      pinned ← revisionOf svc lease
      armGate gate
      asked ← okOf (editedIn svc lease [edited', above])
      -- the read has pinned its version and is held before its first quantum
      awaitReached gate
      -- a removal in the second region commits meanwhile, and the read then goes on
      later ← okOf (removeAt svc lease (tile 3 3 33) Nothing)
      disarmGate gate
      openGate gate
      removal ← await svc later >>= expectSuccess
      answer ← await svc asked >>= expectSuccess
      removeRevision removal `shouldSatisfy` (> pinned)
      (editedContent answer, says answer [edited', above]) `shouldBe` (pinned, [Just True, Just False])
      -- a read made afterwards sees the later state, at its revision
      fresh ← ask svc lease [edited', above]
      (editedContent fresh, says fresh [edited', above]) `shouldBe` (removeRevision removal, [Just True, Just True])
      settleChecks svc
  where
    revisionOf svc lease = maybe (fail "the arena is gone") (pure . viewRevision) =<< inspectArena svc lease

-- | The read's own charge is its request and the reader's accounting alone: a bank with room for that and too little for a
-- regional copy of the same request still answers it.
retainedBank ∷ Spec
retainedBank =
  it "succeeds when the retained bank cannot hold a regional copy of the same request, and holds no copy or reservation" $ do
    let record = 160
        setup svc = do
          (_, lease) ← openMain svc "main"
          removed svc lease inside
          drained svc lease
          pure lease
    base ← withService defaultConfig $ \svc → setup svc >> bankHeld svc
    let room = fromInteger (sum (map snd base)) + record + regionSnapshotReservation 1 - 1
    withService defaultConfig {configRetainedBytes = room} $ \svc → do
      lease ← setup svc
      bankHeld svc >>= (`shouldBe` base)
      requestRegionSnapshot svc lease [edited'] >>= \refused → refusedWith refused `shouldBe` Just (RefusedBusy BusyRetained)
      answer ← ask svc lease [edited']
      says answer [edited'] `shouldBe` [Just True]
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      bankHeld svc >>= (`shouldBe` base)
      settleChecks svc

residencyAndRevisions ∷ Spec
residencyAndRevisions =
  it "leaves the revisions, the residency and its generation as they were, and charges no bank for copied content" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      _ ← readCell svc lease (tile 40 40 3)
      drained svc lease
      atStart ← state svc lease
      bank ← bankHeld svc
      answer ← ask svc lease [edited', above, apart, region 2 2 0]
      says answer [edited', above, apart] `shouldBe` [Just True, Just False, Just False]
      state svc lease >>= (`shouldBe` atStart)
      -- no regional charge exists, and the retained bank is as it was once the answer is taken
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      bankHeld svc >>= (`shouldBe` bank)
      settleChecks svc

refusals ∷ Spec
refusals =
  describe "refuses as a regional snapshot request does" $ do
    let same name config regions = it ("a request that names " <> name) $
          withService config $ \svc → do
            (_, lease) ← openMain svc "main"
            asked ← editedIn svc lease regions
            snapshot ← requestRegionSnapshot svc lease regions
            refusedWith asked `shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False
            refusedWith asked `shouldBe` refusedWith snapshot
            settleChecks svc
        capped = configWith (\s → s {specHoldRegions = 2})
    same "no region" defaultConfig []
    same "a region twice" defaultConfig [edited', edited']
    same "more regions than a hold may" capped [region 0 0 0, region 1 0 0, region 2 0 0]
    same "a region of unsupported coordinates" defaultConfig [RegionCoord maxBound 0 0]
    same "a region while the extent is smaller than one" (tightConfig (2, 1, 2) 2 4096) [edited']
    it "a lease that was released" $
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        _ ← releaseLease svc lease
        asked ← editedIn svc lease [edited']
        snapshot ← requestRegionSnapshot svc lease [edited']
        refusedWith asked `shouldSatisfy` (/= Nothing)
        refusedWith asked `shouldBe` refusedWith snapshot
        settleChecks svc
    it "a lease of another service" $
      withService defaultConfig $ \svc → withService defaultConfig $ \other → do
        (_, lease) ← openMain other "main"
        asked ← editedIn svc lease [edited']
        refusedWith asked `shouldBe` Just RefusedAuthority
        settleChecks svc

failure ∷ Spec
failure =
  it "fails typed when a page it must read comes back short, and never answers a region no" $ do
    probe ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor probe) $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      H.addRule probe 1 (\case OpReadAt {} → True; _ → False) H.ZeroBytes
      settlement ← okOf (editedIn svc lease [edited']) >>= await svc
      settlement `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIntegrity _))) → True; _ → False
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Helpers

axis ∷ Integer → AxisCoord
axis = either (error . show) id . axisFromInteger
