-- | The conditional corner edit through the live arena ('narrowAt', 'narrowWith'): what a narrowing
-- publishes and refuses, how it settles against another edit, a cancellation and a storage failure,
-- and that every read of the arena (a cell, a column, a surface, a resident snapshot, a regional
-- copy, knowledge and a reload after eviction) answers the one committed cell at its revision.
--
-- Every example decides its race by a gate or a grant, never by a delay, and asserts the outcome
-- (the cell, the revision, the settlement), never the order or number of steps behind it.
module Test.TerrainRuntime.Narrowing
  ( family
  , settledEdits
  , racing
  , reloaded
  , failedStaging
  , taggedRuns
  ) where

import Control.Concurrent.STM
import Control.Monad (foldM, forM_, void, when)
import qualified Data.ByteString.Short as SBS
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, CornerFill (..), mkCornerCell, mkMaterialId, mkZRange)
import Hetoimasia.Terrain.Changes (ChangeRun (..), Replacement (..), narrowedCell)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, decomposeTile)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Palette (emptyPalette, internMaterial)
import Hetoimasia.Terrain.Query (Occupied, Run (..), mkOccupied, occupiedLevel)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..), modelJobs, modelRegions, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (packTerrain, regionEntryBytes, shortBytes, terrainRunBytes, unpackTerrain, worstExactRegionBytes, worstRegionBytes)
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, placeCells, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.RevealChain (restIdle)
import qualified Test.TerrainRuntime.Storage.Harness as H

-- | Stone to level 31 and soil from 32 to 39 in every column, a material boundary on a region seam, stated by a function from level 0
-- up, stone being the named material below. The sky is from level 40, and from level 6 in column (0, 0), whose surface is level 5. It
-- has no slope.
narrowGround ∷ GeneratorSpec Ground
narrowGround =
  groundSpec
    { genLowest = 0
    , genHighest = 40
    , genSkyLevel = \c → if c == column 0 0 then 6 else 40
    , genChunk = \(RegionCoord rx ry rz) lx ly → case (rz, (rx, ry, lx, ly) == (0, 0, 0, 0)) of
        (0, True) → [SolidStretch 6 Stone FullBlock]
        (0, False) → [SolidStretch 32 Stone FullBlock]
        (1, False) → [SolidStretch 8 Soil FullBlock]
        _ → []
    }

-- | 'narrowGround' with a slope at (2, 0, 0), two opposite corners raised: mask 5. (1, 0, 0) beside it is a full block.
slopedGround ∷ GeneratorSpec Ground
slopedGround =
  narrowGround
    { genChunk = \here@(RegionCoord rx ry rz) lx ly →
        if (rx, ry, rz, lx, ly) == (0, 0, 0, 2, 0) then [SolidStretch 1 Stone SaddleNWSE, SolidStretch 31 Stone FullBlock] else genChunk narrowGround here lx ly
    }

type At = (Integer, Integer, Integer)

tileOf ∷ At → TileCoord
tileOf (x, y, z) = tile x y z

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

-- | The cell a narrowing of an observed cell leaves.
left ∷ Cell → Int → Cell
left observed target = fromMaybe (error "not a narrowing") (narrowedCell observed (mask target))

cellNow ∷ Service → ArenaLease → At → IO Cell
cellNow svc lease at = cellValue <$> readCell svc lease (tileOf at)

narrow ∷ Service → ArenaLease → At → Cell → Int → Maybe Precondition → IO (Either Settlement RemoveAnswer)
narrow svc lease at observed target precondition = okOf (narrowAt svc lease (tileOf at) observed (mask target) precondition) >>= await svc

-- | The surface of a column, at its revision.
topOf ∷ Service → ArenaLease → Column → IO (Revision, Maybe Occupied)
topOf svc lease c = (\answer → (surfaceRevision answer, surfaceTop answer)) <$> (okOf (surfaceAt svc lease c) >>= await svc >>= expectSuccess)

-- | Wait until discovery and reclamation have drained and the owner's backed work is at rest, so a read of the content and of
-- the knowledge are of one pair of revisions.
quiet' ∷ Service → ArenaLease → IO ()
quiet' svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= \st →
    check (statusDiscovery st == DiscoveryIdle && statusPendingReclaimBytes st == 0)
  backedAtRestSTM svc >>= check

-- | Wait until the work an arena's reveal chain goes on with after a load or an edit has run out, the chunks it asks for included.
chainIdle ∷ Service → ArenaLease → IO ()
chainIdle svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery
  inspectModelSTM svc >>= check . null . modelJobs

