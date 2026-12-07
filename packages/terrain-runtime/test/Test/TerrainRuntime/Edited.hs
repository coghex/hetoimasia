-- | Whether regions hold a stored change ('editedIn'): the service reads the arena's edit file at one committed
-- version and says, for each region a request names, whether a run there changes a cell.
--
-- Every example asserts outcomes (the answer, the revisions and the residency read before and after, the typed refusal),
-- never an order, a time or a step count. Each builds its own service; nothing sleeps.
module Test.TerrainRuntime.Edited (spec) where

import Control.Concurrent.STM (atomically, check, readTVar)
import Control.Exception (evaluate, finally)
import Control.Monad (forM_, void)
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), MaterialId, mkMaterialId, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Discovery (RunBody (..), bodyRetained)
import Hetoimasia.Terrain.Residency (LimitsSpec (..), Revision (..), modelRegions, regionCoord, regionGeneration, regionLastUse)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Hetoimasia.Terrain.Source (SourceSpec)
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import qualified Test.TerrainRuntime.Storage.Harness as H

type At = (Integer, Integer, Integer)

spec ∷ Spec
spec = describe "Whether regions hold a stored change" $ do
  unedited
  edits
  boundary
  restored
  retainedBodies
  levelsOfARegion
  pairAcrossASide
  countsFollowEdits
  snapshotAgrees
  retainedCover
  coherence
  retainedBank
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
boundary = describe "at the boundary between two regions" $ do
  it "counts a change at a region's top level for that region only" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (3, 3, 31)
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just True, Just False]
      settleChecks svc
  it "counts a change at the floor of the region above for that one only" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (7, 7, 32)
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just False, Just True]
      settleChecks svc
  it "counts both levels of one column for both regions, the upper one reading from below its floor when the store holds them as one run" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (3, 3, 31)
      removed svc lease (3, 3, 32)
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just True, Just True]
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

-- | The rule that decides which runs count is the one that decides which bodies a stored run retains.
retainedBodies ∷ Spec
retainedBodies =
  it "counts the bodies a stored run retains (air, a mask, an exact cell) and not one that only names the source's cell" $ do
    map (isJust . bodyRetained) [BodyAir, BodyExact stoneCell] `shouldBe` [True, True]
    isJust (bodyRetained BodySource) `shouldBe` False

