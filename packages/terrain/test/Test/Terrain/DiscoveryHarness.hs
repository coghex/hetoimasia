-- | The explicit independent model and the driver of the discovery specs, over
-- a recipe and over a function source.
--
-- /The oracle/ shares no code with the production overlay. It reads a
-- 'SourceSpec', or ground stated for a function source ('StatedGround'), and a
-- list of removed cells as plain data (the naive scans of
-- "Test.Terrain.Model"), decides which neighbouring cells connect by the
-- sampled exact-rational rule of "Test.Terrain.ConnectivityOracle", floods an
-- explicit finite window cell by cell, and derives what a player knows from
-- first principles: the void cells of a flood component are known when one of
-- them is above the authored sky level (or is a top-level cell open to the
-- upper boundary), or was known before; a solid cell is known when it, over a
-- sampled part of a face, lies against a known void cell's open region, or its
-- own void is known. Its expected knowledge is never read from the production
-- overlay or its query answers.
--
-- /The driver/ stages a removal, applies the candidate, runs discovery batches
-- and checks, after every accepted, refused, suspended and resumed step, the
-- invariants of the retained state and the sandwich the oracle gives: the
-- production knowledge lies between the oracle's knowledge after the removals
-- whose obligations are finished and the oracle's knowledge after every removal,
-- and equals the latter when the obligations are drained.
--
-- /The function side/ does the same over a function source. A function scene
-- states its ground as data; 'withStatedSource', the one builder of its
-- generator, shares no code with the oracle's reading of that data
-- ("Test.Terrain.Model"'s 'statedCell'). Its rig holds the packed chunks of
-- the window's regions (and any more an example names) and begins from a
-- prepared state: every one of those chunks has been processed and the
-- obligations drained, so that knowledge already passes across the chunk
-- faces, before the first event of a trace and before the first oracle check.
-- The setup's reports are checked against the limits like every other, and the
-- queue positions it used never count as a removal: the lower bound of the
-- sandwich is the oracle after the removals whose own obligations are finished.
-- An outcome a rig operation must not have (an edit the stated ground does not
-- lead to expect, a batch idle with work queued, a drain that does not end in
-- the oracle's knowledge, a setup that does not finish) fails the example at
-- once. The function side does not check the number of connections inspected,
-- which counts the library's work; the recipe driver alone checks it.
--
-- It is a domain fixture of this suite, built through the package's public API.
module Test.Terrain.DiscoveryHarness
  ( -- * Scenes
    Scene (..)
  , groundScene
  , cellsOfWindow
  , innerCells
  , patchColumn
  , caveRow

    -- * The driver
  , Delay (..)
  , noDelay
  , delayedProvider
  , countingProvider
  , windowProvider
  , windowMarker
  , Rig (..)
  , newRig
  , rigProvider
  , EditKind (..)
  , editRig
  , editRigP
  , Batch (..)
  , batchRig
  , batchRigP
  , drainRig
  , drainWith
  , pendingOf

    -- * The oracle
  , Removed
  , contentWith
  , oracleSequence
  , oracleKnownVoid
  , oracleKnownSolid
  , modelKnowledge
  , modelKnowledgeWith

    -- * Checks
  , invariants
  , stateViolations
  , compareKnowledge
  , compareDrained
  , compareDrainedWith

    -- * Scenes over a function
  , Region
  , FnScene (..)
  , fnGroundScene
  , fnCaveRow
  , fnCellsOfWindow
  , fnInnerCells
  , windowRegions
  , withStatedSource
  , withFnSceneHeld

    -- * The driver over a function
  , FnRig (..)
  , newFnRig
  , newFnRigHolding
  , fnRigProvider
  , editFnRig
  , editFnRigP
  , editFnRigChecked
  , editFnRigUnchecked
  , drainFnRigUnchecked
  , fnCheckedState
  , batchFnRigChecked
  , batchFnRig
  , batchFnRigP
  , drainFnRig
  , drainFnWith
  , fnPendingOf
  , fnFinished
  , fnWithHistory

    -- * The oracle over a function
  , fnContentWith
  , fnOracleKnownVoid
  , fnOracleKnownSolid

    -- * Checks over a function
  , fnInvariants
  , fnStateViolations
  , fnCompareKnowledge
  , fnCompareDrained
  , fnCompareDrainedWith
  ) where

import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as Map
import Data.IORef (IORef, modifyIORef')
import Data.List (find, nub)
import Data.List.NonEmpty (group)
import qualified Data.List.NonEmpty as NonEmpty
import Data.Maybe (fromMaybe, isJust)
import Data.Proxy (Proxy (..))
import Data.Word (Word64)
import GHC.TypeLits (SomeNat (..), someNatVal)
import System.IO.Unsafe (unsafePerformIO)
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Column (..), mkColumn, zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Connectivity (ConnectivityLimits, defaultConnectivityLimits)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated
  ( GeneratedShape
  , GeneratedSource
  , GeneratorSpec (..)
  , HeldSource
  , PackedChunk
  , Stretch (..)
  , generatedShapeKey
  , holdChunk
  , holding
  , noChunks
  , packChunk
  , withGenerated
  )
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Shape (Side (..), cornerMaskValue, keyCorner)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), SourceSpec (..))
import Test.Terrain.ConnectivityFixtures (mustCompile)
import Test.Terrain.ConnectivityOracle
  ( Cell3
  , Content (..)
  , Window (..)
  , contentOf
  , flood
  , hasVoid
  , inWindow
  , openOn
  , samples
  , topOpens
  , windowCells
  )
import Test.Terrain.GeneratedFixtures (Wide (..))
import Test.Terrain.Model (StatedGround (..), lowest, modelCell, mustSource, mustTile, statedCell, topEnd)

-- ---------------------------------------------------------------------------
-- Scenes

-- | A small authored world: the source, the window the oracle floods, and the
-- first level of unobstructed sky above the ground (everything at or above it
-- is air to the upper limit).
data Scene = Scene
  { sceneName ∷ String
  , sceneSpec ∷ SourceSpec
  , sceneWindow ∷ Window
  , sceneSky ∷ Maybe Integer
  }

-- | Stone from the lowest level to @sky@, then air, with the given patches. The
-- window is @[x0, x1) × [y0, y1)@ from @sky - depth@ to @sky + 3@.
groundScene ∷ String → Integer → (Integer, Integer) → (Integer, Integer) → Integer → [PatchSpec] → Scene
groundScene name sky (x0, x1) (y0, y1) depth patches =
  Scene
    { sceneName = name
    , sceneSpec = SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing (Just sky) "stone" 15] patches
    , sceneWindow = Window (x0, x1) (y0, y1) (sky - depth, sky + 3)
    , sceneSky = Just sky
    }

-- | The cells of the oracle window.
cellsOfWindow ∷ Scene → [Cell3]
cellsOfWindow = windowCells . sceneWindow

-- | The cells compared: the window less its outer ring.
innerCells ∷ Scene → [Cell3]
innerCells scene = [c | c@(x, y, z) ← cellsOfWindow scene, x > x0, x < x1 - 1, y > y0, y < y1 - 1, z > z0, z < z1 - 1]
  where
    Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow scene

