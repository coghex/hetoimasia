-- | Whether regions hold a stored change ('editedIn'): the service reads the arena's edit file at one committed
-- version and says, for each region a request names, whether a run there changes a cell.
--
-- Every example asserts outcomes (the answer, the revisions and the residency read before and after, the typed refusal),
-- never an order, a time or a step count. Each builds its own service; nothing sleeps.
module Test.TerrainRuntime.Edited (spec) where

import Control.Concurrent.STM (atomically, check)
import Control.Monad (forM_, void, when)
import qualified Data.ByteString.Short as SBS
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), MaterialId, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (AxisCoord, RegionCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Discovery (Node (..), Record (..), RunBody (..), RunValue (..))
import Hetoimasia.Terrain.Residency (LimitsSpec (..), Revision (..), mkLimits, modelRegions, regionCoord, regionGeneration, regionLastUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), Build, startEditedBuild, stepBuild)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (packTerrain, runsChangeRegion)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io (..))
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (WorkClass (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Store)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Planned (..), TxClass (..))
import Hetoimasia.Terrain.Shape (ShapeId, mkCornerMask, mkShapeId)
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import qualified Test.TerrainRuntime.Storage.Harness as H
import Test.TerrainRuntime.Store.Harness (H (..), deltaFor, fillPlan, runKey, runPlanned, runRec, smallSpec)
import qualified Test.TerrainRuntime.Store.Scenes as Scenes

type At = (Integer, Integer, Integer)

spec ∷ Spec
spec = describe "Whether regions hold a stored change" $ do
  unedited
  edits
  restored
  voidOnly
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

-- | A cell of region (0, 0, 0) that soil fills in 'soilOverStone', and the regions around it: the one beside it, and one
-- nothing in the example touches.
inside ∷ At
inside = (3, 3, 10)

edited', beside, apart ∷ RegionCoord
edited' = region 0 0 0
beside = region 1 0 0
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

mib ∷ Integer
mib = 1024 * 1024

-- | The approved limits with the smallest resident bank they accept, so that reading a few other regions evicts one: the
-- extent stays a whole region, which a request for whole regions needs.
evicting ∷ Config
evicting = defaultConfig {configLimits = either (error . show) id (mkLimits (approved smallestResident))}
  where
    smallestResident = fromMaybe (error "no resident bank is valid") (listToMaybe [r | r ← [65536, 131072 .. 256 * mib], Right _ ← [mkLimits (approved r)]])
    approved resident =
      LimitsSpec
        { specResidentBytes = resident
        , specEditBytes = 64 * mib
        , specStagingBytes = 128 * mib
        , specLoadJobs = 128
        , specQueuedCommands = 256
        , specPinsPerView = 2
        , specAgingQuanta = 8
        , specQueryRegions = 257
        , specExtentX = 16
        , specExtentY = 16
        , specExtentZ = 32
        , specHoldRegions = 256
        , specCameraRegions = 16384
        }

-- ---------------------------------------------------------------------------
-- Examples

