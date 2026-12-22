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
-- The grid's boundaries are those the base records name, looked up as needed ('fetchBound'), and
-- both ends of every requested tile.
--
-- 1. The /domain/ is walked: the changed cells, the neighbours their final cells connect to, and
--    every box their old voids reach. No path of the final terrain leaves it.
-- 2. Its final voids are labelled into connected /classes/. A class is known when it reaches the
--    sky or shares positive volume with known old void, and gains when it holds void that was not
--    known. Each class gets a forest record under its name, and every old root of the domain is
--    replaced.
-- 3. Membership is written by one rule, from the old records, both final cells and the domain
--    together: a source box of the domain gets an area naming its class; a run segment of the domain
--    names its class itself; whatever an old area or run held outside the domain is written again
--    unchanged.
-- 4. Obligations of the domain are finished and the forest links of the replaced classes deleted.
--
-- The finished candidate stays in the private records: its outputs and the control record that
-- counts them and holds a digest of them. 'closureOpen' reads the next header from the control
-- record, with a cursor bound to that preparation, and 'closureOutput' one write at a time,
-- carrying the count and digest of what was taken, which it compares with that preparation's
-- before it answers that none is left;
-- 'closureCandidate' reads it whole the same way. A store publishes by switching to what it holds,
-- once it has been told there is no more.
--
-- State, ownership and lifetime: none. Every function is pure; the private records are the
-- caller's.
module Hetoimasia.Terrain.Internal.Discovery.Closure
  ( ClosureOutcome (..)
  , ClosureStep (..)
  , ClosureMissing (..)
  , ClosureUnfinished (..)
  , closureOpen
  , ClosureTaken
  , takenAfter
  , takenWrites
  , closureOutput
  , closureCandidate
  , beginClosure
  , beginClosureTraced
  , stepClosure
  , stepClosureTraced
  , stepClosureWithin
  , stageClosure
  , sealingEdited
  ) where

import Control.Monad (ap, forM_, when)
import Data.Bits (xor)
import Data.Char (ord)
import Data.Int (Int64)
import Data.List (find, sortOn)
import Data.Word (Word64)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), cellShapeKey)
import Hetoimasia.Terrain.Changes (CellReplacement (..), emptyChanges, maxRecipeReplacedCells, resolveReplacements)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Internal.Cell (bottomLevel, topExclusive)
import Hetoimasia.Terrain.Internal.Changes (retainFinal)
import Hetoimasia.Terrain.Internal.Column (columnView, runsIn)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Axis (..), componentMemberFrom)
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..))
import Hetoimasia.Terrain.Internal.Discovery.Core hiding (Step (..))
import Hetoimasia.Terrain.Internal.Discovery.Grid
import Hetoimasia.Terrain.Internal.Discovery.Limits
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Internal.Discovery.Volume (voidAdded, voidsOverlap)
import Hetoimasia.Terrain.Internal.Discovery.Work
import Hetoimasia.Terrain.Residency (Revision (..))
import Hetoimasia.Terrain.Opening (cellComponents, openingArea, portalOpening, portalsOn)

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
  | -- | The candidate is complete in the private records: 'closureCandidate' reads it.
    ClosureFinished
  | -- | A record has not been supplied. What the units before it wrote stands.
    ClosureSuspended !ClosureMissing [WorkWrite]
  | -- | The header is not the one the preparation is pinned to; it can only be discarded.
    ClosureOutdated
  deriving stock (Eq, Show)

-- | The record a suspended step waits for.
data ClosureMissing
  = MissingTerrain !Lookup
  | MissingPrivate !WorkLookup
  deriving stock (Eq, Show)

-- | Why the private records hold no candidate for a header.
data ClosureUnfinished
  = -- | The preparation has units left to do, or there is none.
    ClosureNotFinished
  | -- | The header is not the one the preparation is pinned to.
    ClosureStale
  | -- | The outputs and gaining classes are not those the control record counts and digests.
    ClosureIncomplete
  | -- | A private record has not been supplied.
    ClosureUnsupplied !WorkLookup
  deriving stock (Eq, Show)

-- | The control record of a finished preparation pinned to a header.
completed ∷ Header → WorkProvider → Either ClosureUnfinished ClosureProgress
completed hdr work = do
  progress ← case workRecord work WorkProgress of
    -- a control record holding exact corner contents is none this preparation wrote ('workRecordSupported')
    WorkFound record@(WorkState p)
      | not (workRecordSupported record) → Left ClosureIncomplete
      | progressPhase p == Complete → Right p
    WorkUnavailable k → Left (ClosureUnsupplied k)
    _ → Left ClosureNotFinished
  when (progressBase progress /= hAuthority hdr) (Left ClosureStale)
  pure progress

