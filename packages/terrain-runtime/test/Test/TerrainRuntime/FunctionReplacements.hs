-- | Replacements of a function arena: one or two observed cells exchanged over generated ground. A replacement asks for the chunk
-- of each of its cells between the stated levels, is judged from the held chunks, plans in hand over them analysed and commits,
-- never sealing; then the reads that follow it, a knowledge read across a built cell's faces and a surface read
-- above its sky level among them. Over the labelled generator of "Test.TerrainRuntime.FunctionArena.Rig" and the worlds the examples
-- state; they assert outcomes against stated values, never order, timing or step counts.
module Test.TerrainRuntime.FunctionReplacements
  ( family
  , callingThreads
  , settledPlacements
  , heldAndOvertaken
  , settledKnowledge
  ) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM_, void)
import qualified Data.Set as Set
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisMaxValue, axisMinValue)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), Revision (..), fundExactCorners, limitExactEditChunkCells)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Port (StoragePort (..))
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.FunctionArena.Rig
import Test.TerrainRuntime.FunctionEdits (analysed, block, configOf, editConfig, knownTile, onThread, onThreads, openOver, readColumn, readKnowledge, runsOf, smallConfig, surfaceOf)
import Test.TerrainRuntime.FunctionKnowledge (referenceWith)
import Test.TerrainRuntime.Replacements (Edit, answer, asking, op, replaced, tileOf)
import Test.TerrainRuntime.RevealChain (chunksGenerated, restIdle)
import qualified Test.TerrainRuntime.Storage.Harness as H

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "Replacements of a function arena"

-- | Which threads a replacement calls the game's functions on.
callingThreads ∷ Spec
callingThreads =
  it "replaces a solid into open sky and a cell of the ground in two regions, replays it from its receipt, settles a stale view with no revision, answers one that leaves the ground as it is unchanged, moving no revision, and calls no function on the owner or the submitter's thread" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      let exchange = [((0, 0, 45), Air, block "rock"), ((16, 0, 20), block "dirt", block "rock")]
      (answers, submitter) ← onThread $ do
        first ← replaced svc lease 1 (asking 0 exchange)
        again ← replaced svc lease 1 (asking 0 exchange)
        stale ← replaced svc lease 2 (asking 1 [((16, 0, 20), block "dirt", Air)])
        -- an untouched cell of the ground replaced by what it holds: judged from its chunk, unchanged
        unchanged ← replaced svc lease 3 (asking 1 [((0, 0, 20), block "dirt", block "dirt")])
        pure [first, again, stale, unchanged]
      answers `shouldBe` [Right (answer 1 1 True), Right (answer 1 1 True), Left (Failed StaleView), Right (answer 3 1 False)]
      map cellValue <$> mapM (readCell svc lease) [tile 0 0 45, tile 16 0 20, tile 0 0 20] `shouldReturn` [block "rock", block "rock", block "dirt"]
      statusContentRevision <$> atomically (heldStatusSTM svc lease) `shouldReturn` Revision 1
      owner ← ownerThreads rig
      onThreads rig (Set.insert submitter owner) `shouldReturn` []
      settleChecks svc