-- | A region is 32 levels: the cells of one column on either side of a floor belong to two regions, and a run that crosses
-- the floor changes cells in both.
levelsOfARegion ∷ Spec
levelsOfARegion = describe "across the levels of a region" $ do
  it "counts a cell at a region's top level for that region only, and at the floor of the region above for that one only" $
    forM_ [((3, 3, 31), [Just True, Just False]), ((7, 7, 32), [Just False, Just True])] $ \(at, expected) →
      withService defaultConfig $ \svc → do
        (_, lease) ← openMain svc "main"
        removed svc lease at
        answer ← ask svc lease [edited', above]
        says answer [edited', above] `shouldBe` expected
        settleChecks svc
  it "counts two removed levels of one column for both regions, and a region again once its only changed cell is restored" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease (3, 3, 31)
      removed svc lease (3, 3, 32)
      ask svc lease [edited', above] >>= \answer → says answer [edited', above] `shouldBe` [Just True, Just True]
      replaced svc lease 1 (3, 3, 31) Air soilCell
      ask svc lease [edited', above] >>= \answer → says answer [edited', above] `shouldBe` [Just False, Just True]
      settleChecks svc

-- | A replacement that moves a cell across the side of a region changes cells in both regions, and each is counted.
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

-- | The count is the number of changed cells: a region stays a yes until the last of them is restored, whichever order they
-- were changed and restored in, and a cell narrowed away to air is a change like a removal.
countsFollowEdits ∷ Spec
countsFollowEdits =
  it "stays yes while any changed cell is left, and no once the last is restored, across removals, a narrowing and a replacement" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      let one = (3, 3, 10)
          two = (4, 3, 10)
          three = (5, 3, 10)
          isEdited = (\answer → says answer [edited']) <$> ask svc lease [edited']
      removed svc lease one
      removed svc lease two
      narrowed svc lease three
      isEdited >>= (`shouldBe` [Just True])
      replaced svc lease 1 one Air soilCell
      isEdited >>= (`shouldBe` [Just True])
      replaced svc lease 2 two Air soilCell
      isEdited >>= (`shouldBe` [Just True])
      replaced svc lease 3 three fraction soilCell
      isEdited >>= (`shouldBe` [Just False])
      settleChecks svc
  where
    fraction = CornerSolid (material "soil") (either (error . show) id (mkCornerMask 14))

-- | What a regional snapshot copies and what this answer says are one decision.
snapshotAgrees ∷ Spec
snapshotAgrees =
  it "agrees with the regional snapshot of the same version: a region it answers yes for has terrain runs to copy, and one it answers no for has none" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      narrowed svc lease (20, 20, 10)
      drained svc lease
      let regions = [edited', above, apart, region 1 1 0]
      answer ← ask svc lease regions
      says answer regions `shouldBe` [Just True, Just False, Just False, Just True]
      copied ← withRegionSnapshot svc lease regions $ \case
        Right snapshot → pure [case regionTerrain snapshot r of PartReady runs → Just (not (null runs)); _ → Nothing | r ← regions]
        Left settlement → fail ("the snapshot ended " <> show settlement)
      copied `shouldBe` Right [Just True, Just False, Just False, Just True]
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

-- | The read's own charge is its request and the reader's accounting alone: a bank with room for that and too little for a
-- regional copy of the same request still answers it.
retainedBank ∷ Spec
retainedBank =
  it "succeeds when the retained bank cannot hold a regional copy of the same request, and holds no copy or reservation" $ do
    -- the request's record: the command's, 128 bytes for each region it names ('commandRecordBytes') and the fixed overhead of its staged answer ('editedRecordBytes')
    let record = 128 + 32 * 4 + 192
        setup svc = do
          (_, lease) ← openMain svc "main"
          removed svc lease inside
          drained svc lease
          pure lease
    base ← withService defaultConfig $ \svc → setup svc >> bankHeld svc
    let room = fromInteger (sum (map snd base)) + record
    withService defaultConfig {configRetainedBytes = room} $ \svc → do
      lease ← setup svc
      bankHeld svc >>= (`shouldBe` base)
      requestRegionSnapshot svc lease [edited'] >>= \refused → refusedWith refused `shouldBe` Just (RefusedBusy BusyRetained)
      answer ← ask svc lease [edited']
      says answer [edited'] `shouldBe` [Just True]
      atomically (inspectRegionalSTM svc) >>= (`shouldBe` [])
      bankHeld svc >>= (`shouldBe` base)
      settleChecks svc

-- | What the walk of a request's record leaves out: the endpoint, the constants and the values every request shares.
skipped ∷ [String]
skipped = ["Endpoint", "Done", "False", "True", "[]", "Nothing"]

-- | A request is charged for the regions it names from its admission, whatever its host does: at the cap, and for a single region, whose fixed
-- overhead has no other regions' spare bytes to hide in.
heldAtCap ∷ Spec
heldAtCap = describe "charges a request for the regions it names and the answer it holds, until its answer is taken" $ do
  it "at the region cap" $ heldWhileDelivering [region x y 0 | x ← [0 .. 15], y ← [0 .. 15]]
  it "for one region, with its settlement withheld" $ heldWhileDelivering [edited']

heldWhileDelivering ∷ [RegionCoord] → IO ()
heldWhileDelivering regions = withService defaultConfig $ \svc → do
  (_, lease) ← openMain svc "main"
  base ← sum . map snd <$> bankHeld svc
  let charged = fromIntegral (128 + 32 * 4 * length regions + 192)
  host ← newHost False
  request ← okOf (editedWith svc (hostEndpoint svc Nothing host) lease regions)
  -- its answer is built and staged in its record, and its settlement is withheld
  waitFor (readTVar (hostReady host) >>= check . (>= 1))
  settledOf host >>= (`shouldBe` [])
  held ← sum . map snd <$> bankHeld svc
  held - base `shouldBe` toInteger charged
  -- while its answer is staged, the request's record keeps what it is charged for and nothing of how the answer was read
  staged ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no record while staged") (evaluate . snd)
  stagedWalk ← retainedBy skipped [] staged
  retThunks stagedWalk `shouldBe` 0
  retBytes stagedWalk `shouldSatisfy` (<= charged)
  grant host
  waitFor (readTVar (hostSettled host) >>= check . not . null)
  settledOf host >>= \settled → case settled of
    [Succeeded (AEdited answer)] → do
      says answer regions `shouldBe` replicate (length regions) (Just False)
      -- what the delivery retains is the flags and nothing of how they were read: within the 128 bytes a region is charged and the fixed overhead
      retained ← retainedBy [] [] answer
      retBytes retained `shouldSatisfy` (<= 128 * length regions + 192)
      retThunks retained `shouldBe` 0
      -- and the request's record with the answer it holds untaken, walked together, is within the charge of both
      settledRecord ← atomically (inspectRequestSTM svc request) >>= maybe (fail "no untaken record") (evaluate . snd)
      together ← retainedBy skipped [] (settledRecord, answer)
      retThunks together `shouldBe` 0
      retBytes together `shouldSatisfy` (<= charged)
    other → expectationFailure ("a settlement of the request: " <> show (length other))
  -- settled and untaken, it still holds the regions and the answer it names
  sum . map snd <$> bankHeld svc >>= (`shouldBe` held)
  atomically (takeSTM svc request) >>= (`shouldBe` Taken)
  sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
  settleChecks svc

-- | What a cancelled read's build still holds stays charged until the build has drained.
cancelled ∷ Spec
cancelled = describe "a cancelled read" $ do
  it "decides a cancellation at once but keeps the request's record charged until its read in flight has drained" $ do
    storage ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← openMain svc "main"
      removed svc lease inside
      drained svc lease
      base ← sum . map snd <$> bankHeld svc
      firstRead ← H.addGateOnce storage (\case OpReadAt {} → True; _ → False)
      flip finally (H.openGate firstRead) $ do
        host ← newHost True
        request ← okOf (editedWith svc (hostEndpoint svc Nothing host) lease [edited', above])
        H.awaitReached firstRead 1
        cancel svc request >>= (`shouldBe` CancelWon)
        settledOf host >>= (`shouldBe` [Cancelled])
        -- decided; the read still holds the regions it names and what it has found, so its record stays charged
        sum . map snd <$> bankHeld svc >>= (`shouldBe` base + 128 + 32 * 4 * 2 + 192)
        inspectInvariants svc >>= (`shouldBe` [])
        H.openGate firstRead
        waitDrain (backedAtRestSTM svc >>= check)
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
      -- the read has ended and the owner holds its flags, before it stages them
      awaitReached gate
      cancel svc request >>= (`shouldBe` CancelWon)
      settledOf host >>= (`shouldBe` [Cancelled])
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base + 128 + 32 * 4 * 2 + 192)
      inspectInvariants svc >>= (`shouldBe` [])
      disarmGate gate
      openGate gate
      -- the delivery ends after the read has left the table of gathers: wait for the bank itself
      waitDrain (inspectRetainedChargesSTM svc >>= \(use, _) → check (toInteger use == base))
      sum . map snd <$> bankHeld svc >>= (`shouldBe` base)
      settledOf host >>= (`shouldBe` [Cancelled])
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

-- | The terrain runs a snapshot of the edited region copies, shown: the run values are not part of the service's interface.
runsOf ∷ Service → ArenaLease → IO String
runsOf svc lease =
  withRegionSnapshot svc lease [edited'] (\case
    Right snapshot → case regionTerrain snapshot edited' of
      PartReady runs → pure (show runs)
      other → fail ("the region's terrain was not ready: " <> take 100 (show other))
    Left settlement → fail ("the snapshot ended " <> show settlement))
    >>= either (\refused → fail ("the snapshot was refused: " <> show refused)) pure

-- | What the snapshot of the edited region says of one cell: the cell, the levels the region's retained runs of its column cover there, and
-- the content revision it is of.
cellInSnapshot ∷ Service → ArenaLease → Integer → Integer → Integer → IO (RegionPart Cell, Int, Revision)
cellInSnapshot svc lease x y z =
  withRegionSnapshot svc lease [edited'] (\case
    Right snapshot → case regionTerrain snapshot edited' of
      PartReady runs →
        pure (regionCell snapshot (tile x y z), length [() | (col, span', _) ← runs, col == column x y, zRangeLo span' <= z, z < zRangeHi span'], regionSnapshotContentRevision snapshot)
      other → fail ("the region's terrain was not ready: " <> take 100 (show other))
    Left settlement → fail ("the snapshot ended " <> show settlement))
    >>= either (\refused → fail ("the snapshot was refused: " <> show refused)) pure

-- | Where the answer follows the runs the edit file retains and not whether a cell differs from its source: a cell narrowed back to the
-- source's own mask keeps its run, and a solid narrowed away to the source's air has none.
retainedCover ∷ Spec
retainedCover = describe "follows the runs the edit file retains" $ do
  it "answers yes for a cell that was widened and narrowed back to the source's own mask, and its regional snapshot copies the run" $ do
    let mask3 = CornerSolid (material "soil") (either (error . show) id (mkCornerMask 3))
        mask7 = CornerSolid (material "soil") (either (error . show) id (mkCornerMask 7))
    withService defaultConfig $ \svc → do
      lease ← openWith svc (layered [(Nothing, Just 40, "soil", 3)] [])
      replaced svc lease 1 inside mask3 mask7
      ask svc lease [edited'] >>= \answer → says answer [edited'] `shouldBe` [Just True]
      widened ← runsOf svc lease
      narrowing ← okOf (narrowAt svc lease (tile 3 3 10) mask7 (either (error . show) id (mkCornerMask 3)) Nothing) >>= await svc >>= expectSuccess
      answer ← ask svc lease [edited', above]
      says answer [edited', above] `shouldBe` [Just True, Just False]
      -- the narrowing committed: the answer is of its revision, and the region's snapshot copies a run that is not the widened one
      editedContent answer `shouldBe` removeRevision narrowing
      narrowed' ← runsOf svc lease
      widened `shouldNotBe` "[]"
      narrowed' `shouldNotBe` "[]"
      narrowed' `shouldNotBe` widened
      -- the snapshot resolves the narrowed cell to the source's own mask, under a run of the edit file that covers it, at the revision answered
      (cellNow, covering, content) ← cellInSnapshot svc lease 3 3 10
      cellNow `shouldBe` PartReady mask3
      covering `shouldBe` 1
      content `shouldBe` editedContent answer
      settleChecks svc
  it "answers no for a solid placed in the source's air as the region's only change and narrowed away to air" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openMain svc "main"
      -- the region above the surface: its source holds only air
      let cell = (3, 3, 45)
      replaced svc lease 1 cell Air soilCell
      ask svc lease [above] >>= \answer → says answer [above] `shouldBe` [Just True]
      void (okOf (narrowAt svc lease (tile 3 3 45) soilCell (either (error . show) id (mkCornerMask 0)) Nothing) >>= await svc >>= expectSuccess)
      answer ← ask svc lease [above]
      says answer [above] `shouldBe` [Just False]
      settleChecks svc

-- | An arena over a given source.
openWith ∷ Service → SourceSpec → IO ArenaLease
openWith svc spec' = do
  client ← okOf (registerClient svc)
  okOf (openArena svc client "main" spec') >>= await svc >>= expectSuccess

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