-- | Everything a client can read of one cell and of the region holding it, at one version.
data Seen = Seen
  { seenCell ∷ (Revision, Cell)
  , seenColumn ∷ (Revision, [Cell])
  , seenResident ∷ (Revision, SnapshotCell)
  , seenRegional ∷ (Revision, RegionPart Cell)
  , seenRegionalKnowledge ∷ (Revision, RegionPart D.CellKnowledge)
  , seenKnowledge ∷ (Revision, D.CellKnowledge)
  }

-- | 'Seen' of a cell once its ground is in. The reads load the chunks of the cell's region and of those across its faces, and a load can
-- advance what is known, so the region's knowledge is read and a copy of it taken and released first, and the arena's reveal chain runs
-- out before the reads that are kept.
views ∷ Service → ArenaLease → At → IO Seen
views svc lease at@(x, y, z) = do
  let here = tileOf at
      (held, _) = decomposeTile here
  void (okOf (knowledgeAt svc lease here) >>= await svc >>= expectSuccess)
  withRegionSnapshot svc lease [held] (either (fail . show) (const (pure ()))) >>= either (fail . show) pure
  quiet' svc lease
  restIdle svc lease
  found ← readCell svc lease here
  runs ← okOf (columnAt svc lease (column x y) (range z (z + 1))) >>= await svc >>= expectSuccess
  resident ← withSnapshot svc lease [held] (\snapshot → pure (snapshotRevision snapshot, snapshotCell snapshot here)) >>= either (fail . show) pure
  knowledge ← okOf (knowledgeAt svc lease here) >>= await svc >>= expectSuccess
  regional ← withRegionSnapshot svc lease [held] (\case
    Right snapshot → pure (regionSnapshotContentRevision snapshot, regionCell snapshot here, regionSnapshotKnowledgeRevision snapshot, regionCellKnowledge snapshot here)
    Left settlement → fail (show settlement)) >>= either (fail . show) pure
  let (content, regionalCell, knowledgeRev, regionalKnowledge) = regional
  pure
    Seen
      { seenCell = (cellRevision found, cellValue found)
      , seenColumn = (columnRevision runs, [cell | Run _ cell ← columnAnswerRuns runs])
      , seenResident = resident
      , seenRegional = (content, regionalCell)
      , seenRegionalKnowledge = (knowledgeRev, regionalKnowledge)
      , seenKnowledge = (knowledgeRevision knowledge, knowledgeValue knowledge)
      }

-- | Every read answers the cell at the content revision, and the regional knowledge is the direct knowledge at the same knowledge revision.
agree ∷ Seen → Word64 → Cell → Expectation
agree found revision expected = do
  seenCell found `shouldBe` (Revision revision, expected)
  seenColumn found `shouldBe` (Revision revision, [expected])
  seenResident found `shouldBe` (Revision revision, Known expected)
  seenRegional found `shouldBe` (Revision revision, PartReady expected)
  seenRegionalKnowledge found `shouldBe` (fst (seenKnowledge found), PartReady (snd (seenKnowledge found)))

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "A conditional corner edit through the live arena"

