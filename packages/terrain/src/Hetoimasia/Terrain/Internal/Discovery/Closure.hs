-- | The closure of a replacement that can seal: the void it touches, worked out again from the
-- terrain, as a preparation of private steps that ends in one candidate.
--
-- 'beginClosure' puts a request to 'stageReplacement'. Whatever that answers is the answer, except
-- 'MaySeal', which starts a preparation. Each 'stepClosure' then performs as many /units/ as its
-- allowance affords and returns the private records they wrote; the caller applies them and calls
-- again. Everything needed to continue is in those records ("Hetoimasia.Terrain.Internal.Discovery.Work"),
-- so a preparation resumes from the immutable source, the pinned base and the records alone. A unit
-- is atomic and small (one record, one changed cell, one face of one box, one box of an area, one
-- segment of a run, one obligation, one link): it reads at most a box's neighbourhood and one
-- forest chain and writes a few records.
--
-- The work is done on the grid of "Hetoimasia.Terrain.Internal.Discovery.Grid", so it is
-- proportional to the boxes and records, never to the levels or cells they span:
--
-- 1. The boundaries the changed cells and the base records make are recorded.
-- 2. The /domain/ is walked: the changed cells, the neighbours their final cells connect to, and
--    every box their old voids reach. No path of the final terrain leaves it.
-- 3. Its final voids are labelled into connected /classes/. A class is known when it reaches the
--    sky or shares positive volume with known old void, and gains when it holds void that was not
--    known. A class every box of which is a family along an axis stays a family along it.
-- 4. Membership is written by one rule, from the old records, both final cells and the domain
--    together: a source box of the domain gets an area naming its class; a run segment of the domain
--    names its class itself; whatever an old area or run held outside the domain is written again
--    unchanged.
-- 5. Obligations of the domain are finished and the forest links of the replaced classes deleted.
--
-- State, ownership and lifetime: none. Every function is pure; the private records are the
-- caller's.
module Hetoimasia.Terrain.Internal.Discovery.Closure
  ( ClosureOutcome (..)
  , ClosureStep (..)
  , ClosureMissing (..)
  , beginClosure
  , beginClosureTraced
  , stepClosure
  , stepClosureTraced
  , stageClosure
  ) where

import Control.Monad (ap, forM_, when)
import Data.Bits ((.&.))
import Data.Int (Int64)
import Data.List (find, sortOn)
import Data.Word (Word64)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), cellShapeKey)
import Hetoimasia.Terrain.Changes (CellReplacement (..), emptyChanges, resolveReplacements)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Internal.Cell (bottomLevel, topExclusive)
import Hetoimasia.Terrain.Internal.Changes (retainFinal)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Axis (..))
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Discovery.Core hiding (Step (..))
import Hetoimasia.Terrain.Internal.Discovery.Grid
import Hetoimasia.Terrain.Internal.Discovery.Limits
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Internal.Discovery.Volume (voidAdded, voidsOverlap)
import Hetoimasia.Terrain.Internal.Discovery.Work
import Hetoimasia.Terrain.Opening (cellComponents, openingArea, portalOpening, portalsOn)
import Hetoimasia.Terrain.Query (cellAt)

-- | The result of putting a request to the closure's entry.
data ClosureOutcome
  = -- | 'stageReplacement' answered it: its outcome, which is never 'MaySeal'. No private record
    -- was made.
    ClosureDecided !PlaceOutcome
  | -- | The request may seal: the first private records of its preparation.
    ClosureBegun [WorkWrite]
  deriving stock (Eq, Show)

-- | The result of one step of a preparation.
data ClosureStep
  = -- | At least one unit was done: the private records to apply before the next step.
    ClosureAdvanced [WorkWrite]
  | -- | The preparation is finished: the one candidate.
    ClosureStaged !Candidate
  | -- | A record has not been supplied. The writes of the units done before it are to be applied.
    ClosureSuspended !ClosureMissing [WorkWrite]
  | -- | The header is not the one the preparation is pinned to; it can only be discarded.
    ClosureOutdated
  deriving stock (Eq, Show)

-- | The record a suspended step waits for.
data ClosureMissing
  = MissingTerrain !RecordKey
  | MissingPrivate !WorkKey
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Entry

-- | Put a replacement of one or two observed cells to 'stageReplacement', and start a preparation
-- when it answers 'MaySeal'. A certified, malformed, stale or unchanged request has exactly that
-- entry's answer.
beginClosure ∷ Env → Header → Provider → Allowance → [CellReplacement] → Either Refusal ClosureOutcome
beginClosure env hdr prov allow entries = fst (beginClosureTraced env hdr prov allow entries)