-- | The header a finished preparation's candidate leads to, and the cursor over its writes:
-- its control record, and whether a class gained known void. The two belong to that preparation.
closureOpen ∷ Header → WorkProvider → Either ClosureUnfinished (Header, ClosureTaken)
closureOpen hdr work = do
  progress ← completed hdr work
  gains ← case workAbove work belowGains of
    WorkFound (WorkGain _, _) → Right True
    WorkUnavailable k → Left (ClosureUnsupplied k)
    _ → Right False
  when (gains /= (progressGained progress > 0)) (Left ClosureIncomplete)
  next ← nextHeader hdr gains progress
  pure (next, ClosureTaken (progressStamp progress) Nothing 0 0)

-- | A hash of a finished preparation's control record.
progressStamp ∷ ClosureProgress → Word64
progressStamp = hashed . show

nextHeader ∷ Header → Bool → ClosureProgress → Either ClosureUnfinished Header
nextHeader hdr gains progress = do
  let base = progressBase progress
      advance revision = either (const (Left ClosureStale)) Right (bump revision)
  content ← advance (authContent base)
  knowledge ← if gains then advance (authKnowledge base) else Right (authKnowledge base)
  store ← advance (authStore base)
  pure
    hdr
      { hAuthority = base {authContent = content, authKnowledge = knowledge, authStore = store}
      , hBytes = hBytes hdr + progressGrown progress
      , hReplaced = True
      , hRebuilt = True
      , hConsumed = hConsumed hdr + progressConsumed progress
      }

-- | What a publisher has taken of a finished candidate: the preparation it was opened on, the
-- key of its last write, how many it took and the sum of their hashes. A publisher may keep it
-- to resume; only 'closureOpen' and 'closureOutput' make one.
data ClosureTaken = ClosureTaken !Word64 !(Maybe RecordKey) !Int !Word64
  deriving stock (Eq, Show)

-- | The key of the last write taken.
takenAfter ∷ ClosureTaken → Maybe RecordKey
takenAfter (ClosureTaken _ after _ _) = after

-- | How many writes were taken.
takenWrites ∷ ClosureTaken → Int
takenWrites (ClosureTaken _ _ number _) = number

-- | The next write of a finished candidate and what has then been taken, one lookup at a time.
-- 'Nothing' once none is left, the control record is still the one the cursor was opened on and
-- what was taken is what it counts and digests: only then are the writes the candidate's. A
-- missing or substituted output, or another preparation's records, is 'ClosureIncomplete'.
closureOutput ∷ Header → WorkProvider → ClosureTaken → Either ClosureUnfinished (Maybe ((RecordKey, Maybe Record), ClosureTaken))
closureOutput hdr work (ClosureTaken stamp after number digest) =
  case workAbove work (maybe belowOutputs WorkOutput after) of
    WorkFound (WorkOutput key, record@(WorkWrites value))
      -- an output holding exact corner contents is none this preparation wrote ('workRecordSupported')
      | not (workRecordSupported record) → Left ClosureIncomplete
      | otherwise → Right (Just ((key, value), ClosureTaken stamp (Just key) (number + 1) (digest + writeDigest key value)))
    WorkUnavailable k → Left (ClosureUnsupplied k)
    _ → do
      progress ← completed hdr work
      if progressStamp progress == stamp && number == progressWrites progress && digest == progressDigest progress
        then Right Nothing
        else Left ClosureIncomplete

-- | Above every count and below every gaining class.
belowGains ∷ WorkKey
belowGains = WorkGain (BoxKey minBound minBound minBound)

-- | Above every gaining class and below every output.
belowOutputs ∷ WorkKey
belowOutputs = WorkGain (BoxKey maxBound maxBound maxBound)

-- | The candidate a finished preparation holds, read from its private records alone and bound to
-- the header it is pinned to. It reads every output into memory, as applying a candidate does;
-- it is no step's charge. Its report counts the changed entries, the obligations finished, the
-- classes that gained known void, the writes and their bytes with the header.
closureCandidate ∷ Header → WorkProvider → Either ClosureUnfinished Candidate
closureCandidate hdr work = do
  progress ← completed hdr work
  (next, opened) ← closureOpen hdr work
  gained ← gains belowGains []
  when
    (length gained /= progressGained progress || sum (map gainDigest gained) /= progressGainDigest progress)
    (Left ClosureIncomplete)
  writes ← outputs opened []
  let report =
        Report
          { reportUpdates = progressChanged progress
          , reportJoins = 0
          , reportRetired = fromIntegral (progressConsumed progress)
          , reportReads = 0
          , reportAttemptedReads = 0
          , reportWrites = progressWrites progress
          , reportDeltaBytes = headerBytes + progressDelta progress
          , reportScratchBytes = 0
          , reportNewlyKnown = [RebuiltNode (authContent (hAuthority next)) (boxTile anchor) True | anchor ← gained]
          , reportPendingAfter = pendingObligations next
          }
  -- an entry changes its cell exactly when its final cell is not the one observed: a preparation begins only for a request
  -- whose every observation is the cell the records resolve
  pure (Candidate (progressBase progress) next writes True (not (null gained)) report (sealingEdited (progressEntries progress)))
  where
    gains after acc = case workAbove work after of
      WorkFound (key@(WorkGain anchor), _) → gains key (anchor : acc)
      WorkUnavailable k → Left (ClosureUnsupplied k)
      _ → Right (reverse acc)
    outputs taken acc =
      closureOutput hdr work taken >>= \case
        Just (write, further) → outputs further (write : acc)
        Nothing → Right (reverse acc)

