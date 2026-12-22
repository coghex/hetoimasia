-- | Conditional replacements through the production service: one or two observed cells published in one settlement, whether
-- or not placing solid could sever a way through, and replayed from their receipts.
--
-- Every race is decided by a gate or a grant, never by a delay, and every example asserts outcomes. The one wait that is
-- not a gate is for discovery, or a function arena's reveal chain, to drain: before knowledge beyond the changed cells is read,
-- and before a fault, a gate or a reading its work would disturb.
module Test.TerrainRuntime.Replacements
  ( family
  , besideHeldRead
  , settledStale
  , contending

    -- * Shared with the replacements of a function arena
  , Edit
  , tileOf
  , op
  , asking
  , answer
  , replaced
  ) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM, forM_, unless, void, when)
import Data.List (nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Coordinate (TileCoord, axisValue, decomposeTile)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Query (Run (..), occupiedLevel)
import Hetoimasia.Terrain.Residency (ArenaId (..), LimitsSpec (..), Revision (..), modelJobs, modelRegions, regionBytes, regionCoord)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt
import Hetoimasia.Terrain.Runtime.Settlement
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (NativeOp (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (Errno (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), pageSizeW)
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Test.Hspec
import Test.TerrainRuntime.ExactCells (accepting, fourCorners, openAccepting, withMore)
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.RevealChain (restIdle)
import Test.TerrainRuntime.StagedReads (gallery)
import Test.TerrainRuntime.Usage (usageSTM)
import qualified Test.TerrainRuntime.Storage.Harness as H

type At = (Integer, Integer, Integer)

-- | A cell asked for: where, what the caller observed there and what it asks for.
type Edit = (At, Cell, Cell)

tileOf ∷ At → TileCoord
tileOf (x, y, z) = tile x y z

soil, fraction ∷ Cell
soil = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 15))
fraction = CornerSolid (either (error . show) id (mkMaterialId "soil")) (either (error . show) id (mkCornerMask 14))

-- | One corner, partly filled; and four materials of which the last corner's is one no arena here holds.
oneCorner, undeclaredCorner ∷ Cell
oneCorner = cornersOf [(NorthWest, "soil", PartialCorner 3)]
undeclaredCorner = cornersOf [(NorthWest, "ash", FullCorner), (NorthEast, "clay", FullCorner), (SouthEast, "slate", FullCorner), (SouthWest, "gravel", PartialCorner 2)]

cornersOf ∷ [(Corner, String, CornerFill)] → Cell
cornersOf corners = either (error . show) id (mkCornerCell [(corner, named name, fill) | (corner, name, fill) ← corners])
  where
    named ∷ String → MaterialId
    named = either (error . show) id . mkMaterialId

-- | Soil fills every column up to level 40 ('groundSpec'): 'source' is the top soil cell on one side of a
-- region seam, and 'yard' the air above the flat surface on the other.
source, yard ∷ At
source = (15, 0, 39)
yard = (16, 0, 40)

-- | The one way into the pit 'carveDoorway' digs: solid there leaves the cell below with no way out.
doorway ∷ At
doorway = (16, 0, 39)

-- | Move the source cell into the open yard, and into the doorway.
intoYard, intoDoorway ∷ [Edit]
intoYard = [(source, soil, Air), (yard, Air, soil)]
intoDoorway = [(source, soil, Air), (doorway, Air, soil)]

op ∷ Integer → OperationId
op n = fromMaybe (error "not an operation identity") (mkOperationId n)

requestIn ∷ ArenaId → Revision → [Edit] → ReceiptRequest
requestIn arena revision edits =
  either (error . show) id (mkReceiptRequest arena revision [ReceiptEntry (tileOf at) observed final | (at, observed, final) ← edits])

-- | A request of the arena's first incarnation.
asking ∷ Word64 → [Edit] → ReceiptRequest
asking revision = requestIn (ArenaId 0) (Revision (fromIntegral revision))

answer ∷ Integer → Word64 → Bool → ReplaceAnswer
answer n revision = ReplaceAnswer (op n) (ArenaId 0) (Revision (fromIntegral revision))

replaced ∷ Service → ArenaLease → Integer → ReceiptRequest → IO (Either Settlement ReplaceAnswer)
replaced svc lease n request = okOf (replaceAt svc lease (op n) request) >>= await svc

isRead ∷ NativeOp → Bool
isRead = \case OpReadAt {} → True; _ → False

cellNow ∷ Service → ArenaLease → At → IO Cell
cellNow svc lease at = cellValue <$> readCell svc lease (tileOf at)

cellsNow ∷ Service → ArenaLease → [At] → IO [Cell]
cellsNow svc lease = mapM (cellNow svc lease)

slots ∷ Service → ArenaLease → IO (Maybe (Int, Int))
slots svc lease = atomically (inspectReceiptsSTM svc lease)

revisionOf ∷ Service → ArenaLease → IO Revision
revisionOf svc lease = maybe (fail "the arena is gone") (pure . viewRevision) =<< inspectArena svc lease

knowledgeRevisionOf ∷ Service → ArenaLease → IO Revision
knowledgeRevisionOf svc lease = maybe (fail "the arena is gone") (pure . viewKnowledgeRevision) =<< inspectArena svc lease

-- | Wait until discovery (over a function arena, its reveal chain) and reclamation have drained, so that content and knowledge are
-- of one pair of revisions.
drained ∷ Service → ArenaLease → IO ()
drained svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= \st →
    check (statusDiscovery st == DiscoveryIdle && statusPendingReclaimBytes st == 0)
  backedAtRestSTM svc >>= check

-- | Wait until the work an arena's reveal chain goes on with after a load or an edit has run out, the chunks it asks for included.
chainIdle ∷ Service → ArenaLease → IO ()
chainIdle svc lease = waitDrain $ do
  heldStatusSTM svc lease >>= check . (== DiscoveryIdle) . statusDiscovery
  inspectModelSTM svc >>= check . null . modelJobs

-- | What every read says of some cells at one version: the content revision with the cells, and the knowledge revision with
-- what is known of them.
data Seen = Seen
  { seenContent ∷ (Revision, [Cell])
  , seenKnowledge ∷ (Revision, [D.CellKnowledge])
  }
  deriving stock (Eq, Show)

-- | Read the cells through the point, column, resident and regional reads, which must agree on content, and through the
-- point and regional knowledge reads, which must agree on knowledge. The reads load the chunks of the cells' regions and of those across
-- their faces, and a load can advance what is known, so the knowledge is read and a copy of the regions taken and released first, and the
-- arena's reveal chain runs out before the reads that are compared.
views ∷ Service → ArenaLease → [At] → IO Seen
views svc lease ats = do
  let tiles = map tileOf ats
      held = nub (map (fst . decomposeTile) tiles)
  forM_ tiles $ \at → okOf (knowledgeAt svc lease at) >>= await svc >>= expectSuccess
  withRegionSnapshot svc lease held (either (fail . show) (const (pure ()))) >>= either (fail . show) pure
  drained svc lease
  restIdle svc lease
  points ← mapM (readCell svc lease) tiles
  columns ← forM ats $ \(x, y, z) → okOf (columnAt svc lease (column x y) (range z (z + 1))) >>= await svc >>= expectSuccess
  knowledge ← forM tiles $ \at → okOf (knowledgeAt svc lease at) >>= await svc >>= expectSuccess
  resident ← withSnapshot svc lease held (\snapshot → pure (snapshotRevision snapshot, map (snapshotCell snapshot) tiles)) >>= either (fail . show) pure
  (content, regional, knowledgeAtCopy, regionalKnowledge) ←
    withRegionSnapshot svc lease held (\case
      Left settlement → fail (show settlement)
      Right snapshot → pure (regionSnapshotContentRevision snapshot, map (regionCell snapshot) tiles, regionSnapshotKnowledgeRevision snapshot, map (regionCellKnowledge snapshot) tiles)) >>= either (fail . show) pure
  let cells = map cellValue points
      revision = content
      known = map knowledgeValue knowledge
  map cellRevision points `shouldBe` map (const revision) points
  [(columnRevision c, [cell | Run _ cell ← columnAnswerRuns c]) | c ← columns] `shouldBe` [(revision, [cell]) | cell ← cells]
  resident `shouldBe` (revision, map Known cells)
  regional `shouldBe` map PartReady cells
  map knowledgeRevision knowledge `shouldBe` map (const knowledgeAtCopy) knowledge
  regionalKnowledge `shouldBe` map PartReady known
  pure (Seen (revision, cells) (knowledgeAtCopy, known))

topOf ∷ Service → ArenaLease → At → IO (Maybe Integer)
topOf svc lease (x, y, _) = do
  found ← okOf (surfaceAt svc lease (column x y)) >>= await svc >>= expectSuccess
  pure (toInteger . axisValue . occupiedLevel <$> surfaceTop found)

-- | Dig two cells below the surface beside the source: the upper one is then the only way into the lower. The arena is at
-- revision 2 afterwards.
carveDoorway ∷ Service → ArenaLease → IO ()
carveDoorway svc lease = forM_ [(16, 0, 39), (16, 0, 38)] (void . removeCell' svc lease . tileOf)

-- | Holds, at its first write, the discovery publication by which an arena first learns of a gallery just opened, and reads the arena's
-- revisions as that publication commits. Once told to ('learnsAfterOne') it lets the next publication through: that one prepares what the
-- one after learns from, and advances no knowledge. Between the two the slot also serves maintenance, whose writes are not held.
data Learning = Learning
  { learningStorage ∷ H.Probe
  , learningStage ∷ TVar Stage
  , learningHeld ∷ TMVar H.Gate
  -- ^ The gate, once the publication has reached its first write.
  , learningLearnt ∷ TMVar (Revision, Revision)
  -- ^ The content and knowledge revisions as it committed, read before the owner did anything else.
  }

-- | Where the holder stands; each stage after the first carries how to read the arena's content and knowledge revisions.
data Stage
  = Unheld
  | -- | One publication is still to pass.
    AfterOne (IO (Revision, Revision))
  | -- | The next discovery the slot is granted to is held if it writes; the gate on its writes, once it has the slot.
    Next (IO (Revision, Revision)) (Maybe H.Gate)
  | -- | It writes: the next discovery to commit is this one.
    Writing (IO (Revision, Revision)) H.Gate

newLearning ∷ H.Probe → IO Learning
newLearning storage = Learning storage <$> newTVarIO Unheld <*> newEmptyTMVarIO <*> newEmptyTMVarIO

learnsAfterOne ∷ Learning → IO (Revision, Revision) → IO ()
learnsAfterOne learning = atomically . writeTVar (learningStage learning) . AfterOne

-- | Every step runs on the owner's thread and returns at once: what waits is the storage's worker.
holdsLearning ∷ Learning → Probe
holdsLearning learning = Probe $ \case
  PointDiscoveryCommitted _ → readTVarIO stage >>= \case
    AfterOne revisions → moveFrom (\case AfterOne _ → True; _ → False) (Next revisions Nothing)
    Writing revisions _ → do
      learnt ← revisions
      atomically (writeTMVar (learningLearnt learning) learnt)
      moveFrom (const True) Unheld
    _ → pure ()
  PointDiscoveryGranted _ → readTVarIO stage >>= \case
    Next revisions Nothing → do
      gate ← H.addGate (learningStorage learning) (\case OpWriteAt {} → True; _ → False)
      -- an example that ended meanwhile has opened what it saw, which was not this gate
      kept ← atomically $ readTVar stage >>= \case
        Next _ Nothing → True <$ writeTVar stage (Next revisions (Just gate))
        _ → pure False
      unless kept (H.openGate gate)
    _ → pure ()
  PointSlotStepped _ phase → readTVarIO stage >>= \case
    Next revisions (Just gate)
      | phase == "writing" → atomically $ readTVar stage >>= \case
          Next _ (Just _) → writeTVar stage (Writing revisions gate) >> writeTMVar (learningHeld learning) gate
          _ → pure ()
      | phase == "over" → moveFrom (\case Next _ _ → True; _ → False) (Next revisions Nothing) >> H.openGate gate
    _ → pure ()
  _ → pure ()
  where
    stage = learningStage learning
    moveFrom from to = atomically (readTVar stage >>= \now → when (from now) (writeTVar stage to))

-- | Hold nothing from here on: the stage ends and the gate it had is read in one transaction, so a gate made after it is opened by its maker.
letLearn ∷ Learning → IO ()
letLearn learning =
  atomically (swapTVar (learningStage learning) Unheld) >>= \case
    Next _ (Just gate) → H.openGate gate
    Writing _ gate → H.openGate gate
    _ → pure ()

-- | A host that grants only what needs no new revision, with what it was told when asked.
refusing ∷ Service → IO (Endpoint, TVar (Maybe Request), TVar [(StagedEffect, Maybe Bool)], TVar [Settlement])
refusing svc = do
  submitted ← newTVarIO Nothing
  told ← newTVarIO []
  settled ← newTVarIO []
  let endpoint =
        Endpoint
          { endpointReady = pure ()
          , endpointEligible =
              readTVar submitted >>= \case
                Nothing → pure False
                Just request →
                  stagedEditEffect svc request >>= \case
                    Nothing → pure False
                    Just effect → do
                      changes ← stagedRemovalChanges svc request
                      modifyTVar' told ((effect, changes) :)
                      pure (effect /= StagedAdvances)
          , endpointSettle = \s → modifyTVar' settled (s :)
          , endpointPrepare = Nothing
          }
  pure (endpoint, submitted, told, settled)

settledAs ∷ TVar [Settlement] → IO [Settlement]
settledAs settled = waitFor (readTVar settled >>= \found → check (not (null found)) >> pure found)

-- ---------------------------------------------------------------------------
-- The application's side of recovery. The engine keeps no journal: a game records what it means to do and what that is
-- worth under one operation identity, before it asks, and records the credit before it acknowledges.

data Intent = Intent
  { intentOperation ∷ Integer
  , intentEdits ∷ [Edit]
  , intentWorth ∷ Rational
  }

-- | The credits recorded, by operation: an operation is credited at most once however often it is asked for.
type Credits = Map.Map Integer Rational

-- | Ask for an intent against the arena as it is and record its credit if it committed. The observations are the log's; the
-- incarnation and revision are the arena's.
carryOut ∷ Service → ArenaLease → Credits → Intent → IO (Either Settlement ReplaceAnswer, Credits)
carryOut svc lease credits intent = do
  (arena, revision) ← (\found → (cellIncarnation found, cellRevision found)) <$> readCell svc lease (tileOf source)
  carryOutAt svc lease credits arena revision intent

-- | The same with the incarnation and revision given: a retry of an identity asks with those recorded under it, whatever the
-- arena's are now.
carryOutAt ∷ Service → ArenaLease → Credits → ArenaId → Revision → Intent → IO (Either Settlement ReplaceAnswer, Credits)
carryOutAt svc lease credits arena revision intent = do
  outcome ← replaced svc lease (intentOperation intent) (requestIn arena revision (intentEdits intent))
  pure (outcome, either (const credits) (const (Map.insert (intentOperation intent) (intentWorth intent) credits)) outcome)

-- | The group every example of this module is in; "Test.TerrainRuntime.Concurrent" composes the fragments below in it.
family ∷ Spec → Spec
family = describe "A conditional replacement through the live arena"

-- | A committed pair beside a held read.
besideHeldRead ∷ Spec
besideHeldRead =
  it "commits a source-only fraction and then a full cell across a region seam, each answered by every read, while a held read keeps the old version" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      replaced svc lease 1 (asking 0 [(source, soil, fraction)]) >>= (`shouldBe` Right (answer 1 1 True))
      was ← views svc lease [source, yard]
      seenContent was `shouldBe` (Revision 1, [fraction, Air])
      let held = map (fst . decomposeTile . tileOf) [source, yard]
          shown snapshot = (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) [source, yard])
      outcome ← withSnapshot svc lease held $ \snapshot → do
        regional ← withRegionSnapshot svc lease held $ \case
          Left settlement → fail (show settlement)
          Right copy → do
            replaced svc lease 2 (asking 1 [(source, fraction, Air), (yard, Air, soil)]) >>= (`shouldBe` Right (answer 2 2 True))
            (regionSnapshotContentRevision copy, map (regionCell copy . tileOf) [source, yard]) `shouldBe` (Revision 1, [PartReady fraction, PartReady Air])
        either (fail . show) pure regional
        shown snapshot `shouldBe` (Revision 1, [Known fraction, Known Air])
      outcome `shouldBe` Right ()
      now ← views svc lease [source, yard]
      seenContent now `shouldBe` (Revision 2, [Air, soil])
      topOf svc lease source >>= (`shouldBe` Just 38)
      topOf svc lease yard >>= (`shouldBe` Just 40)
      settleChecks svc

-- | Stale observations and revisions, and cells of several materials and fills, read once settled.
settledStale ∷ Spec
settledStale = do
  it "exchanges cells of several materials and fills in an arena that accepts them, two of one column and two across a region seam, compares the whole of both, and keeps no detail of a cell topped up to one full material" $
    withService (accepting defaultConfig) $ \svc → do
      (_, lease) ← openAccepting svc "main" (withMore groundSpec)
      let (deep, over) = ((3, 0, 20), (3, 0, 21))
          every = [deep, over, source, yard]
          seen = views svc lease every
      replaced svc lease 1 (asking 0 [(deep, soil, fourCorners 1), (over, soil, oneCorner)]) >>= (`shouldBe` Right (answer 1 1 True))
      replaced svc lease 2 (asking 1 [(source, soil, fourCorners 2), (yard, Air, fourCorners 1)]) >>= (`shouldBe` Right (answer 2 2 True))
      earlier ← seen
      seenContent earlier `shouldBe` (Revision 2, [fourCorners 1, oneCorner, fourCorners 2, fourCorners 1])
      -- one corner's fill alone: the content advances once, and what is known of every cell stands
      replaced svc lease 3 (asking 2 [(source, fourCorners 2, fourCorners 3), (yard, fourCorners 1, fourCorners 1)]) >>= (`shouldBe` Right (answer 3 3 True))
      later ← seen
      seenContent later `shouldBe` (Revision 3, [fourCorners 1, oneCorner, fourCorners 3, fourCorners 1])
      seenKnowledge later `shouldBe` seenKnowledge earlier
      -- an exchange of equal cells is a receipt at the revision it found
      replaced svc lease 4 (asking 3 [(source, fourCorners 3, fourCorners 3), (deep, fourCorners 1, fourCorners 1)]) >>= (`shouldBe` Right (answer 4 3 False))
      -- one fill of either cell not the arena's leaves both as they were, and so does a material it does not hold in the last corner
      forM_ [[(source, fourCorners 3, Air), (yard, fourCorners 4, soil)], [(source, fourCorners 2, Air), (yard, fourCorners 1, soil)]] $ \edits →
        replaced svc lease 5 (asking 3 edits) >>= (`shouldBe` Left (Failed StaleView))
      (refusedWith <$> replaceAt svc lease (op 5) (asking 3 [(source, fourCorners 3, Air), (yard, fourCorners 1, undeclaredCorner)])) >>= (`shouldSatisfy` \case Just (RefusedInvalid _) → True; _ → False)
      slots svc lease >>= (`shouldBe` Just (4, 0))
      cellsNow svc lease every >>= (`shouldBe` snd (seenContent later))
      -- topped up to one material in full, a cell is that material's block again and joins the ground around it
      replaced svc lease 5 (asking 3 [(deep, fourCorners 1, cornersOf [(corner, "soil", FullCorner) | corner ← [minBound .. maxBound]]), (over, oneCorner, soil)]) >>= (`shouldBe` Right (answer 5 4 True))
      runs ← okOf (columnAt svc lease (column 3 0) (range 10 30)) >>= await svc >>= expectSuccess
      [cell | Run _ cell ← columnAnswerRuns runs] `shouldBe` [soil]
      settleChecks svc

  it "settles a stale view for a stale destination beside a valid source, for an old revision, and for a request both stale and sealing" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      replaced svc lease 1 (asking 0 [(source, soil, soil), (yard, soil, Air)]) >>= (`shouldBe` Left (Failed StaleView))
      replaced svc lease 2 (asking 0 [(source, soil, Air), (yard, soil, soil)]) >>= (`shouldBe` Left (Failed StaleView))
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      carveDoorway svc lease
      -- an unrelated change has moved the revision: a fresh identity must observe it
      replaced svc lease 3 (asking 0 intoYard) >>= (`shouldBe` Left (Failed StaleView))
      replaced svc lease 4 (asking 0 intoDoorway) >>= (`shouldBe` Left (Failed StaleView))
      replaced svc lease 5 (asking 2 [(source, soil, Air), (doorway, soil, soil)]) >>= (`shouldBe` Left (Failed StaleView))
      cellsNow svc lease [source, yard, doorway] >>= (`shouldBe` [soil, Air, Air])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      settleChecks svc

-- | Pairs overtaken, withheld, cancelled, released or failed while staged, and what their receipts keep.
contending ∷ Spec
contending = do
  it "settles a stale view when another edit overtakes a staged pair, for one that would commit" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      carveDoorway svc lease
      host ← newHost False
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 2 intoYard))
      waitFor (stagedEditEffect svc request >>= check . (== Just StagedAdvances))
      void (removeCell' svc lease (tile 0 0 39))
      -- staged again as stale, it waits for its host
      waitFor (stagedEditEffect svc request >>= check . (== Just StagedStale))
      settledOf host >>= (`shouldBe` [])
      grant host
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      settledOf host >>= (`shouldBe` [Failed StaleView])
      cellsNow svc lease [source, yard, doorway] >>= (`shouldBe` [soil, Air, Air])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      revisionOf svc lease >>= (`shouldBe` Revision 3)
      settleChecks svc

  forM_
    [ ("a host that grants it afterwards", False, soil)
    , ("a host that was already eligible", True, soil)
    -- an observation that does not match is stale by its cells, which are compared again at the new store version
    , ("a mismatched observation", False, Air)
    ]
    $ \(label, eligible, observed) →
   it ("compares a pair again when its arena publishes knowledge alone after it was staged, joining the gallery opened before it, for " <> label) $ do
    storage ← H.newProbe
    learning ← newLearning storage
    withServiceSeam quiet defaultConfig alwaysAdmitting (holdsLearning learning) (H.seamFor storage) $ \svc → flip finally (letLearn learning) $ do
      client ← okOf (registerClient svc)
      lease ← okOf (openGeneratedArena svc client "main" gallery) >>= await svc >>= expectSuccess
      let far = (24, 0, 36)
          beside = (21, 0, 37)
          floor' = (20, 0, 37)
      forM_ [(20, 0, 39), (20, 0, 38)] (void . removeCell' svc lease . tileOf)
      -- the closed gallery is loaded by these reads, and nothing is known of it
      was ← views svc lease [far, beside]
      map D.cellVoid (take 1 (snd (seenKnowledge was))) `shouldBe` [D.VoidUnknown]
      map D.cellSolid (drop 1 (snd (seenKnowledge was))) `shouldBe` [D.SolidUnknown]
      let revisions = (,) <$> revisionOf svc lease <*> knowledgeRevisionOf svc lease
      learnsAfterOne learning revisions
      -- the source removal opens the gallery; the destination is in the open yard
      replaced svc lease 1 (asking 2 [(floor', soil, Air), (yard, Air, soil)]) >>= (`shouldBe` Right (answer 1 3 True))
      -- discovery has the slot to publish what it learns of the gallery, and its first write is held at the storage
      writes ← waitFor (readTMVar (learningHeld learning))
      flip finally (H.openGate writes) $ do
        host ← newHost eligible
        waiting ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 2) (asking 3 [(source, observed, Air), ((17, 0, 40), Air, soil)]))
        waitFor (readTVar (hostReady host) >>= check . (>= 1))
        -- nothing it learnt is published yet
        (content, knowledge) ← revisions
        content `shouldBe` Revision 3
        -- discovery now publishes knowledge, and no content, after the pair was staged: it is compared and checked again
        H.openGate writes
        (content', knowledge') ← waitFor (readTMVar (learningLearnt learning))
        (content', knowledge' > knowledge) `shouldBe` (content, True)
        waitFor (readTVar (hostReady host) >>= check . (>= 2))
        unless eligible $ do
          revisionOf svc lease >>= (`shouldBe` Revision 3)
          settledOf host >>= (`shouldBe` [])
          waitFor (stagedEditEffect svc waiting >>= check . (== Just (if observed == soil then StagedAdvances else StagedStale)))
          grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        settledOf host >>= (`shouldBe` [if observed == soil then Succeeded (AReplaced (answer 2 4 True)) else Failed StaleView])
      now ← views svc lease [far, beside]
      map D.cellVoid (take 1 (snd (seenKnowledge now))) `shouldBe` [D.VoidKnown]
      map D.cellSolid (drop 1 (snd (seenKnowledge now))) `shouldBe` [D.SolidKnown]
      settleChecks svc

  it "charges a region no more for a cell changed back and forth: what one replacement shrinks the next fills" $
    withService (groundConfigWith (\limits → limits {specExtentX = 1, specExtentY = 1, specExtentZ = 1})) $ \svc → do
      (_, lease) ← openGround svc "main"
      let at = (0, 0, 0)
          -- read once the reveal chain has loaded the chunks across the cell's faces, which are listed beside its region
          charged = chainIdle svc lease >> map regionBytes . modelRegions <$> inspectModel svc
      full ← cellNow svc lease at
      cornered ← case full of
        CornerSolid material _ → pure (CornerSolid material (either (error . show) id (mkCornerMask 12)))
        other → fail ("not a solid: " <> show other)
      let flipTo n (observed, final) = replaced svc lease n (asking (fromIntegral n - 1) [(at, observed, final)]) >>= (`shouldBe` Right (answer n (fromIntegral n) True))
      flipTo 1 (full, cornered)
      expanded ← charged
      flipTo 2 (cornered, full)
      charged >>= (`shouldBe` expanded)
      forM_ [(3, (full, cornered)), (4, (cornered, full)), (5, (full, cornered)), (6, (cornered, full)), (7, (full, cornered))] (uncurry flipTo)
      charged >>= (`shouldBe` expanded)
      cellNow svc lease at >>= (`shouldBe` cornered)
      settleChecks svc

  it "cancels the read of a pair overtaken while its own cells are being read, and holds its stale outcome through that read's failure and a pause" $ do
    storage ← H.newProbe
    pages ← newTVarIO []
    let note = \case
          PointGatherPage request page → atomically (modifyTVar' pages (<> [(request, page)]))
          _ → pure ()
    withServiceSeam quiet defaultConfig alwaysAdmitting (Probe note) (H.seamFor storage) $ \svc → do
      (_, lease) ← openGround svc "main"
      -- the store holds a run beside the source, and both cells are resident, so the pair waits for no load
      void (removeCell' svc lease (tile 15 1 39))
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      drained svc lease
      atomically (writeTVar pages [])
      reading ← H.addGateOnce storage isRead
      host ← newHost False
      flip finally (H.openGate reading) $ do
        request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 1 intoYard))
        H.awaitReached reading 1
        -- the held read is the pair's own: it is the only request, and this page is the one its gather submitted
        (mine, PageNo page) ← waitFor (readTVar pages >>= \case [held] → pure held; _ → retry)
        void (removeCell' svc lease (tile 0 0 39))
        waitFor (stagedEditEffect svc request >>= check . (== Just StagedStale))
        -- the reveal chain of that removal has read what it reads, so the fault below is met by the pair's read alone
        chainIdle svc lease
        -- that read fails when it is let go: its gather was cancelled, so nothing hears of it
        H.addRule storage 1 (\case OpReadAt offset _ → offset == page * pageSizeW; _ → False) (H.FailWith (Errno 5))
        H.openGate reading
        drained svc lease
        length . filter ((== mine) . fst) <$> readTVarIO pages >>= (`shouldBe` 1)
        settledOf host >>= (`shouldBe` [])
        void (removeCell' svc lease (tile 40 40 38))
        drained svc lease
        -- another edit's failed write pauses the arena: the overtaken pair needs no storage, and keeps waiting
        H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
        paused ← newHost True
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing paused) lease (tile 40 40 37) Nothing)
        waitFor (readTVar (hostSettled paused) >>= check . not . null)
        settledOf paused >>= (`shouldSatisfy` \case [Failed (StorageFailed _)] → True; _ → False)
        settledOf host >>= (`shouldBe` [])
        grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        settledOf host >>= (`shouldBe` [Failed StaleView])
      slots svc lease >>= (`shouldBe` Just (0, 0))
      settleChecks svc

  it "admits the last changing edit while an overtaken pair's host withholds its grant" $
    withService defaultConfig {configFirstRevision = maxBound - 3} $ \svc → do
      (_, lease) ← openGround svc "main"
      host ← newHost False
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking (maxBound - 3) intoYard))
      void (removeCell' svc lease (tile 0 0 39))
      waitFor (stagedEditEffect svc request >>= check . (== Just StagedStale))
      second ← removeCell' svc lease (tile 0 0 38)
      removeRevision second `shouldBe` Revision (maxBound - 1)
      cancel svc request >>= (`shouldBe` CancelWon)
      settleChecks svc

  it "answers the read-only query with the refusal admission then gives, and with nothing for what admission takes or settles" $ do
    let gravel = CornerSolid (either (error . show) id (mkMaterialId "gravel")) (either (error . show) id (mkCornerMask 15))
        -- the query first: it holds no slot, and admission then answers as it said
        asked svc lease n request = do
          held ← atomically (inspectReceiptsSTM svc lease)
          answered ← atomically (replacementRefusalSTM svc lease (op n) request)
          atomically (inspectReceiptsSTM svc lease) >>= (`shouldBe` held)
          replaceAt svc lease (op n) request >>= \case
            Left refused → answered `shouldBe` Just refused
            Right accepted → do
              answered `shouldBe` Nothing
              void (await svc accepted)
          pure answered
        invalid svc lease n request =
          asked svc lease n request >>= \case
            Just (RefusedInvalid _) → pure ()
            other → expectationFailure (show (n, requestEntries request, other))
        taken svc lease n request = asked svc lease n request >>= (`shouldBe` Nothing)
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      taken svc lease 1 (asking 0 [(source, soil, soil)])
      -- the held identity is classified before the request's own validity
      taken svc lease 1 (asking 0 [(source, soil, gravel)])
      taken svc lease 1 (asking 0 [(source, soil, soil)])
      invalid svc lease 2 (asking 0 [(source, soil, gravel)])
      taken svc lease 3 (asking 9 intoYard)
      taken svc lease 4 (asking 0 intoYard)
      settleChecks svc
    -- exact corner contents: whole where the arena accepts them, not at all where it does not, whatever the service funds
    withService (accepting defaultConfig) $ \svc → do
      (client, lease) ← openAccepting svc "main" (withMore groundSpec)
      taken svc lease 1 (asking 0 [(source, soil, fourCorners 1), (yard, Air, oneCorner)])
      taken svc lease 1 (asking 0 [(source, soil, undeclaredCorner), (yard, Air, oneCorner)])
      invalid svc lease 2 (asking 1 [(yard, oneCorner, oneCorner), (source, fourCorners 1, undeclaredCorner)])
      invalid svc lease 2 (asking 1 [(source, undeclaredCorner, Air)])
      taken svc lease 2 (asking 1 [(source, fourCorners 1, soil)])
      plain ← okOf (openGeneratedArena svc client "plain" (withMore groundSpec)) >>= await svc >>= expectSuccess
      incarnation ← maybe (error "the arena is gone") viewIncarnation <$> inspectArena svc plain
      let ofPlain = requestIn incarnation (Revision 0)
      invalid svc plain 1 (ofPlain [(source, soil, fourCorners 1)])
      invalid svc plain 1 (ofPlain [(yard, Air, soil), (source, fourCorners 1, Air)])
      slots svc plain >>= (`shouldBe` Just (0, 0))
      taken svc plain 1 (ofPlain intoYard)
      settleChecks svc
    withService (groundConfigWith (\limits → limits {specExtentX = 1, specExtentY = 1, specExtentZ = 1})) $ \svc → do
      (_, lease) ← openGround svc "main"
      let inside = (0, 0, 0)
      full ← cellNow svc lease inside
      taken svc lease 1 (asking 0 [(inside, full, full)])
      taken svc lease 1 (asking 0 [(yard, Air, Air)])
      invalid svc lease 2 (asking 0 [(yard, Air, Air)])
      -- the comparison settles before the extent is looked at
      taken svc lease 3 (asking 9 [(yard, Air, Air)])
      settleChecks svc

  it "admits, commits and replays a pair that can only leave the content as it is when no further revision is left" $
    withService defaultConfig {configFirstRevision = maxBound - 1} $ \svc → do
      (_, lease) ← openGround svc "main"
      let unchanged = asking (maxBound - 1) [(source, soil, soil), (yard, Air, Air)]
      replaceAt svc lease (op 1) (asking (maxBound - 1) intoYard) >>= (\r → refusedWith r `shouldBe` Just RefusedExhausted)
      replaced svc lease 2 unchanged >>= (`shouldBe` Right (answer 2 (maxBound - 1) False))
      replaced svc lease 2 unchanged >>= (`shouldBe` Right (answer 2 (maxBound - 1) False))
      revisionOf svc lease >>= (`shouldBe` Revision (maxBound - 1))
      settleChecks svc

  it "accounts a staged pair by its cells, in two regions or in one" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      forM_ [(1, intoYard), (2, [((1, 0, 39), soil, Air), ((1, 0, 40), Air, soil)])] $ \(n, edits) → do
        host ← newHost False
        request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op n) (asking (fromIntegral n - 1) edits))
        waitFor (stagedEditEffect svc request >>= check . (== Just StagedAdvances))
        -- each reading of the account is made with the reveal chain's work run out
        chainIdle svc lease
        atomically (usageSTM svc) >>= (`shouldBe` [])
        grant host
        waitFor (readTVar (hostSettled host) >>= check . not . null)
        settledOf host >>= (`shouldBe` [Succeeded (AReplaced (answer n (fromIntegral n) True))])
        chainIdle svc lease
        atomically (usageSTM svc) >>= (`shouldBe` [])
      settleChecks svc

  it "publishes neither cell when cancellation wins, and keeps a success that won, which replays after a later edit whatever the entry order" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openGround svc "main"
      was ← views svc lease [source, yard]
      armGate gate
      cancelled ← okOf (replaceAt svc lease (op 1) (asking 0 intoYard))
      awaitReached gate
      cancelPending svc cancelled >>= (`shouldBe` CancelWon)
      disarmGate gate
      openGate gate
      await svc cancelled >>= (`shouldBe` Left Cancelled)
      views svc lease [source, yard] >>= (`shouldBe` was)
      slots svc lease >>= (`shouldBe` Just (0, 0))
      -- the same identity is fresh; this time the success is published before the cancellation, and its reply is never read
      host ← newHost True
      request ← okOf (replaceWith svc (hostEndpoint svc Nothing host) lease (op 1) (asking 0 intoYard))
      waitFor (readTVar (hostSettled host) >>= check . not . null)
      cancel svc request >>= (`shouldBe` AlreadySettled)
      retire svc request
      void (removeCell' svc lease (tile 0 0 39))
      -- the application's recovery: it asks again with what it recorded under the identity, the entries in either order, though the
      -- arena has moved on, and records the credit under the operation before it acknowledges; answered again, it is credited once
      let lost = Intent 1 (reverse intoYard) (1 / 16)
      (recovered, credits) ← carryOutAt svc lease Map.empty (ArenaId 0) (Revision 0) lost
      recovered `shouldBe` Right (answer 1 1 True)
      (again, credited) ← carryOutAt svc lease credits (ArenaId 0) (Revision 0) lost
      again `shouldBe` recovered
      credited `shouldBe` Map.fromList [(1, 1 / 16)]
      cellsNow svc lease [source, yard] >>= (`shouldBe` [Air, soil])
      revisionOf svc lease >>= (`shouldBe` Revision 2)
      acknowledgeReceipt svc lease (op 1) >>= (`shouldBe` Right Acknowledged)
      settleChecks svc

  it "leaves both cells and every committed receipt when the arena's lease is released first, or no receipt slot is free" $ do
    gate ← newDisarmedGate
    withGatedService defaultConfig alwaysAdmitting (\case PointBeforeCommit _ → True; _ → False) gate $ \svc → do
      (_, lease) ← openGround svc "main"
      client ← okOf (registerClient svc)
      other ← okOf (attachArena svc client "main") >>= await svc >>= expectSuccess
      let nothing = asking 0 [(yard, Air, Air)]
      replaced svc lease 1 nothing >>= (`shouldBe` Right (answer 1 0 False))
      armGate gate
      _ ← okOf (replaceAt svc other (op 2) (asking 0 intoYard))
      awaitReached gate
      okOf (releaseLease svc other)
      disarmGate gate
      openGate gate
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      slots svc lease >>= (`shouldBe` Just (1, 0))
      forM_ [2 .. fromIntegral receiptSlots] $ \n → replaced svc lease n nothing >>= (`shouldBe` Right (answer n 0 False))
      (refusedWith <$> replaceAt svc lease (op (fromIntegral receiptSlots + 1)) (asking 0 intoYard)) >>= (`shouldBe` Just (RefusedBusy BusyReceipts))
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      replaced svc lease 1 nothing >>= (`shouldBe` Right (answer 1 0 False))
      revisionOf svc lease >>= (`shouldBe` Revision 0)
      settleChecks svc

  forM_ [("", False), (", its cells holding exact corner contents", True)] $ \(label, exact) →
   it ("leaves both cells, the revision and the committed receipts when storage fails" <> label) $ do
    storage ← H.newProbe
    withServiceSeam quiet (if exact then accepting defaultConfig else defaultConfig) alwaysAdmitting noProbe (H.seamFor storage) $ \svc → do
      (_, lease) ← if exact then openAccepting svc "main" (withMore groundSpec) else openGround svc "main"
      let nothing = asking 0 [(yard, Air, Air)]
      replaced svc lease 1 nothing >>= (`shouldBe` Right (answer 1 0 False))
      -- both cells' regions and the chunk are in and staged, so the next write is the replacement's own
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      drained svc lease
      H.addRule storage 1 (\case OpWriteAt {} → True; _ → False) (H.FailWith (Errno 5))
      replaced svc lease 2 (asking 0 (if exact then [(source, soil, fourCorners 1), (yard, Air, oneCorner)] else intoYard)) >>= (`shouldSatisfy` \case Left (Failed (StorageFailed _)) → True; _ → False)
      cellsNow svc lease [source, yard] >>= (`shouldBe` [soil, Air])
      revisionOf svc lease >>= (`shouldBe` Revision 0)
      slots svc lease >>= (`shouldBe` Just (1, 0))
      replaced svc lease 1 nothing >>= (`shouldBe` Right (answer 1 0 False))
      settleChecks svc

  it "lets a host that refuses any new revision settle a replay, an unchanged pair and a stale one, and withholds a change, sealing or not" $
    withService defaultConfig $ \svc → do
      (_, lease) ← openGround svc "main"
      carveDoorway svc lease
      let committed = asking 2 [(source, soil, soil)]
      replaced svc lease 1 committed >>= (`shouldBe` Right (answer 1 2 False))
      let cases =
            [ (1, committed, StagedReplay, Succeeded (AReplaced (answer 1 2 False)))
            , (2, asking 2 [(source, soil, soil), (yard, Air, Air)], StagedUnchanged, Succeeded (AReplaced (answer 2 2 False)))
            , (3, asking 2 [(source, soil, Air), (yard, soil, soil)], StagedStale, Failed StaleView)
            ]
      forM_ cases $ \(n, request, effect, expected) → do
        (endpoint, submitted, told, settled) ← refusing svc
        handle ← okOf (replaceWith svc endpoint lease (op n) request)
        atomically (writeTVar submitted (Just handle))
        settledAs settled >>= (`shouldBe` [expected])
        seen ← readTVarIO told
        -- a host that asked was told it needs no revision
        forM_ seen $ \(found, changes) → (found, changes) `shouldBe` (effect, Just False)
        retire svc handle
      forM_ [(5, intoYard), (6, intoDoorway)] $ \(n, edits) → do
        (endpoint, submitted, _, settled) ← refusing svc
        change ← okOf (replaceWith svc endpoint lease (op n) (asking 2 edits))
        atomically (writeTVar submitted (Just change))
        -- what the host's refusal does is not recorded (a refused grant keeps nothing of its transaction): ask the service itself
        waitFor (stagedEditEffect svc change >>= check . (== Just StagedAdvances))
        atomically (stagedRemovalChanges svc change) >>= (`shouldBe` Just True)
        readTVarIO settled >>= (`shouldBe` [])
        cancel svc change >>= (`shouldBe` CancelWon)
      cellsNow svc lease [source, yard, doorway] >>= (`shouldBe` [soil, Air, Air])
      settleChecks svc

  forM_
    [ ("", tightGroundConfig (2, 1, 2) 2 4096, (`openGround` "main"), [(Air, soil)])
    , -- the last of the three changes one corner's fill alone, in each cell
      (", cells of several materials and fills included", accepting (tightGroundConfig (2, 1, 8) 2 4096), \svc → openAccepting svc "main" (withMore groundSpec), [(fourCorners 1, fourCorners 2), (fourCorners 3, fourCorners 4)])
    ]
   $ \(label, config, open, contents) →
   it ("keeps the receipt and both versions through held reads, eviction and reload" <> label) $
    withService config $ \svc → do
      (_, lease) ← open svc
      let low = (1, 0, 1)
          high = (16, 0, 64)
          pair = [low, high]
          held = map (fst . decomposeTile . tileOf) pair
          exchanges = [(n, asking (fromIntegral n - 1) [(low, lowWas, lowNow), (high, highWas, highNow)]) | (n, (lowWas, highWas), (lowNow, highNow)) ← zip3 [1 ..] ((soil, Air) : contents) contents]
          commitAll = forM_ exchanges $ \(n, asked) → replaced svc lease n asked >>= (`shouldBe` Right (answer n (fromIntegral n) True))
          final = Revision (fromIntegral (length contents))
          (lowLast, highLast) = last contents
          -- each in a region of its own between the stated levels, so each holds its chunk: with the pair's they overfill the bank
          others = [(x, y, z) | z ← [-32, 32, 0], y ← [0, 16, -16], x ← [0, 32, -16, 48, -32, 64], (x, y, z) /= (0, 0, 0)]
          resident = any ((`elem` held) . regionCoord) . modelRegions <$> inspectModel svc
          press [] = fail "the regions stayed resident"
          press (here : rest) = do
            _ ← readCellPatient svc lease (tileOf here)
            still ← resident
            when still (press rest)
      -- a borrow holds resident regions: read both first
      mapM_ (readCellPatient svc lease . tileOf) pair
      outcome ← withSnapshot svc lease held $ \snapshot → do
        commitAll
        (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) pair) `shouldBe` (Revision 0, [Known soil, Known Air])
      outcome `shouldBe` Right ()
      press others
      found ← forM pair (readCellPatient svc lease . tileOf)
      [(cellRevision c, cellValue c) | c ← found] `shouldBe` [(final, lowLast), (final, highLast)]
      reloaded ← withSnapshot svc lease held (\snapshot → pure (snapshotRevision snapshot, map (snapshotCell snapshot . tileOf) pair))
      reloaded `shouldBe` Right (final, [Known lowLast, Known highLast])
      -- each is replayed from its receipt, the content being where the last left it
      commitAll
      revisionOf svc lease >>= (`shouldBe` final)
      settleChecks svc

  it "lets an application rebuild from its own log across arena lifetimes: each committed operation credited once, a failed comparison never" $
    withService defaultConfig $ \svc → do
      let moved = Intent 1 intoYard (1 / 16)
          -- committed, but the application stops before it records the credit
          narrowed = Intent 2 [((0, 0, 39), soil, fraction)] (1 / 8)
          -- its observation is wrong, in this arena and in the next
          mistaken = Intent 3 [((1, 0, 39), Air, soil)] (1 / 4)
          journal = [moved, narrowed, mistaken]
      (client, first) ← openGround svc "main"
      (outcome, credited) ← carryOut svc first Map.empty moved
      fmap replacedChanged outcome `shouldBe` Right True
      acknowledgeReceipt svc first (op 1) >>= (`shouldBe` Right Acknowledged)
      (unrecorded, _) ← carryOut svc first credited narrowed
      fmap replacedChanged unrecorded `shouldBe` Right True
      (refused, afterRefusal) ← carryOut svc first credited mistaken
      refused `shouldBe` Left (Failed StaleView)
      afterRefusal `shouldBe` credited
      -- the arena ends with its store and its receipts; the application still holds its log and its credits
      okOf (releaseLease svc first)
      second ← okOf (openGeneratedArena svc client "rebuilt" groundSpec) >>= await svc >>= expectSuccess
      rebuilt ← foldIntents (carryOut svc second) credited journal
      rebuilt `shouldBe` Map.fromList [(1, 1 / 16), (2, 1 / 8)]
      sum (Map.elems rebuilt) `shouldBe` 3 / 16
      cellsNow svc second [source, yard, (0, 0, 39), (1, 0, 39)] >>= (`shouldBe` [Air, soil, fraction, soil])
      settleChecks svc
  where
    foldIntents run = go
      where
        go credits [] = pure credits
        go credits (intent : rest) = run credits intent >>= \(_, next) → go next rest