-- | 'beginClosure' and the records the provider answered it.
beginClosureTraced ∷ Env → Header → Provider → Allowance → [CellReplacement] → (Either Refusal ClosureOutcome, ReadSet)
beginClosureTraced env hdr prov allow entries = case stageReplacementTraced env hdr prov allow entries of
  (Left refusal, rs) → (Left refusal, rs)
  (Right MaySeal, rs) → (maybe (Left (Corrupt BadAccounting)) begin (resolveReplacements (envSource env) entries), rs)
  (Right outcome, rs) → (Right (ClosureDecided outcome), rs)
  where
    limits = envLimits env
    base = hAuthority hdr
    begin resolved = do
      -- no revision a finished closure advances may wrap
      mapM_ (bumped . ($ base)) [authContent, authKnowledge, authStore]
      let empty = Progress base (sortOn replaceTile resolved) (CutEntries 0) 0 0 0 False
          size = workBytes WorkProgress (WorkState empty)
          record = WorkState empty {progressBytes = size}
          retained = headerBytes + hBytes hdr + size
          within capacity need available
            | need > available = Left (CapacityBlocked capacity need available)
            | otherwise = Right ()
      within CapacityWrites 1 (min (limitDeltaRecords limits) (allowWrites allow))
      within CapacityDeltaBytes (headerBytes + size) (min (limitDeltaBytes limits) (allowDeltaBytes allow))
      within CapacityRetainedBytes retained (limitRetainedBytes limits)
      pure (ClosureBegun [(WorkProgress, Just record)])
    bumped revision = either (const (Left AuthorityOverflow)) Right (bump revision)

-- | Perform the next units of a preparation, as many as the allowance affords. The allowance bounds
-- this step's reads, writes, written bytes and scratch, private records included; the private
-- records together are bounded by the retained limit, beside the base. A step that cannot do even
-- one unit is refused with what that unit needs.
stepClosure ∷ Env → Header → Provider → WorkProvider → Allowance → Either Refusal ClosureStep
stepClosure env hdr prov work allow = fst (stepClosureTraced env hdr prov work allow)