-- | A vertical column of one content from @lo@ to @hi@ (exclusive).
patchColumn ∷ Integer → Integer → Integer → Integer → CellSpec → PatchSpec
patchColumn x y lo hi = PatchSpec x y lo hi

-- | A row of air along X at fixed @y@ and level, from @x0@ to @x1@ inclusive.
caveRow ∷ Integer → Integer → Integer → Integer → [PatchSpec]
caveRow y z x0 x1 = [PatchSpec x y z (z + 1) SpecAir | x ← [x0 .. x1]]

-- ---------------------------------------------------------------------------
-- The oracle

-- | A removed cell.
type Removed = Cell3

-- | What a cell holds once the removals are applied, in the oracle's reading.
contentWith ∷ Scene → [Removed] → Cell3 → Maybe Content
contentWith scene removed cell@(_, _, z)
  | z < negate topEnd || z >= topEnd = Nothing
  | otherwise = Just (contentOf (modelCell (sceneSpec scene) [(rx, ry, rz, rz + 1) | (rx, ry, rz) ← removed] cell))

-- | The void cells known after the removals, given the void cells known before.
oracleKnownVoid ∷ Scene → [Removed] → Set Cell3 → Set Cell3
oracleKnownVoid scene removed = knownVoidOver (contentWith scene removed) (sceneWindow scene) (sceneSky scene)

-- | The void cells of a window known given what its cells hold, the sky level
-- and the void cells known before.
knownVoidOver ∷ (Cell3 → Maybe Content) → Window → Maybe Integer → Set Cell3 → Set Cell3
knownVoidOver content window sky previous = Set.fromList [c | (c, comp) ← Map.toList components, Set.member comp knownComponents]
  where
    components = flood content window
    isSeed c@(_, _, z) =
      Set.member c previous
        || maybe False (z >=) sky
        || (z == topEnd - 1 && maybe False topOpens (content c))
    knownComponents = Set.fromList [comp | (c, comp) ← Map.toList components, isSeed c]

-- | The oracle's known void cells after each prefix of a removal sequence: the
-- first element is before any removal.
oracleSequence ∷ Scene → [Removed] → [Set Cell3]
oracleSequence scene removals = scanl step (oracleKnownVoid scene [] Set.empty) [1 .. length removals]
  where
    step previous n = oracleKnownVoid scene (take n removals) previous

-- | The solid cells known given the known void cells: a solid cell is known
-- when its own void is known or, over a sampled point of a shared face, it lies
-- against the open region of a known void cell; the top level also lies against
-- the sky.
oracleKnownSolid ∷ Scene → [Removed] → Set Cell3 → Set Cell3
oracleKnownSolid scene removed = knownSolidOver (contentWith scene removed) (sceneWindow scene)

-- | The solid cells of a window known given what its cells hold and the known
-- void cells.
knownSolidOver ∷ (Cell3 → Maybe Content) → Window → Set Cell3 → Set Cell3
knownSolidOver content window known = Set.fromList [c | c ← Set.toList candidates, solidKnown c]
  where
    candidates =
      Set.filter (inWindow window) (Set.union known (Set.fromList [n | c ← Set.toList known, (_, _, _, step) ← directions, let n = step c]))
        `Set.union` Set.fromList [c | c@(_, _, z) ← windowCells window, z == topEnd - 1]
    solidKnown c = case content c of
      Nothing → False
      Just CAir → False
      Just cc
        | hasVoid cc && Set.member c known → True
        | otherwise → any (exposedTo c cc) directions
    exposedTo c@(_, _, z) cc (index, mine, _, step) =
      let n = step c
       in if inWindow window n && isJust (content n)
            then Set.member n known && maybe False (\nc → exposedTable Lazy.! (index, contentIndex cc, contentIndex nc)) (content n)
            else mine == TopFace && z == topEnd - 1 && exposedTable Lazy.! (6, contentIndex cc, 0)

-- | The six directions: table index, my face, their face and the neighbour.
directions ∷ [(Int, FaceKind, FaceKind, Cell3 → Cell3)]
directions =
  [ (0, WallFace East, WallFace West, \(x, y, z) → (x + 1, y, z))
  , (1, WallFace West, WallFace East, \(x, y, z) → (x - 1, y, z))
  , (2, WallFace South, WallFace North, \(x, y, z) → (x, y + 1, z))
  , (3, WallFace North, WallFace South, \(x, y, z) → (x, y - 1, z))
  , (4, TopFace, BottomFace, \(x, y, z) → (x, y, z + 1))
  , (5, BottomFace, TopFace, \(x, y, z) → (x, y, z - 1))
  ]

contentIndex ∷ Content → Int
contentIndex CAir = 0
contentIndex CBlock = 1
contentIndex (CShape s) = 1 + s

fromContentIndex ∷ Int → Content
fromContentIndex 0 = CAir
fromContentIndex 1 = CBlock
fromContentIndex n = CShape (n - 1)

-- | Whether, over some sampled point of the shared face, the neighbour is open
-- and the cell is not. Index 6 is the sky above: always open.
exposedTable ∷ Lazy.Map (Int, Int, Int) Bool
exposedTable =
  Lazy.fromList
    ( [ ((i, a, b), any (\p → openOn (fromContentIndex b) theirs p && not (openOn (fromContentIndex a) mine p)) samples)
      | (i, mine, theirs, _) ← directions
      , a ← [0 .. 15]
      , b ← [0 .. 15]
      ]
        <> [((6, a, 0), any (\p → not (openOn (fromContentIndex a) TopFace p)) samples) | a ← [0 .. 15]]
    )

-- | What the production queries say of a cell: void known, solid known.
modelKnowledge ∷ Env → Provider → Cell3 → Either String (Bool, Bool)
modelKnowledge = modelKnowledgeWith id

-- | The same through a transformation of the answer, which a negative control
-- uses to model a wrong implementation of one query.
modelKnowledgeWith ∷ (CellKnowledge → CellKnowledge) → Env → Provider → Cell3 → Either String (Bool, Bool)
modelKnowledgeWith f env provider cell = case observedValue (queryCell env provider (mustTile3 cell)) of
  Left u → Left (show u)
  Right ck0 → let ck = f ck0 in Right (cellVoid ck == VoidKnown, cellSolid ck == SolidKnown)
  where
    mustTile3 (x, y, z) = mustTile x y z

-- ---------------------------------------------------------------------------
-- The driver

-- | Records the provider withholds: every lookup in a delayed column, and
-- exact records by key.
data Delay = Delay
  { delayColumns ∷ Set Column
  , delayKeys ∷ Set RecordKey
  }

noDelay ∷ Delay
noDelay = Delay Set.empty Set.empty

-- | A provider that withholds the delayed records and serves the rest.
delayedProvider ∷ Delay → Provider → Provider
delayedProvider d p =
  p
    { fetchRecord = \k → if Set.member k (delayKeys d) then Unavailable (LookupRecord k) else fetchRecord p k
    , fetchFloorRun = \c z →
        if Set.member c (delayColumns d)
          then Unavailable (LookupRecord (KeyRun c z))
          else case fetchFloorRun p c z of
            Found (lo, _, _) | Set.member (KeyRun c lo) (delayKeys d) → Unavailable (LookupRecord (KeyRun c lo))
            other → other
    }