unedited ∷ Spec
unedited =
  it "answers no for every region of an unedited arena, whether it is resident, was evicted or was never loaded" $
    withService evicting $ \svc → do
      (_, lease) ← openMain svc "main"
      -- one region loaded and pressed out again, one loaded and kept, one never touched
      _ ← readCell svc lease (tile 20 3 3)
      pressOut svc lease (region 1 0 0)
      _ ← readCell svc lease (tile 3 3 3)
      resident ← map regionCoord . modelRegions <$> inspectModel svc
      (resident `shouldSatisfy` elem edited') >> (resident `shouldSatisfy` notElem beside) >> (resident `shouldSatisfy` notElem apart)
      answer ← ask svc lease [edited', beside, apart]
      says answer [edited', beside, apart] `shouldBe` [Just False, Just False, Just False]
      editedContent answer `shouldBe` Revision 0
      settleChecks svc

edits ∷ Spec
edits = describe "after an edit" $ do
  forM_
    [ ("a removal", \svc lease → removed svc lease inside)
    , ("a narrowing", \svc lease → narrowed svc lease inside)
    , ("a replacement", \svc lease → replaced svc lease 1 inside soilCell stoneCell)
    ]
    $ \(name, edit) →
      it ("answers yes for the region of " <> name <> ", and no for a neighbouring region with no change") $
        withService defaultConfig $ \svc → do
          (_, lease) ← openMain svc "main"
          edit svc lease
          view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
          answer ← ask svc lease [edited', beside, apart]
          says answer [edited', beside, apart] `shouldBe` [Just True, Just False, Just False]
          editedContent answer `shouldBe` viewRevision view
          settleChecks svc
  it "answers yes for an edited region that was evicted, and asking does not make it resident" $
    withService evicting $ \svc → do
      (_, lease) ← openMain svc "main"
      let (x, y, z) = (20, 3, 10)
      removed svc lease (x, y, z)
      pressOut svc lease (region 1 0 0)
      held ← map regionCoord . modelRegions <$> inspectModel svc
      held `shouldSatisfy` notElem beside
      answer ← ask svc lease [beside]
      says answer [beside] `shouldBe` [Just True]
      map regionCoord . modelRegions <$> inspectModel svc >>= (`shouldBe` held)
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
  it "answers no from a committed version of the store, beside a region that answers yes" $
    H.withEnv $ \env → do
      let h0 = H.newStoreH smallSpec
          born = BornNode (Revision 1) (tile 2 3 2)
          records =
            [ (runKey 2 3 2, Just (RecRunWith 3 (RunValue BodySource (Just born))))
            , (runKey (16 + 2) 3 2, Just (runRec 3))
            ]
      backing ← H.openBacking env (hIdent h0) (hCfg h0)
      let commit (h, store) rs = do
            plan ← case fillPlan h (deltaFor (hStore h) True False 1 rs) Ordinary of
              Right (Planned p) → pure p
              other → fail ("the runs were not planned: " <> either id (\case Planned _ → "planned"; o → show o) other)
            txn ← H.runTxn env backing store plan
            store' ← H.finishPublish txn
            h' ← either fail (pure . fst) (runPlanned h (Planned plan))
            pure (h', store')
      (_, store) ← commit (h0, hStore h0) records
      let io = Io (H.envSvc env) backing ExplicitWork
          denv = Scenes.envFor (Scenes.limitsWith 64) Scenes.twoOpenings
      (pinned, build) ← either (fail . show) pure (startEditedBuild store denv [region 0 0 0, region 1 0 0, region 2 0 0])
      found ← toEnd io pinned build
      found `shouldBe` Right [(region 0 0 0, False), (region 1 0 0, True), (region 2 0 0, False)]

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
      answer ← ask svc lease [edited', beside, apart, region 2 2 0]
      says answer [edited', beside, apart] `shouldBe` [Just True, Just False, Just False]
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

-- | Read cells of other regions until this one is no longer resident.
pressOut ∷ Service → ArenaLease → RegionCoord → IO ()
pressOut svc lease held = go others
  where
    others = [(x, y, z) | z ← [0, -32, 32, 64], y ← [0, 16, -16, 32], x ← [32, 48, -16, -32, 64, 80], (x, y, z) /= (0, 0, 0)]
    go [] = expectationFailure "the region stayed resident under every read"
    go ((x, y, z) : rest) = do
      _ ← readCell svc lease (tile x y z)
      resident ← any ((== held) . regionCoord) . modelRegions <$> inspectModel svc
      when resident (go rest)

toEnd ∷ Io → Store → Build → IO (Either String [(RegionCoord, Bool)])
toEnd io store b0 = go b0
  where
    go b = do
      (b', p) ← stepBuild io OwnerRunning store b
      case p of
        BMore → go b'
        BNoted h → pure (Left ("noted " <> show h))
        BBlocked wait → atomically wait >> go b'
        BEdited found → pure (Right found)
        BDone _ → pure (Left "a copy")
        BPressed busy → pure (Left ("pressed " <> show busy))
        BFailed h → pure (Left ("failed " <> show h))
        BDrained → pure (Left "drained")