-- | 'stepClosure' and the terrain records the provider answered it.
stepClosureTraced ∷ Env → Header → Provider → WorkProvider → Allowance → (Either Refusal ClosureStep, ReadSet)
stepClosureTraced env hdr prov0 work allow = case runM readProgress env prov start of
  Left failed → stop False start failed
  Right (progress, s)
    | progressBase progress /= hAuthority hdr → (Right ClosureOutdated, readSetOf s)
    | progressPhase progress == Complete → (finish env hdr progress work, readSetOf s)
    | otherwise → loop False s
  where
    limits = envLimits env
    prov = prov0 {providerRebuilt = hRebuilt hdr}
    caps = capsOf limits allow hdr
    start = (emptyS caps) {sBacking = work}
    loop done s = case runM (unit env hdr) env prov s of
      Right (finished, s')
        | finished → (Right (ClosureAdvanced (written s')), readSetOf s')
        | otherwise → loop True s'
      Left failed → stop done s failed
    written s = Map.toAscList (sWork s)
    -- the units done before the one that stopped stand: it is discarded whole
    stop done s (Failure why _ _ rs) = case why of
      StopCapacity capacity
        | done → (Right (ClosureAdvanced (written s)), readSetOf s)
        | otherwise → (needed capacity, rs)
      StopMissing k → (Right (ClosureSuspended (MissingTerrain k) (written s)), rs)
      StopWork k → (Right (ClosureSuspended (MissingPrivate k) (written s)), rs)
      StopCorrupt integrity → (Left (Corrupt integrity), rs)
      StopOverflow → (Left AuthorityOverflow, rs)
    -- What the first unit needs: it is run again with nothing capped, and every figure read from
    -- the state it ends in. One that then waits for a record is suspended, since what it needs is
    -- not yet known.
    needed capacity =
      let uncapped = Caps maxBound maxBound maxBound maxBound maxBound (headerBytes + hBytes hdr)
       in case runM (unit env hdr) env prov (emptyS uncapped) {sBacking = work} of
            Right (_, s) → Left $ case capacity of
              CapacityReads → CapacityBlocked capacity (sReads s) (capReads caps)
              CapacityWrites → CapacityBlocked capacity (Map.size (sWork s)) (capWrites caps)
              CapacityDeltaBytes → CapacityBlocked capacity (headerBytes + sWorkCost s) (capDelta caps)
              CapacityScratchBytes → CapacityBlocked capacity (sPeak s) (capScratch caps)
              CapacityRetainedBytes → CapacityBlocked capacity (retainedNeed s) (capRetained caps)
              CapacityObligations → CapacityBlocked capacity (limitPendingObligations limits + 1) (limitPendingObligations limits)
            Left (Failure why _ _ _) → case why of
              StopMissing k → Right (ClosureSuspended (MissingTerrain k) [])
              StopWork k → Right (ClosureSuspended (MissingPrivate k) [])
              StopCorrupt integrity → Left (Corrupt integrity)
              StopOverflow → Left AuthorityOverflow
              StopCapacity other → Left (CapacityBlocked other maxBound maxBound)
    retainedNeed s = case Map.lookup WorkProgress (sWork s) of
      Just (Just (WorkState p)) → headerBytes + hBytes hdr + progressBytes p
      _ → headerBytes + hBytes hdr

readProgress ∷ M Progress
readProgress = privateGet WorkProgress >>= \case
  Just (WorkState p) → pure p
  _ → corrupt BadAccounting

-- | The whole preparation in one call, over records held in memory and one allowance for each step.
-- The outcome is 'stageReplacement''s for every request it does not answer 'MaySeal', and never
-- 'MaySeal'.
stageClosure ∷ Env → Header → Provider → Allowance → [CellReplacement] → Either Refusal PlaceOutcome
stageClosure env hdr prov allow entries = beginClosure env hdr prov allow entries >>= \case
  ClosureDecided outcome → Right outcome
  ClosureBegun writes → go (applyWork writes emptyBacking)
  where
    go backing = stepClosure env hdr prov (backingProvider backing) allow >>= \case
      ClosureAdvanced writes → go (applyWork writes backing)
      ClosureStaged candidate → Right (PlaceStaged candidate)
      ClosureSuspended (MissingTerrain k) _ → Right (PlaceSuspended k)
      _ → Left (Corrupt BadAccounting)

-- | The candidate of a finished preparation: its outputs read whole from the private records, which
-- is no step's charge; the candidate is checked against the retained limit. Its report counts the
-- changed entries, the obligations finished and the writes; the reads were charged to the steps,
-- and 'candidateKnowledge' says whether knowledge advances.
finish ∷ Env → Header → Progress → WorkProvider → Either Refusal ClosureStep
finish env hdr progress work
  | retained > limitRetainedBytes (envLimits env) = Left (CapacityBlocked CapacityRetainedBytes retained (limitRetainedBytes (envLimits env)))
  | otherwise = outputs (WorkOutput (KeyRun (Column lowest lowest) minBound)) []
  where
    lowest = AxisCoord minBound
    retained = headerBytes + hBytes hdr + progressGrown progress
    outputs cursor acc = case workAbove work cursor of
      WorkFound (key@(WorkOutput record), WorkWrites value) → outputs key ((record, value) : acc)
      WorkUnavailable k → Right (ClosureSuspended (MissingPrivate k) [])
      _ → candidate (reverse acc)
    candidate writes = do
      let base = progressBase progress
          advance revision = either (const (Left AuthorityOverflow)) Right (bump revision)
      content ← advance (authContent base)
      knowledge ← if progressGains progress then advance (authKnowledge base) else Right (authKnowledge base)
      store ← advance (authStore base)
      let next =
            hdr
              { hAuthority = base {authContent = content, authKnowledge = knowledge, authStore = store}
              , hBytes = hBytes hdr + progressGrown progress
              , hReplaced = True
              , hRebuilt = True
              , hConsumed = hConsumed hdr + progressConsumed progress
              }
          report =
            Report
              { reportUpdates = length (progressEntries progress)
              , reportJoins = 0
              , reportRetired = fromIntegral (progressConsumed progress)
              , reportReads = 0
              , reportAttemptedReads = 0
              , reportWrites = length writes
              , reportDeltaBytes = headerBytes + sum [maybe (keyBytes k + entryOverheadBytes) (entryBytes k) v | (k, v) ← writes]
              , reportScratchBytes = 0
              , reportNewlyKnown = []
              , reportPendingAfter = pendingObligations next
              }
      pure (ClosureStaged (Candidate base next writes True (progressGains progress) report))

-- ---------------------------------------------------------------------------
-- The unit monad: 'M' with the control record

newtype U a = U (Progress → M (a, Progress))

runU ∷ U a → Progress → M (a, Progress)
runU (U f) = f

instance Functor U where
  fmap f (U g) = U (fmap (\(a, p) → (f a, p)) . g)

instance Applicative U where
  pure a = U (\p → pure (a, p))
  (<*>) = ap

instance Monad U where
  U g >>= k = U (\p → g p >>= \(a, p') → runU (k a) p')

lift ∷ M a → U a
lift m = U (\p → fmap (,p) m)

progressNow ∷ U Progress
progressNow = U (\p → pure (p, p))

modify ∷ (Progress → Progress) → U ()
modify f = U (\p → pure ((), f p))

-- | Write or delete a private record, keeping the count of private bytes.
wput ∷ WorkKey → Maybe WorkRecord → U ()
wput key value = do
  old ← lift (privateGet key)
  lift (privatePut key value)
  let size = maybe 0 (workBytes key)
  modify (\p → p {progressBytes = progressBytes p + size value - size old})

wget ∷ WorkKey → U (Maybe WorkRecord)
wget = lift . privateGet

-- | Record what the candidate will hold under a terrain key: nothing is written for a value the base
-- already holds, and the change in retained bytes is that of the value before this one.
emit ∷ RecordKey → Maybe Record → U ()
emit key value = do
  base ← lift (getRec key)
  prior ← wget (WorkOutput key)
  let previous = case prior of
        Just (WorkWrites held) → held
        _ → base
      size = maybe 0 (entryBytes key)
  modify (\p → p {progressGrown = progressGrown p + size value - size previous})
  if value /= base
    then wput (WorkOutput key) (Just (WorkWrites value))
    else when (isJust prior) (wput (WorkOutput key) Nothing)

-- | One unit: read the control record, do what its phase says and write it back. Answers whether
-- the preparation is now complete.
unit ∷ Env → Header → M Bool
unit env hdr = do
  progress ← readProgress
  (_, advanced) ← runU (perform env hdr (progressPhase progress)) progress
  let held = headerBytes + hBytes hdr + progressBytes advanced
  caps ← capsNow
  when (held > capRetained caps) (stopWith (StopCapacity CapacityRetainedBytes))
  privatePut WorkProgress (Just (WorkState advanced))
  pure (progressPhase advanced == Complete)

capsNow ∷ M Caps
capsNow = M (\_ _ s → Right (sCaps s, s))

-- ---------------------------------------------------------------------------
-- The grid over the private boundaries

bounds ∷ Bounds M
bounds =
  Bounds
    { boundAtLeast = \kind axis v → (>>= cutOn kind axis) <$> privateAbove (WorkCut kind axis (v - 1))
    , boundAtMost = \kind axis v → (>>= cutOn kind axis) <$> privateAtMost (WorkCut kind axis v)
    }
  where
    cutOn kind axis (key, _) = case key of
      WorkCut k a c | k == kind && a == axis → Just c
      _ → Nothing

-- | The upper end of a box on an axis.
upperOf ∷ Env → BoxKey → Axis → U Int64
upperOf env key axis = lift (nextCut (envConnectivity env) bounds axis (keyAlong axis key))

uppers ∷ Env → BoxKey → U (Int64, Int64, Int64)
uppers env key = (,,) <$> upperOf env key AxisX <*> upperOf env key AxisY <*> upperOf env key AxisZ

-- | The box that holds a tile.
boxHolding ∷ Env → TileCoord → U BoxKey
boxHolding env tile = do
  let own = boxKeyOf tile
      lower key axis = (\v → setAlong axis v key) <$> lift (prevCut (envConnectivity env) bounds axis (keyAlong axis own))
  lower own AxisX >>= (`lower` AxisY) >>= (`lower` AxisZ)

-- | The box across one face of a box, with the two tiles that meet there. None beyond the world.
neighbourBox ∷ Env → BoxKey → (Axis, Bool) → U (Maybe (BoxKey, TileCoord, TileCoord))
neighbourBox env key (axis, up) = do
  let low = keyAlong axis key
  if up
    then do
      high ← upperOf env key axis
      pure $
        if high >= topExclusive
          then Nothing
          else Just (setAlong axis high key, boxTile (setAlong axis (high - 1) key), boxTile (setAlong axis high key))
    else
      if low <= bottomLevel
        then pure Nothing
        else do
          below ← lift (prevCut (envConnectivity env) bounds axis (low - 1))
          pure (Just (setAlong axis below key, boxTile key, boxTile (setAlong axis (low - 1) key)))

member ∷ BoxKey → U (Maybe (Maybe BoxKey))
member key = wget (WorkBox key) >>= \case
  Nothing → pure Nothing
  Just (WorkMember anchor) → pure (Just anchor)
  Just _ → lift (corrupt BadAccounting)

-- | The next domain box after one, in key order.
nextMember ∷ Maybe BoxKey → U (Maybe (BoxKey, Maybe BoxKey))
nextMember cursor = do
  found ← lift (privateAbove (WorkBox (fromMaybe (BoxKey minBound minBound minBound) cursor)))
  pure $ case found of
    Just (WorkBox key, WorkMember anchor) → Just (key, anchor)
    _ → Nothing

-- | A box to be walked or labelled, by its place in the queue.
queuedAt ∷ Word64 → U BoxKey
queuedAt n = wget (WorkQueue n) >>= \case
  Just (WorkWaiting key) → pure key
  _ → lift (corrupt BadAccounting)

-- | Add a box to the domain and to the queue unless the domain holds it. Answers the queue's tail.
admit ∷ BoxKey → Word64 → U Word64
admit key tail' = member key >>= \case
  Just _ → pure tail'
  Nothing → do
    wput (WorkBox key) (Just (WorkMember Nothing))
    wput (WorkQueue tail') (Just (WorkWaiting key))
    pure (tail' + 1)

-- ---------------------------------------------------------------------------
-- Terrain before and after

-- | What a tile holds before the closure.
heldAt ∷ TileCoord → U CellNow
heldAt = lift . cellNow

-- | The changed entry at a tile: one whose final cell differs from the cell the base holds there.
changeAt ∷ TileCoord → U (Maybe CellReplacement)
changeAt tile = do
  progress ← progressNow
  case find ((== tile) . replaceTile) (progressEntries progress) of
    Nothing → pure Nothing
    Just entry → do
      now ← heldAt tile
      pure (if replaceFinal entry == nowCell now then Nothing else Just entry)

-- | What a tile holds after the closure.
finalAt ∷ TileCoord → U Cell
finalAt tile = do
  progress ← progressNow
  case find ((== tile) . replaceTile) (progressEntries progress) of
    Just entry → pure (replaceFinal entry)
    Nothing → nowCell <$> heldAt tile

hasVoid ∷ Cell → Bool
hasVoid = not . null . cellComponents . cellOpenings

-- | The class a rebuild gives the boxes labelled with a lowest box.
className ∷ Header → BoxKey → U Node
className hdr anchor = wget (WorkClass anchor) >>= \case
  Just (WorkCounted tally) → case bump (authContent (hAuthority hdr)) of
    Right revision → pure (RebuiltNode revision (boxTile anchor) (tallyAxes tally) (tallyKnown tally))
    Left _ → lift (stopWith StopOverflow)
  _ → lift (corrupt BadAccounting)

-- ---------------------------------------------------------------------------
-- The phases

perform ∷ Env → Header → Phase → U ()
perform env hdr phase = case phase of
  CutEntries index → do
    entries ← progressEntries <$> progressNow
    case drop index entries of
      entry : _ → do
        mapM_ cut (tileBounds (replaceTile entry))
        next (CutEntries (index + 1))
      [] → next (CutRecords Nothing)
  CutRecords cursor → lift (nextRecord cursor) >>= \case
    Nothing → next (Seed 0 0 0)
    Just (key, record) → do
      mapM_ cut (recordBounds key record)
      next (CutRecords (Just key))
  Seed index slot tail' → seed env index slot tail'
  Walk head' tail' face
    | head' == tail' → next (Scan Nothing)
    | otherwise → walk env head' tail' face
  Scan cursor → scan env cursor
  Label anchor head' tail' slot
    | head' == tail' → do
        wget (WorkClass anchor) >>= \case
          Just (WorkCounted tally) →
            modify (\p → p {progressGains = progressGains p || (tallyKnown tally && tallyGains tally)})
          _ → lift (corrupt BadAccounting)
        next (Scan (Just anchor))
    | otherwise → label env anchor head' tail' slot
  OldAreas cursor →
    lift (nextRecord (Just (fromMaybe (KeyTodo maxBound) cursor))) >>= \case
      Nothing → next (NewAreas Nothing Nothing)
      Just (KeyArea lowest, RecArea upper node) → next (ProbeArea (Area lowest upper node) (boxKeyOf lowest))
      Just (key, _) → lift (corrupt (MalformedRecord key))
  ProbeArea area cursor → member cursor >>= \case
    -- the domain reaches into it: its record goes, and what lies outside the domain is written again
    Just _ → do
      emit (KeyArea (areaLower area)) Nothing
      next (SplitArea area (boxKeyOf (areaLower area)))
    Nothing → nextInside env area cursor >>= next . maybe (OldAreas (Just (KeyArea (areaLower area)))) (ProbeArea area)
  SplitArea area cursor → do
    member cursor >>= \case
      Just _ → pure ()
      Nothing → do
        upper ← uppers env cursor
        emit (KeyArea (boxTile cursor)) (Just (RecArea upper (areaNode area)))
    nextInside env area cursor >>= next . maybe (OldAreas (Just (KeyArea (areaLower area)))) (SplitArea area)
  NewAreas cursor open → nextMember cursor >>= \case
    Nothing → do
      mapM_ write open
      next (Runs Nothing Nothing)
    Just (key, labelled) → do
      let tile = boxTile key
      sourced ← maybe (pure False) (const (readsSource env tile)) labelled
      case labelled of
        Just anchor | sourced → do
          node ← className hdr anchor
          upper ← uppers env key
          -- boxes come in key order, so the next along x of an area follows it
          case open of
            Just area
              | extends area key upper node → next (NewAreas (Just key) (Just area {areaUpper = upper}))
            _ → do
              mapM_ write open
              next (NewAreas (Just key) (Just (Area tile upper node)))
        _ → next (NewAreas (Just key) open)
  Runs position open → runs env hdr position open
  Todos sequence'
    | sequence' >= hTail hdr → next (Links Nothing)
    | otherwise → do
        lift (getRec (KeyTodo sequence')) >>= \case
          Just (RecTodo (Todo tile done))
            | done /= 0 → do
                covered ← boxHolding env tile >>= member
                when (isJust covered) $ do
                  emit (KeyTodo sequence') (Just (RecTodo (Todo tile 0)))
                  modify (\p → p {progressConsumed = progressConsumed p + 1})
            | otherwise → pure ()
          _ → lift (corrupt (MissingObligation sequence'))
        next (Todos (sequence' + 1))
  Links cursor →
    lift (nextRecord (Just (fromMaybe lastRun cursor))) >>= \case
      Just (key@(KeyLink node), _) → do
        (root, _) ← lift (findRoot node)
        dissolved ← wget (WorkDissolved root)
        when (isJust dissolved) (emit key Nothing)
        next (Links (Just key))
      _ → next Complete
  Complete → pure ()
  where
    next phase' = modify (\p → p {progressPhase = phase'})
    write area = emit (KeyArea (areaLower area)) (Just (RecArea (areaUpper area) (areaNode area)))
    extends (Area lowest (x1, y1, z1) held) (BoxKey z y x) (_, y1', z1') node =
      let BoxKey z0 y0 _ = boxKeyOf lowest
       in held == node && x == x1 && y == y0 && z == z0 && y1' == y1 && z1' == z1
    cut (kind, axis, v) = wput (WorkCut kind axis v) (Just WorkMark)
    -- the greatest key a run could have: the links follow it
    lastRun = KeyRun (Column (AxisCoord maxBound) (AxisCoord maxBound)) maxBound

-- | The next box inside an area, in the order of x, then y, then z.
nextInside ∷ Env → Area → BoxKey → U (Maybe BoxKey)
nextInside env (Area lowest (x1, y1, z1) _) key = do
  let origin = boxKeyOf lowest
      restart axes k = foldl (\acc axis → setAlong axis (keyAlong axis origin) acc) k axes
  x ← upperOf env key AxisX
  if x < x1
    then pure (Just (setAlong AxisX x key))
    else do
      y ← upperOf env key AxisY
      if y < y1
        then pure (Just (restart [AxisX] (setAlong AxisY y key)))
        else do
          z ← upperOf env key AxisZ
          pure (if z < z1 then Just (restart [AxisX, AxisY] (setAlong AxisZ z key)) else Nothing)

-- | Start the domain at one changed cell: the cell itself, then each neighbour its final cell
-- connects to.
seed ∷ Env → Int → Int → Word64 → U ()
seed env index slot tail' = do
  entries ← progressEntries <$> progressNow
  case drop index entries of
    [] → next (Walk 0 tail' 0)
    entry : _ → do
      let tile = replaceTile entry
      changed ← changeAt tile
      case changed of
        Nothing → next (Seed (index + 1) 0 tail')
        Just _
          | slot == 0 → boxHolding env tile >>= \key → admit key tail' >>= next . Seed index 1
          | otherwise → do
              let (axis, up) = directions !! (slot - 1)
              reached ← case stepTile axis up tile of
                Nothing → pure tail'
                Just beside → do
                  ours ← finalAt tile
                  theirs ← finalAt beside
                  if connects tile (cellOpenings ours) beside (cellOpenings theirs)
                    then boxHolding env beside >>= (`admit` tail')
                    else pure tail'
              next (if slot == length directions then Seed (index + 1) 0 reached else Seed index (slot + 1) reached)
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | One face of the box at the head of the queue, over the old terrain.
walk ∷ Env → Word64 → Word64 → Int → U ()
walk env head' tail' face = do
  key ← queuedAt head'
  across ← neighbourBox env key (directions !! face)
  reached ← case across of
    Nothing → pure tail'
    Just (other, near, far) → do
      -- a box holds one content, so its lowest tile speaks for the tile at the face
      ours ← heldAt (boxTile key)
      theirs ← heldAt (boxTile other)
      if connects near (openingsOf ours) far (openingsOf theirs)
        then admit other tail'
        else pure tail'
  if face + 1 < length directions
    then next (Walk head' reached (face + 1))
    else do
      wput (WorkQueue head') Nothing
      next (Walk (head' + 1) reached 0)
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | Look at the next domain box: one with final void and no class starts a class.
scan ∷ Env → Maybe BoxKey → U ()
scan _ cursor = nextMember cursor >>= \case
  Nothing → next (OldAreas Nothing)
  Just (key, Just _) → next (Scan (Just key))
  Just (key, Nothing) → do
    final ← finalAt (boxTile key)
    if hasVoid final
      then do
        wput (WorkBox key) (Just (WorkMember (Just key)))
        wput (WorkClass key) (Just (WorkCounted (Tally False False 7)))
        wput (WorkQueue 0) (Just (WorkWaiting key))
        next (Label key 0 1 0)
      else next (Scan (Just key))
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | One part of labelling the box at the head of the queue: what it adds to its class's tally, or
-- one face of it over the final terrain.
label ∷ Env → BoxKey → Word64 → Word64 → Int → U ()
label env anchor head' tail' slot = do
  key ← queuedAt head'
  if slot == 0
    then do
      count env anchor key
      next (Label anchor head' tail' 1)
    else do
      across ← neighbourBox env key (directions !! (slot - 1))
      reached ← case across of
        Nothing → pure tail'
        Just (other, near, far) → do
          ours ← finalAt (boxTile key)
          theirs ← finalAt (boxTile other)
          if connects near (cellOpenings ours) far (cellOpenings theirs)
            then member other >>= \case
              -- no path of the final terrain leaves the domain
              Nothing → lift (corrupt (ConnectionWithoutComponent far))
              Just (Just _) → pure tail'
              Just Nothing → do
                wput (WorkBox other) (Just (WorkMember (Just anchor)))
                wput (WorkQueue tail') (Just (WorkWaiting other))
                pure (tail' + 1)
            else pure tail'
      if slot < length directions
        then next (Label anchor head' reached (slot + 1))
        else do
          wput (WorkQueue head') Nothing
          next (Label anchor (head' + 1) reached 0)
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | What one box adds to its class.
count ∷ Env → BoxKey → BoxKey → U ()
count env anchor key = do
  let tile = boxTile key
  old ← heldAt tile
  final ← finalAt tile
  (x1, y1, z1) ← uppers env key
  oldRoot ← lift (nodeOf tile old 0 >>= traverse findRoot)
  let upper AxisX = x1
      upper AxisY = y1
      upper AxisZ = z1
      openings = cellOpenings final
      oldShape = cellShapeKey (nowCell old)
      finalShape = cellShapeKey final
      oldKnown = maybe False (rootKnown . snd) oldRoot
      sky = z1 >= topExclusive && any (\p → openingArea (portalOpening p) > 0) (portalsOn TopFace openings)
      shares = oldKnown && voidsOverlap oldShape finalShape
      beyond = if oldKnown then voidAdded oldShape finalShape else hasVoid final
  forM_ oldRoot $ \(root, _) → wput (WorkDissolved root) (Just WorkMark)
  wget (WorkClass anchor) >>= \case
    Just (WorkCounted (Tally known gains axes)) →
      wput (WorkClass anchor) (Just (WorkCounted (Tally (known || sky || shares) (gains || beyond) (axes .&. familyAxes key upper openings))))
    _ → lift (corrupt BadAccounting)

-- | Whether a domain tile's void is that of the source cell once the closure is published: no run
-- will name it.
readsSource ∷ Env → TileCoord → U Bool
readsSource env tile = changeAt tile >>= \case
  Just entry → pure (not (isJust (retainedBody (retainFinal (sourceCell env tile) (replaceFinal entry)))))
  Nothing → do
    now ← heldAt tile
    pure $ case nowRun now of
      Nothing → True
      Just (_, RunValue body _) → body == BodySource

sourceCell ∷ Env → TileCoord → Cell
sourceCell env = cellAt (envSource env) emptyChanges

-- ---------------------------------------------------------------------------
-- Runs

-- | Where the next stretch of levels to be written starts: its column, level and, when a base run
-- holds it, that run.
data Stretch = Stretch !Column !Int64 !(Maybe (Int64, Int64, RunValue))

-- | The first stretch at or after a position that a base run or a changed cell holds.
stretchFrom ∷ Maybe (Column, Int64) → U (Maybe Stretch)
stretchFrom position = do
  covering ← case position of
    Nothing → pure Nothing
    Just (column, z) → lift (floorRun column z) >>= \found → pure $ case found of
      Just run@(_, hi, _) | z < hi → Just (Stretch column z (Just run))
      _ → Nothing
  held ← case covering of
    Just stretch → pure (Just stretch)
    Nothing → lift (nextRecord (uncurry KeyRun <$> position)) >>= \case
      Just (KeyRun column lo, record) | Just (hi, run) ← recordRun record → pure (Just (Stretch column lo (Just (lo, hi, run))))
      _ → pure Nothing
  entries ← progressEntries <$> progressNow
  let changes =
        sortOn
          fst
          [ ((Column x y, axisValue z), replaceTile e)
          | e ← entries
          , let TileCoord x y z = replaceTile e
          , maybe True ((Column x y, axisValue z) >=) position
          ]
  waitingChange ← firstChanged changes
  pure $ case (held, waitingChange) of
    (Just stretch@(Stretch column z _), Just at@(column', z'))
      | (column, z) <= at → Just stretch
      | otherwise → Just (Stretch column' z' Nothing)
    (Just stretch, Nothing) → Just stretch
    (Nothing, Just (column, z)) → Just (Stretch column z Nothing)
    (Nothing, Nothing) → Nothing
  where
    firstChanged [] = pure Nothing
    firstChanged ((at, tile) : rest) = changeAt tile >>= \case
      Just _ → pure (Just at)
      Nothing → firstChanged rest

-- | Rewrite one stretch of one column. The run being built is extended by a stretch that holds the
-- same, and written when the next cannot join it.
runs ∷ Env → Header → Maybe (Column, Int64) → Maybe Open → U ()
runs env hdr position open = stretchFrom position >>= \case
  Nothing → do
    mapM_ close open
    next (Todos (hHead hdr))
  Just (Stretch column@(Column x y) low held) → do
    let tile = TileCoord x y (AxisCoord low)
    high ← case held of
      Just (_, hi, _) → min hi <$> lift (nextCut (envConnectivity env) bounds AxisZ low)
      Nothing → pure (low + 1)
    value ← stretchValue env hdr tile held
    open' ← case (open, value) of
      (Just (Open c lo hi piece), Just new)
        | c == column && hi == low && mergeable piece new → pure (Just (Open c lo high piece))
      _ → do
        mapM_ close open
        pure (Open column low high <$> value)
    -- a base run's record goes from its own key; a run built from there writes it again
    case held of
      Just (lo, _, _) | lo == low → emit (KeyRun column low) Nothing
      _ → pure ()
    next (Runs (Just (column, high)) open')
  where
    next phase' = modify (\p → p {progressPhase = phase'})
    close (Open column lo hi piece) = emit (KeyRun column lo) (Just (runRecord hi (pieceRun column lo piece)))
    mergeable (PieceAir a) (PieceAir b) = a == b
    mergeable (PieceRun r) (PieceRun t) = r == t && rvBody r /= BodySource && maybe True rebuiltName (rvOrigin r)
    mergeable _ _ = False

-- | What a stretch holds once the closure is published, or nothing when it holds no run: THE one
-- rule for a run's membership. A changed cell takes the retention rule's body under its final
-- class. A domain cell a run covers keeps its body under its class, and a run that only named a
-- source void goes, since an area names it. Every other stretch is written as it was.
stretchValue ∷ Env → Header → TileCoord → Maybe (Int64, Int64, RunValue) → U (Maybe Piece)
stretchValue env hdr tile@(TileCoord x y _) held = do
  labelled ← boxHolding env tile >>= member
  changed ← changeAt tile
  case (changed, held) of
    (Just entry, _) →
      case retainedBody (retainFinal (sourceCell env tile) (replaceFinal entry)) of
        Nothing → pure Nothing
        Just body → do
          node ← case labelled of
            Just (Just anchor) | hasVoid (replaceFinal entry) → Just <$> className hdr anchor
            _ → pure Nothing
          pure (Just (named body node))
    (Nothing, Just (runLow, _, run@(RunValue body _))) → do
      now ← heldAt tile
      case labelled of
        Just (Just anchor)
          | isJust (nowRun now) →
              if body == BodySource
                then pure Nothing
                else Just . named body . Just <$> className hdr anchor
        _ → pure (Just (runPiece (Column x y) runLow run))
    (Nothing, Nothing) → pure Nothing
  where
    named BodyAir (Just node) = PieceAir node
    named body node = PieceRun (RunValue body node)