-- | A provider that counts every request made of it, independently of the
-- model's own accounting.
countingProvider ∷ IORef Int → Provider → Provider
countingProvider ref p =
  p
    { fetchRecord = \k → tick ref (fetchRecord p k)
    , fetchFloorRun = \c z → tick ref (fetchFloorRun p c z)
    , fetchArea = tick ref . fetchArea p
    , fetchNext = tick ref . fetchNext p
    , fetchBound = \kind axis up v → tick ref (fetchBound p kind axis up v)
    }

tick ∷ IORef Int → a → a
tick ref x = unsafePerformIO (modifyIORef' ref (+ 1) >> pure x)
{-# NOINLINE tick #-}

-- | A provider that serves only the records in a bounded window and answers
-- every other request 'Unavailable', naming the key that would have to be
-- loaded. A floor lookup that finds a run needs that run's key in the window; one
-- that finds none needs the column's marker (see 'windowMarker').
windowProvider ∷ [Lookup] → Provider → Provider
windowProvider window p =
  p
    { fetchRecord = \k → if LookupRecord k `elem` window then fetchRecord p k else Unavailable (LookupRecord k)
    , fetchFloorRun = \c z → case fetchFloorRun p c z of
        Found run@(lo, _, _) | LookupRecord (KeyRun c lo) `elem` window → Found run
        Found (lo, _, _) → Unavailable (LookupRecord (KeyRun c lo))
        Absent | LookupRecord (windowMarker c) `elem` window → Absent
        Absent → Unavailable (LookupRecord (windowMarker c))
        other → other
    }

-- | The key that stands for "this column holds no run at or below a level" in a
-- window.
windowMarker ∷ Column → RecordKey
windowMarker c = KeyRun c minBound

-- | A scene's running state.
data Rig = Rig
  { rigScene ∷ Scene
  , rigEnv ∷ Env
  , rigRetained ∷ Retained
  , rigRemovals ∷ [Removed]
  -- ^ The removals whose edit candidates were applied, in order.
  , rigDelay ∷ Delay
  , rigReports ∷ [Report]
  -- ^ Every applied candidate's report, newest first.
  , rigLog ∷ [String]
  -- ^ Violations noticed while driving, newest first.
  , rigOracle ∷ [Set Cell3]
  -- ^ The oracle's known void cells before any removal and after each applied
  -- removal, in order.
  }

-- | A fresh rig for a scene under the limits.
newRig ∷ DiscoveryLimits → Scene → Rig
newRig limits scene =
  Rig
    { rigScene = scene
    , rigEnv = mkEnv limits (mustSource (sceneSpec scene)) (fst (mustCompile defaultConnectivityLimits' (sceneSpec scene)))
    , rigRetained = newRetained (ArenaId 1)
    , rigRemovals = []
    , rigDelay = noDelay
    , rigReports = []
    , rigLog = []
    , rigOracle = [oracleKnownVoid scene [] Set.empty]
    }

defaultConnectivityLimits' ∷ ConnectivityLimits
defaultConnectivityLimits' = defaultConnectivityLimits

-- | The provider a step reads through: the retained records minus the delayed.
rigProvider ∷ Rig → Provider
rigProvider rig = delayedProvider (rigDelay rig) (retainedProvider (rigRetained rig))

-- | What staging and applying a removal did.
data EditKind
  = EditApplied Report
  | EditNoOp
  | EditSuspendedOn Lookup
  | EditRefused Refusal
  deriving stock (Eq, Show)

-- | Stage and apply the removal of a cell.
editRig ∷ Allowance → Cell3 → Rig → (Rig, EditKind)
editRig allow cell rig = editRigP (rigProvider rig) allow cell rig

-- | The same through an explicit provider (a bounded window, a counted one).
editRigP ∷ Provider → Allowance → Cell3 → Rig → (Rig, EditKind)
editRigP provider allow cell rig =
  case stageRemoval (rigEnv rig) (retainedHeader (rigRetained rig)) provider allow (mustTile3 cell) of
    Left refusal → (rig, EditRefused refusal)
    Right NoChange → (rig, EditNoOp)
    Right (EditSuspended k) → (rig, EditSuspendedOn k)
    Right (Staged c) → case applyCandidate c (rigRetained rig) of
      Left e → (rig {rigLog = ("apply refused " <> show e) : rigLog rig}, EditNoOp)
      Right retained' →
        let removals' = rigRemovals rig <> [cell]
         in ( rig
            { rigRetained = retained'
            , rigRemovals = removals'
            , rigOracle = rigOracle rig <> [oracleKnownVoid (rigScene rig) removals' (last (rigOracle rig))]
            , rigReports = candidateReport c : rigReports rig
            }
        , EditApplied (candidateReport c)
        )
  where
    mustTile3 (x, y, z) = mustTile x y z

-- | What a discovery batch did.
data Batch
  = BatchIdle
  | BatchProgress Report Halt
  | BatchStalled Lookup
  | BatchRefused Refusal
  deriving stock (Eq, Show)

-- | Run one discovery batch and apply its candidate.
batchRig ∷ Allowance → Rig → (Rig, Batch)
batchRig allow rig = batchRigP (rigProvider rig) allow rig

-- | The same through an explicit provider.
batchRigP ∷ Provider → Allowance → Rig → (Rig, Batch)
batchRigP provider allow rig = case stepDiscovery (rigEnv rig) (retainedHeader (rigRetained rig)) provider allow of
  Left refusal → (rig, BatchRefused refusal)
  Right Idle → (rig, BatchIdle)
  Right (Stalled k) → (rig, BatchStalled k)
  Right (Progress c halt) → case applyCandidate c (rigRetained rig) of
    Left e → (rig {rigLog = ("apply refused " <> show e) : rigLog rig}, BatchIdle)
    Right retained' → (rig {rigRetained = retained', rigReports = candidateReport c : rigReports rig}, BatchProgress (candidateReport c) halt)

-- | Run batches until the obligations are drained, at most a bounded number.
drainRig ∷ Allowance → Rig → Rig
drainRig = drainWith checkedBatch

-- | After every batch of a drain, check the retained state and the knowledge
-- against the oracle's bounds, so an intermediate violation cannot hide behind
-- a correct end state.
checkedBatch ∷ Batch → Rig → Rig
checkedBatch (BatchProgress _ _) rig = rig {rigLog = rigLog rig <> map ("during a drain: " <>) (stateViolations rig)}
checkedBatch _ rig = rig

-- | Drain, calling a hook after every batch.
drainWith ∷ (Batch → Rig → Rig) → Allowance → Rig → Rig
drainWith hook allow = go (100000 ∷ Int)
  where
    go 0 rig = rig {rigLog = "drain did not finish" : rigLog rig}
    go n rig = case batchRig allow rig of
      (rig', BatchProgress r h) → go (n - 1) (hook (BatchProgress r h) rig')
      (rig', other) → hook other rig'

-- | The unfinished obligations.
pendingOf ∷ Rig → Integer
pendingOf = toInteger . pendingObligations . retainedHeader . rigRetained

-- ---------------------------------------------------------------------------
-- Checks

-- | The structural invariants of the retained state: it rebuilds from its own
-- records, the removed runs are exactly the removals applied, the header names
-- exactly the obligations held and no violation was logged.
invariants ∷ Rig → [String]
invariants rig = rigLog rig <> stateViolations' rig

-- | The invariants and the oracle bounds of the current state.
stateViolations ∷ Rig → [String]
stateViolations rig = stateViolations' rig <> compareKnowledge rig

stateViolations' ∷ Rig → [String]
stateViolations' rig =
  case retainedFromRecords (retainedHeader retained) (retainedRecords retained) of
      Left e → ["retained state is not legitimate: " <> show e]
      Right _ → []
    <> [ "removed runs differ from the applied removals"
       | expandedRuns /= Set.fromList (rigRemovals rig)
       ]
    <> concatMap reportBounds (rigReports rig)
    <> [ "connections inspected " <> show inspected <> ", expected " <> show expectedInspected <> ": a connection was inspected twice or lost"
       | inspected /= expectedInspected
       ]
  where
    limits = envLimits (rigEnv rig)
    reportBounds r =
      [ "a report exceeds a limit: " <> show r
      | reportUpdates r > max 1 (limitBatchUpdates limits)
          || reportWrites r > limitDeltaRecords limits
          || reportReads r > limitInspectedRecords limits
          || reportDeltaBytes r > limitDeltaBytes limits
          || reportScratchBytes r > limitScratchBytes limits
      ]
    edits = length (rigRemovals rig)
    inspected = sum (map reportUpdates (rigReports rig)) - edits
    header = retainedHeader (rigRetained rig)
    partial = sum [fromIntegral done - 1 | (KeyTodo _, RecTodo (Todo _ done)) ← retainedRecords (rigRetained rig)] ∷ Int
    expectedInspected = (fromIntegral edgeCount - 1) * fromIntegral (hHead header) + partial
    retained = rigRetained rig
    expandedRuns =
      Set.fromList
        [ (toInteger (axisValue x), toInteger (axisValue y), z)
        | (Column x y, range) ← retainedRemovals retained
        , z ← [zRangeLo range .. zRangeHi range - 1]
        ]

-- | Compare production knowledge with the oracle's sandwich over the window's
-- inner cells: between the knowledge after the removals whose obligations are
-- finished and the knowledge after every removal.
compareKnowledge ∷ Rig → [String]
compareKnowledge rig = concatMap check inner
  where
    scene = rigScene rig
    sequenceK = rigOracle rig
    finished = fromIntegral (hHead (retainedHeader (rigRetained rig)))
    lowerVoid = sequenceK !! min finished (length sequenceK - 1)
    upperVoid = last sequenceK
    lowerSolid = oracleKnownSolid scene (take finished (rigRemovals rig)) lowerVoid
    upperSolid = oracleKnownSolid scene (rigRemovals rig) upperVoid
    Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow scene
    inner = [c | c@(x, y, z) ← cellsOfWindow scene, x > x0, x < x1 - 1, y > y0, y < y1 - 1, z > z0, z < z1 - 1]
    provider = retainedProvider (rigRetained rig)
    check c = case modelKnowledge (rigEnv rig) provider c of
      Left e → [show c <> ": query unresolved " <> e]
      Right (v, s) →
        [show c <> ": void known " <> show v <> " outside oracle bounds" | v /= Set.member c upperVoid && (v || Set.member c lowerVoid)]
          <> [show c <> ": solid known " <> show s <> " outside oracle bounds" | s /= Set.member c upperSolid && (s || Set.member c lowerSolid)]

-- | Compare production knowledge with the oracle exactly; use it when the
-- obligations are drained.
compareDrained ∷ Rig → [String]
compareDrained = compareDrainedWith id

-- | The exact comparison through a transformation of the production answers.
compareDrainedWith ∷ (CellKnowledge → CellKnowledge) → Rig → [String]
compareDrainedWith f rig =
  [ "obligations remain: " <> show (pendingOf rig) | pendingOf rig /= 0 ]
    <> concatMap check inner
  where
    scene = rigScene rig
    knownV = last (rigOracle rig)
    knownS = oracleKnownSolid scene (rigRemovals rig) knownV
    Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow scene
    inner = [c | c@(x, y, z) ← cellsOfWindow scene, x > x0, x < x1 - 1, y > y0, y < y1 - 1, z > z0, z < z1 - 1]
    provider = retainedProvider (rigRetained rig)
    check c = case modelKnowledgeWith f (rigEnv rig) provider c of
      Left e → [show c <> ": query unresolved " <> e]
      Right (v, s) →
        [show c <> ": void known " <> show v <> ", oracle " <> show (Set.member c knownV) | v /= Set.member c knownV]
          <> [show c <> ": solid known " <> show s <> ", oracle " <> show (Set.member c knownS) | s /= Set.member c knownS]

-- ---------------------------------------------------------------------------
-- Scenes over a function

-- | A chunk, by region: X and Y in units of 16 columns, Z in units of 32 levels.
type Region = (Integer, Integer, Integer)

-- | A small world over a function source: its ground stated as data, and the
-- window the oracle floods.
data FnScene = FnScene
  { fnSceneName ∷ String
  , fnSceneGround ∷ StatedGround
  , fnSceneWindow ∷ Window
  }

-- | Stone from the lowest level to @sky@, then air, with the given cells, over
-- the materials @stone@ and @slab@. The window is @[x0, x1) × [y0, y1)@ from
-- @sky - depth@ to @sky + 3@.
fnGroundScene ∷ String → Integer → (Integer, Integer) → (Integer, Integer) → Integer → [(Cell3, Maybe (String, Int))] → FnScene
fnGroundScene name sky (x0, x1) (y0, y1) depth cells =
  FnScene
    { fnSceneName = name
    , fnSceneGround = StatedGround ["stone", "slab"] sky [(sky, "stone", 15)] cells
    , fnSceneWindow = Window (x0, x1) (y0, y1) (sky - depth, sky + 3)
    }

-- | A row of air along X at fixed @y@ and level, from @x0@ to @x1@ inclusive.
fnCaveRow ∷ Integer → Integer → Integer → Integer → [(Cell3, Maybe (String, Int))]
fnCaveRow y z x0 x1 = [((x, y, z), Nothing) | x ← [x0 .. x1]]

-- | The cells of a function scene's window.
fnCellsOfWindow ∷ FnScene → [Cell3]
fnCellsOfWindow = windowCells . fnSceneWindow

-- | The cells compared: the window less its outer ring.
fnInnerCells ∷ FnScene → [Cell3]
fnInnerCells scene = [c | c@(x, y, z) ← fnCellsOfWindow scene, x > x0, x < x1 - 1, y > y0, y < y1 - 1, z > z0, z < z1 - 1]
  where
    Window (x0, x1) (y0, y1) (z0, z1) = fnSceneWindow scene

-- | The chunks a window's cells lie in.
windowRegions ∷ Window → [Region]
windowRegions (Window (x0, x1) (y0, y1) (z0, z1)) =
  [ (rx, ry, rz)
  | rx ← [x0 `div` 16 .. (x1 - 1) `div` 16]
  , ry ← [y0 `div` 16 .. (y1 - 1) `div` 16]
  , rz ← [z0 `div` 32 .. (z1 - 1) `div` 32]
  ]

regionCoord ∷ Region → RegionCoord
regionCoord (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

-- | What the continuation makes of the function source that stated ground
-- describes: the one builder of a function scene's generator. Its materials are
-- the stated ones in order, its lowest level is at or below every stated cell
-- and the top of the first band (which must be a full block, the material below
-- the lowest level), its highest level and every column's sky level are the
-- stated sky, and its chunk function gives each level the stated cell there or
-- else the band's. It reads the data through a map and never through the
-- oracle's reading.
withStatedSource ∷ StatedGround → (∀ s. GeneratedSource s → r) → r
withStatedSource ground k = cells `seq` case someNatVal (toInteger (length materials)) of
  Just (SomeNat (_ ∷ Proxy n)) → withGenerated (spec ∷ GeneratorSpec (Wide n)) (\e → error ("the stated ground was refused: " <> show e)) k
  Nothing → error "a stated ground declares no materials"
  where
    materials = statedMaterials ground
    sky = statedSky ground
    bands = statedBands ground
    rockName = case bands of
      (_, name, 15) : _ → name
      _ → error "the first band of stated ground must be a full block"
    -- a cell stated twice would have two meanings (the oracle reads the first): refused, forced
    -- before the source is handed on, whatever chunks are later read
    cells = Map.fromListWithKey (\c _ _ → error ("a stated cell is given twice: " <> show c)) (statedCells ground)
    firstTop = case bands of
      (top, _, _) : _ → top
      [] → sky
    lowestLevel = max lowest (minimum ((sky - 1) : firstTop : [z | ((_, _, z), _) ← statedCells ground]))
    index name = fromMaybe (error ("an undeclared material: " <> name)) (lookup name (zip materials [0 ..]))
    shapeOf mask = fromMaybe (error ("no shape has the corner mask " <> show mask)) (find (\shape → cornerMaskValue (keyCorner (generatedShapeKey shape)) == mask) [minBound .. maxBound ∷ GeneratedShape])
    bandAt z = case [(material, mask) | (top, material, mask) ← bands, z < top] of
      found : _ → Just found
      [] → Nothing
    at x y z
      | z < lowestLevel = Just (rockName, 15)
      | z >= sky = Nothing
      | Just value ← Map.lookup (x, y, z) cells = value
      | otherwise = bandAt z
    spec ∷ GeneratorSpec (Wide n)
    spec =
      GeneratorSpec
        { genMaterialName = \(Wide i) → materials !! i
        , genBelowMaterial = Wide (index rockName)
        , genLowest = lowestLevel
        , genHighest = sky
        , genSkyLevel = const sky
        , genChunk = \(RegionCoord rx ry rz) lx ly →
            let x = toInteger rx * 16 + toInteger lx
                y = toInteger ry * 16 + toInteger ly
                base = toInteger rz * 32
             in [ case NonEmpty.head run of
                    Just (material, mask) | mask /= 0 → SolidStretch (fromIntegral (NonEmpty.length run)) (Wide (index material)) (shapeOf mask)
                    _ → AirStretch (fromIntegral (NonEmpty.length run))
                | run ← group [at x y z | z ← [base .. base + 31]]
                ]
        }

-- | One chunk packed, or the failure of the example.
packedOf ∷ GeneratedSource s → Region → PackedChunk s
packedOf source region = either (\e → error ("the chunk " <> show region <> " was refused: " <> show e)) id (packChunk source (regionCoord region))

-- | What the continuation makes of a function scene's source held with the
-- chunks of these regions, for the logical reads of "Hetoimasia.Terrain.Query".
withFnSceneHeld ∷ FnScene → [Region] → (∀ s. HeldSource s → r) → r
withFnSceneHeld scene regions k = withStatedSource (fnSceneGround scene) (\source → k (holding source (foldr (holdChunk . packedOf source) noChunks regions)))

-- ---------------------------------------------------------------------------
-- The driver over a function

-- | A function scene's running state.
data FnRig = FnRig
  { fnRigScene ∷ FnScene
  , fnRigEnv ∷ Env
  , fnRigRegions ∷ [Region]
  -- ^ The chunks supplied as ground, each processed during the setup.
  , fnRigRetained ∷ Retained
  , fnRigRemovals ∷ [Removed]
  -- ^ The removals whose edit candidates were applied, in order.
  , fnRigHistory ∷ Set Removed
  -- ^ Removed cells retained before the scene, far outside its window ('fnWithHistory'): the
  -- retained runs must hold them, and the oracle, which reads only the window, needs none of them.
  , fnRigQueued ∷ [Maybe Word64]
  -- ^ For each applied removal, in order, the last queue position its edit
  -- allocated, if it allocated any.
  , fnRigDelay ∷ Delay
  , fnRigSetup ∷ [Report]
  -- ^ The reports of the setup's chunk candidates and batches, newest first.
  , fnRigReports ∷ [Report]
  -- ^ Every applied candidate's report after the setup, newest first.
  , fnRigOracle ∷ [Set Cell3]
  -- ^ The oracle's known void cells before any removal and after each applied
  -- removal, in order.
  }

-- | A fresh rig for a function scene under the limits, holding the chunks of
-- the window's regions, in its prepared state.
newFnRig ∷ DiscoveryLimits → FnScene → FnRig
newFnRig = newFnRigHolding []

-- | The same, holding the chunks of these regions as well.
newFnRigHolding ∷ [Region] → DiscoveryLimits → FnScene → FnRig
newFnRigHolding extra limits scene =
  checkedSetup . prepare $
    FnRig
      { fnRigScene = scene
      , fnRigEnv = withStatedSource (fnSceneGround scene) (\source → mkFunctionEnv limits source (foldr (withChunk . groundChunk source . packedOf source) noGround regions))
      , fnRigRegions = regions
      , fnRigRetained = newRetained (ArenaId 1)
      , fnRigRemovals = []
      , fnRigHistory = Set.empty
      , fnRigQueued = []
      , fnRigDelay = noDelay
      , fnRigSetup = []
      , fnRigReports = []
      , fnRigOracle = [fnOracleKnownVoid scene [] Set.empty]
      }
  where
    regions = nub (windowRegions (fnSceneWindow scene) <> extra)

-- | A prepared rig whose state is not legitimate, whose setup reports exceed a limit, or whose
-- knowledge is not the oracle's, is a violation.
checkedSetup ∷ FnRig → FnRig
checkedSetup rig = case fnInvariants rig <> fnCompareDrained rig of
  [] → rig
  problems → violation rig ("the prepared state is not legitimate: " <> unwords problems)

-- | An operation's report must fit the allowance that call was given, beside the environment's
-- limits ('fnInvariants'), or the operation is a violation.
withinAllowance ∷ Allowance → Report → FnRig → FnRig
withinAllowance allow r rig
  | fitsAllowance allow r = rig
  | otherwise = violation rig ("a report exceeds its call's allowance " <> show allow <> ": " <> show r)

-- | A report within the allowance its call was given.
fitsAllowance ∷ Allowance → Report → Bool
fitsAllowance allow r =
  reportReads r <= allowReads allow
    && reportAttemptedReads r <= allowReads allow
    && reportWrites r <= allowWrites allow
    && reportDeltaBytes r <= allowDeltaBytes allow
    && reportScratchBytes r <= allowScratchBytes allow

-- | The state an operation left: it must hold the invariants and the stated limits, and lie within
-- the oracle's bounds, or the operation is a violation.
fnCheckedState ∷ String → FnRig → FnRig
fnCheckedState what rig = case fnStateViolations rig of
  [] → rig
  problems → violation rig ("after " <> what <> ": " <> unwords problems)

-- | An outcome a rig operation must not have: a state outside the invariants, the stated limits or
-- the oracle's bounds after an edit or a batch, the setup or a drain that does not finish, an edit
-- whose outcome the stated ground does not lead to expect, a batch that is idle with work queued, a
-- drain that does not end in the oracle's knowledge. It fails the example at once, so no example can
-- go on past one, or need to look for it.
violation ∷ FnRig → String → a
violation rig problem = error (fnSceneName (fnRigScene rig) <> ": " <> problem)

-- | Process every supplied chunk and drain the obligations, recording the
-- reports. The drain's batches go through the one shared batch path ('batchChecked'); the state it
-- reaches is checked as a whole by 'checkedSetup'.
prepare ∷ FnRig → FnRig
prepare rig0 = asSetup (settle (foldl process rig0 (fnRigRegions rig0)) (100000 ∷ Int))
  where
    -- the drain's reports are the setup's
    asSetup rig = rig {fnRigSetup = fnRigReports rig <> fnRigSetup rig, fnRigReports = []}
    allowance rig = allowanceOf (envLimits (fnRigEnv rig))
    process rig region = case stageChunk (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) (fnRigProvider rig) (allowance rig) (regionCoord region) of
      Right ChunkUnchanged → rig
      Right (ChunkStaged c) → case applyCandidate c (fnRigRetained rig) of
        Right retained → fnOperationLimits ("setup: chunk " <> show region) (candidateReport c) rig {fnRigRetained = retained, fnRigSetup = candidateReport c : fnRigSetup rig}
        Left e → violation rig ("setup: chunk " <> show region <> " not applied " <> show e)
      other → violation rig ("setup: chunk " <> show region <> " " <> show other)
    settle rig 0 = violation rig "setup: the drain did not finish"
    settle rig n = case batchChecked id (fnRigProvider rig) (allowance rig) rig of
      (rig', BatchIdle) → rig'
      (_, BatchProgress _ halt@(HaltSuspended _)) → violation rig ("setup: a batch over every supplied chunk ended " <> show halt)
      (rig', BatchProgress _ _) → settle rig' (n - 1)
      (_, other) → violation rig ("setup: batch " <> show other)

-- | The provider a step reads through: the retained records minus the delayed.
fnRigProvider ∷ FnRig → Provider
fnRigProvider rig = delayedProvider (fnRigDelay rig) (retainedProvider (fnRigRetained rig))

-- | Stage and apply the removal of a cell; an applied removal's state is checked ('fnCheckedState').
editFnRig ∷ Allowance → Cell3 → FnRig → (FnRig, EditKind)
editFnRig allow cell rig = editFnRigP (fnRigProvider rig) allow cell rig

-- | 'editFnRig' where a refusal or a suspension is a violation too. For a trace under the full
-- provider.
editFnRigChecked ∷ Allowance → Cell3 → FnRig → (FnRig, EditKind)
editFnRigChecked allow cell rig = case editFnRig allow cell rig of
  (_, kind@(EditRefused _)) → violation rig ("the removal of " <> show cell <> " ended " <> show kind)
  (_, kind@(EditSuspendedOn _)) → violation rig ("the removal of " <> show cell <> " ended " <> show kind)
  done → done

-- | 'batchFnRig' where a refusal or a stall is a violation too. For a trace under the full provider.
batchFnRigChecked ∷ Allowance → FnRig → (FnRig, Batch)
batchFnRigChecked allow rig = case batchFnRig allow rig of
  (_, batch@(BatchRefused _)) → violation rig ("a batch ended " <> show batch)
  (_, batch@(BatchStalled _)) → violation rig ("a batch ended " <> show batch)
  done → done

-- | The same through an explicit provider (a bounded window, a counted one). The check runs before
-- the pair is built, so it fails even an example that reads only the outcome.
editFnRigP ∷ Provider → Allowance → Cell3 → FnRig → (FnRig, EditKind)
editFnRigP provider allow cell rig = case editRaw provider allow cell rig of
  (rig', EditApplied _)
    | not (namesCell (lookup (KeyTodo (hTail (retainedHeader (fnRigRetained rig)))) (retainedRecords (fnRigRetained rig')))) →
        violation rig ("the removal of " <> show cell <> " was applied with an obligation that does not name it")
  (rig', kind@(EditApplied r)) → let checked = withinAllowance allow r (fnCheckedState ("the removal of " <> show cell) (fnOperationLimits ("the removal of " <> show cell) r rig')) in checked `seq` (checked, kind)
  other → other
  where
    -- the obligation of the removal, plain or heading a list of owed visits, names the removed tile
    namesCell record = case record >>= obligationOf of
      Just (OwnEdit todo, _) → todoTile todo == (let (x, y, z) = cell in mustTile x y z)
      _ → False

-- | 'editFnRig' without the state check, for a measurement of the library's work alone.
editFnRigUnchecked ∷ Allowance → Cell3 → FnRig → FnRig
editFnRigUnchecked allow cell rig = fst (editRaw (fnRigProvider rig) allow cell rig)

editRaw ∷ Provider → Allowance → Cell3 → FnRig → (FnRig, EditKind)
editRaw provider allow cell rig =
  case stageRemoval (fnRigEnv rig) header provider allow (mustTile3 cell) of
    Left refusal → (rig, EditRefused refusal)
    Right NoChange
      | solid → violation rig ("the removal of solid " <> show cell <> " changed nothing")
      | otherwise → (rig, EditNoOp)
    Right (Staged _) | not solid → violation rig ("the removal of " <> show cell <> ", air or removed, was staged")
    Right (EditSuspended k) → (rig, EditSuspendedOn k)
    Right (Staged c) → case applyCandidate c (fnRigRetained rig) of
      Left e → violation rig ("the removal of " <> show cell <> ": apply refused " <> show e)
      Right retained'
        | hTail (retainedHeader retained') /= hTail header + 1 →
            violation rig ("the removal of " <> show cell <> " was applied without exactly one obligation")
      Right retained' →
        let removals' = fnRigRemovals rig <> [cell]
            tail' = hTail (retainedHeader retained')
         in ( rig
            { fnRigRetained = retained'
            , fnRigRemovals = removals'
            , fnRigQueued = fnRigQueued rig <> [Just (tail' - 1)]
            , fnRigOracle = fnRigOracle rig <> [fnOracleKnownVoid (fnRigScene rig) removals' (last (fnRigOracle rig))]
            , fnRigReports = candidateReport c : fnRigReports rig
            }
        , EditApplied (candidateReport c)
        )
  where
    header = retainedHeader (fnRigRetained rig)
    mustTile3 (x, y, z) = mustTile x y z
    solid = Set.notMember cell (fnRigHistory rig) && statedCell (fnSceneGround (fnRigScene rig)) [(x, y, z, z + 1) | (x, y, z) ← fnRigRemovals rig] cell /= Nothing

-- | Run one discovery batch and apply its candidate; a batch's state is checked ('fnCheckedState').
-- A suspension while the rig withholds nothing is a violation: the provider then holds every record.
batchFnRig ∷ Allowance → FnRig → (FnRig, Batch)
batchFnRig allow rig = case batchFnRigP (fnRigProvider rig) allow rig of
  (_, batch@(BatchProgress _ (HaltSuspended _)))
    | withholdsNothing → violation rig ("a batch that withholds nothing ended " <> show batch)
  done → done
  where
    withholdsNothing = Set.null (delayColumns (fnRigDelay rig)) && Set.null (delayKeys (fnRigDelay rig))

-- | The same through an explicit provider. The check runs before the pair is built.
batchFnRigP ∷ Provider → Allowance → FnRig → (FnRig, Batch)
batchFnRigP = batchChecked (fnCheckedState "a batch")

-- | The one batch path every checked batch takes, the setup's included: the outcome must keep what
-- its halt promises ('fnBatchContract') and a report must fit its call's allowance; the state a
-- batch that made progress leaves is then checked by the given check.
batchChecked ∷ (FnRig → FnRig) → Provider → Allowance → FnRig → (FnRig, Batch)
batchChecked check provider allow rig = case batchRaw provider allow rig of
  (rig', batch)
    | problems@(_ : _) ← fnBatchContract rig' batch → violation rig' ("a batch: " <> unwords problems)
  (rig', batch@(BatchProgress r _)) → let checked = withinAllowance allow r (check (fnOperationLimits "a batch" r rig')) in checked `seq` (checked, batch)
  other → other

-- | What a batch's outcome promises about the queue it leaves: a batch that made progress made at
-- least one structural update (one that cannot make its first is refused), a batch that stops full performed
-- exactly the batch limit of updates, one that stops drained leaves no unfinished obligation, and one
-- that stops on a record or a resource, stalls or is refused leaves its work queued. Under every
-- provider.
fnBatchContract ∷ FnRig → Batch → [String]
fnBatchContract rig batch = case batch of
  BatchProgress r halt
    | reportUpdates r < 1 → ["a batch made progress (" <> show halt <> ") with no structural update"]
  BatchProgress r HaltBatchFull
    | reportUpdates r /= limitBatchUpdates (envLimits (fnRigEnv rig)) → ["a batch stopped full after " <> show (reportUpdates r) <> " updates"]
  BatchProgress _ HaltDrained
    | pending /= 0 → ["a batch stopped drained with " <> show pending <> " obligations left"]
  BatchProgress _ halt@(HaltSuspended _) | pending == 0 → ["a batch stopped " <> show halt <> " with nothing queued"]
  BatchProgress _ halt@(HaltCapacity _) | pending == 0 → ["a batch stopped " <> show halt <> " with nothing queued"]
  BatchStalled k | pending == 0 → ["a batch stalled on " <> show k <> " with nothing queued"]
  BatchRefused r | pending == 0 → ["a batch was refused " <> show r <> " with nothing queued"]
  _ → []
  where
    pending = fnPendingOf rig

batchRaw ∷ Provider → Allowance → FnRig → (FnRig, Batch)
batchRaw provider allow rig = case stepDiscovery (fnRigEnv rig) (retainedHeader (fnRigRetained rig)) provider allow of
  Left refusal → (rig, BatchRefused refusal)
  Right Idle
    | fnPendingOf rig == 0 → (rig, BatchIdle)
    | otherwise → violation rig ("a batch was idle with " <> show (fnPendingOf rig) <> " obligations queued")
  Right (Stalled k) → (rig, BatchStalled k)
  Right (Progress c halt) → case applyCandidate c (fnRigRetained rig) of
    Left e → violation rig ("a batch: apply refused " <> show e)
    Right retained' → (rig {fnRigRetained = retained', fnRigReports = candidateReport c : fnRigReports rig}, BatchProgress (candidateReport c) halt)

-- | Run batches until the obligations are drained; every batch checks its own state, and at the end
-- the knowledge must equal the oracle's exactly. A failure of either, or a drain that ends on a
-- refusal or a stall, is a violation.
drainFnRig ∷ Allowance → FnRig → FnRig
drainFnRig = drainFnWith checked
  where
    checked (BatchProgress _ _) rig = rig
    checked BatchIdle rig = case fnCompareDrained rig of
      [] → rig
      problems → violation rig ("at the end of a drain: " <> unwords problems)
    checked other rig = violation rig ("a drain ended with " <> show (fnPendingOf rig) <> " obligations left: " <> show other)

-- | Drain without any check of the state, for a measurement of the library's work alone: it is
-- still a violation unless the queue ends empty.
drainFnRigUnchecked ∷ Allowance → FnRig → FnRig
drainFnRigUnchecked allow = go (100000 ∷ Int)
  where
    go 0 rig = violation rig "a drain did not finish"
    go n rig = case batchRaw (fnRigProvider rig) allow rig of
      (rig', BatchProgress _ _) → go (n - 1) rig'
      (rig', BatchIdle) → rig'
      (_, other) → violation rig ("a drain ended with " <> show (fnPendingOf rig) <> " obligations left: " <> show other)

-- | Drain, calling a hook after every batch.
drainFnWith ∷ (Batch → FnRig → FnRig) → Allowance → FnRig → FnRig
drainFnWith hook allow = go (100000 ∷ Int)
  where
    go 0 rig = violation rig "a drain did not finish"
    go n rig = case batchFnRig allow rig of
      (rig', BatchProgress r h) → go (n - 1) (hook (BatchProgress r h) rig')
      (rig', other) → hook other rig'

-- | The unfinished obligations.
fnPendingOf ∷ FnRig → Integer
fnPendingOf = toInteger . pendingObligations . retainedHeader . fnRigRetained

-- | How many of the applied removals, from the first, have every obligation
-- their edits allocated finished. The setup's chunk obligations never count.
fnFinished ∷ FnRig → Int
fnFinished rig = length (takeWhile done (fnRigQueued rig))
  where
    done = maybe True (< hHead (retainedHeader (fnRigRetained rig)))

-- | The rig with @n@ unrelated removed runs far from the scene added to its
-- retained records.
fnWithHistory ∷ Int → FnRig → FnRig
fnWithHistory n rig =
  rig
    { fnRigRetained = either (error . show) id (retainedFromRecords header {hBytes = hBytes header + sum [entryBytes k r | (k, r) ← extra]} (retainedRecords retained <> extra))
    , fnRigHistory = Set.union (fnRigHistory rig) (Set.fromList [(1000 + toInteger i, 1000, 1000) | i ← [0 .. n - 1]])
    }
  where
    retained = fnRigRetained rig
    header = retainedHeader retained
    extra = [(KeyRun col 1000, RecRun 1001) | i ← [0 .. n - 1], Right col ← [mkColumn (1000 + toInteger i) 1000]]

-- ---------------------------------------------------------------------------
-- The oracle over a function

-- | What a cell holds once the removals are applied, in the oracle's reading of
-- the stated ground.
fnContentWith ∷ FnScene → [Removed] → Cell3 → Maybe Content
fnContentWith scene removed cell@(_, _, z)
  | z < negate topEnd || z >= topEnd = Nothing
  | otherwise = Just (contentOf (statedCell (fnSceneGround scene) [(rx, ry, rz, rz + 1) | (rx, ry, rz) ← removed] cell))

-- | The void cells known after the removals, given the void cells known before.
fnOracleKnownVoid ∷ FnScene → [Removed] → Set Cell3 → Set Cell3
fnOracleKnownVoid scene removed = knownVoidOver (fnContentWith scene removed) (fnSceneWindow scene) (Just (statedSky (fnSceneGround scene)))

-- | The solid cells known given the known void cells.
fnOracleKnownSolid ∷ FnScene → [Removed] → Set Cell3 → Set Cell3
fnOracleKnownSolid scene removed = knownSolidOver (fnContentWith scene removed) (fnSceneWindow scene)

-- ---------------------------------------------------------------------------
-- Checks over a function

-- | The invariants and the oracle bounds of the current state.
fnStateViolations ∷ FnRig → [String]
fnStateViolations rig = fnInvariants rig <> fnCompareKnowledge rig

-- | The structural invariants of the retained state: it rebuilds from its own
-- records, the removed runs are exactly the removals applied, and every report
-- of the setup and the trace is within the limits.
-- | The stated limits, all eight, in one place. A report holds the batch, read (attempted reads
-- included), record, delta-byte and scratch limits and the pending-obligation limit after it
-- ('fnReportLimits'); a state holds the pending-obligation and retained-byte limits
-- ('fnStateLimits'). The eighth, 'limitBoundaryFaces', bounds a boundary query's page, which no
-- function-ground example makes.
fnReportLimits ∷ FnRig → Report → [String]
fnReportLimits rig r =
  [ "a report exceeds a limit: " <> show r
  | reportUpdates r > max 1 (limitBatchUpdates limits)
      || reportWrites r > limitDeltaRecords limits
      || reportReads r > limitInspectedRecords limits
      || reportAttemptedReads r > limitInspectedRecords limits
      || reportDeltaBytes r > limitDeltaBytes limits
      || reportScratchBytes r > limitScratchBytes limits
      || toInteger (reportPendingAfter r) > toInteger (limitPendingObligations limits)
  ]
  where
    limits = envLimits (fnRigEnv rig)

fnStateLimits ∷ FnRig → [String]
fnStateLimits rig =
  [ "pending obligations " <> show (fnPendingOf rig) <> " over the limit" | fnPendingOf rig > toInteger (limitPendingObligations limits)]
    <> [ "retained bytes " <> show (retainedBytes (fnRigRetained rig)) <> " over the limit" | retainedBytes (fnRigRetained rig) > limitRetainedBytes limits]
  where
    limits = envLimits (fnRigEnv rig)

-- | The limits checked after one operation: its report and the state it left.
fnOperationLimits ∷ String → Report → FnRig → FnRig
fnOperationLimits what r rig = case fnReportLimits rig r <> fnStateLimits rig of
  [] → rig
  problems → violation rig ("after " <> what <> ": " <> unwords problems)

fnInvariants ∷ FnRig → [String]
fnInvariants rig =
  case retainedFromRecords (retainedHeader retained) (retainedRecords retained) of
      Left e → ["retained state is not legitimate: " <> show e]
      Right _ → []
    <> [ "removed runs differ from the applied removals"
       | expandedRuns /= Set.union (fnRigHistory rig) (Set.fromList (fnRigRemovals rig))
       ]
    <> fnStateLimits rig
    <> concatMap (fnReportLimits rig) (fnRigSetup rig <> fnRigReports rig)
  where
    retained = fnRigRetained rig
    expandedRuns =
      Set.fromList
        [ (toInteger (axisValue x), toInteger (axisValue y), z)
        | (Column x y, range) ← retainedRemovals retained
        , z ← [zRangeLo range .. zRangeHi range - 1]
        ]

-- | Compare production knowledge with the oracle's sandwich over the window's
-- inner cells: between the knowledge after the removals whose obligations are
-- finished and the knowledge after every removal.
fnCompareKnowledge ∷ FnRig → [String]
fnCompareKnowledge rig = concatMap check (fnInnerCells scene)
  where
    scene = fnRigScene rig
    sequenceK = fnRigOracle rig
    finished = fnFinished rig
    lowerVoid = sequenceK !! min finished (length sequenceK - 1)
    upperVoid = last sequenceK
    lowerSolid = fnOracleKnownSolid scene (take finished (fnRigRemovals rig)) lowerVoid
    upperSolid = fnOracleKnownSolid scene (fnRigRemovals rig) upperVoid
    provider = retainedProvider (fnRigRetained rig)
    check c = case modelKnowledge (fnRigEnv rig) provider c of
      Left e → [show c <> ": query unresolved " <> e]
      Right (v, s) →
        [show c <> ": void known " <> show v <> " outside oracle bounds" | v /= Set.member c upperVoid && (v || Set.member c lowerVoid)]
          <> [show c <> ": solid known " <> show s <> " outside oracle bounds" | s /= Set.member c upperSolid && (s || Set.member c lowerSolid)]
          <> fnVoidPresence id rig c

-- | Whether a cell has a void, which the stated ground decides at once, whatever is known: air (a
-- removed cell, the sky, a stated air cell) and every shaped cell has one, a full block none. An
-- answer of 'NoVoidHere' for a cell with a void, or of an unknown or known void for a full block, is
-- a mismatch, so no comparison reads "void not known" for both "no void" and "void unknown".
fnVoidPresence ∷ (CellKnowledge → CellKnowledge) → FnRig → Cell3 → [String]
fnVoidPresence f rig c@(x, y, z) = case observedValue (queryCell (fnRigEnv rig) (retainedProvider (fnRigRetained rig)) (mustTile x y z)) of
  Left _ → []
  Right ck →
    let present = cellVoid (f ck) /= NoVoidHere
     in [show c <> ": void present " <> show present <> ", stated ground " <> show stated | present /= stated]
  where
    stated = case statedCell (fnSceneGround (fnRigScene rig)) [(rx, ry, rz, rz + 1) | (rx, ry, rz) ← fnRigRemovals rig] c of
      Nothing → True
      Just (_, mask) → mask /= 15

-- | Compare production knowledge with the oracle exactly; use it when the
-- obligations are drained.
fnCompareDrained ∷ FnRig → [String]
fnCompareDrained = fnCompareDrainedWith id

-- | The exact comparison through a transformation of the production answers.
fnCompareDrainedWith ∷ (CellKnowledge → CellKnowledge) → FnRig → [String]
fnCompareDrainedWith f rig =
  [ "obligations remain: " <> show (fnPendingOf rig) | fnPendingOf rig /= 0 ]
    <> concatMap check (fnInnerCells scene)
  where
    scene = fnRigScene rig
    knownV = last (fnRigOracle rig)
    knownS = fnOracleKnownSolid scene (fnRigRemovals rig) knownV
    provider = retainedProvider (fnRigRetained rig)
    check c = case modelKnowledgeWith f (fnRigEnv rig) provider c of
      Left e → [show c <> ": query unresolved " <> e]
      Right (v, s) →
        [show c <> ": void known " <> show v <> ", oracle " <> show (Set.member c knownV) | v /= Set.member c knownV]
          <> [show c <> ": solid known " <> show s <> ", oracle " <> show (Set.member c knownS) | s /= Set.member c knownS]
          <> fnVoidPresence f rig c