-- | The tiles a sealing replacement changes, in tile order: the entries whose final cell is not the cell observed. A preparation
-- begins only for a request whose every observation is exactly the cell the records resolve at its base ('stageReplacement'
-- answers any other stale), so an entry changes its cell exactly when its final cell differs from its observation.
sealingEdited ∷ [CellReplacement] → [TileCoord]
sealingEdited entries = [replaceTile e | e ← sortOn replaceTile entries, replaceFinal e /= replaceObserved e]

-- | The digest of one write and of one gaining class: a hash of what is written. The control
-- record holds their sums, which bind a finished preparation to exactly its outputs.
writeDigest ∷ RecordKey → Maybe Record → Word64
writeDigest key value = hashed (show (key, value))

gainDigest ∷ BoxKey → Word64
gainDigest = hashed . show

-- | The 64-bit FNV-1a hash of a string's code points.
hashed ∷ String → Word64
hashed = foldl' (\h c → (h `xor` fromIntegral (ord c)) * 1099511628211) 14695981039346656037

-- ---------------------------------------------------------------------------
-- Entry

-- | Put a replacement of one or two observed cells to 'stageReplacement', and start a preparation
-- when it answers 'MaySeal'. A certified, malformed, stale or unchanged request has exactly that
-- entry's answer. A closure's inputs are at most 'maxRecipeReplacedCells' whatever the ground, so a request of more is
-- 'PlaceInvalid' here even over a function source, whose three cells 'stageReplacement' itself takes.
beginClosure ∷ Env → Header → Provider → Allowance → [CellReplacement] → Either Refusal ClosureOutcome
beginClosure env hdr prov allow entries = fst (beginClosureTraced env hdr prov allow entries)

-- | 'beginClosure' and the records the provider answered it.
beginClosureTraced ∷ Env → Header → Provider → Allowance → [CellReplacement] → (Either Refusal ClosureOutcome, ReadSet)
beginClosureTraced env hdr prov allow entries = if not (null (drop maxRecipeReplacedCells entries)) then (Right (ClosureDecided PlaceInvalid), noReads) else case stageReplacementTraced env hdr prov allow entries of
  (Left refusal, rs) → (Left refusal, rs)
  -- only a recipe answers 'MaySeal': over a function source a replacement never rebuilds
  (Right MaySeal, rs) → case envRecipe env of
    Nothing → (Left (Corrupt RecipeOnly), rs)
    Just recipe → (maybe (Left (Corrupt BadAccounting)) begin (resolveReplacements (recipeSource recipe) entries), rs)
  (Right outcome, rs) → (Right (ClosureDecided outcome), rs)
  where
    limits = envLimits env
    base = hAuthority hdr
    begin resolved = do
      -- no revision a finished closure surely advances may wrap; knowledge is checked once it is
      -- known to advance
      mapM_ (bumped . ($ base)) [authContent, authStore]
      let empty = ClosureProgress base (sortOn replaceTile resolved) (Seed 0 0 0) 0 0 0 0 0 0 0 0 0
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
-- this step's reads, writes of private records, written bytes and scratch; the private records
-- together, and the candidate, are bounded by the retained limit beside the base. A step that
-- cannot do even one unit is refused with the resource, the figure its rejected charge would have
-- reached and the figure available; nothing is read or written beyond what was charged.
stepClosure ∷ Env → Header → Provider → WorkProvider → Allowance → Either Refusal ClosureStep
stepClosure env hdr prov work allow = fst (stepClosureTraced env hdr prov work allow)

-- | 'stepClosure' and every terrain record the provider answered it, those of a unit that did not
-- fit included.
stepClosureTraced ∷ Env → Header → Provider → WorkProvider → Allowance → (Either Refusal ClosureStep, ReadSet)
stepClosureTraced = stepClosureWithin maxBound