-- | A closed shaft and solids above the sky, read once settled.
settledPlacements ∷ Spec
settledPlacements = do
  it "commits a solid placed in the one way out of a shaft as any other, sealing nothing" $ do
    rig ← newRig
    withRigService rig editConfig $ \svc → do
      lease ← openOver svc rig "main" shaftWorld
      replaced svc lease 1 (asking 0 [((0, 0, 39), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      cellValue <$> readCell svc lease (tile 0 0 39) `shouldReturn` block "rock"
      settleChecks svc

  it "admits a pair of cells of several materials in two regions with both its chunks up to the largest chunk figure whose reserve holds it, and one byte past it refuses the pair whole and still takes either cell" $
    -- a query's one region, 299,264 stored, a job of 421,888 and the chunk, against two regions at 299,264 with a column's 48, an
    -- interval's 128, 94 of growth and a chunk each
    forM_ [(122084, 2), (122085, 1)] $ \(figure, most) → do
      let config = accepting (configOf ((generatedSpec 2 0) {specQueryRegions = 1, specExtentX = 16, specExtentY = 16, specChunkBytes = figure}) (16 * 1024 * 1024))
          pair = [((0, 0, 20), block "dirt", fourCorners 1), ((16, 0, 20), block "dirt", fourCorners 2)]
      either (error . show) limitExactEditChunkCells (fundExactCorners (configLimits config)) `shouldBe` most
      rig ← newRig
      withRigService rig config $ \svc → do
        (_, lease) ← openAccepting svc "main" (withMore (generator rig))
        if most == 2
          then replaced svc lease 1 (asking 0 pair) >>= (`shouldBe` Right (answer 1 1 True))
          else do
            refusedWith <$> replaceAt svc lease (op 1) (asking 0 pair) >>= (`shouldSatisfy` \case Just (RefusedInvalid why) → "EditTooLarge 2 1" `Text.isInfixOf` why; _ → False)
            atomically (inspectReceiptsSTM svc lease) `shouldReturn` Just (0, 0)
            censusRequests <$> atomically (inspectCensusSTM svc) >>= (`shouldSatisfy` null)
            chunkCalls rig `shouldReturn` []
            forM_ (zip [1 ..] pair) $ \(n, one) → replaced svc lease n (asking (fromIntegral n - 1) [one]) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
        map cellValue <$> mapM (readCell svc lease) [tile 0 0 20, tile 16 0 20] `shouldReturn` [fourCorners 1, fourCorners 2]
        settleChecks svc

  it "answers what was built from a column's sky level up and above the highest stated level by cell, column and surface reads" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "rock"), ((0, 0, 41), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((1, 0, 128), Air, block "dirt")]) >>= (`shouldBe` Right (answer 2 2 True))
      built svc lease `shouldReturn` ([block "rock", block "rock", block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 42, Just "rock"), (42, 44, Nothing)], [Just (41, "rock"), Just (128, "dirt")])
      -- the top of the built column taken away
      replaced svc lease 3 (asking 2 [((0, 0, 41), block "rock", Air)]) >>= (`shouldBe` Right (answer 3 3 True))
      built svc lease `shouldReturn` ([block "rock", Air, block "dirt"], [(34, 36, Just "dirt"), (36, 40, Nothing), (40, 41, Just "rock"), (41, 44, Nothing)], [Just (40, "rock"), Just (128, "dirt")])
      settleChecks svc
    -- both stated levels the lowest supported: a surface read's demand is empty, and it still finds the solid placed above them
    low ← newRig
    withRigService low smallConfig $ \svc → do
      lease ← openSpec svc ((generator low) {genLowest = axisMinValue, genHighest = axisMinValue})
      replaced svc lease 1 (asking 0 [((0, 0, 5), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (5, "rock")
      readTVarIO (rigCalls low) `shouldReturn` []
      settleChecks svc
    -- both the highest supported: the sky level is too, and the solid placed at it is found by the look's second read, not taken for
    -- its first
    high ← newRig
    withRigService high smallConfig $ \svc → do
      lease ← openSpec svc ((generator high) {genLowest = axisMaxValue, genHighest = axisMaxValue})
      replaced svc lease 1 (asking 0 [((0, 0, axisMaxValue), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (axisMaxValue, "rock")
      readTVarIO (rigCalls high) `shouldReturn` []
      settleChecks svc

-- | A cancelled read whose preparation is held, and a replacement overtaken while its analysis is on a worker.
heldAndOvertaken ∷ Spec
heldAndOvertaken = do
  it "keeps what a surface read with no demand holds, cancelled while it looks above its sky level, until its preparation ends" $ do
    rig ← newRig
    gate ← newDisarmedGate
    withRigServiceUsing rig smallConfig (gatedProbe (\case PointCaptured {} → True; _ → False) gate) $ \svc → (`finally` openGate gate) $ do
      -- both stated levels the lowest supported: the read's demand is empty, so it holds no model record, only its command slot and
      -- record charge
      lease ← openSpec svc ((generator rig) {genLowest = axisMinValue, genHighest = axisMinValue})
      replaced svc lease 1 (asking 0 [((0, 0, 5), Air, block "rock")]) >>= (`shouldBe` Right (answer 1 1 True))
      restIdle svc lease
      let held = (\rows → [(limitRowName r, limitRowCounted r) | r ← rows, limitRowName r `elem` ["command slots", "retained bank"]]) <$> inspectLimits svc
      idle ← held
      armGate gate
      surface ← okOf (surfaceAt svc lease (column 0 0))
      -- held in its look's preparation
      awaitReached gate
      disarmGate gate
      inspectInvariants svc `shouldReturn` []
      reading ← held
      reading `shouldNotBe` idle
      cancel svc (pendingRequest surface) `shouldReturn` CancelWon
      inspectInvariants svc `shouldReturn` []
      held `shouldReturn` reading
      -- its preparation ends: what it held goes at the owner's safe point
      openGate gate
      restIdle svc lease
      held `shouldReturn` idle
      settleChecks svc

  it "gives up the hand of a replacement a commit overtakes while its analysis is on a worker and its host withholds its outcome" $ do
    rig ← newRig
    storage ← H.newProbe
    -- the replacement's host is not yet eligible, so a later removal asking for no chunk takes the slot; once granted, it withholds
    -- the replacement's outcome from the publication of the removal's commit on, which overtakes it, before any outcome is announced
    first ← newHost False
    let withholds = Probe $ \case
          PointCommitted {} → atomically (writeTVar (hostEligible first) False)
          _ → pure ()
    withRigServicePort rig editConfig withholds (\port → port {spSeam = H.seamFor storage}) $ \svc → do
      (_, lease) ← openGenerated svc rig "main"
      (_, other) ← openGenerated svc rig "other"
      -- the replacement's chunk and the other arena's loaded first and their reveal chains done, so that only requests in hand
      -- analyse them again
      void (readCell svc lease (tile 0 0 20))
      void (readKnowledge svc other knownTile)
      restIdle svc lease
      restIdle svc other
      void (okOf (replaceWith svc (hostEndpoint svc Nothing first) lease (op 1) (asking 0 [((0, 0, 20), block "dirt", block "rock")])))
      -- the removal held at its first write
      writes ← H.addGateOnce storage (\case OpWriteAt {} → True; _ → False)
      flip finally (H.openGate writes >> releaseSky rig (column 0 0)) $ do
        later ← newHost True
        void (okOf (removeWith svc (hostEndpoint svc Nothing later) lease (tile 0 0 (-3)) Nothing))
        H.awaitReached writes 1
        -- while that commit is held, the replacement takes the hand: its analysis held on its worker
        holdSky rig (column 0 0)
        grant first
        awaitSkyHeld rig (column 0 0)
        analysed svc `shouldReturn` [1]
        -- the removal commits and overtakes it
        H.openGate writes
        void (waitFor (readTVar (hostSettled later) >>= check . not . null))
        settledOf later `shouldReturn` [Succeeded (ARemoved (RemoveAnswer (ArenaId 0) (Revision 1) True))]
        -- its hand is given up: once its analysis reports, a knowledge read of the other arena takes the hand and answers
        releaseSky rig (column 0 0)
        void (bounded (readKnowledge svc other knownTile))
        restIdle svc other
        analysed svc `shouldReturn` [0]
        settledOf first `shouldReturn` []
        grant first
        void (waitFor (readTVar (hostSettled first) >>= check . not . null))
        settledOf first `shouldReturn` [Failed StaleView]
        settleChecks svc

-- | Knowledge of a closed solid, and the ground restored, read once settled.
settledKnowledge ∷ Spec
settledKnowledge = do
  it "answers a knowledge read of a solid built and closed in at the highest stated level as the kernel does, recording no defect" $ do
    rig ← newRig
    withRigService rig closedConfig $ \svc → do
      lease ← openOver svc rig "main" flatWorld
      forM_ (zip [1 ..] closing) $ \(n, edits) →
        replaced svc lease n (asking (fromIntegral n - 1) edits) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
      -- the first read loads what it asks for and reveals; the second is compared
      void (readKnowledge svc lease middle)
      restIdle svc lease
      known ← readKnowledge svc lease middle
      generated ← chunksGenerated rig
      referenceWith flatWorld [[CellReplacement (tileOf at) observed final | (at, observed, final) ← edits] | edits ← closing] generated [middle] `shouldReturn` [known]
      settleChecks svc

  it "answers the ground again where a solid placed at a column's sky level is replaced by air, and the region stays edited" $ do
    rig ← newRig
    withRigService rig smallConfig $ \svc → do
      lease ← openSpec svc ((generator rig) {genLowest = 32})
      replaced svc lease 1 (asking 0 [((0, 0, 40), Air, block "dirt")]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [((0, 0, 40), block "dirt", Air)]) >>= (`shouldBe` Right (answer 2 2 True))
      cellValue <$> readCell svc lease (tile 0 0 40) `shouldReturn` Air
      surfaceOf svc lease (column 0 0) `shouldReturn` Just (35, "dirt")
      edited ← okOf (editedIn svc lease [RegionCoord 0 0 1]) >>= await svc >>= expectSuccess
      regionEdited edited (RegionCoord 0 0 1) `shouldBe` Just True
      settleChecks svc

-- ---------------------------------------------------------------------------
-- Worlds and cells

-- | Rock to level 40 under a sky at level 40, but for the column @(0, 0)@: a shaft of air from level 30 up, whose one way out is
-- its cell at level 39.
shaftWorld ∷ World
shaftWorld = World (const 40) $ \(RegionCoord x y z) lx ly → case z of
  0 | (x, y, lx, ly) == (0, 0, 0, 0) → [SolidStretch 30 Rock FullBlock]
  0 → [SolidStretch 32 Rock FullBlock]
  1 | (x, y, lx, ly) == (0, 0, 0, 0) → []
  1 → [SolidStretch 8 Rock FullBlock]
  _ → []

-- | Rock up to the highest stated level, 128, which is every column's sky level.
flatWorld ∷ World
flatWorld = World (const 128) (\_ _ _ → [SolidStretch 32 Rock FullBlock])

-- | A cell at the highest stated level of 'flatWorld', over its ground.
middle ∷ TileCoord
middle = tile 5 5 128

-- | Solids placed at 'middle', on its four sides and on top of it, two to a replacement.
closing ∷ [[Edit]]
closing =
  [ [((5, 5, 128), Air, block "rock"), ((4, 5, 128), Air, block "rock")]
  , [((6, 5, 128), Air, block "rock"), ((5, 4, 128), Air, block "rock")]
  , [((5, 6, 128), Air, block "rock"), ((5, 5, 129), Air, block "rock")]
  ]

-- ---------------------------------------------------------------------------
-- Limits and readings

-- | The rig's limits ('generatedSpec') with an extent of whole regions, which the cells around 'middle' lie in, over a resident bank
-- that holds every chunk the example loads.
closedConfig ∷ Config
closedConfig = configOf ((generatedSpec 2 0) {specExtentX = 16, specExtentY = 16}) (16 * 1024 * 1024)

-- | An arena over a generator: the built-by-hand and restored examples state the lowest level 32, so that a surface read's demand,
-- from the level under it to the sky level, is two regions, as the rig's queries are ('smallConfig').
openSpec ∷ Service → GeneratorSpec Mat → IO ArenaLease
openSpec svc given = do
  client ← okOf (registerClient svc)
  okOf (openGeneratedArena svc client "main" given) >>= await svc >>= expectSuccess

-- | What the built-by-hand example reads: the cells it placed, the built column's levels 34 to 43, and the surfaces of both columns.
built ∷ Service → ArenaLease → IO ([Cell], [(Integer, Integer, Maybe String)], [Maybe (Integer, String)])
built svc lease = do
  cells ← mapM (fmap cellValue . readCell svc lease) [tile 0 0 40, tile 0 0 41, tile 1 0 128]
  runs ← runsOf <$> readColumn svc lease (column 0 0) (range 34 44)
  surfaces ← mapM (surfaceOf svc lease) [column 0 0, column 1 0]
  pure (cells, runs, surfaces)