-- | Edits and refusals read once their outcome is settled, on an idle service.
settledEdits ∷ Spec
settledEdits = do
  it "takes a full cell to air in four accepted edits, each answered by every read at its revision" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 5)
      cellMaterial full `shouldBe` Just ("stone", 15)
      (_, topBefore) ← topOf svc lease (column 0 0)
      level ← maybe (fail "no surface") (pure . occupiedLevel) topBefore
      agreeAll ← views svc lease (0, 0, 5)
      agree agreeAll 0 full
      let step (revision, observed) target = do
            answer ← narrow svc lease (0, 0, 5) observed target Nothing >>= expectSuccess
            answer `shouldBe` RemoveAnswer (ArenaId 0) (Revision (revision + 1)) True
            let now = left observed target
            found ← views svc lease (0, 0, 5)
            agree found (revision + 1) now
            -- the surface follows the cell: the narrowed cell is still the column's top, and the air one is not
            (surfaceRev, top) ← topOf svc lease (column 0 0)
            surfaceRev `shouldBe` Revision (revision + 1)
            case mkOccupied level now of
              Just occupied → top `shouldBe` Just occupied
              Nothing → fmap occupiedLevel top `shouldNotBe` Just level
            pure (revision + 1, now)
      (revision, final) ← foldM step (0, full) [14, 12, 8, 0]
      (revision, final) `shouldBe` (4, Air)
      settleChecks svc

  it "narrows an intermediate corner cell in its own family and a cell across a material boundary, leaving every neighbour alone" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      corner ← cellNow svc lease (1, 0, 0)
      boundary ← cellNow svc lease (3, 0, 32)
      below ← cellNow svc lease (3, 0, 31)
      side ← cellNow svc lease (0, 0, 4)
      cellMaterial boundary `shouldBe` Just ("soil", 15)
      narrow svc lease (1, 0, 0) corner 7 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      agreeCorner ← views svc lease (1, 0, 0)
      agree agreeCorner 1 (left corner 7)
      -- an intermediate mask narrows again, to another intermediate mask
      narrow svc lease (1, 0, 0) (left corner 7) 3 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      narrow svc lease (3, 0, 32) boundary 14 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 3) True))
      agreeBoundary ← views svc lease (3, 0, 32)
      agree agreeBoundary 3 (left boundary 14)
      -- the stone beside the soil across the seam, and the other columns, keep what they held
      views svc lease (3, 0, 31) >>= \found → agree found 3 below
      views svc lease (0, 0, 4) >>= \found → agree found 3 side
      views svc lease (1, 0, 0) >>= \found → agree found 3 (left (left corner 7) 3)
      settleChecks svc

  it "settles a duplicate, a changed observation and a stale pick as stale_view, and refuses what is no narrowing" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 3)
      soil ← cellNow svc lease (3, 0, 32)
      slope ← cellNow svc lease (2, 0, 0)
      first' ← narrow svc lease (0, 0, 3) full 14 Nothing >>= expectSuccess
      first' `shouldBe` RemoveAnswer (ArenaId 0) (Revision 1) True
      -- the same request again, the cell as it was, another material and another mask are no longer the cell
      narrow svc lease (0, 0, 3) full 14 Nothing >>= (`shouldBe` Left (Failed StaleView))
      narrow svc lease (0, 0, 3) full 12 Nothing >>= (`shouldBe` Left (Failed StaleView))
      narrow svc lease (0, 0, 4) soil 14 Nothing >>= (`shouldBe` Left (Failed StaleView))
      narrow svc lease (0, 0, 4) slope 4 Nothing >>= (`shouldBe` Left (Failed StaleView))
      -- a pick built from an earlier revision, or from another incarnation, is stale; the current one narrows
      narrow svc lease (0, 0, 4) full 14 (Just (Precondition (ArenaId 0) (Revision 0))) >>= (`shouldBe` Left (Failed StaleView))
      narrow svc lease (0, 0, 4) full 14 (Just (Precondition (ArenaId 9) (Revision 1))) >>= (`shouldBe` Left (Failed StaleView))
      unchanged ← views svc lease (0, 0, 4)
      agree unchanged 1 full
      narrow svc lease (0, 0, 4) full 14 (Just (Precondition (ArenaId 0) (Revision 1))) >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      -- what is no narrowing is refused before anything is admitted: air, a corner solid of
      -- mask 0, a target that equals the observed corners and one that adds a corner; and exact corner contents in an
      -- arena not opened to accept them, though the target is a strict subset of theirs
      let material = case full of
            CornerSolid m _ → m
            other → error ("not a corner solid: " <> show other)
          exact = either (error . show) id (mkCornerCell [(NorthWest, material, FullCorner), (NorthEast, material, PartialCorner 3)])
          refused observed target = refusedWith <$> narrowAt svc lease (tileOf (0, 0, 2)) observed (mask target) Nothing
      forM_ [(Air, 14), (slope, 14), (CornerSolid material (mask 0), 14), (full, 15), (left full 12, 12), (left full 12, 14), (exact, 1)] $ \(observed, target) →
        refused observed target >>= (`shouldSatisfy` \r → case r of Just (RefusedInvalid _) → True; _ → False)
      -- any live lease of the arena may narrow, an attached one included
      other ← okOf (registerClient svc)
      attached ← okOf (attachArena svc other "main") >>= await svc >>= expectSuccess
      narrow svc attached (0, 0, 2) full 8 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 3) True))
      -- the refusals and the stale settlements changed nothing
      final ← views svc lease (0, 0, 2)
      agree final 3 (left full 8)
      settleChecks svc

  it "keeps the material and fill of every corner a narrowing leaves in an arena that accepts exact corner contents, down to air, and settles any other observation stale" $
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      let named name = either (error . show) id (mkMaterialId name)
          cornersOf = either (error . show) id . mkCornerCell
          (here, beside) = ((0, 0, 3), (0, 0, 4))
          narrowed revision = Right (RemoveAnswer (ArenaId 0) (Revision revision) True)
          stale = Left (Failed StaleView)
          three = cornersOf [(NorthWest, named "ash", PartialCorner 1), (NorthEast, named "clay", PartialCorner 5), (SouthEast, named "slate", PartialCorner 9)]
      soil ← cellNow svc lease here
      placeCells svc lease 1 [(here, soil, fourCorners 1), (beside, soil, fourCorners 2)]
      -- one corner's fill, the ordinary cell it replaced, and a material the arena does not hold in one corner
      forM_ [fourCorners 2, soil, cornersOf [(NorthWest, named "ash", PartialCorner 1), (NorthEast, named "granite", PartialCorner 5)]] $ \observed →
        narrow svc lease here observed 1 Nothing >>= (`shouldBe` stale)
      narrow svc lease here (fourCorners 1) 7 (Just (Precondition (ArenaId 0) (Revision 0))) >>= (`shouldBe` stale)
      refusedWith <$> narrowAt svc lease (tileOf here) (fourCorners 1) (mask 15) Nothing >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      narrow svc lease here (fourCorners 1) 7 (Just (Precondition (ArenaId 0) (Revision 1))) >>= (`shouldBe` narrowed 2)
      views svc lease here >>= \found → agree found 2 three
      -- a narrowing of what is left compares that; the last corner cleared, and a whole cell removed, leave air
      narrow svc lease here (fourCorners 1) 1 Nothing >>= (`shouldBe` stale)
      narrow svc lease here three 4 Nothing >>= (`shouldBe` narrowed 3)
      cellNow svc lease here >>= (`shouldBe` cornersOf [(SouthEast, named "slate", PartialCorner 9)])
      narrow svc lease here (cornersOf [(SouthEast, named "slate", PartialCorner 9)]) 0 Nothing >>= (`shouldBe` narrowed 4)
      void (removeCell' svc lease (tileOf beside))
      mapM (cellNow svc lease) [here, beside] >>= (`shouldBe` [Air, Air])
      -- the one receipt is the replacement's
      atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` Just (1, 0))
      settleChecks svc

-- | Edits overtaken, staged together, withheld by their host, cancelled against their commit, or read beside held copies.
racing ∷ Spec
racing = do
  forM_ [("without a revision guard", False), ("with a revision guard", True)] $ \(label, guarded') →
    it ("recomputes a narrowing an unrelated edit overtook " <> label) $
      withService defaultConfig $ \svc → do
        (_, lease) ← openSloped svc
        full ← cellNow svc lease (0, 0, 3)
        host ← newHost False
        let pick = if guarded' then Just (Precondition (ArenaId 0) (Revision 0)) else Nothing
        request ← okOf (narrowWith svc (hostEndpoint svc Nothing host) lease (tileOf (0, 0, 3)) full (mask 14) pick)
        waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
        -- staged as a change, and not yet published
        atomically (stagedEditEffect svc request) `shouldReturn` Just StagedAdvances
        atomically (stagedRemovalChanges svc request) `shouldReturn` Just True
        removed ← removeCell' svc lease (tile 5 5 5)
        removeRevision removed `shouldBe` Revision 1
        -- a guard the arena has moved past settles when the overtaking edit commits: the host is not yet eligible, so nothing of the
        -- narrowing can have been planned or written
        when guarded' $
          waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s) >>= (`shouldBe` [Failed StaleView])
        grant host
        settled ← waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s)
        if guarded'
          then do
            settled `shouldBe` [Failed StaleView]
            found ← views svc lease (0, 0, 3)
            agree found 1 full
          else do
            settled `shouldBe` [Succeeded (ANarrowed (RemoveAnswer (ArenaId 0) (Revision 2) True))]
            found ← views svc lease (0, 0, 3)
            agree found 2 (left full 14)
        settleChecks svc

  it "commits two narrowings of one cell in admission order, the second observing what the first leaves, though both were prepared before the first published" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 3)
      hostA ← newHost False
      hostB ← newHost False
      _ ← okOf (narrowWith svc (hostEndpoint svc Nothing hostA) lease (tileOf (0, 0, 3)) full (mask 14) Nothing)
      _ ← okOf (narrowWith svc (hostEndpoint svc Nothing hostB) lease (tileOf (0, 0, 3)) (left full 14) (mask 12) Nothing)
      -- both are staged against the full cell, before either is eligible: the second has not seen the first's edit
      waitFor (readTVar (hostReady hostA) >>= \n → check (n >= 1))
      waitFor (readTVar (hostReady hostB) >>= \n → check (n >= 1))
      -- both are eligible at once, so admission order alone decides
      atomically (writeTVar (hostEligible hostA) True >> writeTVar (hostEligible hostB) True)
      settledA ← waitFor (readTVar (hostSettled hostA) >>= \s → if null s then retry else pure s)
      settledB ← waitFor (readTVar (hostSettled hostB) >>= \s → if null s then retry else pure s)
      (settledA, settledB)
        `shouldBe` ( [Succeeded (ANarrowed (RemoveAnswer (ArenaId 0) (Revision 1) True))]
                   , [Succeeded (ANarrowed (RemoveAnswer (ArenaId 0) (Revision 2) True))]
                   )
      found ← views svc lease (0, 0, 3)
      agree found 2 (left (left full 14) 12)
      settleChecks svc

  it "settles stale_view for a narrowing whose cell an earlier edit changed while it waited" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 3)
      host ← newHost False
      _ ← okOf (narrowWith svc (hostEndpoint svc Nothing host) lease (tileOf (0, 0, 3)) full (mask 14) Nothing)
      waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- the same cell is narrowed first, by another request
      narrow svc lease (0, 0, 3) full 12 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      -- a narrowing staged against a cell that is no longer the observed one, its host not yet eligible, is stale: neither a change
      -- nor the unchanged success of a removal of air
      mismatched ← newHost False
      stale ← okOf (narrowWith svc (hostEndpoint svc Nothing mismatched) lease (tileOf (0, 0, 3)) full (mask 8) Nothing)
      waitFor (readTVar (hostReady mismatched) >>= \n → check (n >= 1))
      atomically (stagedEditEffect svc stale) `shouldReturn` Just StagedStale
      settledOf mismatched `shouldReturn` []
      grant mismatched
      waitFor (readTVar (hostSettled mismatched) >>= \s → if null s then retry else pure s) >>= (`shouldBe` [Failed StaleView])
      grant host
      settled ← waitFor (readTVar (hostSettled host) >>= \s → if null s then retry else pure s)
      settled `shouldBe` [Failed StaleView]
      found ← views svc lease (0, 0, 3)
      agree found 1 (left full 12)
      settleChecks svc

  it "lets a host that cannot publish the next revision still receive stale_view for a duplicate, and withholds a genuine change" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 3)
      narrow svc lease (0, 0, 3) full 14 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      -- the host's largest representable revision is 1: it grants an edit that advances the arena only while revision 2 would fit
      let ceiling' = 1 ∷ Integer
          ceilingHost = do
            host ← newHost False
            requestVar ← newTVarIO Nothing
            let eligible = readTVar requestVar >>= \case
                  Nothing → pure False
                  Just request → stagedEditEffect svc request >>= \case
                    Just StagedAdvances → pure (2 <= ceiling')
                    Just _ → pure True
                    Nothing → pure False
            pure (host, requestVar, (hostEndpoint svc Nothing host) {endpointEligible = eligible})
      (duplicateHost, duplicateVar, duplicateEndpoint) ← ceilingHost
      (changeHost, changeVar, changeEndpoint) ← ceilingHost
      duplicate ← okOf (narrowWith svc duplicateEndpoint lease (tileOf (0, 0, 3)) full (mask 14) Nothing)
      atomically (writeTVar duplicateVar (Just duplicate))
      genuine ← okOf (narrowWith svc changeEndpoint lease (tileOf (0, 0, 3)) (left full 14) (mask 12) Nothing)
      atomically (writeTVar changeVar (Just genuine))
      -- the duplicate settles stale_view with no revision to publish
      waitFor (readTVar (hostSettled duplicateHost) >>= \s → if null s then retry else pure s) >>= (`shouldBe` [Failed StaleView])
      -- the change needs revision 2 and is withheld: it is neither committed nor settled, and a cancellation still wins
      waitFor (readTVar (hostReady changeHost) >>= \n → check (n >= 1))
      atomically (stagedEditEffect svc genuine) `shouldReturn` Just StagedAdvances
      settledOf changeHost `shouldReturn` []
      cancel svc genuine >>= (`shouldBe` CancelWon)
      settledOf changeHost `shouldReturn` [Cancelled]
      found ← views svc lease (0, 0, 3)
      agree found 1 (left full 14)
      settleChecks svc

  describe "cancellation against publication" $ do
    it "leaves the cell and the revision when the cancellation wins before the commit" $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\p → case p of PointBeforeCommit _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openSloped svc
        full ← cellNow svc lease (0, 0, 3)
        armGate gate
        host ← newHost True
        request ← okOf (narrowWith svc (hostEndpoint svc (Just lease) host) lease (tileOf (0, 0, 3)) full (mask 14) Nothing)
        awaitReached gate
        cancel svc request >>= (`shouldBe` CancelWon)
        openGate gate
        settledOf host `shouldReturn` [Cancelled]
        found ← views svc lease (0, 0, 3)
        agree found 0 full
        settleChecks svc

    it "answers already settled, and the edit stands, when the commit wins" $ do
      gate ← newDisarmedGate
      withGatedService defaultConfig alwaysAdmitting (\p → case p of PointCommitted _ _ → True; _ → False) gate $ \svc → do
        (_, lease) ← openSloped svc
        full ← cellNow svc lease (0, 0, 3)
        armGate gate
        host ← newHost True
        request ← okOf (narrowWith svc (hostEndpoint svc (Just lease) host) lease (tileOf (0, 0, 3)) full (mask 14) Nothing)
        awaitReached gate
        cancel svc request >>= (`shouldBe` AlreadySettled)
        openGate gate
        settledOf host `shouldReturn` [Succeeded (ANarrowed (RemoveAnswer (ArenaId 0) (Revision 1) True))]
        found ← views svc lease (0, 0, 3)
        agree found 1 (left full 14)
        settleChecks svc

  it "holds a resident snapshot and a taken regional copy on the cell they were taken at, while fresh reads answer the narrowed one" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      full ← cellNow svc lease (0, 0, 3)
      let here = tileOf (0, 0, 3)
          (held, _) = decomposeTile here
      quiet' svc lease
      outcome ← withRegionSnapshot svc lease [held] $ \case
        Left settlement → fail (show settlement)
        Right oldRegional → withSnapshot svc lease [held] $ \oldResident → do
          narrow svc lease (0, 0, 3) full 14 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
          regionSnapshotContentRevision oldRegional `shouldBe` Revision 0
          regionCell oldRegional here `shouldBe` PartReady full
          snapshotCell oldResident here `shouldBe` Known full
          fresh ← views svc lease (0, 0, 3)
          agree fresh 1 (left full 14)
      either (\refused → fail (show refused)) (either (\refused → fail (show refused)) pure) outcome
      settleChecks svc

-- | The narrowed cell read again from the store.
reloaded ∷ Spec
reloaded =
  it "answers the narrowed cell after repeated eviction and reload from the arena's store" $
    withService (tightGroundConfig (2, 1, 2) 2 4096) $ \svc → do
      (_, lease) ← openFunction svc
      corner ← cellNow svc lease (1, 0, 0)
      full ← cellNow svc lease (0, 0, 1)
      narrow svc lease (1, 0, 0) corner 7 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      narrow svc lease (0, 0, 1) full 14 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 2) True))
      -- the chunks the reveal chain loads across the faces the edits opened are in before the pressure begins
      chainIdle svc lease
      let (held, _) = decomposeTile (tileOf (0, 0, 1))
          -- each in a region of its own between the stated levels, so each holds its chunk: with the edited one they overfill the bank
          others = [(x, y, z) | z ← [0, 32], y ← [0, 16, -16], x ← [16, 32, -16, 48, -32, 64, -48, 80]]
          press [] = pure False
          press (at : rest) = do
            _ ← cellNow svc lease at
            resident ← any ((== held) . regionCoord) . modelRegions <$> inspectModel svc
            if resident then press rest else pure True
          check' = do
            c ← readCell svc lease (tile 1 0 0)
            f ← readCell svc lease (tile 0 0 1)
            (cellValue c, cellValue f, cellRevision c, cellRevision f) `shouldBe` (left corner 7, left full 14, Revision 2, Revision 2)
            -- the reloaded resident detail itself, not only the answers read from the store's runs
            resident ← withSnapshot svc lease [held] (\snapshot → pure (snapshotRevision snapshot, snapshotCell snapshot (tile 1 0 0), snapshotCell snapshot (tile 0 0 1)))
            resident `shouldBe` Right (Revision 2, Known (left corner 7), Known (left full 14))
      forM_ [1 ∷ Int, 2] $ \_ → do
        evicted ← press others
        evicted `shouldBe` True
        check'
      settleChecks svc

-- | A staging read that fails on a storage worker.
failedStaging ∷ Spec
failedStaging =
  it "leaves the old version observable when the staging read fails" $ do
    probe ← H.newProbe
    withServiceSeam quiet defaultConfig alwaysAdmitting noProbe (H.seamFor probe) $ \svc → do
      (_, lease) ← openFunction svc
      full ← cellNow svc lease (0, 0, 3)
      other ← cellNow svc lease (0, 0, 4)
      -- history in the store, so the next staging reads a page; that read comes back short
      narrow svc lease (0, 0, 4) other 14 Nothing >>= (`shouldBe` Right (RemoveAnswer (ArenaId 0) (Revision 1) True))
      -- the setup's own reveal chain and reclamation have drained, so the fault is met by the target's staging read alone
      quiet' svc lease
      H.addRule probe 1 (\case OpReadAt {} → True; _ → False) H.ZeroBytes
      narrow svc lease (0, 0, 3) full 14 Nothing >>= (`shouldSatisfy` \case Left (Failed (StorageFailed (FaultIntegrity _))) → True; _ → False)
      -- the committed version is what every read still says: the failed edit left no trace of itself
      kept ← cellNow svc lease (0, 0, 3)
      kept `shouldBe` full
      cellNow svc lease (0, 0, 4) >>= (`shouldBe` left other 14)
      view ← inspectArena svc lease >>= maybe (fail "arena vanished") pure
      viewRevision view `shouldBe` Revision 1
      settleChecks svc

-- | The tagged runs of a delivered copy, and the pure packing of a region's terrain.
taggedRuns ∷ Spec
taggedRuns = do
  it "gives a regional copy the tagged runs of the arena's replacements" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openSloped svc
      corner ← cellNow svc lease (1, 0, 0)
      full ← cellNow svc lease (0, 0, 3)
      void (narrow svc lease (1, 0, 0) corner 7 Nothing)
      void (narrow svc lease (0, 0, 3) full 0 Nothing)
      removed ← removeCell' svc lease (tile 2 0 1)
      removeRevision removed `shouldBe` Revision 3
      quiet' svc lease
      let (held, _) = decomposeTile (tile 0 0 0)
      withRegionSnapshot svc lease [held] (\case
        Left settlement → fail (show settlement)
        Right snapshot →
          regionTerrain snapshot held
            `shouldBe` PartReady
              [ (column 0 0, range 3 4, Tagged ReplaceAir)
              , (column 1 0, range 0 1, Tagged (ReplaceMask (mask 7)))
              , (column 2 0, range 1 2, Tagged ReplaceAir)
              ]) >>= either (\refused → fail (show refused)) pure
      settleChecks svc

  describe "the packed terrain of a region" $ do
    let pal = either (error . show) snd (internMaterial (either (error . show) id (mkMaterialId "slab")) emptyPalette)
        slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (mask 9)
        kinds z = if even z then D.BodyExact slab else if z `mod` 4 == 1 then D.BodyAir else D.BodyMask (mask 8)
    it "round-trips runs of every kind, one for every level of a column, in any order" $ do
      let held = region 0 0 0
          alternating = [(column 3 4, toInteger z, toInteger z + 1, kinds z) | z ← [0 .. 31 ∷ Int]]
          shaft = [(column 0 0, 4, 9, D.BodyMask (mask 14))]
          retained body = fromMaybe (error "a run that changes a cell") (D.bodyRetained body)
          packed = packTerrain pal held [(c, fromInteger lo, fromInteger hi, body) | (c, lo, hi, body) ← reverse (alternating <> shaft)]
      -- a column's runs ascend, and the columns follow in the order of their place in the region
      fmap (fmap (\found → [(c, tag) | (c, _, tag) ← found]) . unpackTerrain pal held) packed
        `shouldBe` Just (Just [(c, retained body) | (c, _, _, body) ← shaft <> alternating])
      -- a run that only names a void changes no cell and is not packed
      fmap (fmap length . unpackTerrain pal held) (packTerrain pal held [(column 1 1, 2, 5, D.BodySource)]) `shouldBe` Just (Just 0)
      -- a tag past an exact cell, a cell the palette does not assign, air as a cell, a truncated cell
      unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 17]) `shouldBe` Nothing
      unpackTerrain pal held (SBS.pack [0, 2, 0, 1, 1]) `shouldBe` Nothing
      unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 16, 0x01, 0x00, 0x2f]) `shouldBe` Nothing
      unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 16, 0x00, 0x00, 0x00]) `shouldBe` Nothing
      -- the retired side family: every clear-tag word at palette index 1 is refused, and the same low bits with the tag set are corners
      forM_ [0x10 .. 0x1f] $ \w → unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 16, 0x00, 0x00, w]) `shouldBe` Nothing
      let full = CornerSolid (either (error . show) id (mkMaterialId "slab")) (mask 15)
      packTerrain pal held [(column 0 0, 0, 1, D.BodyExact full)] `shouldBe` Just (SBS.pack [0, 1, 0, 1, 16, 0x01, 0x00, 0x1f])
      let lowest = either (error . show) id (mkZRange 0 1)
          retainedFull = fromMaybe (error "a run that changes a cell") (D.bodyRetained (D.BodyExact full))
      unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 16, 0x01, 0x00, 0x1f]) `shouldBe` Just [(column 0 0, lowest, retainedFull)]
      unpackTerrain pal held (SBS.pack [0, 1, 0, 1, 16, 0x00, 0x00]) `shouldBe` Nothing
      -- a run that is empty, or ends beyond the region's 32 levels, is not a region's
      unpackTerrain pal held (SBS.pack [0, 1, 5, 5, 0]) `shouldBe` Nothing
      unpackTerrain pal held (SBS.pack [0, 1, 31, 33, 0]) `shouldBe` Nothing
      fmap length (unpackTerrain pal held (SBS.pack [0, 1, 31, 32, 0])) `shouldBe` Just 1
    it "carries exact corner contents under a tag of their own, eight bytes of four lanes, and refuses every malformed one" $ do
      let held = region 0 0 0
          names = ["slab", "ash", "clay", "slate"]
          material' name = either (error . show) id (mkMaterialId name)
          wide = foldl' (\p name → either (error . show) snd (internMaterial (material' name) p)) emptyPalette names
          corners fill = either (error . show) id (mkCornerCell [(NorthWest, material' "ash", FullCorner), (NorthEast, material' "clay", PartialCorner fill), (SouthEast, material' "slate", PartialCorner 15)])
          runs = [(column 1 2, z, z + 1, D.BodyExact (corners (1 + fromInteger z `mod` 15))) | z ← [0 .. 31]]
          packed = packTerrain wide held [(c, fromInteger lo, fromInteger hi, body) | (c, lo, hi, body) ← runs]
          packedRun lanes = unpackTerrain wide held (SBS.pack ([0, 1, 4, 5, 17] <> lanes))
      -- each is a run of its own, whichever corner's fill it differs in, in eleven bytes
      fmap SBS.length packed `shouldBe` Just (2 + 32 * 11)
      fmap (unpackTerrain wide held) packed `shouldBe` Just (Just [(c, range lo hi, fromMaybe (error "changes a cell") (D.bodyRetained body)) | (c, lo, hi, body) ← runs])
      -- the lanes SW, SE, NE, NW, high byte first: an index in the low 12 bits and a fill above them, zero of both an open corner
      fmap (map (\(_, _, run) → run)) (packedRun [0x00, 0x00, 0xf0, 0x04, 0x50, 0x03, 0x00, 0x02]) `shouldBe` Just [fromMaybe (error "changes a cell") (D.bodyRetained (D.BodyExact (corners 5)))]
      -- no corner, a fill of no material, a material the palette does not assign, one full material (an ordinary cell's), and a cut cell
      forM_ [replicate 8 0, [0, 0, 0, 0, 0x50, 0, 0, 2], [0, 0, 0, 0, 0, 5, 0, 2], [0, 0, 0, 0, 0x0f, 0xff, 0, 2], [0, 0, 0, 0, 0, 2, 0, 2], [0, 0xf0, 4, 0x50, 3, 0, 2]] $ \lanes →
        (lanes, packedRun lanes) `shouldBe` (lanes, Nothing)
    it "has no packed form for an exact cell of a material the palette does not assign" $ do
      let iceCell = CornerSolid (either (error . show) id (mkMaterialId "ice")) (mask 9)
      packTerrain pal (region 0 0 0) [(column 0 0, 0, 1, D.BodyExact iceCell)] `shouldBe` Nothing
    it "is bounded by what a snapshot reserves for a region, at one run for every level of every column" $ do
      let held = region 0 0 0
          worst = [(column x y, toInteger z, toInteger z + 1, kinds z) | x ← [0 .. 15], y ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
          packed = fromMaybe (error "a worst-case region packs") (packTerrain pal held [(c, fromInteger lo, fromInteger hi, body) | (c, lo, hi, body) ← worst])
          knowledgeWorst = shortBytes (2 + 256 * (1 + 2 * 32) + 256)
      -- a run for every level of every column: an exact cell, a mask or air
      fmap length (unpackTerrain pal held packed) `shouldBe` Just (256 * 32)
      regionEntryBytes + shortBytes (SBS.length packed) + knowledgeWorst `shouldSatisfy` (<= worstRegionBytes)
      -- and the widest part, every level an exact cell, is what the reservation counts
      let widest = [(column x y, toInteger z, toInteger z + 1, D.BodyExact slab) | x ← [0 .. 15], y ← [0 .. 15], z ← [0 .. 31 ∷ Int]]
          packedWidest = fromMaybe (error "a widest region packs") (packTerrain pal held [(c, fromInteger lo, fromInteger hi, body) | (c, lo, hi, body) ← widest])
      SBS.length packedWidest `shouldBe` 256 * (2 + terrainRunBytes * 32)
      regionEntryBytes + shortBytes (SBS.length packedWidest) + knowledgeWorst `shouldBe` worstRegionBytes
      -- where cells may hold exact corner contents, every level may hold some
      let mixed = either (error . show) id (mkCornerCell [(NorthWest, either (error . show) id (mkMaterialId "slab"), PartialCorner 3)])
          packedMixed = fromMaybe (error "a widest region packs") (packTerrain pal held [(c, fromInteger lo, fromInteger hi, D.BodyExact mixed) | (c, lo, hi, _) ← widest])
      SBS.length packedMixed `shouldBe` 256 * (2 + 11 * 32)
      regionEntryBytes + shortBytes (SBS.length packedMixed) + knowledgeWorst `shouldBe` worstExactRegionBytes
      worstExactRegionBytes `shouldBe` 107792

-- | A client with a named arena over 'slopedGround'.
openSloped ∷ Service → IO (Client, ArenaLease)
openSloped svc = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client "main" slopedGround) >>= await svc >>= expectSuccess
  pure (client, lease)

-- | The same over 'narrowGround'.
openFunction ∷ Service → IO (Client, ArenaLease)
openFunction svc = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArena svc client "main" narrowGround) >>= await svc >>= expectSuccess
  pure (client, lease)
