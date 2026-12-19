-- | WHAT A REQUEST KEEPS OF A COLUMN IS BOUNDED BY WHAT IT NEEDS, never by the column's history. In a
-- column of sixty separate removed runs, a cell read keeps at most one, a removal at most three (its
-- cell and the two beside it), and a staged removal's overlay stays within the part of its staging that
-- covers it. A surface whose column was dug out below the first window it reads is answered at its true
-- top, found by reading further down, never at the edge of what was read. Counted, never timed.
--
-- * WHAT A READ KEEPS IS WHAT ITS RANGE CAN HOLD, never cut at the answer's limit: removed runs that
--   meet source air merge with it, so a column of thousands of removed runs may answer one run. A read
--   keeps at most its range's levels / 2 + 1 runs (coalesced runs are a level apart), its window pins
--   the pin credit less those runs' bytes, and keeping more is a defect at any step.
--
-- * OVER A RECIPE, A SURFACE READS A WINDOW OF AT MOST 'limitRangeLevels' LEVELS AT A TIME: while the levels read hold
--   no occupied cell, the next read is the window below, and nothing of the one above is kept.
module Test.TerrainRuntime.Backed.Ranges (spec) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM_, unless)
import Data.List (nub)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Changes (changeColumnBytes, replacementRunBytes)
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisValue, decomposeTile)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..), maxPackedChunkBytes)
import Hetoimasia.Terrain.Cell (zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Query (Occupied (..), QueryLimits (..), Run (..), defaultQueryLimits)
import Hetoimasia.Terrain.Residency (JobInfo (..), LimitsSpec (..), RegionDemand (..), coverageBox, coverageCells, coverageUnion, mkLimits, modelJobs)
import Hetoimasia.Terrain.Source (CellSpec (..), PatchSpec (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Gather (gatherPinLimit)
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import Hetoimasia.Terrain.Runtime.Settlement
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.State (windowPageBytes)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.Fixtures

-- | The range of a surface's first read: the topmost level, whose floor lookup finds the column's last run.
firstRead ∷ Num a ⇒ [(a, a)]
firstRead = [(4611686018427387903, 4611686018427387904)]

-- | Wait until the work an arena's reveal chain goes on with after a load or an edit has run out, the chunks it asks for included.
chainIdle ∷ Service → ArenaLease → IO ()
chainIdle svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery
  inspectModelSTM svc >>= check . null . modelJobs

-- | Soil from level 0 to 39 under a sky at 40, air from -10 to -1, and stone, the named material, below the lowest stated level, -10.
caved ∷ GeneratorSpec Ground
caved =
  groundSpec
    { genLowest = -10
    , genChunk = \(RegionCoord _ _ z) _ _ → case z of
        -1 → [SolidStretch 22 Stone FullBlock, AirStretch 10]
        0 → [SolidStretch 32 Soil FullBlock]
        1 → [SolidStretch 8 Soil FullBlock]
        _ → []
    }

-- | Stone at every level below a sky at 8, stated from level 0.
smallStone ∷ GeneratorSpec Ground
smallStone =
  groundSpec
    { genLowest = 0
    , genHighest = 8
    , genSkyLevel = const 8
    , genChunk = \(RegionCoord _ _ z) _ _ → [SolidStretch 8 Stone FullBlock | z == 0]
    }

spec ∷ Spec
spec = describe "What a request keeps of a column" $ do
  it "holds the pin credit of a read through the delivery of its runs and gives it back when the delivery ends" $ do
    atDelivery <- newTVarIO []
    troubles <- newTVarIO []
    resting <- newTVarIO []
    mismatched <- newTVarIO []
    svcRef <- newTVarIO Nothing
    let probe = Probe $ \case
          -- the owner is about to deliver a request's runs: the read's pin is released, its credit is not
          PointGathered _ → readTVarIO svcRef >>= mapM_ (\svc → do
            l ← atomically (inspectEditBankSTM svc)
            -- the service's own invariants hold with the credit held and no gather left: it is a delivery's, not a leak
            found ← inspectBacked svc
            -- held at the delivery with no other work: not at rest and not quiescent, and the bank check refuses one delivery too few or too many
            rest ← atomically ((,) <$> backedAtRestSTM svc <*> backedQuiescentSTM svc)
            wrong ← atomically ((,) <$> inspectBackedAssumingSTM 0 svc <*> inspectBackedAssumingSTM 2 svc)
            atomically (modifyTVar' atDelivery (A.lgCachePinned l :) >> modifyTVar' troubles (found :) >> modifyTVar' resting (rest :) >> modifyTVar' mismatched (wrong :)))
          _ → pure ()
    withServiceUsing defaultConfig alwaysAdmitting probe $ \svc → do
      atomically (writeTVar svcRef (Just svc))
      (_, lease) ← openGround svc "main"
      mapM_ (\z → removeCell' svc lease (tile 5 5 z)) [-100, -98 .. 18]
      -- the removals have all ended: only the read that follows is looked at, and it is the service's only work
      -- (quiescent, not only at rest: no internal transaction is left to take the slot while the read is delivered)
      waitDrain (backedQuiescentSTM svc >>= check)
      atomically (writeTVar atDelivery [] >> writeTVar troubles [] >> writeTVar resting [] >> writeTVar mismatched [])
      baseline ← A.lgCachePinned <$> atomically (inspectEditBankSTM svc)
      _ ← okOf (cellAt svc lease (tile 5 5 (-99))) >>= bounded . await svc >>= expectSuccess
      held ← readTVarIO atDelivery
      held `shouldSatisfy` (\xs → not (null xs))
      -- the read's credit is held at the delivery: what the cache holds pinned is above what it held before the read (released before the delivery, it would equal it)
      held `shouldSatisfy` all (> baseline)
      -- and none is held once the delivery has ended
      -- (the credit is released as the delivery returns, a moment after the answer is staged: waited for, not slept for)
      waitDrain (inspectEditBankSTM svc >>= \l → check (A.lgCachePinned l == baseline))
      readTVarIO troubles >>= (`shouldSatisfy` all null)
      readTVarIO resting >>= (`shouldSatisfy` all (== (False, False)))
      readTVarIO mismatched >>= (`shouldSatisfy` all (\(few, many) → not (null few) && not (null many)))
      waitDrain ((&&) <$> backedAtRestSTM svc <*> backedQuiescentSTM svc >>= check)
      inspectBacked svc >>= (`shouldBe` [])
  it "keeps at most one run for a cell, at most three for a removal, and a staged removal's overlay within its part, in a column of sixty runs" $ do
    gathered ← newTVarIO Map.empty
    windows ← newTVarIO []
    let probe = Probe $ \case
          PointGatheredRuns rid n → atomically (modifyTVar' gathered (Map.insertWith max rid n))
          PointGatherWindow _ peak pin _ _ _ → atomically (modifyTVar' windows ((peak, pin) :))
          _ → pure ()
    withServiceUsing defaultConfig alwaysAdmitting probe $ \svc → do
      (_, lease) ← openGround svc "main"
      -- sixty separate runs: every other level from -100 to 18
      mapM_ (\z → removeCell' svc lease (tile 5 5 z)) [-100, -98 .. 18]
      atomically (writeTVar gathered Map.empty)
      _ ← okOf (cellAt svc lease (tile 5 5 (-99))) >>= bounded . await svc >>= expectSuccess
      cellRuns ← Map.elems <$> readTVarIO gathered
      cellRuns `shouldSatisfy` (\ns → not (null ns) && all (<= 1) ns)
      -- what the read pins plus what it keeps stay within the one pin credit: its window may pin fewer
      -- pages than a load's, and it pinned no more than that
      ws ← readTVarIO windows
      ws `shouldSatisfy` (\xs → not (null xs) && all (\(peak, pin) → peak <= pin && pin < gatherPinLimit) xs)
      -- a removal between two runs: it reads them and coalesces with both; its host is not eligible yet,
      -- so it stays staged
      atomically (writeTVar gathered Map.empty)
      host ← newHost False
      _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) lease (tile 5 5 (-99)) Nothing)
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      removalRuns ← Map.elems <$> readTVarIO gathered
      removalRuns `shouldSatisfy` (\ns → not (null ns) && all (<= 3) ns)
      overlays ← atomically (inspectStagedOverlaySTM svc)
      -- the staged overlay's part of a removal's staging: four runs of one column, and the working interval
      let part = changeColumnBytes + 4 * replacementRunBytes + changeColumnBytes + replacementRunBytes
      map snd overlays `shouldSatisfy` (\bs → not (null bs) && all (<= part) bs)
      grant host
      waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))

  it "answers a surface whose column was dug out below the first window it reads at its true top, reading further down" $
    withService defaultConfig $ \svc → do
      client ← okOf (registerClient svc)
      -- stone below -10, air from -10 to 0, soil from 0 to 40
      lease ← okOf (openGeneratedArena svc client "caved" caved) >>= await svc >>= expectSuccess
      -- the soil is removed (one run from 0), and the stone from -20 to -11 (another run, below the air and the lowest stated level)
      mapM_ (\z → removeCell' svc lease (tile 7 7 z)) ([0 .. 39] <> [-20 .. -11])
      answer ← okOf (surfaceAt svc lease (column 7 7)) >>= bounded . await svc >>= expectSuccess
      fmap (axisValue . occupiedLevel) (surfaceTop answer) `shouldBe` Just (-21)

  -- stone at the even levels 0 to 22 of one column, every one removed: twelve removed runs, a level
  -- apart, each merging with the source's air around it
  it "keeps every removed run a column query's range holds, inside its pin credit, and answers one air run where an answer may return four" $ do
    windows ← newTVarIO []
    let config = defaultConfig {configQueryLimits = defaultQueryLimits {limitReturnedRuns = 4}}
        source = layered [(Just 0, Just 24, "stone", 15)] [PatchSpec 3 3 (2 * k + 1) (2 * k + 2) SpecAir | k ← [0 .. 11]]
    withServiceUsing config alwaysAdmitting (recordWindows windows) $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openArena svc client "combed" source) >>= await svc >>= expectSuccess
      mapM_ (\z → removeCell' svc lease (tile 3 3 z)) [0, 2 .. 22]
      atomically (writeTVar windows [])
      answer ← okOf (columnAt svc lease (column 3 3) (range 0 24)) >>= bounded . await svc >>= expectSuccess
      [(zRangeLo (runRange r), zRangeHi (runRange r), cellMaterial (runCell r)) | r ← columnAnswerRuns answer] `shouldBe` [(0, 24, Nothing)]
      -- it kept the twelve, within the twenty-four its 24 levels can hold (a run for each level, whatever its tag), and pinned what the credit leaves
      readTVarIO windows >>= (`shouldBe` [(12, 24, [(0, 24)])]) . map (\(_, _, kept, cap, levels) → (kept, cap, levels))
      readTVarIO windows >>= mapM_ (\(_, pin, _, cap, levels) → contained pin cap (length levels))

  -- stone at the even levels 0 to 46 of one column, those from 8 up removed: the first occupied cell is
  -- at 6, five windows of 8 levels below the source's top (47)
  it "answers a surface whose first occupied cell lies several windows down, reading one window of at most the range limit at a time and keeping at most what it holds" $ do
    windows ← newTVarIO []
    let config = defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = 8}}
        source = layered [(Just 0, Just 48, "stone", 15)] [PatchSpec 4 4 (2 * k + 1) (2 * k + 2) SpecAir | k ← [0 .. 23]]
    withServiceUsing config alwaysAdmitting (recordWindows windows) $ \svc → do
      client ← okOf (registerClient svc)
      lease ← okOf (openArena svc client "dug" source) >>= await svc >>= expectSuccess
      mapM_ (\z → removeCell' svc lease (tile 4 4 z)) [8, 10 .. 46]
      atomically (writeTVar windows [])
      answer ← okOf (surfaceAt svc lease (column 4 4)) >>= bounded . await svc >>= expectSuccess
      fmap (axisValue . occupiedLevel) (surfaceTop answer) `shouldBe` Just 6
      read' ← reverse <$> readTVarIO windows
      -- the first read is the probe for the column's last run (its floor lookup at the topmost level); the windows then slid down 8 levels at a time, and each kept at most the 8 runs 8 levels can hold (the
      -- answer's demand, at 6, differs from the one admitted, at the source's top: the request is admitted
      -- again and reads the same windows once more)
      nub [levels | (_, _, _, _, levels) ← read'] `shouldBe` [firstRead, [(39, 47)], [(31, 39)], [(23, 31)], [(15, 23)], [(7, 15)], [(-1, 7)]]
      -- each window keeps what its 8 levels can hold and the nearest run below it, the first read the run of its one level and the last run
      [kept | (_, _, kept, _, _) ← read'] `shouldSatisfy` all (<= 9)
      [cap | (_, _, _, cap, _) ← read'] `shouldSatisfy` all (`elem` [2, 9])
      mapM_ (\(_, pin, _, cap, levels) → contained pin cap (length levels)) read'

  -- the same column as above: between two of its windows the owner keeps the next window's two numbers and nothing of the window it just read
  it "keeps nothing of a surface window's runs once the next window is stored: two evaluated numbers, with the read's credit returned" $ do
    seen ← newTVarIO []
    svcRef ← newTVarIO Nothing
    let config = defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = 8}}
        source = layered [(Just 0, Just 48, "stone", 15)] [PatchSpec 4 4 (2 * k + 1) (2 * k + 2) SpecAir | k ← [0 .. 23]]
        probe = Probe $ \case
          -- the request is about to be prepared again: the delivery that stored its window has ended
          PointPreparing _ → readTVarIO svcRef >>= mapM_ (\svc → do
            windows ← atomically (inspectSurfaceWindowsSTM svc)
            unless (Map.null windows) $ do
              held ← retainedBy [] ["PackedRuns", "SBS"] windows
              pinned ← A.lgCachePinned <$> atomically (inspectEditBankSTM svc)
              atomically (modifyTVar' seen ((retThunks held, Map.findWithDefault 0 "PackedRuns" (retConstructors held) + Map.findWithDefault 0 "SBS" (retConstructors held), pinned) :)))
          _ → pure ()
    withServiceUsing config alwaysAdmitting probe $ \svc → do
      atomically (writeTVar svcRef (Just svc))
      client ← okOf (registerClient svc)
      lease ← okOf (openArena svc client "dug" source) >>= await svc >>= expectSuccess
      mapM_ (\z → removeCell' svc lease (tile 4 4 z)) [8, 10 .. 46]
      waitDrain (backedQuiescentSTM svc >>= check)
      baseline ← A.lgCachePinned <$> atomically (inspectEditBankSTM svc)
      answer ← okOf (surfaceAt svc lease (column 4 4)) >>= bounded . await svc >>= expectSuccess
      fmap (axisValue . occupiedLevel) (surfaceTop answer) `shouldBe` Just 6
      between ← readTVarIO seen
      -- several windows were stored, each held as evaluated numbers, with no packed runs and no read's credit left behind
      length between `shouldSatisfy` (>= 4)
      [thunks | (thunks, _, _) ← between] `shouldSatisfy` all (== 0)
      [runs | (_, runs, _) ← between] `shouldSatisfy` all (== 0)
      [pinned | (_, _, pinned) ← between] `shouldSatisfy` all (<= baseline)

  -- stone at level 0 of every column, and in column (4, 4) solid patches far above it, removed: the
  -- surface reads down to 0 across the empty gap below them
  it "answers a surface across an empty gap below removed cells in as many reads whatever the gap's width, and goes on below a removed cell the gap ends at" $ do
    let readsFor patches = do
          windows ← newTVarIO []
          let source = layered [(Just 0, Just 1, "stone", 15)] [PatchSpec 4 4 z (z + 1) (SpecCorner "stone" 15) | z ← patches]
          withServiceUsing defaultConfig alwaysAdmitting (recordWindows windows) $ \svc → do
            client ← okOf (registerClient svc)
            lease ← okOf (openArena svc client "far" source) >>= await svc >>= expectSuccess
            mapM_ (\z → removeCell' svc lease (tile 4 4 z)) patches
            atomically (writeTVar windows [])
            answer ← okOf (surfaceAt svc lease (column 4 4)) >>= bounded . await svc >>= expectSuccess
            recorded ← readTVarIO windows
            pure (fmap (axisValue . occupiedLevel) (surfaceTop answer), nub [levels | (_, _, _, _, levels) ← reverse recorded])
        far = 10 ^ (12 ∷ Int)
    -- a gap of a thousand levels: the window holding the removed patch, then the one ending at 0 + 1
    (near, nearWindows) ← readsFor [1000]
    (near, nearWindows) `shouldBe` (Just 0, [firstRead, [(969, 1001)], [(-63, 1)]])
    -- a gap of 10^12 levels: as many reads
    (atFar, farWindows) ← readsFor [far]
    (atFar, length farWindows) `shouldBe` (Just 0, length nearWindows)
    -- the gap ends at a removed cell (100): the next window lands on it and goes on below
    (below, windows) ← readsFor [100, far]
    (below, windows) `shouldBe` (Just 0, [firstRead, [(fromInteger far + 1 - 32, fromInteger far + 1)], [(37, 101)], [(-127, 1)]])

  -- column (3, 4) resident over two vertical regions, one segment each: two removals in the first, a
  -- third in the second
  it "patches resident detail at the removed cell only: after removals in two segments of one column, every cell of both segments is what the store answers" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      _ ← okOf (columnAt svc lease (column 3 4) (range 0 64)) >>= await svc >>= expectSuccess
      mapM_ (\z → removeCell' svc lease (tile 3 4 z)) [9, 5, 35]
      let levels = [0 .. 63]
          regions = nub [fst (decomposeTile (tile 3 4 z)) | z ← levels]
      authority ← mapM (\z → cellValue <$> readCell svc lease (tile 3 4 z)) levels
      detail ← withSnapshot svc lease regions $ \snapshot → pure [snapshotCell snapshot (tile 3 4 z) | z ← levels]
      -- every level known, and each the store's cell (the three removed ones air)
      detail `shouldBe` Right (map Known authority)
      [z | (z, Air) ← zip levels authority] `shouldBe` [5, 9, 35] <> [40 .. 63]

  -- the smallest edit bank the model allows bounds what an edit may stage and retain, never what a read may rebuild: the
  -- replacements the store holds are all funded by the read that gathers them
  it "rebuilds every run a column read gathers whatever the edit bank is" $ do
    let spec' = LimitsSpec {specResidentBytes = 256 * 1048576, specEditBytes = 72, specStagingBytes = 128 * 1048576, specLoadJobs = 128, specQueuedCommands = 256, specPinsPerView = 2, specAgingQuanta = 8, specQueryRegions = 257, specExtentX = 16, specExtentY = 16, specExtentZ = 32, specHoldRegions = 256, specCameraRegions = 16384, specChunkBytes = toInteger maxPackedChunkBytes}
        config = defaultConfig {configLimits = either (error . show) id (mkLimits spec')}
    withServiceUsing config alwaysAdmitting (Probe (const (pure ()))) $ \svc → do
      client ← okOf (registerClient svc)
      -- solid stone at every level 0 to 7, so each removal below changes a cell
      lease ← okOf (openGeneratedArena svc client "small" smallStone) >>= await svc >>= expectSuccess
      changed ← mapM (\z → removeChangedFlag <$> removeCell' svc lease (tile 3 3 z)) [0, 2, 4, 6]
      changed `shouldBe` [True, True, True, True]
      -- the four removed runs are read back whole, with the stone between them
      answer ← okOf (columnAt svc lease (column 3 3) (range 0 8)) >>= bounded . await svc >>= expectSuccess
      [(zRangeLo (runRange r), zRangeHi (runRange r), isJust (cellMaterial (runCell r))) | r ← columnAnswerRuns answer]
        `shouldBe` [(0, 1, False), (1, 2, True), (2, 3, False), (3, 4, True), (4, 5, False), (5, 6, True), (6, 7, False), (7, 8, True)]

  -- column (3, 4): sixteen separate removed runs, at the even levels 0 to 30 of its region; a load reads
  -- every column it touches over the region's 32 levels, whatever it covers of it
  it "keeps no more of a load's column than its scratch charges: a one-cell load beside sixteen separate removals, and a fragmented cover of the same column" $ do
    named ← newTVarIO Nothing
    loads ← newTVarIO []
    let points = Probe $ \case
          PointLoadGathered aid at runs columns → readTVarIO named >>= mapM_ (\svc → do
            model ← atomically (inspectModelSTM svc)
            let charged = [(jobScratch j, coverageCells (jobCoverage j)) | j ← modelJobs model, jobArena j == aid, jobRegion j == at]
            atomically (modifyTVar' loads ((runs, columns, charged) :)))
          _ → pure ()
    withServiceUsing defaultConfig alwaysAdmitting points $ \svc → do
      atomically (writeTVar named (Just svc))
      (client, lease) ← openGround svc "main"
      mapM_ (\z → removeCell' svc lease (tile 3 4 z)) [0, 2 .. 30]
      -- the chunk the reveal chain loads below the region's floor is in, so each load recorded below is the example's own
      chainIdle svc lease
      -- a one-cell load: (3, 4, 1) was never loaded
      atomically (writeTVar loads [])
      _ ← readCell svc lease (tile 3 4 1)
      oneCell ← readTVarIO loads
      chainIdle svc lease
      -- a fragmented cover of the same column, levels 9 and 21 (never loaded), as one view's demand
      atomically (writeTVar loads [])
      view ← okOf (openView svc client)
      let (home, _) = decomposeTile (tile 3 4 0)
          cell z = either (error . show) id (coverageBox 3 4 4 5 z (z + 1))
      _ ← okOf (setViewDemand svc view lease [RegionDemand home (coverageUnion (cell 9) (cell 21)) False])
      waitFor (readTVar loads >>= check . not . null)
      fragmented ← readTVarIO loads
      okOf (clearViewDemand svc view)
      closeView svc view
      forM_ [oneCell, fragmented] $ \recorded → do
        length recorded `shouldBe` 1
        forM_ recorded $ \(runs, columns, charged) → do
          -- it kept the column's sixteen runs: 16 x 24 + 48 = 432, within what one column over 32 levels
          -- can hold, 48 + 32 x 24 = 816
          (runs, columns) `shouldBe` (16, 1)
          let kept = toInteger (runs * replacementRunBytes + columns * changeColumnBytes)
          kept `shouldSatisfy` (<= toInteger (changeColumnBytes + 32 * replacementRunBytes))
          -- and the model's scratch for the job charges at least that beside its frame and two bytes a cell
          map (\(scratch, cells) → toInteger scratch - 256 - 2 * toInteger cells) charged `shouldSatisfy` \rest → not (null rest) && all (>= kept) rest

  -- the same dug column: the surface's window slides, and the request ends as its next read is prepared
  it "keeps no window for a surface cancelled after its window slid, nor for one whose arena closed" $
    mapM_
      ( \ending → do
          hold ← preparationHold fst
          let config = defaultConfig {configQueryLimits = defaultQueryLimits {limitRangeLevels = 8}}
              source = layered [(Just 0, Just 48, "stone", 15)] [PatchSpec 4 4 (2 * k + 1) (2 * k + 2) SpecAir | k ← [0 .. 23]]
          withServiceUsing config alwaysAdmitting (holdProbe hold) $ \svc → do
            holdService hold svc
            client ← okOf (registerClient svc)
            lease ← okOf (openArena svc client "dug" source) >>= await svc >>= expectSuccess
            mapM_ (\z → removeCell' svc lease (tile 4 4 z)) [8, 10 .. 46]
            host ← newHost True
            request ← okOf (surfaceWith svc (hostEndpoint svc Nothing host) lease (column 4 4))
            flip finally (holdRelease hold) $ do
              -- held as the read after the first slide is prepared: the window is kept for it
              holdReached hold
              length . fst <$> atomically (inspectRequestScratchSTM svc) `shouldReturn` 1
              if ending == "cancelled"
                then cancel svc request `shouldReturn` CancelWon
                else releaseLease svc lease >>= (`shouldBe` Right ())
              holdRelease hold
              waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
              waitDrain (backedQuiescentSTM svc >>= check)
              atomically (inspectRequestScratchSTM svc) `shouldReturn` ([], [])
      )
      ["cancelled", "its arena closed" ∷ String]
  where
    recordWindows windows = Probe $ \case
      PointGatherWindow _ peak pin kept cap levels → atomically (modifyTVar' windows ((peak, pin, kept, cap, levels) :))
      _ → pure ()
    -- the pages a read may pin and the runs it may keep fit its one pin credit together
    contained pin cap columns =
      pin * windowPageBytes + cap * replacementRunBytes + columns * changeColumnBytes `shouldSatisfy` (<= fromIntegral A.readerPinnedCacheBytes)