-- | 'stepClosureTraced' of at most so many units. None reads nothing and advances by no record. Over a function source no
-- preparation can have begun, and a step is refused.
stepClosureWithin ∷ Int → Env → Header → Provider → WorkProvider → Allowance → (Either Refusal ClosureStep, ReadSet)
stepClosureWithin most env hdr prov0 work allow = case envRecipe env of
  Nothing → (Left (Corrupt RecipeOnly), noReads)
  Just _ → loop 0 (emptyS caps) {sBacking = work}
  where
    limits = envLimits env
    prov = prov0 {providerRebuilt = hRebuilt hdr}
    -- the private records and the candidate are checked against the retained limit by the units
    caps = (capsOf limits allow hdr) {capRetained = maxBound}
    loop units s = if units >= most then (Right (advanced s), readSetOf s) else case runM (unit env hdr) env prov s of
      Right (result, s') → case result of
        Worked → loop (units + 1) s'
        Outdated → (Right ClosureOutdated, readSetOf s')
        Ended
          | units > 0 → (Right (advanced s), readSetOf s')
          | otherwise → (Right ClosureFinished, readSetOf s')
      Left (Failure why _ _ rs) → case why of
        StopCapacity capacity needed
          | units > 0 → (Right (advanced s), rs)
          | otherwise → (Left (CapacityBlocked capacity needed (available capacity)), rs)
        StopMissing k → (Right (ClosureSuspended (MissingTerrain k) (written s)), rs)
        StopWork k → (Right (ClosureSuspended (MissingPrivate k) (written s)), rs)
        StopCorrupt integrity → (Left (Corrupt integrity), rs)
        StopOverflow → (Left AuthorityOverflow, rs)
        -- only a chunk's steps are held to the retained limit once; a closure runs none
        StopRetained needed
          | units > 0 → (Right (advanced s), rs)
          | otherwise → (Left (CapacityBlocked CapacityRetainedBytes needed (available CapacityRetainedBytes)), rs)
    advanced s = ClosureAdvanced (written s)
    written s = Map.toAscList (sWork s)
    available = \case
      CapacityReads → capReads caps
      CapacityWrites → capWrites caps
      CapacityDeltaBytes → capDelta caps
      CapacityScratchBytes → capScratch caps
      CapacityRetainedBytes → limitRetainedBytes limits
      CapacityObligations → limitPendingObligations limits

-- | The whole preparation in one call, over records held in memory and one allowance for each step.
-- The outcome is 'stageReplacement''s for every request of one or two cells it does not answer 'MaySeal', and never
-- 'MaySeal'.
stageClosure ∷ Env → Header → Provider → Allowance → [CellReplacement] → Either Refusal PlaceOutcome
stageClosure env hdr prov allow entries = beginClosure env hdr prov allow entries >>= \case
  ClosureDecided outcome → Right outcome
  ClosureBegun writes → go (applyWork writes emptyBacking)
  where
    go backing = stepClosure env hdr prov (backingProvider backing) allow >>= \case
      ClosureAdvanced writes → go (applyWork writes backing)
      ClosureFinished → either (const (Left (Corrupt BadAccounting))) (Right . PlaceStaged) (closureCandidate hdr (backingProvider backing))
      ClosureSuspended (MissingTerrain k) _ → Right (PlaceSuspended k)
      _ → Left (Corrupt BadAccounting)

readProgress ∷ M ClosureProgress
readProgress = privateGet WorkProgress >>= \case
  Just (WorkState p) → pure p
  _ → corrupt BadAccounting

-- | What one unit did.
data Done = Worked | Outdated | Ended

-- | One unit: read the control record, do what its phase says and write it back.
unit ∷ Env → Header → M Done
unit env hdr = do
  progress ← readProgress
  if progressBase progress /= hAuthority hdr
    then pure Outdated
    else case progressPhase progress of
      Complete → pure Ended
      phase → do
        (_, advanced) ← runU (perform env hdr phase) progress
        let held = headerBytes + hBytes hdr + progressBytes advanced
        when (held > limitRetainedBytes (envLimits env)) (stopWith (StopCapacity CapacityRetainedBytes held))
        privatePut WorkProgress (Just (WorkState advanced))
        pure Worked

-- ---------------------------------------------------------------------------
-- The unit monad: 'M' with the control record

newtype U a = U (ClosureProgress → M (a, ClosureProgress))

runU ∷ U a → ClosureProgress → M (a, ClosureProgress)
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

progressNow ∷ U ClosureProgress
progressNow = U (\p → pure (p, p))

modify ∷ (ClosureProgress → ClosureProgress) → U ()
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
-- already holds. The change in retained bytes, the writes and their accounted bytes (a deleted
-- entry at the size it had) follow the value that replaces the one before.
emit ∷ RecordKey → Maybe Record → U ()
emit key value = do
  base ← lift (getRec key)
  prior ← wget (WorkOutput key)
  let previous = case prior of
        Just (WorkWrites held) → held
        _ → base
      size = maybe 0 (entryBytes key)
      -- what a write of the key costs, if it is one
      cost written
        | written == base = 0
        | otherwise = maybe (maybe 0 (entryBytes key) base) (entryBytes key) written
      writes written = if written == base then 0 else 1
      before = maybe base (const previous) prior
  let bound = maybe 0 (writeDigest key) . written'
      -- what a write of the key holds, if it is one
      written' held = if held == base then Nothing else Just held
  modify $ \p →
    p
      { progressDigest = progressDigest p + bound value - maybe 0 (const (bound previous)) prior
      , progressGrown = progressGrown p + size value - size previous
      , progressDelta = progressDelta p + cost value - cost before
      , progressWrites = progressWrites p + writes value - writes before
      }
  if value /= base
    then wput (WorkOutput key) (Just (WorkWrites value))
    else when (isJust prior) (wput (WorkOutput key) Nothing)

-- ---------------------------------------------------------------------------
-- The grid

-- | The boundaries of the base and of the requested tiles.
bounds ∷ [CellReplacement] → Bounds M
bounds entries =
  Bounds
    { boundAtLeast = \kind axis v → nearest minimum (>= v) kind axis <$> findBound kind axis True v
    , boundAtMost = \kind axis v → nearest maximum (<= v) kind axis <$> findBound kind axis False v
    }
  where
    nearest best within kind axis found =
      case [c | e ← entries, (k, a, c) ← tileBounds (replaceTile e), k == kind, a == axis, within c] <> maybe [] pure found of
        [] → Nothing
        held → Just (best held)

cuts ∷ U (Bounds M)
cuts = bounds . progressEntries <$> progressNow

nextAlong ∷ Env → Axis → Int64 → U Int64
nextAlong _ axis v = cuts >>= \b → lift (recipeM >>= \recipe → nextCut (recipeConn recipe) b axis v)

prevAlong ∷ Env → Axis → Int64 → U Int64
prevAlong _ axis v = cuts >>= \b → lift (recipeM >>= \recipe → prevCut (recipeConn recipe) b axis v)

-- | The upper end of a box on an axis.
upperOf ∷ Env → BoxKey → Axis → U Int64
upperOf env key axis = nextAlong env axis (keyAlong axis key)

uppers ∷ Env → BoxKey → U (Int64, Int64, Int64)
uppers env key = (,,) <$> upperOf env key AxisX <*> upperOf env key AxisY <*> upperOf env key AxisZ

-- | The box that holds a tile.
boxHolding ∷ Env → TileCoord → U BoxKey
boxHolding env tile = do
  let own = boxKeyOf tile
      lower key axis = (\v → setAlong axis v key) <$> prevAlong env axis (keyAlong axis own)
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
          below ← prevAlong env axis (low - 1)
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
    let TileCoord x y z = boxTile key
    wput (WorkColumn (axisValue x) (axisValue y) (axisValue z)) (Just WorkMark)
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
    Right revision → pure (RebuiltNode revision (boxTile anchor) (tallyKnown tally))
    Left _ → lift (stopWith StopOverflow)
  _ → lift (corrupt BadAccounting)

-- ---------------------------------------------------------------------------
-- The phases

perform ∷ Env → Header → Phase → U ()
perform env hdr phase = case phase of
  Seed index slot tail' → seed env index slot tail'
  Walk head' tail' face
    | head' == tail' → next (Scan Nothing)
    | otherwise → walk env head' tail' face
  Scan cursor → scan env cursor
  Label anchor head' tail' slot
    | head' == tail' → do
        -- the record that keeps the class live
        name ← className hdr anchor
        case name of
          RebuiltNode _ _ known → emit (KeyLink name) (Just (RecRoot (Root 1 known)))
          _ → lift (corrupt BadAccounting)
        wget (WorkClass anchor) >>= \case
          Just (WorkCounted tally) | tallyKnown tally && tallyGains tally → do
            -- the knowledge revision it will advance must not wrap
            when (authKnowledge (hAuthority hdr) == Revision maxBound) (lift (stopWith StopOverflow))
            wput (WorkGain anchor) (Just WorkMark)
            modify (\p → p {progressGained = progressGained p + 1, progressGainDigest = progressGainDigest p + gainDigest anchor})
          _ → pure ()
        next (Scan (Just anchor))
    | otherwise → label env anchor head' tail' slot
  OldAreas cursor →
    lift (nextRecord (Just (fromMaybe (KeyTodo maxBound) cursor))) >>= \case
      Nothing → next (NewAreas Nothing Nothing)
      Just (key@(KeyArea lowest), RecArea upper node) → do
        dead ← replaced node
        if dead
          then do
            emit key Nothing
            next (DeadArea (Area lowest upper node) (boxKeyOf lowest))
          else next (ProbeArea (Area lowest upper node) (boxKeyOf lowest))
      Just (key, _) → lift (corrupt (MalformedRecord key))
  DeadArea area cursor → do
    retiresNothing env (boxTile cursor)
    nextInside env (boxKeyOf (areaLower area)) (areaUpper area) cursor >>= next . maybe (OldAreas (Just (KeyArea (areaLower area)))) (DeadArea area)
  -- a root with no record is not met among the links
  Roots cursor →
    lift (privateAbove (maybe (WorkClass (BoxKey maxBound maxBound maxBound)) WorkDissolved cursor)) >>= \case
      Just (WorkDissolved node, _) → do
        stored ← lift (getRec (KeyLink node))
        case (node, stored) of
          (SrcNode _, Nothing) → next (SourceCheck node Nothing 0 Nothing)
          _ → next (Roots (Just node))
      _ → next (Links Nothing)
  SourceCheck name resume found box → case name of
    SrcNode source → lift recipeM >>= \recipe → case componentMemberFrom (recipeConn recipe) (recipeMembers recipe) source found of
      Nothing → next (maybe (Roots (Just name)) (Links . Just) resume)
      Just (at, Nothing) → next (SourceCheck name resume (at + 1) Nothing)
      Just (at, Just range) → case box of
        Nothing → next (SourceCheck name resume at (Just (rangeLowest range)))
        Just cursor → do
          retiresNothing env (boxTile cursor)
          nextInside env (rangeLowest range) (rangeUpper range) cursor >>= next . \case
            Just further → SourceCheck name resume at (Just further)
            Nothing → SourceCheck name resume (at + 1) Nothing
    _ → lift (corrupt BadAccounting)
  ProbeArea area cursor → member cursor >>= \case
    -- the domain reaches into it: its record goes, and what lies outside the domain is written again
    Just _ → do
      emit (KeyArea (areaLower area)) Nothing
      next (SplitArea area (boxKeyOf (areaLower area)))
    Nothing → nextInside env (boxKeyOf (areaLower area)) (areaUpper area) cursor >>= next . maybe (OldAreas (Just (KeyArea (areaLower area)))) (ProbeArea area)
  SplitArea area cursor → do
    member cursor >>= \case
      Just _ → pure ()
      Nothing → do
        upper ← uppers env cursor
        emit (KeyArea (boxTile cursor)) (Just (RecArea upper (areaNode area)))
    nextInside env (boxKeyOf (areaLower area)) (areaUpper area) cursor >>= next . maybe (OldAreas (Just (KeyArea (areaLower area)))) (SplitArea area)
  NewAreas cursor open → nextMember cursor >>= \case
    Nothing → do
      mapM_ write open
      next (Runs Nothing Nothing)
    Just (key, labelled) → do
      let tile = boxTile key
      sourced ← maybe (pure False) (const (readsSource tile)) labelled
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
    | sequence' >= hTail hdr → next (Roots Nothing)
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
        (root, held, hops) ← lift (walkToRoot node)
        dissolved ← wget (WorkDissolved root)
        if isJust dissolved
          then do
            emit key Nothing
            -- a run or area outside the domain is looked at where it is rewritten; a source
            -- component's name also holds voids no record writes
            case node of
              SrcNode _ → next (SourceCheck node (Just key) 0 Nothing)
              _ → next (Links (Just key))
          else do
            -- a link that survives into a history with a closure must keep that history's bound:
            -- a history that breaks it is not rebuilt, and stays as readable as it was
            when (hops > maxClosureChain || toInteger (rootSize held) < 2 ^ hops) (lift (corrupt (ChainTooLong node)))
            wget (WorkCount root) >>= \case
              Just (WorkNumber n) → wput (WorkCount root) (Just (WorkNumber (n + 1)))
              _ → wput (WorkCount root) (Just (WorkNumber 1))
            next (Links (Just key))
      _ → do
        progress ← progressNow
        let retained = headerBytes + hBytes hdr + progressGrown progress
        -- the whole change, measured once
        when (retained > limitRetainedBytes (envLimits env)) (lift (stopWith (StopCapacity CapacityRetainedBytes retained)))
        next (Counts Nothing)
  Counts cursor → do
    -- below every count: the key before the first is a class tally's greatest
    let from = maybe (WorkClass (BoxKey maxBound maxBound maxBound)) WorkCount cursor
    lift (privateAbove from) >>= \case
      Just (WorkCount root, WorkNumber counted) → do
        (_, held) ← lift (findRoot root)
        when (rootSize held > counted) (lift (corrupt (OversizedClass root)))
        next (Counts (Just root))
      _ → next Complete
  Complete → pure ()
  where
    next phase' = modify (\p → p {progressPhase = phase'})
    write area = emit (KeyArea (areaLower area)) (Just (RecArea (areaUpper area) (areaNode area)))
    extends (Area lowest (x1, y1, z1) held) (BoxKey z y x) (_, y1', z1') node =
      let BoxKey z0 y0 _ = boxKeyOf lowest
       in held == node && x == x1 && y == y0 && z == z0 && y1' == y1 && z1' == z1
    -- the greatest key a run could have: the links follow it
    lastRun = KeyRun (Column (AxisCoord maxBound) (AxisCoord maxBound)) maxBound

-- | The next grid box inside a block of terrain, in the order of x, then y, then z.
nextInside ∷ Env → BoxKey → (Int64, Int64, Int64) → BoxKey → U (Maybe BoxKey)
nextInside env origin (x1, y1, z1) key = do
  let restart axes k = foldl (\acc axis → setAlong axis (keyAlong axis origin) acc) k axes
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

-- | Whether the class a name belongs to is one the closure replaces.
replaced ∷ Node → U Bool
replaced node = do
  (root, _) ← lift (findRoot node)
  isJust <$> wget (WorkDissolved root)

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
          | slot == 0 → do
              modify (\p → p {progressChanged = progressChanged p + 1})
              boxHolding env tile >>= \key → admit key tail' >>= next . Seed index 1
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
    else next (Walk (head' + 1) reached 0)
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | Look at the next domain box: its old class is replaced, and one with final void and no class
-- starts one.
scan ∷ Env → Maybe BoxKey → U ()
scan _ cursor = nextMember cursor >>= \case
  Nothing → next (OldAreas Nothing)
  Just (key, labelled) → do
    dissolve (boxTile key)
    final ← finalAt (boxTile key)
    case labelled of
      Nothing | hasVoid final → do
        wput (WorkBox key) (Just (WorkMember (Just key)))
        wput (WorkClass key) (Just (WorkCounted (Tally False False)))
        wput (WorkQueue 0) (Just (WorkWaiting key))
        next (Label key 0 1 0)
      _ → next (Scan (Just key))
  where
    next phase' = modify (\p → p {progressPhase = phase'})
    -- the root of the void the box held, filled or not, and its family's name
    dissolve tile = do
      old ← heldAt tile
      node ← lift (nodeOf tile old 0)
      forM_ node $ \name → do
        (root, _) ← lift (findRoot name)
        wput (WorkDissolved root) (Just WorkMark)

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
        else next (Label anchor (head' + 1) reached 0)
  where
    next phase' = modify (\p → p {progressPhase = phase'})

-- | What one box adds to its class.
count ∷ Env → BoxKey → BoxKey → U ()
count env anchor key = do
  let tile = boxTile key
  old ← heldAt tile
  final ← finalAt tile
  top ← upperOf env key AxisZ
  oldRoot ← lift (nodeOf tile old 0 >>= traverse findRoot)
  let openings = cellOpenings final
      oldShape = cellShapeKey (nowCell old)
      finalShape = cellShapeKey final
      oldKnown = maybe False (rootKnown . snd) oldRoot
      sky = top >= topExclusive && any (\p → openingArea (portalOpening p) > 0) (portalsOn TopFace openings)
      shares = oldKnown && voidsOverlap oldShape finalShape
      beyond = if oldKnown then voidAdded oldShape finalShape else hasVoid final
  wget (WorkClass anchor) >>= \case
    Just (WorkCounted (Tally known gains)) →
      wput (WorkClass anchor) (Just (WorkCounted (Tally (known || sky || shares) (gains || beyond))))
    _ → lift (corrupt BadAccounting)

-- | Whether a domain tile's void is that of the source cell once the closure is published: no run
-- will name it.
readsSource ∷ TileCoord → U Bool
readsSource tile = changeAt tile >>= \case
  Just entry → (\source → not (isJust (retainedBody (retainFinal source (replaceFinal entry))))) <$> sourceCell tile
  Nothing → do
    now ← heldAt tile
    pure $ case nowRun now of
      Nothing → True
      Just (_, RunValue body _) → body == BodySource

sourceCell ∷ TileCoord → U Cell
sourceCell = lift . sourceCellOf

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
      Just (_, hi, run) → stretchEnd env column low hi run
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

-- | Where a stretch of a run that starts at a level ends. Inside the domain, at the end of its
-- grid box. Outside it the run is written as stored, so the stretch ends at the nearest of the
-- run's end, the level where the domain starts again in this column and a level one of its own
-- name records names, a forest link or a dissolved root: another column's cuts end none. The
-- source is consulted for one kind of run, a mask that writes a replaced class's name, because
-- it decides where the mask is effective and so whether the name is held: that stretch also ends
-- where its column's source content changes before that bound, and nothing past the bound is
-- read. Air and exact bodies hold the same at every level whatever the source, and a run that
-- reads its source covers one level. A column that holds a run is one box wide, so its domain
-- boxes are recorded under it.
stretchEnd ∷ Env → Column → Int64 → Int64 → RunValue → U Int64
stretchEnd env column@(Column x y) low hi (RunValue body origin) = do
  let (cx, cy) = (axisValue x, axisValue y)
  box ← lift (privateAbove (WorkColumn cx cy (low - 1)))
  let boxAt = case box of
        Just (WorkColumn bx by z, _) | bx == cx, by == cy → Just z
        _ → Nothing
  if boxAt == Just low
    then min hi <$> nextAlong env AxisZ low
    else do
      linked ← lift (nextRecord (Just (KeyLink (CellNode column low))))
      dissolved ← lift (privateAbove (WorkDissolved (CellNode column low)))
      let own node = case node of
            CellNode other z | other == column → Just z
            _ → Nothing
          names =
            [ boxAt
            , case linked of
                Just (KeyLink node, _) → own node
                _ → Nothing
            , case dissolved of
                Just (WorkDissolved node, _) → own node
                _ → Nothing
            ]
          bound = minimum (hi : [z | Just z ← names, z > low])
      case body of
        BodyMask _ → do
          retired ← maybe (pure False) replaced origin
          recipe ← lift recipeM
          -- the source is not looked at at all unless the name goes
          pure $! case if retired then runsIn (columnView (recipeSource recipe) emptyChanges column) low bound else [] of
            (_, end, _) : _ → end
            [] → bound
        _ → pure bound

-- | What a stretch holds once the closure is published, or nothing when it holds no run: THE one
-- rule for a run's membership. A changed cell takes the retention rule's body under its final
-- class. A domain cell a run covers keeps its body under its class, and no name where it names no
-- void; a run that only named a source void goes, since an area names it. Outside the domain a run
-- is written as stored, and a replaced class that still holds a void there, written or implied,
-- was not one space: the closure is refused. A replaced class's name written where it holds none
-- (a mask over source air) is dropped.
stretchValue ∷ Env → Header → TileCoord → Maybe (Int64, Int64, RunValue) → U (Maybe Piece)
stretchValue env hdr tile@(TileCoord x y _) held = do
  labelled ← boxHolding env tile >>= member
  changed ← changeAt tile
  case (changed, held) of
    (Just entry, _) → do
      source ← sourceCell tile
      case retainedBody (retainFinal source (replaceFinal entry)) of
        Nothing → pure Nothing
        Just body → do
          node ← case labelled of
            Just (Just anchor) | hasVoid (replaceFinal entry) → Just <$> className hdr anchor
            _ → pure Nothing
          pure (Just (named body node))
    (Nothing, Just (runLow, _, run@(RunValue body origin))) → case labelled of
      Nothing → do
        -- refuses where the level's void is held under a name that goes
        retiresNothing env tile
        retired ← maybe (pure False) replaced origin
        pure $
          if not retired
            then Just (runPiece (Column x y) runLow run)
            -- written here and holding nothing: the name goes, and a run that only named goes
            else if body == BodySource then Nothing else Just (PieceRun (RunValue body Nothing))
      Just anchored → do
        now ← heldAt tile
        -- a run names a void only at a level it covers and where that level has one
        let naming = isJust (nowRun now) && hasVoid (nowCell now)
        case anchored of
          Just anchor
            | naming →
                if body == BodySource
                  then pure Nothing
                  else Just . named body . Just <$> className hdr anchor
          _
            | naming || body == BodyAir → pure (Just (runPiece (Column x y) runLow run))
            -- no name is kept where it names nothing; a run that only named goes
            | body == BodySource → pure Nothing
            | otherwise → pure (Just (PieceRun (RunValue body Nothing)))
    (Nothing, Nothing) → pure Nothing
  where
    named BodyAir (Just node) = PieceAir node
    named body node = PieceRun (RunValue body node)


-- | THE retirement rule, which every site that deletes a link, a run's name or an area asks: no
-- void outside the rebuilt domain may be held, written or implied, under a name whose class the
-- closure replaces. Such a class was not one space, and the closure is refused. A domain tile is
-- renamed by the rebuild and asks nothing.
retiresNothing ∷ Env → TileCoord → U ()
retiresNothing env tile = boxHolding env tile >>= member >>= \case
  Just _ → pure ()
  Nothing → do
    now ← heldAt tile
    names ← lift (namesAt tile now)
    forM_ names $ \name → do
      goes ← replaced name
      when goes (lift (corrupt (RetiredNode name)))
