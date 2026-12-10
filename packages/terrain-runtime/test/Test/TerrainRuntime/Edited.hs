-- | Whether regions were edited ('editedIn'): the service reads the store's marks at one committed version and says, for each
-- region a request names, whether an explicit edit has changed a cell of it since the arena opened.
--
-- Every example asserts outcomes (the answer, the revisions and the residency read before and after, the typed refusal),
-- never an order, a time or a step count. Each builds its own service; nothing sleeps.
module Test.TerrainRuntime.Edited (spec) where

import Control.Concurrent.STM (atomically, check, readTVar, writeTVar, modifyTVar')
import Control.Exception (evaluate, finally)
import Control.Monad (forM_, void)
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Cell (Cell (..), MaterialId, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Residency (Bank (StagingBank), BusyReason (BankFull), LimitsSpec (..), Revision (..), modelRegions, regionCoord, regionGeneration, regionLastUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Usage (usageSTM)
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedData, retainedEach, walkOf)
import qualified Test.TerrainRuntime.Replacements as R
import qualified Test.TerrainRuntime.Storage.Harness as H

type At = (Integer, Integer, Integer)

spec ∷ Spec
spec = describe "Whether regions were edited" $ do
  unedited
  edits
  boundary
  restored
  pairAcrossASide
  sealing
  coherence
  retainedBank
  admittedAtItsCharge
  heldAtCap
  cancelled
  residencyAndRevisions
  refusals
  failure

-- ---------------------------------------------------------------------------
-- Cells and requests

soilCell, stoneCell ∷ Cell
soilCell = CornerSolid (material "soil") (either (error . show) id (mkCornerMask 15))
stoneCell = CornerSolid (material "stone") (either (error . show) id (mkCornerMask 15))

material ∷ String → MaterialId
material = either (error . show) id . mkMaterialId

op ∷ Integer → OperationId
op n = fromMaybe (error "not an operation identity") (mkOperationId n)

-- | A cell of region (0, 0, 0) that soil fills in 'soilOverStone' (soil to level 40, air above), the region above it (a
-- vertical neighbour) and one nothing in the example touches.
inside, inAir ∷ At
inside = (3, 3, 10)
inAir = (3, 3, 45)

edited', above, apart ∷ RegionCoord
edited' = region 0 0 0
above = region 0 0 1
apart = region 5 5 0

-- | Ask whether the regions were edited, and wait for the answer.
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
replaced svc lease n at observed final = replacedAll svc lease n [(at, observed, final)]

-- | Several cells in one receipt: where, what the caller observed and what it asks for.
replacedAll ∷ Service → ArenaLease → Integer → [(At, Cell, Cell)] → IO ()
replacedAll svc lease n entries = do
  view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
  let request = either (error . show) id (mkReceiptRequest (viewIncarnation view) (viewRevision view) [ReceiptEntry (tile x y z) observed final | ((x, y, z), observed, final) ← entries])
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

-- | A request's record charge: 128 bytes and 128 for each region it names.
chargeFor ∷ Int → Int
chargeFor regions = 128 + 128 * regions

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
edits = describe "after an explicit edit" $ do
  forM_
    [ ("a removal", \svc lease → removed svc lease inside, [Just True, Just False, Just False])
    , ("a narrowing", \svc lease → narrowed svc lease inside, [Just True, Just False, Just False])
    , ("a replacement", \svc lease → replaced svc lease 1 inside soilCell stoneCell, [Just True, Just False, Just False])
    , ("a placement in the source's air", \svc lease → replaced svc lease 1 inAir Air soilCell, [Just False, Just True, Just False])
    ]
    $ \(name, edit, expected) →
      it ("answers yes for the region of " <> name <> ", and no for its neighbour and a region apart") $
        withService defaultConfig $ \svc → do
          (_, lease) ← openMain svc "main"
          edit svc lease
          view ← inspectArena svc lease >>= maybe (fail "the arena is gone") pure
          answer ← ask svc lease [edited', above, apart]
          says answer [edited', above, apart] `shouldBe` expected
          editedContent answer `shouldBe` viewRevision view
          settleChecks svc

-- | A region is 32 levels: the cells of one column on either side of a floor belong to two regions.
boundary ∷ Spec
boundary = describe "at the boundary between two regions" $ do
  it "answers yes for a region's top level alone, and for the floor of the region above alone" $
    forM_ [((3, 3, 31), [Just True, Just False]), ((7, 7, 32), [Just False, Just True])] $ \(at, expected) →
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        removed svc lease at
        answer ← ask svc lease [edited', above]
        says answer [edited', above] `shouldBe` expected
        settleChecks svc
  it "marks only the region of the cell an edit changes when its run joins one across the boundary" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (3, 3, 32)
      ask svc lease [edited', above] >>= \answer → says answer [edited', above] `shouldBe` [Just False, Just True]
      -- the level below joins the run of air across the floor: its own region is marked, and no region beside the two
      removed svc lease (3, 3, 31)
      answer ← ask svc lease [edited', above, region 0 0 2, region 0 0 (-1), region 1 0 0]
      says answer [edited', above, region 0 0 2, region 0 0 (-1), region 1 0 0] `shouldBe` [Just True, Just True, Just False, Just False, Just False]
      settleChecks svc

-- | Edited means changed since the arena opened: a region stays yes once every changed cell is restored.
restored ∷ Spec
restored = describe "after a restoration" $ do
  it "answers yes for a region whose only changed cell was replaced by its source cell" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      ask svc lease [edited'] >>= \answer → says answer [edited'] `shouldBe` [Just True]
      -- the cell goes back to what the source holds there
      replaced svc lease 1 inside Air soilCell
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just True, Just False]
      settleChecks svc
  it "answers yes for a solid placed in the source's air and narrowed away to air again" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      replaced svc lease 1 inAir Air soilCell
      void (okOf (narrowAt svc lease (tile 3 3 45) soilCell (either (error . show) id (mkCornerMask 0)) Nothing) >>= await svc >>= expectSuccess)
      answer ← ask svc lease [above, edited']
      says answer [above, edited'] `shouldBe` [Just True, Just False]
      settleChecks svc

-- | A replacement whose two cells lie on either side of a region's side marks both regions.
pairAcrossASide ∷ Spec
pairAcrossASide =
  it "answers yes for both regions of a replacement whose two cells are in regions on either side of a boundary" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      replacedAll svc lease 1 [((15, 0, 39), soilCell, Air), ((16, 0, 40), Air, soilCell)]
      let left = region 0 0 1
          right = region 1 0 1
      answer ← ask svc lease [left, right, edited']
      says answer [left, right, edited'] `shouldBe` [Just True, Just True, Just False]
      settleChecks svc

-- | A sealing replacement publishes its marks with its switch: a read while it is prepared, or one pinned before the switch,
-- answers no.
sealing ∷ Spec
sealing =
  it "answers no while a sealing replacement is prepared and to a read pinned before its switch, and yes once it is switched" $ do
    gate ← newDisarmedGate
    -- stone below level 8 and a corridor at level 5 along x from 12 to 20; stone beside it moves into the one way through, across x = 16
    let cave = SourceSpec ["stone"] [CornerLayerSpec Nothing (Just 8) "stone" 15] [PatchSpec x 8 5 6 SpecAir | x ← [12 .. 20]]
        pair = [((15, 9, 5), stoneCell, Air), ((16, 8, 5), Air, stoneCell)]
        regions = [region 0 0 0, region 1 0 0, apart]
    withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
      lease ← R.openWith svc cave
      host ← newHost True
      armGate gate
      _ ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (R.asking 0 pair))
      awaitReached gate
      -- the switch waits for its host's grant
      atomically (writeTVar (hostEligible host) False)
      disarmGate gate
      openGate gate
      preparing ← ask svc lease regions
      says preparing regions `shouldBe` [Just False, Just False, Just False]
      -- a read pinned before the switch, whose answer waits for its own host
      reader ← newHost False
      pinned ← okOf (editedWith svc (hostEndpoint svc Nothing reader) lease regions)
      waitFor (readTVar (hostReady reader) >>= check . (>= 1))
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Succeeded (AReplaced (R.answer 1 1 True))])
      grant reader
      waitFor (readTVar (hostSettled reader) >>= check . not . null)
      settledOf reader >>= \case
        [Succeeded (AEdited answer)] → (editedContent answer, says answer regions) `shouldBe` (Revision 0, [Just False, Just False, Just False])
        other → expectationFailure ("the pinned read settled " <> show (length other) <> " times")
      atomically (takeSTM svc pinned) >>= (`shouldBe` Taken)
      switched ← ask svc lease regions
      (editedContent switched, says switched regions) `shouldBe` (Revision 1, [Just True, Just True, Just False])
      settleChecks svc

-- | The answer is one committed state: a removal committed while the read waits on its first page is in none of its flags, so
-- the read took its pin before the removal and kept it for every region.
coherence ∷ Spec
coherence =
  it "reports the revision it pinned and every flag of that one state, while a removal commits during its read of the first region" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      pinned ← maybe (fail "the arena is gone") (pure . viewRevision) =<< inspectArena svc lease
      firstRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate firstRead) $ do
        asked ← okOf (editedIn svc lease [edited', above])
        -- the read has pinned its version and waits for the first page of the first region
        H.awaitReached firstRead 1
        -- meanwhile a removal in the second region commits, and is awaited
        removal ← removeCell' svc lease (tile 3 3 33)
        removeRevision removal `shouldSatisfy` (> pinned)
        H.openGate firstRead
        answer ← await svc asked >>= expectSuccess
        (editedContent answer, says answer [edited', above]) `shouldBe` (pinned, [Just True, Just False])
        -- a read made afterwards sees the later state, at its revision
        fresh ← ask svc lease [edited', above]
        (editedContent fresh, says fresh [edited', above]) `shouldBe` (removeRevision removal, [Just True, Just True])
        settleChecks svc

-- | The read's own charge is its request's record alone: a bank with room for that and too little for a regional copy of the
-- same request, whose record alone is a read's 384, still answers it.
retainedBank ∷ Spec
retainedBank =
  it "succeeds when the retained bank cannot hold a regional copy of the same request, and holds no copy or reservation" $ do
    let setup svc = do
          (_, lease) ← openMain svc "main"
          removed svc lease inside
          drained svc lease
          pure lease
    base ← withService defaultConfig $ \svc → setup svc >> bankHeld svc
    let room = fromInteger (sum (map snd base)) + fromIntegral (chargeFor 1)
    withService defaultConfig {configRetainedBytes = room} $ \svc → do
      lease ← setup svc
      bankHeld svc >>= (`shouldBe` base)
      -- the regional copy is refused at the record check, which comes before its reservation's
      let used = room - fromIntegral (chargeFor 1)
      requestRegionSnapshot svc lease [edited'] >>= \refused → refusedWith refused `shouldBe` Just (RefusedBusy (BusyModel (BankFull StagingBank room used 384)))
      answer ← ask svc lease [edited']
      says answer [edited'] `shouldBe` [Just True]
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      bankHeld svc >>= (`shouldBe` base)
      settleChecks svc

-- | Admission takes the charge its host's settlement selects: with 256 bytes free a one-region read is admitted when its host settles
-- directly and refused when its host prepares, which 384 bytes admit.
admittedAtItsCharge ∷ Spec
admittedAtItsCharge =
  it "admits a one-region read in 256 free bytes when its host settles directly, refuses it when its host prepares, and admits that in 384" $ do
    let setup svc = snd <$> openMain svc "main"
    base ← withService defaultConfig $ \svc → setup svc >> bankHeld svc
    let submitted preparing free = withService defaultConfig {configRetainedBytes = fromInteger (sum (map snd base)) + free} $ \svc → do
          lease ← setup svc
          bankHeld svc >>= (`shouldBe` base)
          host ← newHost True
          outcome ← editedWith svc (endpointOf preparing svc host) lease [edited']
          case outcome of
            Left refused → pure (Just refused)
            Right _ → do
              waitFor (readTVar (hostSettled host) >>= check . not . null)
              settledOf host >>= \case
                [Succeeded (AEdited answer)] → says answer [edited'] `shouldBe` [Just False]
                other → expectationFailure ("a settlement of the request: " <> show (length other))
              settleChecks svc
              pure Nothing
    let used = fromInteger (sum (map snd base))
    submitted False 256 `shouldReturn` Nothing
    -- the retained bank's capacity refusal, for the record of one region and the preparing host's unit
    submitted True 256 `shouldReturn` Just (RefusedBusy (BusyModel (BankFull StagingBank (used + 256) used 384)))
    submitted True 384 `shouldReturn` Nothing

-- | What the walk of a request's record leaves out: the endpoint, the constants and the values every request shares.
skipped ∷ [String]
skipped = ["Endpoint", "Done", "False", "True", "[]", "Nothing", "FlagsEnd"]

-- | A request is charged for the regions it names from its admission, and a unit more when its host prepares its settlement: at the
-- cap, and for a single region.
heldAtCap ∷ Spec
heldAtCap = describe "charges a request 128 bytes and 128 for each region it names, and 128 more when its host prepares its settlement, until its answer is taken" $ do
  it "at the region cap" $ heldWhileDelivering False [region x y 0 | x ← [0 .. 15], y ← [0 .. 15]]
  it "for one region, with its settlement withheld" $ heldWhileDelivering False [edited']
  it "for one region, its host preparing the settlement, with its settlement withheld" $ heldWhileDelivering True [edited']
  it "at the region cap, its host preparing the settlement" $ heldWhileDelivering True [region x y 0 | x ← [0 .. 15], y ← [0 .. 15]]

-- | A host's endpoint, preparing its settlement when asked: the prepared value is the answer, and its settlement records it as the
-- host's settled answer, keeping nothing but the host's own variable.
endpointOf ∷ Bool → Service → Host → Endpoint
endpointOf preparing svc host
  | preparing = base {endpointPrepare = Just (\answer → PreparedSettlement answer (\a → modifyTVar' settled (Succeeded a :)))}
  | otherwise = base
  where
    base = hostEndpoint svc Nothing host
    !settled = hostSettled host

heldWhileDelivering ∷ Bool → [RegionCoord] → IO ()
heldWhileDelivering preparing regions = withService defaultConfig $ \svc → do
  (_, lease) ← openMain svc "main"
  base ← sum . map snd <$> bankHeld svc
  -- a host that prepares its settlement is charged a unit more, for the engine's answer its prepared value keeps alive
  let charged = chargeFor (length regions) + if preparing then 128 else 0
  host ← newHost False
  request ← okOf (editedWith svc (endpointOf preparing svc host) lease regions)
  -- its answer is read into its record, and its settlement is withheld
  waitFor (readTVar (hostReady host) >>= check . (>= 1))
  settledOf host >>= (`shouldBe` [])
  held ← sum . map snd <$> bankHeld svc
  held - base `shouldBe` toInteger charged
  -- the independent account of the service's usage agrees, its census reporting the read's charge inputs
  atomically (usageSTM svc) >>= (`shouldBe` [])
  -- a read stages no edit: a host's eligibility that asks what it will do at its commit is told nothing to withhold it for
  atomically (stagedEditEffect svc request) >>= (`shouldBe` Nothing)
  atomically (stagedRemovalChanges svc request) >>= (`shouldBe` Nothing)
  -- while its answer waits for its host, the request's record keeps what it is charged for and nothing of how the answer was read:
  -- one form of its delivery, the answer or the host's prepared settlement, never both. The record and the engine's answer it keeps
  -- alive, through the host's prepared value or directly, are walked together, each closure once; the host's callback and its state
  -- are the host's and are left out.
  waiting ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no record while it waits") (evaluate . snd)
  waitingWalk ← retainedData skipped ["PreparedSettlement", "AEdited", "FlagEdited", "FlagUnedited"] waiting
  retThunks waitingWalk `shouldBe` 0
  retBytes waitingWalk `shouldSatisfy` (<= charged)
  retConstructors waitingWalk
    `shouldBe` Map.fromList ((if preparing then [("PreparedSettlement", 1), ("AEdited", 1)] else []) <> [("FlagUnedited", length regions)])
  grant host
  waitFor (readTVar (hostSettled host) >>= check . not . null)
  settledOf host >>= \settled → case settled of
    [Succeeded (AEdited answer)] → do
      says answer regions `shouldBe` replicate (length regions) (Just False)
      -- what the delivery retains is the flags and nothing of how they were read: within the 128 bytes a region is charged and 128 more
      retained ← retainedBy [] [] answer
      retBytes retained `shouldSatisfy` (<= charged)
      retThunks retained `shouldBe` 0
      -- and the request's record with the answer it holds untaken, walked in one sample (they share nothing), is within the charge
      settledRecord ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no untaken record") (evaluate . snd)
      walks ← retainedEach [walkOf skipped [] settledRecord, walkOf [] [] answer]
      map retThunks walks `shouldBe` [0, 0]
      sum (map retBytes walks) `shouldSatisfy` (<= charged)
    other → expectationFailure ("a settlement of the request: " <> show (length other))
  -- settled and untaken, it is still charged
  sum . map snd <$> bankHeld svc >>= (`shouldBe` held)
  atomically (takeSTM svc request) >>= (`shouldBe` Taken)
  sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
  settleChecks svc

-- | Between a read's cancellation and its drain: the census reports its charge, which the usage account agrees with, in an edited
-- row that is no ghost (a ghost is a request withdrawn behind a running preparation, which other work waits on).
cancelledCensus ∷ Service → IO ()
cancelledCensus svc = do
  census ← atomically (inspectCensusSTM svc)
  [censusKind r | r ← censusRequests census, isEdited (censusKind r)] `shouldSatisfy` (not . null)
  any censusGhost (censusRequests census) `shouldBe` False
  atomically (usageSTM svc) >>= (`shouldBe` [])
  where
    isEdited = \case RecordEdited {} → True; _ → False

-- | What a cancelled read's build still holds stays charged until the build has drained.
cancelled ∷ Spec
cancelled = describe "a cancelled read" $ do
  forM_ [False, True] $ \preparing →
   it ("decides a cancellation at once but keeps the request's record charged until its read in flight has drained" <> (if preparing then ", its host preparing the settlement" else "")) $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      base ← sum . map snd <$> bankHeld svc
      firstRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate firstRead) $ do
        host ← newHost True
        request ← okOf (editedWith svc (endpointOf preparing svc host) lease [edited', above])
        H.awaitReached firstRead 1
        cancel svc request >>= (`shouldBe` CancelWon)
        settledOf host >>= (`shouldBe` [Cancelled])
        -- decided; the read still holds the regions it names and what it has found, so its record stays charged
        sum . map snd <$> bankHeld svc >>= (`shouldBe` base + toInteger (chargeFor 2 + if preparing then 128 else 0))
        inspectInvariants svc >>= (`shouldBe` [])
        -- between the cancellation and the drain the census still reports the read, as no ghost, and the usage account agrees
        cancelledCensus svc
        H.openGate firstRead
        waitDrain (backedAtRestSTM svc >>= check)
        sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
        settledOf host >>= (`shouldBe` [Cancelled])
      settleChecks svc
  forM_ [False, True] $ \preparing →
   it ("keeps the record charged when cancelled after some of its regions have finished, until its build has drained" <> (if preparing then ", its host preparing the settlement" else "")) $ do
    gate ← newDisarmedGate
    -- the owner is held as the build steps on with two of its four regions finished
    let twoFinished = \case PointRegionStep _ 2 → True; _ → False
        regions = [region x y 0 | x ← [0, 1], y ← [0, 1]]
    withGatedServiceUsing (gatedProbe twoFinished gate) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      base ← sum . map snd <$> bankHeld svc
      armGate gate
      host ← newHost True
      request ← okOf (editedWith svc (endpointOf preparing svc host) lease regions)
      awaitReached gate
      cancel svc request >>= (`shouldBe` CancelWon)
      settledOf host >>= (`shouldBe` [Cancelled])
      -- the build still holds the four regions it was asked about: its record stays charged for all four
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base + toInteger (chargeFor 4 + if preparing then 128 else 0))
      inspectInvariants svc >>= (`shouldBe` [])
      cancelledCensus svc
      disarmGate gate
      openGate gate
      waitDrain (inspectRetainedChargesSTM svc >>= \(use, _) → check (toInteger use == base))
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
      settledOf host >>= (`shouldBe` [Cancelled])
      settleChecks svc
  it "keeps the record charged while the owner delivers the flags it found, and returns it once the delivery has ended" $ do
    gate ← newDisarmedGate
    let delivering = \case PointGathered {} → True; _ → False
    withGatedServiceUsing (gatedProbe delivering gate) gate $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      base ← sum . map snd <$> bankHeld svc
      armGate gate
      host ← newHost True
      request ← okOf (editedWith svc (hostEndpoint svc Nothing host) lease [edited', above])
      -- the read has ended and the owner holds its flags, before it puts them in the record
      awaitReached gate
      cancel svc request >>= (`shouldBe` CancelWon)
      settledOf host >>= (`shouldBe` [Cancelled])
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base + toInteger (chargeFor 2))
      inspectInvariants svc >>= (`shouldBe` [])
      cancelledCensus svc
      disarmGate gate
      openGate gate
      -- the delivery ends after the read has left the table of gathers: wait for the bank itself
      waitDrain (inspectRetainedChargesSTM svc >>= \(use, _) → check (toInteger use == base))
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
      settledOf host >>= (`shouldBe` [Cancelled])
      settleChecks svc

residencyAndRevisions ∷ Spec
residencyAndRevisions =
  it "loads nothing and leaves the revisions, the residency and its generation as they were, and charges no bank for copied content" $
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

-- | The condition an arena's storage is paused on.
pausedOn ∷ Service → ArenaLease → IO [Condition]
pausedOn svc lease = do
  status ← arenaStatus svc lease >>= expectRight
  pure $ case statusStorage status of
    StoragePaused conditions → conditions
    StorageReady → []

failure ∷ Spec
failure = describe "fails typed when a page it must read cannot be read, and never answers a region no" $ do
  let setup probe k = withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor probe) $ \svc → do
        (_, lease) ← openMain svc "main"
        removed svc lease inside
        drained svc lease
        atFirst ← ask svc lease [edited', above]
        k svc lease atFirst
      isRead = \case OpReadAt {} → True; _ → False
  it "fails with the integrity fault and its pause when the page comes back short, and answers as atFirst once the arena is retried" $ do
    probe ← H.newProbe
    setup probe $ \svc lease atFirst → do
      H.addRule probe 1 isRead H.ZeroBytes
      settlement ← okOf (editedIn svc lease [edited']) >>= await svc
      settlement `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIntegrity _))) → True; _ → False
      pausedOn svc lease `shouldReturn` [CondIntegrity]
      void (retryArena svc lease >>= expectRight >>= await svc)
      pausedOn svc lease `shouldReturn` []
      atLast ← ask svc lease [edited', above]
      (editedContent atLast, says atLast [edited', above]) `shouldBe` (editedContent atFirst, says atFirst [edited', above])
      settleChecks svc
  it "fails with the I/O fault and its pause when the read of the page fails, and answers as atFirst once the arena is retried" $ do
    probe ← H.newProbe
    setup probe $ \svc lease atFirst → do
      H.addRule probe 1 isRead (H.FailWith (Errno 5))
      settlement ← okOf (editedIn svc lease [edited']) >>= await svc
      settlement `shouldSatisfy` \case Left (Failed (StorageFailed (FaultIo _))) → True; _ → False
      pausedOn svc lease `shouldReturn` [CondIo]
      void (retryArena svc lease >>= expectRight >>= await svc)
      pausedOn svc lease `shouldReturn` []
      atLast ← ask svc lease [edited', above]
      (editedContent atLast, says atLast [edited', above]) `shouldBe` (editedContent atFirst, says atFirst [edited', above])
      settleChecks svc
