-- | Closures: the rebuild of the void a sealing replacement touches.
--
-- The oracle shares only the geometry primitives with the model. It keeps the final cell of every
-- edited tile, floods the voids of a finite window cell by cell, joining two across a face where
-- their openings overlap over positive area, and carries knowledge from one terrain to the next by
-- one rule: a space of the new terrain is known when it reaches the sky or shares positive volume
-- with space that was known. Whether two cells' voids share volume it decides by sampling surface
-- heights, where the model decides it exactly.
module Test.Terrain.DiscoveryClosure (spec) where

import Control.Exception (AllocationLimitExceeded (..), evaluate, finally, try)
import Control.Monad (forM_)
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import qualified Data.Set as Set
import Data.Maybe (fromMaybe, isNothing)
import Data.Set (Set)
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Cell (..), Column, MaterialId, cellShapeKey)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Connectivity (ComponentKey, VoidLookup (..), lookupVoid)
import qualified Hetoimasia.Terrain.Connectivity as Connectivity
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord)
import Hetoimasia.Terrain.Discovery
import qualified Hetoimasia.Terrain.Discovery.Stored as Stored
import Hetoimasia.Terrain.Geometry (FaceKind (..), surfaceHeight)
import Hetoimasia.Terrain.Opening (cellComponents, connectCells, connectionArea, keyOpenings, airOpenings, CellOpenings, openingArea, portalOpening, portalsOn)
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Shape (CornerMask, Side (..), mkCornerMask)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), Source, SourceSpec (..))
import System.IO.Unsafe (unsafePerformIO)
import System.Mem (disableAllocationLimit, enableAllocationLimit, getAllocationCounter, setAllocationCounter)
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Window (..))
import Test.Terrain.ConnectivityFixtures (compiledWith)
import Test.Terrain.DiscoveryHarness (Rig (..), Scene (..), caveRow, countingProvider, groundScene, newRig)
import Test.Terrain.Model (cellOf, mustColumn, mustSource, mustTile, topEnd)

-- ---------------------------------------------------------------------------
-- Worlds

data World = World
  { worldScene ∷ Scene
  , worldSource ∷ Source
  , worldEnv ∷ Env
  , worldConn ∷ Connectivity.Connectivity
  }

worldOf ∷ Scene → World
worldOf scene =
  World
    scene
    (mustSource (sceneSpec scene))
    (rigEnv (newRig defaultDiscoveryLimits scene))
    (compiledWith Connectivity.defaultConnectivityLimits (sceneSpec scene))

-- | Rock from the bottom to the top of the world, with the given air and shapes: every space is
-- finite and inside the window.
sealedWorld ∷ String → Window → [PatchSpec] → World
sealedWorld name window patches =
  worldOf (Scene name (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] patches) window Nothing)

-- | Two rooms at level 2 joined by two one-cell passages far enough apart that neither is seen from
-- the other: x 1 to 3 and x 5 to 7 over y 1 to 9, with passages at x 4, y 2 and y 8.
rooms ∷ World
rooms =
  sealedWorld "rooms" (Window (0, 9) (0, 11) (0, 5)) $
    [PatchSpec x y 2 3 SpecAir | x ← [1, 2, 3, 5, 6, 7], y ← [1 .. 9]]
      <> [PatchSpec 4 y 2 3 SpecAir | y ← [2, 8]]

-- | A tunnel at level 2 from x 1 to 7, y 2.
tunnel ∷ World
tunnel = sealedWorld "tunnel" (Window (0, 9) (0, 5) (0, 5)) (caveRow 2 2 1 7)

-- | Three stacked closed ramps beside a shaft: their levels are separate voids until the shaft
-- joins them, and a further ramp column stands apart.
stacked ∷ World
stacked =
  sealedWorld "stacked" (Window (0, 8) (0, 5) (-1, 8)) $
    [PatchSpec 3 2 1 6 (SpecCorner "stone" 12), PatchSpec 4 2 1 6 SpecAir, PatchSpec 6 2 1 6 (SpecCorner "stone" 12)]

-- | Rock below level 4 and sky above, with a shaft at (2, 2) down to a tunnel at level 1.
shaftWorld ∷ World
shaftWorld = worldOf (groundScene "shaft" 4 (0, 8) (0, 5) 5 (PatchSpec 2 2 1 4 SpecAir : caveRow 2 1 3 5))

-- | Two buried rooms at level 1, spaces of their own in the source, joined by two passages far
-- apart, under open ground.
buriedRooms ∷ World
buriedRooms =
  worldOf . groundScene "buried rooms" 4 (0, 9) (0, 11) 5 $
    [PatchSpec x y 1 2 SpecAir | x ← [1, 2, 3, 5, 6, 7], y ← [1 .. 9]]
      <> [PatchSpec 4 y 1 2 SpecAir | y ← [2, 8]]

-- | A column of closed ramps beside a shaft that is open to the sky.
openStack ∷ World
openStack =
  worldOf . groundScene "open stack" 4 (0, 8) (0, 5) 5 $
    [PatchSpec 3 2 0 3 (SpecCorner "stone" 12), PatchSpec 4 2 0 4 SpecAir]

-- | Rock to the top of the world, with a shaft of four cells open at the top.
skyShaft ∷ World
skyShaft = sealedWorld "sky shaft" (Window (0, 5) (0, 5) (topEnd - 5, topEnd)) [PatchSpec 2 2 (topEnd - 4) topEnd SpecAir]

-- | Rock to the top of the world: one opening at the top, at x 2, over a passage to x 5.
lastOpening ∷ World
lastOpening =
  sealedWorld "last opening" (Window (0, 8) (1, 6) (topEnd - 4, topEnd)) $
    PatchSpec 2 3 (topEnd - 2) topEnd SpecAir : [PatchSpec x 3 (topEnd - 2) (topEnd - 1) SpecAir | x ← [3, 4, 5]]

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

stone ∷ MaterialId
stone = case cellOf "stone" 15 of
  CornerSolid material _ → material
  _ → error "stone"

rock, ramp ∷ Cell
rock = cellOf "stone" 15
ramp = cellOf "stone" 12

-- ---------------------------------------------------------------------------
-- The oracle

data Truth = Truth
  { truthEdits ∷ Map Cell3 Cell
  , truthKnown ∷ Set Cell3
  }

tileOf ∷ Cell3 → TileCoord
tileOf (x, y, z) = mustTile x y z

sourceCellAt ∷ World → Cell3 → Cell
sourceCellAt w = cellAt (worldSource w) emptyChanges . tileOf

cellNowAt ∷ World → Truth → Cell3 → Cell
cellNowAt w truth c = Map.findWithDefault (sourceCellAt w c) c (truthEdits truth)

openingsOfCell ∷ Cell → CellOpenings
openingsOfCell = maybe airOpenings keyOpenings . cellShapeKey

voided ∷ Cell → Bool
voided = not . null . cellComponents . openingsOfCell

windowCellsOf ∷ World → [Cell3]
windowCellsOf w =
  let Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow (worldScene w)
   in [(x, y, z) | x ← [x0 .. x1 - 1], y ← [y0 .. y1 - 1], z ← [z0 .. z1 - 1]]

innerOf ∷ World → [Cell3]
innerOf w =
  let Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow (worldScene w)
   in [c | c@(x, y, z) ← windowCellsOf w, x > x0, x < x1 - 1, y > y0, y < y1 - 1, z > z0, z < z1 - 1 || z1 == topEnd]

beside ∷ Cell3 → [Cell3]
beside (x, y, z) = [(x - 1, y, z), (x + 1, y, z), (x, y - 1, z), (x, y + 1, z), (x, y, z - 1), (x, y, z + 1)]

meet ∷ World → Truth → Cell3 → Cell3 → Bool
meet w truth a b =
  not (null (connectCells (tileOf a) (openingsOfCell (cellNowAt w truth a)) (tileOf b) (openingsOfCell (cellNowAt w truth b))))

-- | The spaces of the window.
spaces ∷ World → Truth → [Set Cell3]
spaces w truth = go (Set.fromList [c | c ← windowCellsOf w, voided (cellNowAt w truth c)])
  where
    go open = case Set.lookupMin open of
      Nothing → []
      Just start →
        let found = flood open (Set.singleton start) [start]
         in found : go (Set.difference open found)
    flood _ seen [] = seen
    flood open seen (c : rest) =
      let next = [n | n ← beside c, Set.member n open, not (Set.member n seen), meet w truth c n]
       in flood open (foldr Set.insert seen next) (next <> rest)

sky ∷ World → Truth → Set Cell3 → Bool
sky w truth space = case sceneSky (worldScene w) of
  Just level → any (\(_, _, z) → z >= level) space
  Nothing → any (\c@(_, _, z) → z == topEnd - 1 && any open (portalsOn TopFace (openingsOfCell (cellNowAt w truth c)))) space
  where
    open p = openingArea (portalOpening p) > 0

-- | Whether two cells' voids share positive volume: both surfaces are below the top of the cell at
-- some point of a fine grid of the footprint.
share ∷ Cell → Cell → Bool
share a b
  | a == b = voided a
  | otherwise = or [height a p < 1 && height b p < 1 | p ← samples]

samples ∷ [(Rational, Rational)]
samples = [(fromIntegral i / 16 + 1 / 37, fromIntegral j / 16 + 1 / 41) | i ← [0 .. 15 ∷ Int], j ← [0 .. 15 ∷ Int]]

height ∷ Cell → (Rational, Rational) → Rational
height cell (x, y) = case surfaceHeight (cellShapeKey cell) x y of
  Right (Just h) → h
  _ → 0

initial ∷ World → Truth
initial w =
  let blank = Truth Map.empty Set.empty
   in blank {truthKnown = Set.unions (filter (sky w blank) (spaces w blank))}

-- | The truth after a change of cells: knowledge carried over by volume and sky.
change ∷ World → [(Cell3, Cell)] → Truth → Truth
change w cells truth =
  let next = truth {truthEdits = foldr (uncurry Map.insert) (truthEdits truth) cells}
      kept c = Set.member c (truthKnown truth) && share (cellNowAt w truth c) (cellNowAt w next c)
   in next {truthKnown = Set.unions [s | s ← spaces w next, sky w next s || any kept s]}

-- ---------------------------------------------------------------------------
-- Driving the model

full ∷ World → Allowance
full = allowanceOf . envLimits . worldEnv

must ∷ Show e ⇒ Either e a → a
must = either (error . show) id

observe ∷ World → Retained → Cell3 → Cell
observe w ret c = must (observedValue (queryResolvedCell (worldEnv w) (retainedProvider ret) (tileOf c)))

entriesFor ∷ World → Retained → [(Cell3, Cell)] → [CellReplacement]
entriesFor w ret cells = [CellReplacement (tileOf c) (observe w ret c) final | (c, final) ← cells]

certified ∷ World → Retained → [(Cell3, Cell)] → Either Refusal PlaceOutcome
certified w ret cells = stageReplacement (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (entriesFor w ret cells)

closed ∷ World → Retained → [(Cell3, Cell)] → Either Refusal PlaceOutcome
closed w ret cells = stageClosure (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (entriesFor w ret cells)

applied ∷ Candidate → Retained → Retained
applied candidate = must . applyCandidate candidate

-- | Apply a replacement through the closure's entry.
put ∷ World → [(Cell3, Cell)] → Retained → Retained
put w cells ret = case closed w ret cells of
  Right (PlaceStaged c) → applied c ret
  Right PlaceUnchanged → ret
  other → error ("put " <> show cells <> ": " <> show other)

-- | Apply a replacement the certificate must refuse.
seal ∷ World → [(Cell3, Cell)] → Retained → Retained
seal w cells ret = case certified w ret cells of
  Right MaySeal → put w cells ret
  other → error ("expected MaySeal for " <> show cells <> ": " <> show other)

dig ∷ World → Cell3 → Retained → Retained
dig w c ret = case stageRemoval (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (tileOf c) of
  Right (Staged candidate) → applied candidate ret
  Right NoChange → ret
  other → error ("dig: " <> show other)

narrow ∷ World → Cell3 → Int → Retained → Retained
narrow w c m ret = case stageNarrowing (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (tileOf c) (mask m) of
  Right (NarrowStaged candidate) → applied candidate ret
  Right NarrowRefused → ret
  other → error ("narrow: " <> show other)

drain ∷ World → Retained → Retained
drain w ret = case stepDiscovery (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) of
  Right (Progress candidate _) → drain w (applied candidate ret)
  Right Idle → ret
  other → error ("drain: " <> show other)

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

replayed ∷ Retained → Retained
replayed ret = either (error . ("replay: " <>) . show) id (retainedFromRecords (retainedHeader ret) (retainedRecords ret))

-- ---------------------------------------------------------------------------
-- Comparing

known ∷ World → Retained → Cell3 → VoidKnowledge
known w ret c = cellVoid (must (observedValue (queryCell (worldEnv w) (retainedProvider ret) (tileOf c))))

solid ∷ World → Retained → Cell3 → SolidKnowledge
solid w ret c = cellSolid (must (observedValue (queryCell (worldEnv w) (retainedProvider ret) (tileOf c))))

classOf ∷ World → Retained → Cell3 → Maybe Node
classOf w ret c = must (observedValue (queryCellClass (worldEnv w) (retainedProvider ret) (tileOf c)))

-- | Every difference between the model and the truth over the inner window: knowledge, the exposure
-- of full blocks, and the partition into classes.
differences ∷ World → Truth → Retained → [String]
differences w truth ret = resolved <> cells <> exposure <> split <> joined
  where
    inner = innerOf w
    resolved =
      [ "cell at " <> show c <> ": " <> show (observe w ret c) <> ", expected " <> show (cellNowAt w truth c)
      | c ← inner
      , observe w ret c /= cellNowAt w truth c
      ]
    voids = [c | c ← inner, voided (cellNowAt w truth c)]
    cells =
      [ "void at " <> show c <> ": " <> show (known w ret c) <> ", expected " <> show expected
      | c ← inner
      , let expected
              | not (voided (cellNowAt w truth c)) = NoVoidHere
              | Set.member c (truthKnown truth) = VoidKnown
              | otherwise = VoidUnknown
      , known w ret c /= expected
      ]
    -- a solid is exposed by its own known void, by a known void lying over part of one of its
    -- faces that its own void does not meet, or by the sky above the top of the world
    exposedTruth c@(_, _, z) =
      (voided (cellNowAt w truth c) && Set.member c (truthKnown truth))
        || (z == topEnd - 1 && sum [openingArea (portalOpening p) | p ← portalsOn TopFace (openingsOfCell (cellNowAt w truth c))] < 1)
        || or
          [ over - met > 0
          | (n, face) ← zip (beside c) [WallFace East, WallFace West, WallFace South, WallFace North, TopFace, BottomFace]
          , Set.member n (truthKnown truth)
          , let over = sum [openingArea (portalOpening p) | p ← portalsOn face (openingsOfCell (cellNowAt w truth n))]
                met = sum [connectionArea link | link ← connectCells (tileOf c) (openingsOfCell (cellNowAt w truth c)) (tileOf n) (openingsOfCell (cellNowAt w truth n))]
          ]
    exposure =
      [ "solid at " <> show c <> ": " <> show (solid w ret c)
      | c ← inner
      , cellNowAt w truth c /= Air
      , (solid w ret c == SolidKnown) /= exposedTruth c
      ]
    truthSpaces = spaces w truth
    rootsOf space = Set.fromList [classOf w ret c | c ← voids, Set.member c space]
    split = ["one space, classes " <> show (Set.toList roots) | space ← truthSpaces, let roots = rootsOf space, Set.size roots > 1]
    joined =
      let all' = concatMap (Set.toList . rootsOf) truthSpaces
       in ["a class spans two spaces" | length all' /= Set.size (Set.fromList all')]

shouldAgree ∷ HasCallStack ⇒ World → Truth → Retained → Expectation
shouldAgree w truth ret = differences w truth ret `shouldBe` []

unfinished ∷ Retained → Integer
unfinished = fromIntegral . pendingObligations . retainedHeader

-- ---------------------------------------------------------------------------
-- Histories

data Op
  = Replace [(Cell3, Cell)]
  | Dig Cell3
  | Narrow Cell3 Int
  deriving stock (Eq, Show)

-- | One operation on the model and the truth. A removal or narrowing that the model refuses leaves
-- both as they were.
operate ∷ World → (Retained, Truth) → Op → (Retained, Truth, Bool)
operate w (ret, truth) op = case op of
  Replace cells →
    let changed = [(c, final) | (c, final) ← cells, observe w ret c /= final]
        sealing = certified w ret cells == Right MaySeal
     in (put w cells ret, if null changed then truth else change w changed truth, sealing)
  Dig c → follow c Air (dig w c ret)
  Narrow c m → follow c (narrowed (cellNowAt w truth c) m) (narrow w c m ret)
  where
    -- a refused edit leaves the model as it was; an applied one has the oracle's own result
    follow c final next = (next, if next == ret then truth else change w [(c, final)] truth, False)
    narrowed cell m = case cell of
      CornerSolid material _ → corner material m
      Air → Air
    corner material m = if m == 0 then Air else CornerSolid material (mask m)

-- | Whether known space gains volume between two truths: a known cell whose void was not known
-- before, or now holds void the known one did not.
gains ∷ World → Truth → Truth → Bool
gains w was now = any gained (windowCellsOf w)
  where
    gained c =
      Set.member c (truthKnown now)
        && (not (Set.member c (truthKnown was)) || deeper (cellNowAt w was c) (cellNowAt w now c))
    deeper old new = old /= new && or [height new p < height old p | p ← samples]

-- | The revisions a closure advances: content once, and knowledge once exactly when known space
-- gains volume.
revisions ∷ World → Truth → Truth → Retained → Retained → [String]
revisions w was now old new =
  ["content revision" | authContent (authority new) /= bumped (authContent (authority old))]
    <> [ "knowledge revision, gain " <> show (gains w was now)
       | authKnowledge (authority new) /= (if gains w was now then bumped else id) (authKnowledge (authority old))
       ]
  where
    authority = hAuthority . retainedHeader
    bumped (Revision n) = Revision (n + 1)

-- | The whole-source readers of every buried component of a rebuilt history against the flood: its
-- surviving classes, whether it is known and the boundary of its known parts.
sources ∷ World → Truth → Retained → [String]
sources w truth ret
  | not (hRebuilt (retainedHeader ret)) = []
  | otherwise = concatMap wrong (Set.toList keys)
  where
    keys =
      Set.fromList
        [ key
        | c ← innerOf w
        , InComponent key ← [lookupVoid (worldConn w) (tileOf c) 0]
        , sceneSky (worldScene w) == Nothing || Connectivity.isExterior (worldConn w) key == Just False
        ]
    wrong key =
      let held = survivors w truth key
          expected = not (null held) && all (`Set.member` truthKnown truth) held
       in ["parts of " <> show key <> ": " <> show (parts w ret key) | parts w ret key /= expectedParts w truth ret key]
            <> ["number of parts of " <> show key | Set.size (parts w ret key) /= length (filter (any (`elem` held)) (spaces w truth))]
            <> ["knowledge of " <> show key | observedValue (queryComponentKnown (worldEnv w) (retainedProvider ret) key) /= Right expected]
            <> ["boundary of " <> show key | boundaryCellsOf w ret key /= expectedBoundary w truth key]

-- | Run a history, comparing the model with the truth after every operation: at once for a
-- closure, which completes discovery where it rebuilds, and once the queue is drained, before and
-- after replaying the records.
history ∷ World → [Op] → [String]
history w = go (1 ∷ Int) fresh (initial w)
  where
    go _ _ _ [] = []
    go n ret truth (op : rest) =
      let (staged, truth', sealing) = operate w (ret, truth) op
          settled = drain w staged
          found =
            [("at once: " <>) d | sealing, d ← differences w truth' staged <> revisions w truth truth' ret staged]
              <> differences w truth' settled
              <> sources w truth' settled
              <> ["replay before draining" | retainedFromRecords (retainedHeader staged) (retainedRecords staged) /= Right staged]
              <> ["replay" | retainedFromRecords (retainedHeader settled) (retainedRecords settled) /= Right settled]
       in case found of
            [] → go (n + 1) settled truth' rest
            _ → [show n <> " " <> show op <> ": " <> d | d ← take 4 found]

-- | The model and the truth after a history, drained after every operation.
run ∷ World → [Op] → (Retained, Truth)
run w = foldl step (fresh, initial w)
  where
    step (ret, truth) op = let (next, now, _) = operate w (ret, truth) op in (drain w next, now)

-- | The first failing histories among every sequence of the alphabet to a depth, after a prefix.
histories ∷ World → [Op] → [Op] → Int → [([Op], [String])]
histories w prefix alphabet depth =
  take 3 [(ops, found) | rest ← sequences depth, let ops = prefix <> rest, let found = history w ops, not (null found)]
  where
    sequences 0 = [[]]
    sequences n = [op : rest | op ← alphabet, rest ← sequences (n - 1 ∷ Int)]

-- ---------------------------------------------------------------------------
-- Preparations driven by hand

-- | Run a preparation step by step under an allowance, rebuilding the records, the private records
-- and the environment from their listed contents before every step.
resumed ∷ World → Retained → [(Cell3, Cell)] → Allowance → (Candidate, Int)
resumed w ret cells allow =
  case beginClosure (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (entriesFor w ret cells) of
    Right (ClosureBegun writes) → go 0 (Map.toList (applyWork writes emptyBacking))
    other → error ("not begun: " <> show other)
  where
    go steps held = from steps held
    from steps held =
      let again = replayed ret
          backing = Map.fromList held
       in case stepClosure (worldEnv w) (retainedHeader again) (retainedProvider again) (backingProvider backing) allow of
            Right (ClosureAdvanced writes)
              | length writes > allowWrites allow → error ("a step wrote past its allowance: " <> show (length writes))
              | headerBytes + sum (map workWriteBytes writes) > allowDeltaBytes allow → error "a step wrote past its bytes"
              | otherwise → from (steps + 1) (Map.toList (applyWork writes backing))
            Right ClosureFinished → (finished (retainedHeader again) backing, steps)
            other → error ("step: " <> show other)

small ∷ Allowance
small = Allowance {allowReads = 90, allowWrites = 8, allowDeltaBytes = 4096, allowScratchBytes = 40000}

-- | A shaft of the given depth under open ground, plugged at level 0: the reads asked of the
-- provider and the private records written.
shaftCost ∷ Integer → (Int, Int, Int, Int, VoidKnowledge)
shaftCost depth = unsafePerformIO $ do
  reads' ← newIORef 0
  private ← newIORef 0
  let w = worldOf (Scene "deep" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing (Just 4) "stone" 15] [PatchSpec 2 2 (negate depth) 4 SpecAir]) (Window (0, 5) (0, 5) (-2, 6)) (Just 4))
      provider = countingProvider reads' (retainedProvider fresh)
      env = worldEnv w
      header = retainedHeader fresh
      entries = entriesFor w fresh [((2, 2, 0), rock)]
      go backing written = case stepClosure env header provider (counted (backingProvider backing)) (full w) of
        Right (ClosureAdvanced writes) → go (applyWork writes backing) (written + length writes)
        Right ClosureFinished →
          let candidate = finished header backing
           in pure (written, length (candidateWrites candidate), applied candidate fresh)
        other → error (show other)
      counted work =
        WorkProvider
          { workRecord = \key → ticked (workRecord work key)
          , workAbove = \key → ticked (workAbove work key)
          }
      ticked ∷ a → a
      ticked answer = unsafePerformIO (modifyIORef' private (+ 1) >> pure answer)
  (written, published, after') ← case beginClosure env header provider (full w) entries of
    Right (ClosureBegun writes) → go (applyWork writes emptyBacking) (length writes)
    other → error (show other)
  asked ← readIORef reads'
  asked' ← readIORef private
  pure (asked, asked', written, published, known w after' (2, 2, -1))
{-# NOINLINE shaftCost #-}

-- ---------------------------------------------------------------------------

-- | The records of a run over the levels @[lo, hi)@ as the runs it is cut into, one for each region it covers (no run crosses the level that
-- starts a region). The record of each is made from its own upper end.
cutRuns ∷ Column → Int64 → Int64 → (Int64 → Record) → [(RecordKey, Record)]
cutRuns column lo hi make = go lo
  where
    go from
      | from >= hi = []
      | otherwise = let to = min hi ((from `div` 32 + 1) * 32) in (KeyRun column from, make to) : go to

spec ∷ Spec
spec = describe "DiscoveryClosure" $ do
  describe "the two entries" $ do
    it "gives a certified request #788's candidate and no private record, and refuses as it does" $ do
      let w = rooms
          cases = [[((2, 3, 2), rock)], [((4, 2, 2), ramp)], [((2, 3, 2), Air)], [((1, 1, 1), Air)]]
      forM_ cases $ \cells → do
        let expected = certified w fresh cells
        expected `shouldSatisfy` (/= Right MaySeal)
        case beginClosure (worldEnv w) (retainedHeader fresh) (retainedProvider fresh) (full w) (entriesFor w fresh cells) of
          Right (ClosureDecided outcome) → Right outcome `shouldBe` expected
          other → expectationFailure (show other)
        closed w fresh cells `shouldBe` expected
      let stale = [CellReplacement (tileOf (2, 3, 2)) rock Air]
      beginClosure (worldEnv w) (retainedHeader fresh) (retainedProvider fresh) (full w) stale `shouldBe` Right (ClosureDecided PlaceStale)
      beginClosure (worldEnv w) (retainedHeader fresh) (retainedProvider fresh) (full w) [] `shouldBe` Right (ClosureDecided PlaceInvalid)

    it "gives a source-only narrowing and a fill beside a visible detour the same candidate through both" $ do
      let w = rooms
      forM_ [[((2, 3, 1), CornerSolid stone (mask 3))], [((2, 4, 2), rock), ((6, 4, 2), rock)]] $ \cells → do
        certified w fresh cells `shouldSatisfy` \case
          Right (PlaceStaged _) → True
          _ → False
        closed w fresh cells `shouldBe` certified w fresh cells

  describe "closing passages" $ do
    it "keeps one class while a distant passage survives and splits at the last, whatever was known, in either order" $ do
      forM_ [((4, 2, 2), (4, 8, 2)), ((4, 8, 2), (4, 2, 2))] $ \(first', second) → do
        let w = rooms
            one = seal w [(first', rock)] fresh
            truth1 = change w [(first', rock)] (initial w)
        shouldAgree w truth1 one
        classOf w one (2, 2, 2) `shouldBe` classOf w one (6, 6, 2)
        let two = seal w [(second, rock)] one
            truth2 = change w [(second, rock)] truth1
        shouldAgree w truth2 two
        classOf w two (2, 2, 2) `shouldNotBe` classOf w two (6, 6, 2)
        shouldAgree w truth2 (replayed two)

    it "keeps both explored chambers known, and leaves an unexplored one unknown through a severed passage" $ do
      let w = shaftWorld
      -- the tunnel under the shaft is known; sealing its middle leaves both sides known and apart
      let cut = seal w [((3, 2, 1), rock)] fresh
          truth = change w [((3, 2, 1), rock)] (initial w)
      shouldAgree w truth cut
      known w cut (4, 2, 1) `shouldBe` VoidKnown
      classOf w cut (4, 2, 1) `shouldNotBe` classOf w cut (2, 2, 1)
      solid w cut (3, 2, 1) `shouldBe` SolidKnown

    it "finishes the obligations it covers, keeps the others, and never discovers past the cut" $ do
      let w = tunnel
      -- two openings are dug and not yet discovered: one beside the passage to be sealed, one far from it
      let queued = dig w (7, 3, 2) (dig w (1, 3, 2) fresh)
          truth = change w [((7, 3, 2), Air)] (change w [((1, 3, 2), Air)] (initial w))
      unfinished queued `shouldBe` 2
      let cut = seal w [((4, 2, 2), rock)] queued
          truth' = change w [((4, 2, 2), rock)] truth
      -- both openings belong to the rebuilt space, so both are finished
      unfinished cut `shouldBe` 0
      shouldAgree w truth' cut
      shouldAgree w truth' (drain w (replayed cut))
      -- an opening dug apart from the sealed space stays pending
      let apart = sealedWorld "apart" (Window (0, 9) (0, 9) (0, 5)) (caveRow 2 2 1 7 <> caveRow 6 2 1 3)
          waiting = dig apart (2, 7, 2) fresh
          sealedApart = seal apart [((4, 2, 2), rock)] waiting
      unfinished sealedApart `shouldBe` 1
      shouldAgree apart (change apart [((4, 2, 2), rock)] (change apart [((2, 7, 2), Air)] (initial apart))) (drain apart sealedApart)

    it "reopens a sealed passage with one class again, and opening one side to the sky leaves the other unknown" $ do
      let w = tunnel
          cut = seal w [((4, 2, 2), rock)] fresh
          back = drain w (put w [((4, 2, 2), Air)] cut)
      classOf w back (2, 2, 2) `shouldBe` classOf w back (6, 2, 2)
      shouldAgree w (change w [((4, 2, 2), Air)] (change w [((4, 2, 2), rock)] (initial w))) back

  describe "explored chambers" $ do
    it "stay known on both sides of the last passage, as two classes" $ do
      let w = buriedRooms
          steps = [Dig (2, 5, 3), Dig (2, 5, 2), Replace [((4, 2, 1), rock)], Replace [((4, 8, 1), rock)]]
      history w steps `shouldBe` []
      let (ret, truth) = run w steps
      map (known w ret) [(2, 5, 1), (6, 5, 1)] `shouldBe` [VoidKnown, VoidKnown]
      classOf w ret (2, 5, 1) `shouldNotBe` classOf w ret (6, 5, 1)
      shouldAgree w truth ret

    it "leave the sealed side unknown when the other is opened to the sky, for a source space and a dug one" $ do
      let open = [Dig (2, 5, 3), Dig (2, 5, 2)]
          source = [Replace [((4, 2, 1), rock)], Replace [((4, 8, 1), rock)]] <> open
          -- a tunnel dug through rock, then sealed in the middle and opened at one end
          dug = [Dig (x, 5, 1) | x ← [1 .. 5]] <> [Replace [((3, 5, 1), rock)], Dig (1, 5, 3), Dig (1, 5, 2)]
          solidWorld = worldOf (groundScene "rock" 4 (0, 8) (3, 8) 5 [])
      history buriedRooms source `shouldBe` []
      history solidWorld dug `shouldBe` []
      let (rooms', _) = run buriedRooms source
          (tunnel', _) = run solidWorld dug
      map (known buriedRooms rooms') [(2, 5, 1), (6, 5, 1)] `shouldBe` [VoidKnown, VoidUnknown]
      map (known solidWorld tunnel') [(1, 5, 1), (5, 5, 1)] `shouldBe` [VoidKnown, VoidUnknown]

    it "keep a known run's cut-off ends, a partial fill and a reshape that shares no volume, at once and after replay" $ do
      let column = [Dig (2, 5, z) | z ← [3, 2, 1, 0]]
      history buriedRooms (column <> [Replace [((2, 5, 2), rock)]]) `shouldBe` []
      history buriedRooms (column <> [Narrow (4, 5, 1) 3, Replace [((2, 5, 1), CornerSolid stone (mask 3))]]) `shouldBe` []
      history shaftWorld [Narrow (3, 2, 1) 3, Replace [((3, 2, 1), cellOf "stone" 3)], Replace [((3, 2, 1), CornerSolid stone (mask 12))]] `shouldBe` []

  describe "the sky" $ do
    it "keeps the cut-off part of an exterior space known and apart, and hides a wall whose only opening it filled" $ do
      let w = shaftWorld
          plugged = seal w [((2, 2, 2), rock)] fresh
          truth = change w [((2, 2, 2), rock)] (initial w)
      shouldAgree w truth plugged
      known w plugged (4, 2, 1) `shouldBe` VoidKnown
      classOf w plugged (4, 2, 1) `shouldNotBe` classOf w plugged (2, 2, 3)
      -- a wall the filled cell alone exposed reads unexposed once the space beside it is gone
      let filled = put w [((5, 2, 1), rock)] plugged
      solid w filled (6, 2, 1) `shouldBe` SolidUnknown

  describe "families" $ do
    it "keeps stacked ramps beside a sealed shaft apart level by level, and joins them where one space spans them" $ do
      let w = stacked
      history w [Replace [((4, 2, 3), rock)]] `shouldBe` []
      history w [Replace [((4, 2, 2), rock)], Replace [((4, 2, 4), rock)], Dig (4, 2, 2)] `shouldBe` []
      history w [Replace [((4, 2, 3), rock)], Replace [((3, 2, 2), rock)], Narrow (3, 2, 2) 3] `shouldBe` []

  describe "a void made again where a closure dissolved one" $ do
    it "is unknown and a class of its own until discovery reaches it, however it is made" $ do
      let w = tunnel
          cut = seal w [((4, 2, 2), rock)] fresh
          check made = do
            known w made (4, 2, 2) `shouldBe` VoidUnknown
            classOf w made (4, 2, 2) `shouldNotBe` classOf w made (3, 2, 2)
      check (dig w (4, 2, 2) cut)
      check (narrow w (4, 2, 2) 3 cut)
      case certified w cut [((4, 2, 2), Air)] of
        Right (PlaceStaged candidate) → check (applied candidate cut)
        other → expectationFailure (show other)

  describe "a plug dug out of a sealed shaft" $
    it "is a void of its own, joining neither end, until discovery reaches it" $ do
      let column z = (2, 2, topEnd - z)
          solidWorld = sealedWorld "solid top" (Window (0, 5) (0, 5) (topEnd - 5, topEnd)) []
          dugShaft = drain solidWorld (foldl (\ret z → dig solidWorld (column z) ret) fresh [1, 2, 3, 4])
      forM_ [(skyShaft, fresh), (solidWorld, dugShaft)] $ \(w, open') → do
        let cut = drain w (seal w [(column 2, rock)] open')
            reopened = dig w (column 2) cut
            joined = drain w reopened
        map (known w cut . column) [1, 3] `shouldBe` [VoidKnown, VoidKnown]
        classOf w cut (column 1) `shouldNotBe` classOf w cut (column 3)
        known w reopened (column 2) `shouldBe` VoidUnknown
        Set.size (Set.fromList (map (classOf w reopened . column) [1, 2, 3])) `shouldBe` 3
        replayed reopened `shouldBe` reopened
        map (known w joined . column) [1, 2, 3] `shouldBe` [VoidKnown, VoidKnown, VoidKnown]
        Set.size (Set.fromList (map (classOf w joined . column) [1, 2, 3])) `shouldBe` 1

  describe "two cells at once" $ do
    it "gives either order the same candidate, and restores both from the same records" $ do
      let w = tunnel
          pair = [((3, 2, 2), rock), ((4, 2, 2), rock)]
      closed w fresh pair `shouldBe` closed w fresh (reverse pair)
      let cut = put w pair fresh
      shouldAgree w (change w pair (initial w)) cut
      let restore = [((3, 2, 2), Air), ((4, 2, 2), Air)]
      forM_ [restore, reverse restore] $ \cells → do
        let back = drain w (put w cells cut)
        shouldAgree w (change w cells (change w pair (initial w))) back
        replayed back `shouldBe` back

  describe "restored faces and reshapes" $ do
    it "finishes pending discovery through a face the closure restores" $ do
      let w = tunnel
          queued = dig w (2, 3, 2) fresh
          cells = [((2, 3, 2), rock), ((4, 2, 2), rock)]
          cut = seal w cells queued
          truth = change w cells (change w [((2, 3, 2), Air)] (initial w))
      unfinished queued `shouldBe` 1
      unfinished cut `shouldBe` 0
      shouldAgree w truth cut
      shouldAgree w truth (replayed cut)

    it "gains nothing for a reshape that shares no volume with the known void it replaces, at once and after replay" $ do
      -- the two three-corner shapes leave their void at different corners
      let w = buriedRooms
          explored = [Dig (2, 5, 3), Dig (2, 5, 2)]
          low = CornerSolid stone (mask 14)
          other = CornerSolid stone (mask 11)
      share low other `shouldBe` False
      let steps = explored <> [Replace [((3, 5, 1), low)], Replace [((3, 5, 1), other), ((4, 2, 1), rock)], Replace [((4, 8, 1), rock)]]
      history w steps `shouldBe` []

    it "writes the records of a restored and a filled cell together, in either order" $ do
      let w = stacked
          filled = seal w [((4, 2, 3), rock)] fresh
          pair = [((4, 2, 3), Air), ((4, 2, 4), rock)]
          truth = change w pair (change w [((4, 2, 3), rock)] (initial w))
      closed w filled pair `shouldBe` closed w filled (reverse pair)
      let both = put w pair filled
      shouldAgree w truth (drain w both)
      replayed both `shouldBe` both

  describe "figures in a rebuilt history" $ do
    it "stages a closure and every Part 1 operation under the smallest limits those figures allow" $ do
      let smallest =
            must . mkDiscoveryLimits $
              DiscoverySpec
                { specBatchUpdates = 1
                , specInspectedRecords = toInteger worstNarrowReads
                , specDeltaRecords = toInteger worstNarrowWrites
                , specDeltaBytes = toInteger minimumDeltaBytes
                , specScratchBytes = toInteger minimumScratchBytes
                , specPendingObligations = 16
                , specRetainedBytes = 8 * 1024 * 1024
                , specBoundaryFaces = toInteger minimumBoundaryFaces
                }
          w = tunnel {worldEnv = mkEnv smallest (worldSource tunnel) (worldConn tunnel)}
          cut = seal w [((4, 2, 2), rock)] fresh
          narrowed' = narrow w (2, 2, 1) 3 (dig w (6, 3, 2) cut)
          after' = drain w (put w [((4, 2, 2), ramp)] narrowed')
      observe w narrowed' (2, 2, 1) `shouldBe` CornerSolid stone (mask 3)
      hRebuilt (retainedHeader after') `shouldBe` True
      unfinished after' `shouldBe` 0
      replayed after' `shouldBe` after'

    it "refuses a preparation whose private records do not fit, and leaves the base as it was" $ do
      let tight =
            must . mkDiscoveryLimits $
              DiscoverySpec
                { specBatchUpdates = 1
                , specInspectedRecords = toInteger worstNarrowReads
                , specDeltaRecords = toInteger worstNarrowWrites
                , specDeltaBytes = toInteger minimumDeltaBytes
                , specScratchBytes = toInteger minimumScratchBytes
                , specPendingObligations = 16
                , specRetainedBytes = toInteger minimumRetainedBytes
                , specBoundaryFaces = toInteger minimumBoundaryFaces
                }
          w = tunnel {worldEnv = mkEnv tight (worldSource tunnel) (worldConn tunnel)}
      case closed w fresh [((4, 2, 2), rock)] of
        Left (CapacityBlocked CapacityRetainedBytes needed available) → do
          available `shouldBe` minimumRetainedBytes
          needed `shouldSatisfy` (> available)
        other → expectationFailure (show other)

  describe "whole-source readers" $ do
    it "report exactly the surviving classes, none included, their knowledge and their boundary" $ do
      let w = rooms
          (north, south) = (((4, 2, 2), rock), ((4, 8, 2), rock))
          split = put w [south] (put w [north] fresh)
          truth = change w [south] (change w [north] (initial w))
          key = componentAt w (2, 2, 2)
      parts w split key `shouldBe` expectedParts w truth split key
      Set.size (parts w split key) `shouldBe` 2
      observedValue (queryComponentKnown (worldEnv w) (retainedProvider split) key) `shouldBe` Right False
      boundaryCellsOf w split key `shouldBe` Set.empty
      -- a component whose every void was filled has no survivor
      let pocket = sealedWorld "pocket" (Window (0, 8) (0, 6) (0, 5)) (caveRow 2 2 1 3 <> [PatchSpec 5 2 2 3 SpecAir])
          emptied = put pocket [((5, 2, 2), rock)] (seal pocket [((2, 2, 2), rock)] fresh)
          lone = componentAt pocket (5, 2, 2)
      parts pocket emptied lone `shouldBe` Set.empty
      observedValue (queryComponentKnown (worldEnv pocket) (retainedProvider emptied) lone) `shouldBe` Right False

    it "list the boundary of the known parts, split where what lies across differs" $ do
      -- an explored tunnel under the sky, cut off by a plug, with a block dug out beside it
      let w = sealedWorld "shown" (Window (0, 9) (0, 6) (0, 5)) (caveRow 2 2 1 7)
          shown = dig w (6, 3, 2) (dig w (1, 3, 2) fresh)
          cut = put w [((4, 2, 2), rock)] (drain w shown)
          key = componentAt w (2, 2, 2)
      -- nothing of a sealed unknown space is known, so it lists nothing
      boundaryCellsOf w cut key `shouldBe` Set.empty
      -- a buried tunnel, a space of its own in the source, reached by digging down to it
      let buried = worldOf (groundScene "buried" 4 (0, 9) (0, 6) 5 (caveRow 2 1 1 7))
          steps = [Dig (2, 2, 3), Dig (2, 2, 2), Replace [((4, 2, 1), rock)], Dig (6, 3, 1)]
          (reached, truth) = run buried steps
          tunnelKey = componentAt buried (1, 2, 1)
      shouldAgree buried truth reached
      Set.size (parts buried reached tunnelKey) `shouldBe` 2
      parts buried reached tunnelKey `shouldBe` expectedParts buried truth reached tunnelKey
      observedValue (queryComponentKnown (worldEnv buried) (retainedProvider reached) tunnelKey) `shouldBe` Right True
      boundaryCellsOf buried reached tunnelKey `shouldBe` expectedBoundary buried truth tunnelKey

  describe "regions" $ do
    it "assembles the cell answers of a rebuilt history" $ do
      let w = shaftWorld
          cut = seal w [((3, 2, 1), rock)] fresh
          region = RegionCoord 0 0 0
          plan = cellPlan region
          ask tile = must (observedValue (queryCell (worldEnv w) (retainedProvider cut) tile))
      case assembleRegionKnowledge plan (map ask (planTiles plan)) of
        Nothing → expectationFailure "the plan's answers did not assemble"
        Just compressed → forM_ (innerOf w) $ \c → regionKnowledgeAt compressed (tileOf c) `shouldBe` Just (ask (tileOf c))

  describe "private steps" $ do
    it "resumes a cut of many pieces from records alone and reaches the uninterrupted candidate" $ do
      let w = sealedWorld "long" (Window (0, 20) (0, 6) (0, 5)) (caveRow 2 2 1 17)
          dug = drain w (foldr (\x → narrow w (x, 3, 2) 3 . dig w (x, 3, 2)) fresh [2, 5, 11, 15])
          cells = [((8, 2, 2), rock)]
          (candidate, steps) = resumed w dug cells small
      steps `shouldSatisfy` (> 1)
      Right (PlaceStaged candidate) `shouldBe` closed w dug cells
      -- the same cut, suspended part way: a run far along the tunnel is not supplied at first
      let env = worldEnv w
          provider = retainedProvider dug
          withheld =
            provider
              { fetchFloorRun = \column z →
                  if column == mustColumn 15 3 then Unavailable (LookupFloor column z) else fetchFloorRun provider column z
              }
      begun ← case beginClosure env (retainedHeader dug) provider (full w) (entriesFor w dug cells) of
        Right (ClosureBegun writes) → pure (applyWork writes emptyBacking)
        other → error (show other)
      stood ← case stepClosure env (retainedHeader dug) withheld (backingProvider begun) (full w) of
        Right (ClosureSuspended (MissingTerrain _) writes) → pure (applyWork writes begun)
        other → error (show other)
      -- the units done before the missing record are in what it returned
      Map.lookup WorkProgress stood `shouldNotBe` Map.lookup WorkProgress begun
      Map.size stood `shouldSatisfy` (> Map.size begun)
      let resume backing =
            let again = replayed dug
             in case stepClosure env (retainedHeader again) (retainedProvider again) (backingProvider (Map.fromList (Map.toList backing))) (full w) of
                  Right (ClosureAdvanced writes) → resume (applyWork writes backing)
                  Right ClosureFinished → finished (retainedHeader again) backing
                  other → error (show other)
      resume stood `shouldBe` candidate

    it "suspends on a record it is not given and continues once it is" $ do
      let w = tunnel
          ret = drain w (dig w (7, 3, 2) fresh)
          cells = [((3, 2, 2), rock)]
          provider = retainedProvider ret
          held = KeyRun (mustColumn 7 3) 2
          withheld = provider {fetchNext = \cursor → case fetchNext provider cursor of
                                  Found (key, _) | key == held → Unavailable (LookupNext cursor)
                                  other → other}
          env = worldEnv w
          header = retainedHeader ret
          go supplied backing = case stepClosure env header (if supplied then provider else withheld) (backingProvider backing) (full w) of
            Right (ClosureSuspended (MissingTerrain key) writes)
              | not supplied → do
                  -- the lookup that answers the run withheld, not the run itself
                  key `shouldSatisfy` (\case LookupNext _ → True; _ → False)
                  go True (applyWork writes backing)
            Right (ClosureAdvanced writes) → go supplied (applyWork writes backing)
            Right ClosureFinished → do
              supplied `shouldBe` True
              Right (PlaceStaged (finished header backing)) `shouldBe` closed w ret cells
            other → expectationFailure (show other)
      case beginClosure env header provider (full w) (entriesFor w ret cells) of
        Right (ClosureBegun writes) → go False (applyWork writes emptyBacking)
        other → expectationFailure (show other)

    it "refuses a step that cannot do one unit with what that unit needs, leaving the base as it was" $ do
      let w = tunnel
          cells = [((4, 2, 2), rock)]
          env = worldEnv w
          header = retainedHeader fresh
          provider = retainedProvider fresh
      case beginClosure env header provider (full w) (entriesFor w fresh cells) of
        Right (ClosureBegun writes) → do
          let backing = backingProvider (applyWork writes emptyBacking)
              step allow = stepClosure env header provider backing allow
          forM_
            [ (CapacityReads, \n → (full w) {allowReads = n})
            , (CapacityWrites, \n → (full w) {allowWrites = n})
            , (CapacityDeltaBytes, \n → (full w) {allowDeltaBytes = n})
            , (CapacityScratchBytes, \n → (full w) {allowScratchBytes = n})
            ]
            $ \(capacity, allowing) → do
              -- granting each reported figure in turn reaches a step that advances, and one less
              -- than a figure is refused with that figure again
              let reach given = case step (allowing given) of
                    Left (CapacityBlocked refused needed available) → do
                      (refused, available) `shouldBe` (capacity, given)
                      needed `shouldSatisfy` (> given)
                      case step (allowing (needed - 1)) of
                        Left (CapacityBlocked _ again _) → again `shouldBe` needed
                        other → expectationFailure (show capacity <> " one short: " <> show other)
                      reach needed
                    Right (ClosureAdvanced _) → given `shouldSatisfy` (> 0)
                    other → expectationFailure (show capacity <> ": " <> show other)
              reach 0
          -- with no read allowed, nothing is asked of either provider
          let untouched = WorkProvider (error "asked") (error "asked")
          stepClosure env header provider untouched (full w) {allowReads = 0}
            `shouldBe` Left (CapacityBlocked CapacityReads 1 0)
        other → expectationFailure (show other)
      retainedHeader fresh `shouldBe` header

    it "is outdated once another candidate is applied" $ do
      let w = tunnel
      case beginClosure (worldEnv w) (retainedHeader fresh) (retainedProvider fresh) (full w) (entriesFor w fresh [((4, 2, 2), rock)]) of
        Right (ClosureBegun writes) → do
          let moved = dig w (1, 3, 2) fresh
          stepClosure (worldEnv w) (retainedHeader moved) (retainedProvider moved) (backingProvider (applyWork writes emptyBacking)) (full w)
            `shouldBe` Right ClosureOutdated
        other → expectationFailure (show other)

    it "asks and writes alike for a shaft of ten levels and of a billion" $ do
      let (reads10, private10, writes10, published10, below10) = shaftCost 10
          (readsLong, privateLong, writesLong, publishedLong, belowLong) = shaftCost 1000000000
      -- terrain lookups, private reads, private writes and candidate writes
      (reads10, private10, writes10, published10) `shouldBe` (readsLong, privateLong, writesLong, publishedLong)
      (below10, belowLong) `shouldBe` (VoidKnown, VoidKnown)

  describe "a surviving void widened after a closure" $ do
    it "keeps what was known of it, and a source space regains the cell an ordinary removal opens" $ do
      let steps = [Dig (2, 5, 3), Dig (2, 5, 2), Replace [((4, 2, 1), rock)], Replace [((4, 8, 1), rock)]]
      history buriedRooms (steps <> [Narrow (3, 5, 1) 3]) `shouldBe` []
      history buriedRooms (steps <> [Replace [((3, 5, 1), CornerSolid stone (mask 7))], Narrow (3, 5, 1) 3]) `shouldBe` []
      history buriedRooms (steps <> [Replace [((3, 5, 1), rock)], Dig (3, 5, 1)]) `shouldBe` []

  describe "boundaries between and within classes" $ do
    it "list both faces where two known classes of one component meet, and none where one class continues" $ do
      let w = skyShaft
          steps = [Replace [((2, 2, topEnd - 2), ramp)]]
      history w steps `shouldBe` []
      let (ret, truth) = run w steps
          key = componentAt w (2, 2, topEnd - 1)
      Set.size (parts w ret key) `shouldBe` 2
      boundaryCellsOf w ret key `shouldBe` expectedBoundary w truth key

    it "page a rebuilt component under the smallest limits, from the first page to the last" $ do
      let smallest =
            must . mkDiscoveryLimits $
              DiscoverySpec
                { specBatchUpdates = 1
                , specInspectedRecords = toInteger worstNarrowReads
                , specDeltaRecords = toInteger worstNarrowWrites
                , specDeltaBytes = toInteger minimumDeltaBytes
                , specScratchBytes = toInteger minimumScratchBytes
                , specPendingObligations = 16
                , specRetainedBytes = 8 * 1024 * 1024
                , specBoundaryFaces = toInteger minimumBoundaryFaces
                }
          w = shaftWorld
          env = mkEnv smallest (worldSource w) (worldConn w)
          cut = seal w [((2, 2, 2), rock)] fresh
          provider = retainedProvider cut
          key = componentAt w (2, 2, 1)
          pages from seen = case observedValue (queryKnownBoundary env provider key from) of
            Right (Just page) → do
              length (pageFaces page) `shouldSatisfy` (<= minimumBoundaryFaces)
              let total = seen + length (pageFaces page)
              case pageNext page of
                Nothing → pure total
                Just next → do
                  next `shouldSatisfy` (> from)
                  pages next total
            other → expectationFailure (show (const () <$> other)) >> pure seen
      faces' ← pages boundaryStart (0 ∷ Int)
      faces' `shouldSatisfy` (> 0)

  describe "the last opening to the sky" $ do
    it "leaves the surviving void known as one class, at once and after replay" $ do
      let w = lastOpening
          cells = [((2, 3, topEnd - 1), rock)]
          cut = seal w cells fresh
          truth = change w cells (initial w)
      shouldAgree w truth cut
      shouldAgree w truth (replayed cut)
      known w cut (4, 3, topEnd - 2) `shouldBe` VoidKnown
      classOf w cut (2, 3, topEnd - 2) `shouldBe` classOf w cut (5, 3, topEnd - 2)

  describe "identities" $ do
    it "answer a replaced class only against the version that held it" $ do
      let w = tunnel
          one = seal w [((4, 2, 2), rock)] fresh
          two = seal w [((2, 2, 2), rock)] one
      case classOf w one (3, 2, 2) of
        Just old → do
          observedValue (queryNodeClass (worldEnv w) (retainedProvider one) old) `shouldBe` Right old
          observedValue (queryNodeClass (worldEnv w) (retainedProvider two) old) `shouldBe` Left (Inconsistent (RetiredNode old))
        Nothing → expectationFailure "the tunnel has no class"

    it "keep no record of a void the closure filled" $ do
      let w = sealedWorld "capped" (Window (0, 9) (0, 5) (topEnd - 4, topEnd)) (caveRow 2 (topEnd - 3) 1 5)
          pit = (7, 2, topEnd - 1)
          narrowed = drain w (narrow w pit 7 fresh)
          links ret = length [() | (KeyLink _, RecRoot _) ← retainedRecords ret]
          cells = [(pit, rock), ((3, 2, topEnd - 3), rock)]
          cut = put w cells narrowed
      links narrowed `shouldBe` 1
      -- the two halves of the tunnel have a record each, and the filled void none
      links cut `shouldBe` 2
      case beginClosure (worldEnv w) (retainedHeader narrowed) (retainedProvider narrowed) (full w) (entriesFor w narrowed cells) of
        Right (ClosureBegun _) → pure ()
        other → expectationFailure (show other)

  describe "a candidate's report" $ do
    it "counts the changed cells alone, and a deleted record at the size it had" $ do
      let w = tunnel
          dug = drain w (dig w (6, 3, 2) fresh)
          cells = [((4, 2, 2), rock), ((6, 2, 2), Air)]
          held = Map.fromList (retainedRecords dug)
      case closed w dug cells of
        Right (PlaceStaged c) → do
          reportUpdates (candidateReport c) `shouldBe` 1
          let size (key, written) = maybe (maybe 0 (entryBytes key) (Map.lookup key held)) (entryBytes key) written
          [() | (_, Nothing) ← candidateWrites c] `shouldSatisfy` (not . null)
          reportDeltaBytes (candidateReport c) `shouldBe` headerBytes + sum (map size (candidateWrites c))
          reportWrites (candidateReport c) `shouldBe` length (candidateWrites c)
        other → expectationFailure (show other)

  describe "a finished preparation" $ do
    it "holds its candidate in the private records, read whole or not at all" $ do
      let w = tunnel
          cells = [((4, 2, 2), rock)]
          header = retainedHeader fresh
          held = steppedBackings w (worldEnv w) fresh cells small
      case held of
        done : earlier : _ → do
          Right (PlaceStaged (finished header done)) `shouldBe` closed w fresh cells
          -- nothing but the pinned header and the listed records is needed
          closureCandidate header (backingProvider (Map.fromList (Map.toList done))) `shouldBe` Right (finished header done)
          closureCandidate header (backingProvider earlier) `shouldBe` Left ClosureNotFinished
          closureCandidate (retainedHeader (dig w (1, 3, 2) fresh)) (backingProvider done) `shouldBe` Left ClosureStale
          -- the outputs of another cut from the same base, as many of them, make no candidate
          case steppedBackings w (worldEnv w) fresh [((5, 2, 2), rock)] small of
            other : _ → do
              let outputsOf = Map.filterWithKey (\key _ → case key of WorkOutput _ → True; _ → False)
                  swapped = Map.union (outputsOf other) (Map.difference done (outputsOf done))
              Map.size (outputsOf other) `shouldBe` Map.size (outputsOf done)
              closureCandidate header (backingProvider swapped) `shouldBe` Left ClosureIncomplete
            [] → expectationFailure "no other preparation"
          -- one write at a time, with the header from the control record
          let candidate = finished header done
              taken backing cursor = case closureOutput header (backingProvider backing) cursor of
                Right (Just (write, further)) → ((write, further) :) <$> taken backing further
                Right Nothing → Right []
                Left why → Left why
          opened ← case closureOpen header (backingProvider done) of
            Right (next, cursor) → do
              next `shouldBe` candidateNext candidate
              pure cursor
            other → error (show other)
          fmap (map fst) (taken done opened) `shouldBe` Right (candidateWrites candidate)
          -- what was taken resumes from where it stood
          case taken done opened of
            Right ((_, stood) : rest) → taken done stood `shouldBe` Right rest
            other → expectationFailure (show other)
          -- another preparation from the same base, continued after a write the two share
          case (taken done opened, steppedBackings w (worldEnv w) fresh (cells <> [((6, 2, 2), rock)]) small) of
            (Right ((first', stood) : _), foreign' : _) → do
              take 1 (candidateWrites (finished header foreign')) `shouldBe` [first']
              taken foreign' stood `shouldBe` Left ClosureIncomplete
            other → expectationFailure (show (fmap (map fst) (fst other)))
          -- swapped and missing outputs are never reported as the whole candidate
          case steppedBackings w (worldEnv w) fresh [((5, 2, 2), rock)] small of
            other : _ → do
              let outputsOf = Map.filterWithKey (\key _ → case key of WorkOutput _ → True; _ → False)
                  swapped = Map.union (outputsOf other) (Map.difference done (outputsOf done))
              taken swapped opened `shouldBe` Left ClosureIncomplete
            [] → expectationFailure "no other preparation"
          case [key | key@(WorkOutput _) ← Map.keys done] of
            lost : _ → do
              closureCandidate header (backingProvider (Map.delete lost done)) `shouldBe` Left ClosureIncomplete
              taken (Map.delete lost done) opened `shouldBe` Left ClosureIncomplete
            [] → expectationFailure "no output"
        _ → expectationFailure "the preparation took no steps"

    it "answers that it is finished with the one read that needs, and not with none" $ do
      let w = tunnel
          header = retainedHeader fresh
          step reads' = case steppedBackings w (worldEnv w) fresh [((4, 2, 2), rock)] (full w) of
            done : _ → stepClosure (worldEnv w) header (retainedProvider fresh) (backingProvider done) (full w) {allowReads = reads'}
            [] → Left AuthorityOverflow
      step 1 `shouldBe` Right ClosureFinished
      step 0 `shouldBe` Left (CapacityBlocked CapacityReads 1 0)
      -- and the scratch one private read is charged, which its record fits
      case steppedBackings w (worldEnv w) fresh [((4, 2, 2), rock)] (full w) of
        done : _ → do
          let scratch n = stepClosure (worldEnv w) header (retainedProvider fresh) (backingProvider done) (full w) {allowScratchBytes = n}
          case Map.lookup WorkProgress done of
            Just record → workBytes WorkProgress record `shouldBe` controlRecordBytes
            Nothing → expectationFailure "no control record"
          scratch controlRecordBytes `shouldBe` Right ClosureFinished
          scratch (controlRecordBytes - 1) `shouldBe` Left (CapacityBlocked CapacityScratchBytes controlRecordBytes (controlRecordBytes - 1))
        [] → expectationFailure "the preparation took no steps"
      -- the control record is charged at that bound in every phase of a request of two entries
      let held = steppedBackings w (worldEnv w) fresh [((4, 2, 2), rock), ((6, 2, 2), rock)] small
      length held `shouldSatisfy` (> 1)
      forM_ held $ \backing →
        stepClosure (worldEnv w) header (retainedProvider fresh) (backingProvider backing) (full w) {allowScratchBytes = controlRecordBytes - 1}
          `shouldBe` Left (CapacityBlocked CapacityScratchBytes controlRecordBytes (controlRecordBytes - 1))

    it "traces every lookup of a step, those of a unit that did not fit included" $ do
      let w = tunnel
          header = retainedHeader fresh
      case beginClosure (worldEnv w) header (retainedProvider fresh) (full w) (entriesFor w fresh [((4, 2, 2), rock)]) of
        Right (ClosureBegun writes) → forM_ [16 .. 40] $ \reads' → do
          asked ← newIORef 0
          let (result, ReadSet rs fl areas nexts bounds') = stepClosureTraced (worldEnv w) header (countingProvider asked (retainedProvider fresh)) (backingProvider (applyWork writes emptyBacking)) (full w) {allowReads = reads'}
          _ ← evaluate (either (const (0 ∷ Int)) (const 1) result)
          -- a floor answer's run record is cached beside it, so records are counted by key lookups
          let traced = length fl + length areas + length nexts + length bounds' + length [() | (key, _) ← rs, not (isRun key)]
          readIORef asked >>= (`shouldBe` traced)
        other → expectationFailure (show other)

    it "does nothing when it is allowed no unit" $ do
      let w = tunnel
          header = retainedHeader fresh
      case beginClosure (worldEnv w) header (retainedProvider fresh) (full w) (entriesFor w fresh [((4, 2, 2), rock)]) of
        Right (ClosureBegun writes) → do
          asked ← newIORef 0
          let (result, reads') = stepClosureWithin 0 (worldEnv w) header (countingProvider asked (retainedProvider fresh)) (backingProvider (applyWork writes emptyBacking)) (full w)
          (result, reads') `shouldBe` (Right (ClosureAdvanced []), ReadSet [] [] [] [] [])
          readIORef asked >>= (`shouldBe` (0 ∷ Int))
        other → expectationFailure (show other)

    it "advances knowledge no further than its limit when nothing is gained" $ do
      let w = tunnel
          authority = (hAuthority (retainedHeader fresh)) {authKnowledge = Revision maxBound}
          topped = either (error . show) id (retainedFromRecords (retainedHeader fresh) {hAuthority = authority} [])
      case closed w topped [((4, 2, 2), rock)] of
        Right (PlaceStaged c) → authKnowledge (hAuthority (candidateNext c)) `shouldBe` Revision maxBound
        other → expectationFailure (show other)

    it "reports the classes that gained known void" $ do
      -- an unknown pocket two cells from the open tunnel, opened to it as the shaft is plugged
      let w = worldOf (groundScene "pocket" 4 (0, 8) (0, 6) 5 (PatchSpec 2 2 1 4 SpecAir : PatchSpec 5 4 1 2 SpecAir : caveRow 2 1 3 5))
          cells = [((2, 2, 2), rock), ((5, 3, 1), Air)]
          cut = seal w cells fresh
      known w fresh (5, 4, 1) `shouldBe` VoidUnknown
      known w cut (5, 4, 1) `shouldBe` VoidKnown
      case (closed w fresh cells, classOf w cut (5, 4, 1)) of
        (Right (PlaceStaged c), Just root) → reportNewlyKnown (candidateReport c) `shouldSatisfy` elem root
        other → expectationFailure (show other)

    it "allocates in proportion to the pieces when one step labels boxes it did not write" $ do
      let measure n = do
            let w = sealedWorld "pieces" (Window (0, n + 3) (0, 5) (0, 5)) (caveRow 2 2 1 n)
                dug = drain w (foldl (\ret x → dig w (x, 3, 2) ret) fresh [2, 4 .. n - 1])
                wide =
                  must . mkDiscoveryLimits $
                    DiscoverySpec
                      { specBatchUpdates = 64
                      , specInspectedRecords = 2 ^ (22 ∷ Int)
                      , specDeltaRecords = 2 ^ (22 ∷ Int)
                      , specDeltaBytes = 2 ^ (30 ∷ Int)
                      , specScratchBytes = 2 ^ (30 ∷ Int)
                      , specPendingObligations = 65536
                      , specRetainedBytes = 2 ^ (30 ∷ Int)
                      , specBoundaryFaces = 1024
                      }
                env = mkEnv wide (worldSource w) (worldConn w)
                provider = retainedProvider dug
                cells = [((n `div` 2, 2, 2), rock)]
                -- walk the domain in small steps, and stop before the first class is begun
                -- the records after each step, the latest first: those before any class is begun
                walked = dropWhile (any isClass . Map.keys) (steppedBackings w env dug cells (full w) {allowWrites = 8})
                isClass = \case
                  WorkClass _ → True
                  _ → False
            case walked of
              [] → expectationFailure "nothing was walked" >> pure 0
              checkpoint : _ → do
                toInteger (length [() | WorkBox _ ← Map.keys checkpoint]) `shouldSatisfy` (> n `div` 2)
                -- the provider's indexes are built before anything is measured
                _ ← evaluate (stepWrites env (retainedHeader dug) provider checkpoint (full w) {allowWrites = 8})
                first' ← getAllocationCounter
                _ ← evaluate (stepWrites env (retainedHeader dug) provider checkpoint (allowanceOf wide))
                last' ← getAllocationCounter
                pure (fromIntegral (first' - last') ∷ Integer)
      few ← measure 40
      many ← measure 160
      many `shouldSatisfy` (< 9 * few)

  describe "a component of a history with no closure" $
    it "has one class, answered without any lookup a closure needs" $ do
      let w = tunnel
          key = componentAt w (3, 2, 2)
          none ∷ Fetch a
          none = Unavailable (LookupNext Nothing)
          provider = (retainedProvider fresh) {fetchArea = const none, fetchNext = const none, fetchBound = \_ _ _ _ → none}
      observedValue (queryComponentParts (worldEnv w) provider key) `shouldBe` Right [SrcNode key]

  describe "a component after certified replacements" $
    it "reports what survives: nothing once filled, and the new class once reopened" $ do
      let level = topEnd - 1
          w = sealedWorld "open pocket" (Window (0, 5) (0, 5) (topEnd - 3, topEnd)) [PatchSpec 2 2 level topEnd SpecAir]
          key = componentAt w (2, 2, level)
          partsOf ret = observedValue (queryComponentParts (worldEnv w) (retainedProvider ret) key)
          knownOf ret = observedValue (queryComponentKnown (worldEnv w) (retainedProvider ret) key)
          facesOf ret = fmap (fmap (length . pageFaces)) (observedValue (queryKnownBoundary (worldEnv w) (retainedProvider ret) key boundaryStart))
          filled = case certified w fresh [((2, 2, level), rock)] of
            Right (PlaceStaged c) → applied c fresh
            other → error ("fill: " <> show other)
          reopened = drain w (dig w (2, 2, level) filled)
      knownOf fresh `shouldBe` Right True
      facesOf fresh `shouldBe` Right (Just 6)
      partsOf filled `shouldBe` Right []
      knownOf filled `shouldBe` Right False
      facesOf filled `shouldBe` Right (Just 0)
      case classOf w reopened (2, 2, level) of
        Just node → partsOf reopened `shouldBe` Right [node]
        Nothing → expectationFailure "the reopened cell has no class"

  describe "a component under a run whose levels are voids of their own" $
    it "reports the class of every level, as a point query does" $ do
      let w = sealedWorld "ramps" (Window (0, 5) (0, 5) (0, 12)) [PatchSpec 2 2 1 11 (SpecCorner "stone" 12), PatchSpec 3 2 1 11 SpecAir]
          records = [(KeyRun (mustColumn 2 2) 1, RecMaskRun 11 (mask 7))]
          ret = either (error . show) id (retainedFromRecords (forgedHeader False records) {hReplaced = True} records)
          key = componentAt w (3, 2, 5)
      case observedValue (queryComponentParts (worldEnv w) (retainedProvider ret) key) of
        Right found → forM_ [1 .. 10] $ \z → do
          let own = CellNode (mustColumn 2 2) (fromInteger z)
          classOf w ret (2, 2, z) `shouldBe` Just own
          found `shouldSatisfy` elem own
        other → expectationFailure (show other)

  describe "retirement, whatever kind of name" $
    forM_
      [ ("a source component's", \w → SrcNode (componentAt w (3, 2, 2)))
      , ("a run's", \_ → RunNode (mustColumn 3 2) 2)
      , ("a cell's", \_ → CellNode (mustColumn 3 2) 2)
      , ("a birth", \_ → BornNode (Revision 1) (tileOf (3, 2, 2)))
      , ("a closure's", \_ → RebuiltNode (Revision 1) (tileOf (1, 2, 2)) True)
      ]
      $ \(kind, nameIn) →
        it ("refuses to delete " <> kind <> " name while a void outside the rebuild is held under it") $ do
          let w = worldOf (Scene "apart" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] (caveRow 2 2 1 7 <> [PatchSpec 3 5 2 3 SpecAir])) (Window (0, 9) (0, 7) (0, 5)) Nothing)
              name = nameIn w
              written y = (KeyRun (mustColumn 3 y) 2, RecRunWith 3 (RunValue BodyAir (Just name)))
              records = [(KeyLink name, RecRoot (Root 1 True)), written 2, written 5]
              ret = either (error . show) id (retainedFromRecords (forgedHeader True records) records)
          case closed w ret [((4, 2, 2), rock)] of
            Left (Corrupt (RetiredNode _)) → pure ()
            other → expectationFailure (show other)

  describe "a component under a long run in which nothing survives" $
    it "is passed over box by box, not level by level" $ do
      let w = sealedWorld "long shaft" (Window (0, 5) (0, 5) (0, 5)) [PatchSpec 2 2 1 10001 SpecAir]
          -- the run over levels 1 to 10000, as the runs it is cut into: one for each region it covers
          records = cutRuns (mustColumn 2 2) 1 10001 (\hi → RecRunWith hi (RunValue (BodyExact rock) Nothing))
          ret = either (error . show) id (retainedFromRecords (forgedHeader False records) {hReplaced = True} records)
      observedValue (queryComponentParts (worldEnv w) (retainedProvider ret) (componentAt w (2, 2, 5))) `shouldBe` Right []

  describe "an obligation's marker" $
    it "is finished only where a closure finished it" $ do
      let w = tunnel
          waiting = dig w (7, 3, 2) fresh
          header = retainedHeader waiting
          provider = retainedProvider waiting
          seqNo = hHead header
          zeroed =
            provider
              { fetchRecord = \key → case fetchRecord provider key of
                  Found (RecTodo (Todo tile _)) → Found (RecTodo (Todo tile 0))
                  answer → answer
              }
      observedValue (queryObligation (worldEnv w) header zeroed seqNo)
        `shouldBe` Left (Inconsistent (MalformedRecord (KeyTodo seqNo)))
      -- the filled cell's own obligation is finished by the closure
      let cut = put w [((4, 2, 2), rock)] (dig w (4, 3, 2) fresh)
          queue = retainedHeader cut
      hConsumed queue `shouldSatisfy` (> 0)
      [observedValue (queryObligation (worldEnv w) queue (retainedProvider cut) n) | n ← [hHead queue .. hTail queue - 1]]
        `shouldSatisfy` elem (Right (Just Expanded))

  describe "a run rewrite beside many other columns" $
    it "takes no more than its share of work for what other columns' ends cut" $ do
      let w = sealedWorld "long" (Window (0, 40) (0, 8) (0, 5)) (caveRow 2 2 1 7)
          -- air runs in columns of their own, each starting at its own level and all ending at one
          apart n = foldl (\ret i → foldl (\r z → dig w (8 + i, 6, z) r) ret [100 + i .. 140]) fresh [0 .. n - 1]
          steps n = snd (resumed w (drain w (apart n)) [((4, 2, 2), rock)] small)
          -- what the columns add to the work of the cut alone
          added n = steps n - steps 0
      added 8 `shouldSatisfy` (> 0)
      -- four times the columns: work that grows with their square would be some sixteen times
      added 32 `shouldSatisfy` (< 8 * added 8)

  describe "a run rewrite beside source patches in another column" $
    it "takes no more than its share of work for what that column's patches cut" $ do
      let patched n = sealedWorld "patched" (Window (0, 45) (0, 8) (0, 5)) (caveRow 2 2 1 7 <> [PatchSpec 44 6 (100 + 2 * i) (101 + 2 * i) SpecAir | i ← [0 .. n - 1]])
          -- air runs in columns of their own, each one region tall (a run is cut at the levels that start a region, so a taller one would be
          -- more runs for each patch, and the work would grow with their product)
          apart w n = foldl (\ret i → foldl (\r z → dig w (8 + i, 6, z) r) ret [100 .. 127]) fresh [0 .. n - 1]
          steps w ret = snd (resumed w ret [((4, 2, 2), rock)] small)
          added n = let w = patched n in steps w (drain w (apart w n)) - steps w fresh
      added 8 `shouldSatisfy` (> 0)
      added 32 `shouldSatisfy` (< 8 * added 8)

  describe "a run rewrite across a source of many layers" $ do
    it "does no more work the more layers its runs cross" $ do
      -- thirty-two levels above the tunnel in n layers of two materials by turns
      let layered n material =
            let thickness = 32 `div` n
                band i = CornerLayerSpec (Just (100 + thickness * i)) (Just (100 + thickness * (i + 1))) (material i) 15
             in worldOf $
                  Scene
                    "layers"
                    ( SourceSpec
                        ["stone", "slab"]
                        (CornerLayerSpec Nothing (Just 100) "stone" 15 : map band [0 .. n - 1] <> [CornerLayerSpec (Just 132) Nothing "stone" 15])
                        (caveRow 2 2 1 7)
                    )
                    (Window (0, 12) (0, 8) (0, 5))
                    Nothing
          alternating i = if even i then "slab" else "stone"
          -- the runs over levels 100 to 131, each cut at level 128
          records =
            cutRuns (mustColumn 9 6) 100 132 (\hi → RecMaskRun hi (mask 7))
              <> cutRuns (mustColumn 10 6) 100 132 RecRun
              <> cutRuns (mustColumn 11 6) 100 132 RecRun
          runsHeld = either (error . show) id (retainedFromRecords (forgedHeader False records) {hReplaced = True} records)
          steps w ret = snd (resumed w ret [((4, 2, 2), rock)] small)
          added w = steps w runsHeld - steps w fresh
      added (layered 8 alternating) `shouldSatisfy` (> 0)
      added (layered 32 alternating) `shouldSatisfy` (< 2 * added (layered 8 alternating))

    it "does no more inside a step the more equal layers a mask run crosses" $ do
      -- a mask run of 2048 levels over n layers of one stone
      let tall n =
            let thickness = 2048 `div` n
                band i = CornerLayerSpec (Just (100 + thickness * i)) (Just (100 + thickness * (i + 1))) "stone" 15
             in worldOf $
                  Scene
                    "equal layers"
                    ( SourceSpec
                        ["stone", "slab"]
                        (CornerLayerSpec Nothing (Just 100) "stone" 15 : map band [0 .. n - 1] <> [CornerLayerSpec (Just 2148) Nothing "stone" 15])
                        (caveRow 2 2 1 7)
                    )
                    (Window (0, 12) (0, 8) (0, 5))
                    Nothing
          records = cutRuns (mustColumn 9 6) 100 2148 (\hi → RecMaskRun hi (mask 7))
          held = either (error . show) id (retainedFromRecords (forgedHeader False records) {hReplaced = True} records)
          allocated w ret x = do
            first' ← getAllocationCounter
            _ ← evaluate (snd (resumed w ret [((x, 2, 2), rock)] small))
            last' ← getAllocationCounter
            pure (fromIntegral (first' - last') ∷ Integer)
          added n = do
            let w = tall n
            -- a first cut elsewhere builds what the environment builds once
            _ ← allocated w held 5
            _ ← allocated w fresh 5
            (-) <$> allocated w held 4 <*> allocated w fresh 4
      few ← added 8
      many ← added 2048
      few `shouldSatisfy` (> 0)
      many `shouldSatisfy` (< 2 * few)

  describe "a run rewrite of runs that name a replaced class" $ do
    -- a name by hand for the tunnel's class, which the cut therefore replaces
    let named = RebuiltNode (Revision 1) (tileOf (1, 2, 2)) True
        tunnelNamed size = [(KeyLink named, RecRoot (Root size True)), (KeyArea (tileOf (1, 2, 2)), RecArea (8, 3, 3) named)]
        held records = either (error . show) id (retainedFromRecords (forgedHeader True records) records)
        cut = [((4, 2, 2), rock)]
        -- the cut's tunnel under rows of rock, with the given layers from level 100 up
        layered ∷ [String] → World
        layered materials =
          let top = 100 + fromIntegral (length materials)
              bands = [CornerLayerSpec (Just z) (Just (z + 1)) material 15 | (z, material) ← zip [100 ..] materials]
           in worldOf $
                Scene
                  "layers beside the cut"
                  (SourceSpec ["stone", "slab"] (CornerLayerSpec Nothing (Just 100) "stone" 15 : bands <> [CornerLayerSpec (Just top) Nothing "stone" 15]) (caveRow 2 2 1 7))
                  (Window (0, 12) (0, 8) (0, 5))
                  Nothing

    it "does not cut an exact run at the source layers it crosses" $
      forM_ [8, 28] $ \n → do
        -- n exact runs in columns of their own, each crossing the same n alternating layers (up to the region the runs lie in)
        let w = layered [if even i then "slab" else "stone" | i ← [1 .. n]]
            top = 100 + fromIntegral n
            columns = [mustColumn 1 (10 + 2 * toInteger i) | i ← [1 .. n]]
            ret = held (tunnelNamed 1 <> [(KeyRun column 100, RecRunWith top (RunValue (BodyExact rock) (Just named))) | column ← columns])
            -- reads that grow with the runs, and not with the layers each of them crosses
            allow = (full w) {allowReads = 80 + 16 * n}
        rewritten ← stepped w ret allow (beforeRuns w ret cut)
        rewriting rewritten `shouldBe` False
        let published = applied (finished (retainedHeader ret) (drained w ret rewritten)) ret
        replayed published `shouldBe` published
        forM_ columns $ \column →
          lookup (KeyRun column 100) (retainedRecords published) `shouldBe` Just (RecRunWith top (RunValue (BodyExact rock) Nothing))

    it "reads no source past a name record for a mask run" $
      forM_ [8, 32] $ \n → do
        -- a full mask over many equal layers, with a name record four levels up it; enough layers
        -- that reading past the record does not fit the allocation allowed
        let layers = 128 * n
            w = layered (replicate layers "stone")
            -- the run ends where its region does, so it crosses a few layers of the many the source has
            top = 128
            column = mustColumn 1 1
            ret =
              held $
                tunnelNamed 2
                  <> [ (KeyRun column 100, RecRunWith top (RunValue (BodyMask (mask 15)) (Just named)))
                     , (KeyLink (CellNode column 104), RecChild named)
                     ]
            checkpoint = beforeRuns w ret cut
        -- one unit first, unbounded, builds what is built once
        _ ← evaluate (stretched w ret checkpoint)
        within (128 * 1024) (evaluate (stretched w ret checkpoint)) >>= (`shouldBe` Just (Just (column, 104)))
        let published = applied (finished (retainedHeader ret) (drained w ret checkpoint)) ret
        replayed published `shouldBe` published

  describe "identities that no void holds" $ do
    it "are refused for a source component a closure divided and for a class later fills consume" $ do
      let w = tunnel
          source = classOf w fresh (3, 2, 2)
          split = seal w [((4, 2, 2), rock)] fresh
          left = classOf w split (3, 2, 2)
          gone = foldl (\ret x → drain w (put w [((x, 2, 2), rock)] ret)) split [1, 2, 3]
          asked ret = observedValue . queryNodeClass (worldEnv w) (retainedProvider ret)
      case (source, left) of
        (Just original, Just rebuilt) → do
          asked fresh original `shouldBe` Right original
          asked split original `shouldBe` Left (Inconsistent (RetiredNode original))
          asked split rebuilt `shouldBe` Right rebuilt
          asked gone rebuilt `shouldBe` Left (Inconsistent (RetiredNode rebuilt))
        other → expectationFailure (show other)

  describe "names a distant closure leaves" $ do
    it "answer for a level of a narrowed run that holds no boundary of its own" $ do
      let w = sealedWorld "column" (Window (0, 9) (0, 8) (0, 5)) (caveRow 2 2 1 7)
          narrowed' = drain w (foldl (\ret z → narrow w (3, 5, z) 7 ret) fresh [10 .. 25])
          cut = put w [((4, 2, 2), rock)] narrowed'
          asked ret = observedValue . queryNodeClass (worldEnv w) (retainedProvider ret)
      forM_ [10, 17, 25] $ \z → case classOf w cut (3, 5, z) of
        Just name → asked cut name `shouldBe` Right name
        Nothing → expectationFailure "no class"

    it "refuse a cursor that is not a position of the component, and a key that names none" $ do
      let w = shaftWorld
          other = tunnel
          cut = seal w [((3, 2, 1), rock)] fresh
          provider = retainedProvider cut
          unknownKey = componentAt other (3, 2, 2)
          smallest =
            must . mkDiscoveryLimits $
              DiscoverySpec 1 (toInteger worstNarrowReads) (toInteger worstNarrowWrites) (toInteger minimumDeltaBytes) (toInteger minimumScratchBytes) 16 (8 * 1024 * 1024) (toInteger minimumBoundaryFaces)
          env = mkEnv smallest (worldSource w) (worldConn w)
          key = componentAt w (3, 2, 1)
      observedValue (queryKnownBoundary env provider unknownKey boundaryStart) `shouldBe` Left (Inconsistent (UnknownComponent unknownKey))
      observedValue (queryComponentParts env provider unknownKey) `shouldBe` Left (Inconsistent (UnknownComponent unknownKey))
      case observedValue (queryKnownBoundary env provider key boundaryStart) of
        Right (Just page) | Just cursor ← pageNext page → do
          -- a position of a rebuilt history is none in one with no closure
          observedValue (queryKnownBoundary env (retainedProvider fresh) key cursor) `shouldBe` Left (Inconsistent BadCursor)
        result → expectationFailure (show (const () <$> result))

    it "refuse the cursor of another row of the same family" $ do
      let family =
            worldOf $
              Scene
                "ramp family"
                (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing (Just 0) "stone" 15, CornerLayerSpec (Just 0) (Just 300) "slab" 12] [])
                (Window (-1, 5) (-1, 5) (95, 105))
                Nothing
          few =
            must . mkDiscoveryLimits $
              DiscoverySpec 1 (toInteger worstNarrowReads) (toInteger worstNarrowWrites) (toInteger minimumDeltaBytes) (toInteger minimumScratchBytes) 16 (8 * 1024 * 1024) (toInteger minimumBoundaryFaces)
          env = mkEnv few (worldSource family) (worldConn family)
          row = componentAt family (1, 1, 100)
          other = componentAt family (1, 1, 200)
          ret = put family [((1, 1, 200), rock)] fresh
      row `shouldNotBe` other
      case observedValue (queryKnownBoundary env (retainedProvider ret) row boundaryStart) of
        Right (Just page) | Just cursor ← pageNext page →
          observedValue (queryKnownBoundary env (retainedProvider ret) other cursor) `shouldBe` Left (Inconsistent BadCursor)
        result → expectationFailure (show (const () <$> result))

    it "refuse a search cursor of a longer component that another source gives the same key" $ do
      let tunnelTo n = sealedWorld ("tunnel to " <> show n) (Window (0, 45) (0, 5) (0, 5)) (caveRow 2 2 1 n)
          long = tunnelTo 40
          short = tunnelTo 3
          few w =
            mkEnv
              (must (mkDiscoveryLimits (DiscoverySpec 1 (toInteger worstNarrowReads) (toInteger worstNarrowWrites) (toInteger minimumDeltaBytes) (toInteger minimumScratchBytes) 16 (8 * 1024 * 1024) (toInteger minimumBoundaryFaces))))
              (worldSource w)
              (worldConn w)
          key = componentAt long (1, 2, 2)
          page w ret cursor = observedValue (queryKnownBoundary (few w) (retainedProvider ret) key cursor)
          longRet = put long [((9, 2, 2), rock)] fresh
          shortRet = put short [((3, 2, 2), rock)] fresh
          cursors cursor = case page long longRet cursor of
            Right (Just found) | Just further ← pageNext found → further : cursors further
            Right _ → []
            Left why → error (show why)
          answers = map (page short shortRet) (cursors boundaryStart)
      componentAt short (1, 2, 2) `shouldBe` key
      length [() | Left (Inconsistent BadCursor) ← answers] `shouldSatisfy` (> 0)
      -- never an empty last page in the place of a refusal
      [() | Right (Just found) ← answers, null (pageFaces found), isNothing (pageNext found), pageVisited found == 0] `shouldBe` []

    it "refuse another component's cursor, whether it names a face or a search" $ do
      let w = sealedWorld "row and pocket" (Window (0, 20) (0, 8) (0, 5)) (caveRow 2 2 1 17 <> [PatchSpec 3 6 2 3 SpecAir])
          few =
            must . mkDiscoveryLimits $
              DiscoverySpec 1 (toInteger worstNarrowReads) (toInteger worstNarrowWrites) (toInteger minimumDeltaBytes) (toInteger minimumScratchBytes) 16 (8 * 1024 * 1024) (toInteger minimumBoundaryFaces)
          env = mkEnv few (worldSource w) (worldConn w)
          ret = put w [((9, 2, 2), rock)] fresh
          row = componentAt w (3, 2, 2)
          pocket = componentAt w (3, 6, 2)
          cursors cursor = case observedValue (queryKnownBoundary env (retainedProvider ret) row cursor) of
            Right (Just page) | Just further ← pageNext page → further : cursors further
            Right _ → []
            Left why → error (show why)
          taken = cursors boundaryStart
      taken `shouldSatisfy` (not . null)
      forM_ taken $ \cursor →
        observedValue (queryKnownBoundary env (retainedProvider ret) pocket cursor) `shouldBe` Left (Inconsistent BadCursor)

    it "refuse a cursor whose box an edit has since merged away" $ do
      let level = topEnd - 500
          shaft = sealedWorld "tall shaft" (Window (0, 5) (0, 5) (topEnd - 5, topEnd)) [PatchSpec 2 2 (topEnd - 1000) topEnd SpecAir]
          few =
            must . mkDiscoveryLimits $
              DiscoverySpec 1 (toInteger worstNarrowReads) (toInteger worstNarrowWrites) (toInteger minimumDeltaBytes) (toInteger minimumScratchBytes) 16 (8 * 1024 * 1024) (toInteger minimumBoundaryFaces)
          w = shaft {worldEnv = mkEnv few (worldSource shaft) (worldConn shaft)}
          key = componentAt w (2, 2, level)
          edited = put w [((2, 2, level), CornerSolid stone (mask 1))] fresh
          restored = put w [((2, 2, level), Air)] edited
          pages ret cursor = case observedValue (queryKnownBoundary (worldEnv w) (retainedProvider ret) key cursor) of
            Right (Just page) → (cursor, pageFaces page) : maybe [] (pages ret) (pageNext page)
            other → error (show (const () <$> other))
          now = concatMap snd (pages restored boundaryStart)
          again = [observedValue (queryKnownBoundary (worldEnv w) (retainedProvider restored) key cursor) | (cursor, _) ← pages edited boundaryStart]
      length again `shouldSatisfy` (> 1)
      length [() | Left (Inconsistent BadCursor) ← again] `shouldSatisfy` (> 0)
      forM_ again $ \case
        Right (Just page) → pageFaces page `shouldSatisfy` all (`elem` now)
        Right Nothing → expectationFailure "the shaft is not known"
        Left (Inconsistent BadCursor) → pure ()
        Left other → expectationFailure (show other)

    it "walk a component's members no further than the answer needs" $ do
      let measure n = do
            let w =
                  worldOf . groundScene "rows" 4 (0, 8) (0, 8) 5 $
                    [PatchSpec x 6 1 (if even x then 3 else 2) SpecAir | x ← [1 .. n]] <> caveRow 2 1 1 5
                cut = seal w [((3, 2, 1), rock)] fresh
                provider = retainedProvider cut
                key = componentAt w (3, 6, 1)
                ask k = evaluate (either (const False) not (observedValue (queryComponentKnown (worldEnv w) provider k)))
            _ ← ask key
            first' ← getAllocationCounter
            answered ← ask key
            last' ← getAllocationCounter
            answered `shouldBe` True
            pure (fromIntegral (first' - last') ∷ Integer)
      few ← measure 100
      many ← measure 400
      many `shouldSatisfy` (< 2 * few + 65536)

    it "check areas that share an interval on one axis without comparing every pair" $ do
      let node = RebuiltNode (Revision 1) (tileOf (0, 0, 0)) False
          header records = (retainedHeader fresh) {hReplaced = True, hRebuilt = True, hAuthority = (hAuthority (retainedHeader fresh)) {authContent = Revision 5}, hBytes = sum [entryBytes k r | (k, r) ← records]}
          rows n = (KeyLink node, RecRoot (Root 1 False)) : [(KeyArea (tileOf (0, j, 0)), RecArea (4, fromInteger j + 1, 4) node) | j ← [0 .. n - 1]]
          measure n = do
            let records = rows n
                checked = either (const False) (const True) . retainedFromRecords (header records)
            _ ← evaluate (length (show records))
            first' ← getAllocationCounter
            accepted ← evaluate (checked records)
            last' ← getAllocationCounter
            accepted `shouldBe` True
            pure (fromIntegral (first' - last') ∷ Integer)
      few ← measure 2000
      many ← measure 8000
      many `shouldSatisfy` (< 8 * few)
      -- one area at the origin and a line of them along each of two axes, all sharing an end
      let cross n =
            (KeyLink node, RecRoot (Root 1 False))
              : (KeyArea (tileOf (0, 0, 0)), RecArea (4, 1, 1) node)
              : [(KeyArea (tileOf (0, j, 0)), RecArea (4, fromInteger j + 1, 1) node) | j ← [1 .. n]]
              <> [(KeyArea (tileOf (0, 0, k)), RecArea (4, 1, fromInteger k + 1) node) | k ← [1 .. n]]
          crossed n = do
            let records = cross n
                checked = either (const False) (const True) . retainedFromRecords (header records)
            _ ← evaluate (length (show records))
            first' ← getAllocationCounter
            accepted ← evaluate (checked records)
            last' ← getAllocationCounter
            accepted `shouldBe` True
            pure (fromIntegral (first' - last') ∷ Integer)
      fewer ← crossed 1000
      more ← crossed 4000
      more `shouldSatisfy` (< 8 * fewer)
      -- long strips on rows of their own, and unit boxes along one more row
      let strips n =
            (KeyLink node, RecRoot (Root 1 False))
              : [(KeyArea (tileOf (0, j, 0)), RecArea (fromInteger n, fromInteger j + 1, 1) node) | j ← [0 .. n - 1]]
              <> [(KeyArea (tileOf (i, n, 0)), RecArea (fromInteger i + 1, fromInteger n + 1, 1) node) | i ← [0 .. n - 1]]
          stripped n = do
            let records = strips n
                checked = either (const False) (const True) . retainedFromRecords (header records)
            _ ← evaluate (length (show records))
            first' ← getAllocationCounter
            accepted ← evaluate (checked records)
            last' ← getAllocationCounter
            accepted `shouldBe` True
            pure (fromIntegral (first' - last') ∷ Integer)
      narrower ← stripped 500
      wider ← stripped 2000
      wider `shouldSatisfy` (< 10 * narrower)
      let overlapped = (KeyArea (tileOf (1, 700, 1)), RecArea (3, 701, 3) node) : rows 2000
      retainedFromRecords (header overlapped) overlapped `shouldSatisfy` \case
        Left (MalformedRecord (KeyArea _)) → True
        _ → False

  describe "forest chains and knowledge on replay" $ do
    it "bound a closure history's classes by their records, and leave one with no closure as it was" $ do
      let column = mustColumn 3 3
          node i = RunNode column (1000 + i)
          -- two hops below a root, one more member beside them, under a root of a given size
          two size = [(KeyLink (node 0), RecChild (node 1)), (KeyLink (node 1), RecChild (node 2)), (KeyLink (node 2), RecRoot (Root size True)), (KeyLink (node 3), RecChild (node 2))]
          alone size = [(KeyLink (node 9), RecRoot (Root size True))]
          held rebuilt records = retainedFromRecords (forgedHeader rebuilt records) records
          accepted = either (const False) (const True)
      held True (two 4) `shouldSatisfy` accepted
      -- fewer members than two hops need
      held True (two 3) `shouldSatisfy` \case
        Left (ChainTooLong _) → True
        _ → False
      -- more members than the class has records
      forM_ [two 5, alone (2 ^ (63 ∷ Int) - 1)] $ \records →
        held True records `shouldSatisfy` \case
          Left (OversizedClass _) → True
          _ → False
      held False (alone (2 ^ (63 ∷ Int) - 1)) `shouldSatisfy` accepted
      held False (forgedChain column 64 70) `shouldSatisfy` accepted

    it "find a name's voids wherever a run writes it, and at any level of that run" $ do
      let w = tunnel
          elsewhere = RunNode (mustColumn 15 15) 1000
          crossed = [(KeyLink elsewhere, RecRoot (Root 1 False)), (KeyRun (mustColumn 3 3) 1, RecRunWith 2 (RunValue BodyAir (Just elsewhere)))]
          -- a mask that is ineffective over the air of its lowest level
          named = RebuiltNode (Revision 1) (tileOf (3, 2, 3)) False
          upper = [(KeyLink named, RecRoot (Root 1 False)), (KeyRun (mustColumn 3 2) 2, RecRunWith 4 (RunValue (BodyMask (mask 7)) (Just named)))]
          forged records = either (error . show) id (retainedFromRecords (forgedHeader True records) records)
      observedValue (queryNodeClass (worldEnv w) (retainedProvider (forged crossed)) elsewhere) `shouldBe` Right elsewhere
      classOf w (forged upper) (3, 2, 3) `shouldBe` Just named
      observedValue (queryNodeClass (worldEnv w) (retainedProvider (forged upper)) named) `shouldBe` Right named
      -- filling that level and cutting the tunnel keeps no name over the ineffective level
      let cut = put w [((4, 2, 2), rock), ((3, 2, 3), rock)] (forged upper)
      replayed cut `shouldBe` cut
      -- the same name over one level more, which the cut does not reach: not one space
      let taller = [(KeyLink named, RecRoot (Root 1 False)), (KeyRun (mustColumn 3 2) 2, RecRunWith 5 (RunValue (BodyMask (mask 7)) (Just named)))]
      case closed w (forged taller) [((4, 2, 2), rock), ((3, 2, 3), rock)] of
        Left (Corrupt (RetiredNode _)) → pure ()
        other → expectationFailure (show other)

    it "drop a replaced name where a mask is ineffective, and close as if the run started above it" $ do
      let w = worldOf (Scene "pocket under a mask" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] (caveRow 2 2 1 7 <> [PatchSpec 3 5 2 3 SpecAir])) (Window (0, 9) (0, 7) (0, 5)) Nothing)
          named = RebuiltNode (Revision 1) (tileOf (3, 5, 3)) True
          forged low =
            let records = [(KeyLink named, RecRoot (Root 1 True)), (KeyRun (mustColumn 3 5) low, RecRunWith 4 (RunValue (BodyMask (mask 7)) (Just named)))]
             in either (error . show) id (retainedFromRecords (forgedHeader True records) records)
          cells = [((4, 2, 2), rock), ((3, 5, 3), rock)]
          overAir = put w cells (forged 2)
          above = put w cells (forged 3)
      replayed overAir `shouldBe` overAir
      map (classOf w overAir) [(3, 5, 2), (3, 2, 2), (5, 2, 2)] `shouldBe` map (classOf w above) [(3, 5, 2), (3, 2, 2), (5, 2, 2)]
      map (known w overAir) [(3, 5, 2), (3, 2, 2)] `shouldBe` map (known w above) [(3, 5, 2), (3, 2, 2)]
      forM_ (innerOf w) $ \c → observe w overAir c `shouldBe` observe w above c

    it "refuse a replaced class that still names a void the rebuild does not reach, in any form" $ do
      let w = worldOf (Scene "apart" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] (caveRow 2 2 1 7 <> [PatchSpec 3 5 2 3 SpecAir])) (Window (0, 9) (0, 7) (0, 5)) Nothing)
          named = RebuiltNode (Revision 1) (tileOf (1, 2, 2)) True
          ownName = RunNode (mustColumn 3 2) 3
          forged records = either (error . show) id (retainedFromRecords (forgedHeader True records) records)
          refused records cells = case closed w (forged records) cells of
            Left (Corrupt (RetiredNode _)) → pure ()
            other → expectationFailure (show other)
          cut = [((4, 2, 2), rock)]
      -- an area over the tunnel and one over a cell apart from it, under one name
      refused
        [ (KeyLink named, RecRoot (Root 1 True))
        , (KeyArea (tileOf (1, 2, 2)), RecArea (8, 3, 3) named)
        , (KeyArea (tileOf (3, 5, 2)), RecArea (4, 6, 3) named)
        ]
        cut
      -- an air run beside the tunnel whose own name another run apart from it writes
      refused
        [ (KeyLink ownName, RecRoot (Root 1 True))
        , (KeyRun (mustColumn 3 2) 3, RecRun 4)
        , (KeyRun (mustColumn 3 5) 2, RecRunWith 3 (RunValue BodyAir (Just ownName)))
        ]
        cut
      -- the source component of the cell apart, joined to the tunnel's by hand
      let tunnelSource = SrcNode (componentAt w (3, 2, 2))
          apart = SrcNode (componentAt w (3, 5, 2))
          joined = [(KeyLink apart, RecChild tunnelSource), (KeyLink tunnelSource, RecRoot (Root 2 True))]
      case closed w (either (error . show) id (retainedFromRecords (forgedHeader False joined) joined)) cut of
        Left (Corrupt (RetiredNode _)) → pure ()
        other → expectationFailure (show other)
      -- a cell's name written in the tunnel, held by a level deep inside a mask run apart
      let distant = CellNode (mustColumn 3 5) 17
          inside =
            [ (KeyRun (mustColumn 3 2) 2, RecRunWith 3 (RunValue BodySource (Just distant)))
            , (KeyRun (mustColumn 3 5) 10, RecMaskRun 31 (mask 7))
            ]
      case closed w (either (error . show) id (retainedFromRecords (forgedHeader False inside) inside)) cut of
        Left (Corrupt (RetiredNode _)) → pure ()
        other → expectationFailure (show other)
      -- the same component, a root with no record, named by a run in the tunnel
      let written = [(KeyRun (mustColumn 3 2) 2, RecRunWith 3 (RunValue BodySource (Just apart)))]
      case closed w (either (error . show) id (retainedFromRecords (forgedHeader False written) written)) cut of
        Left (Corrupt (RetiredNode _)) → pure ()
        other → expectationFailure (show other)

    it "leave removal within the smallest allowance after a closure, between two airs on chains" $ do
      let w = tunnel
          others = [mustColumn 15 15, mustColumn 16 16, mustColumn 17 17]
          -- six hops each, the most that sixty-four members allow
          chain c = forgedChain c 6 64 <> [(KeyLink (RunNode c (2000 + i)), RecChild (RunNode c 1006)) | i ← [1 .. 57]]
          column = mustColumn 3 3
          records =
            [ (KeyRun column 1, RecRunWith 2 (RunValue BodyAir (Just (RunNode (mustColumn 15 15) 1000))))
            , (KeyRun column 2, RecRunWith 3 (RunValue (BodyMask (mask 7)) (Just (RunNode (mustColumn 16 16) 1000))))
            , (KeyRun column 3, RecRunWith 4 (RunValue BodyAir (Just (RunNode (mustColumn 17 17) 1000))))
            ]
              <> concatMap chain others
          ret = either (error . show) id (retainedFromRecords (forgedHeader True records) records)
          smallest = (full w) {allowReads = worstNarrowReads, allowWrites = worstNarrowWrites, allowDeltaBytes = minimumDeltaBytes, allowScratchBytes = minimumScratchBytes}
      case stageRemoval (worldEnv w) (retainedHeader ret) (retainedProvider ret) smallest (tileOf (3, 3, 2)) of
        Right (Staged c) → replayed (applied c ret) `shouldBe` applied c ret
        other → expectationFailure (show other)

    it "drop a long chain a closure dissolves, and refuse one that would survive it" $ do
      let w = tunnel
          dug = drain w (dig w (3, 3, 2) (dig w (6, 3, 2) fresh))
          cells = [((4, 2, 2), rock)]
          beside' records =
            let all' = Map.toList (Map.union (Map.fromList records) (Map.fromList (retainedRecords dug)))
             in either (error . show) id (retainedFromRecords (retainedHeader dug) {hBytes = sum [entryBytes k r | (k, r) ← all']} all')
      case classOf w dug (3, 2, 2) of
        Just root → do
          -- the cell asked about is already one link below its root
          let long = chained (maxLinkChain - 1) root dug
              cut = put w cells long
          classOf w long (3, 3, 2) `shouldNotBe` Nothing
          replayed cut `shouldBe` cut
          forM_ (innerOf w) $ \c → observedValue (queryCell (worldEnv w) (retainedProvider cut) (tileOf c)) `shouldSatisfy` isRight
        Nothing → expectationFailure "the tunnel has no class"
      let other = mustColumn 90 90
      case closed w (beside' (forgedChain other 64 70)) cells of
        Left (Corrupt (ChainTooLong _)) → pure ()
        outcome → expectationFailure (show outcome)
      case closed w (beside' [(KeyLink (RunNode other 1), RecRoot (Root 70 True))]) cells of
        Left (Corrupt (OversizedClass _)) → pure ()
        outcome → expectationFailure (show outcome)

    it "refuses a class a closure made known that now ends at an unknown root" $ do
      let w = shaftWorld
          cut = seal w [((3, 2, 1), rock)] fresh
          forge (key, record) = case (key, record) of
            (KeyLink (RebuiltNode _ _ True), RecRoot (Root size True)) → (key, RecRoot (Root size False))
            _ → (key, record)
          records = map forge (retainedRecords cut)
      records `shouldNotBe` retainedRecords cut
      case retainedFromRecords (retainedHeader cut) records of
        Left (MalformedRecord _) → pure ()
        other → expectationFailure (show other)

  describe "a rebuilt boundary page" $ do
    it "lists the layer of tiles that touches each face, under a column of closed ramps" $ do
      -- a buried cell under five levels of closed ramps, reached from a shaft dug beside it
      let w = worldOf (groundScene "tall" 8 (0, 9) (0, 5) 9 (PatchSpec 6 2 1 2 SpecAir : PatchSpec 6 2 2 7 (SpecCorner "stone" 12) : caveRow 2 1 1 3))
          steps = Replace [((2, 2, 1), rock)] : [Dig (5, 2, z) | z ← [7, 6, 5, 4, 3, 2, 1]]
          (ret, truth) = run w steps
          key = componentAt w (6, 2, 1)
      shouldAgree w truth ret
      boundaryCellsOf w ret key `shouldBe` expectedBoundary w truth key
      boundaryCellsOf w ret key `shouldNotBe` Set.empty

    it "advances under a face limit far above what its scratch holds at once, past a long chain" $ do
      let broad =
            must . mkDiscoveryLimits $
              DiscoverySpec
                { specBatchUpdates = 1
                , specInspectedRecords = toInteger worstNarrowReads
                , specDeltaRecords = toInteger worstNarrowWrites
                , specDeltaBytes = toInteger minimumDeltaBytes
                , specScratchBytes = toInteger (max minimumScratchBytes (boundaryQueryScratch 1024))
                , specPendingObligations = 16
                , specRetainedBytes = 8 * 1024 * 1024
                , specBoundaryFaces = 1024
                }
          w = shaftWorld
          env = mkEnv broad (worldSource w) (worldConn w)
          cut = seal w [((2, 2, 2), rock)] fresh
          key = componentAt w (2, 2, 1)
      case classOf w cut (3, 2, 1) of
        Just root → case observedValue (queryKnownBoundary env (retainedProvider (chained 6 root cut)) key boundaryStart) of
          Right (Just page) → pageFaces page `shouldSatisfy` (not . null)
          other → expectationFailure (show (const () <$> other))
        Nothing → expectationFailure "the tunnel has no class"

    it "counts every lookup it asked for, the ones of a face it could not finish included" $ do
      let tight =
            must . mkDiscoveryLimits $
              DiscoverySpec
                { specBatchUpdates = 1
                , specInspectedRecords = toInteger worstNarrowReads
                , specDeltaRecords = toInteger worstNarrowWrites
                , specDeltaBytes = toInteger minimumDeltaBytes
                , specScratchBytes = toInteger minimumScratchBytes
                , specPendingObligations = 16
                , specRetainedBytes = 8 * 1024 * 1024
                , specBoundaryFaces = 128
                }
          w = shaftWorld
          env = mkEnv tight (worldSource w) (worldConn w)
          cut = seal w [((2, 2, 2), rock)] fresh
          key = componentAt w (2, 2, 1)
      asked ← newIORef 0
      let observed = queryKnownBoundary env (countingProvider asked (retainedProvider cut)) key boundaryStart
      case observedValue observed of
        Right (Just page) → pageNext page `shouldNotBe` Nothing
        other → expectationFailure (show (const () <$> other))
      readIORef asked >>= (`shouldBe` observedReads observed)

    it "costs alike at the end of a component of a hundred boxes and of four hundred" $ do
      let measure n = do
            -- a buried row whose cells alternate in height, so each is a box of its own, dug into from
            -- above, and a plug in a tunnel of its own
            let w =
                  worldOf . groundScene "rows" 4 (0, 8) (0, 8) 5 $
                    [PatchSpec x 6 1 (if even x then 3 else 2) SpecAir | x ← [1 .. n]] <> caveRow 2 1 1 5
                cut = seal w [((3, 2, 1), rock)] (drain w (dig w (1, 6, 3) (dig w (1, 6, 2) fresh)))
                provider = retainedProvider cut
                key = componentAt w (3, 6, 1)
                few' =
                  must . mkDiscoveryLimits $
                    DiscoverySpec
                      { specBatchUpdates = 1
                      , specInspectedRecords = 4096
                      , specDeltaRecords = toInteger worstNarrowWrites
                      , specDeltaBytes = toInteger minimumDeltaBytes
                      , specScratchBytes = 4 * 1024 * 1024
                      , specPendingObligations = 16
                      , specRetainedBytes = 8 * 1024 * 1024
                      , specBoundaryFaces = toInteger minimumBoundaryFaces
                      }
                env = mkEnv few' (worldSource w) (worldConn w)
                cursors from = case observedValue (queryKnownBoundary env provider key from) of
                  Right (Just reached) → from : maybe [] cursors (pageNext reached)
                  _ → [from]
                page from = case observedValue (queryKnownBoundary env provider key from) of
                  Right (Just reached) → evaluate (length (pageFaces reached))
                  other → error (show (const () <$> other))
            let starts = cursors boundaryStart
            length starts `shouldSatisfy` (> 20)
            -- the late cursor is found before anything is measured
            final ← evaluate (last starts)
            _ ← page final
            first' ← getAllocationCounter
            _ ← page final
            last' ← getAllocationCounter
            pure (fromIntegral (first' - last') ∷ Integer)
      few ← measure 100
      many ← measure 400
      many `shouldSatisfy` (< 3 * few + 65536)

  describe "area lookups" $ do
    it "answer as a scan does and do not grow with the number of areas" $ do
      let node = RebuiltNode (Revision 1) (tileOf (0, 0, 0)) False
          header = (retainedHeader fresh) {hRebuilt = True}
          -- columns of two-wide areas, every third tile of x left out
          provider n = recordProvider header (Map.fromList [(KeyArea (tileOf (3 * i, j, 0)), RecArea (fromInteger (3 * i + 2), fromInteger (j + 1), 4) node) | i ← [0 .. n - 1], j ← [0 .. 3]])
          holds p c = case fetchArea p (tileOf c) of
            Found _ → True
            _ → False
          probes = [(x, y, z) | x ← [0 .. 40], y ← [0 .. 4], z ← [0, 3, 4]]
      forM_ probes $ \c@(x, y, z) → holds (provider 14) c `shouldBe` (x `mod` 3 < 2 && y < 4 && z < 4)
      let measure n = do
            let p = provider n
                probe = forM_ [1 .. 2000 ∷ Integer] $ \k → evaluate (holds p (3 * (k `mod` n), k `mod` 4, 1))
            -- the index is built as it is first walked
            probe
            first' ← getAllocationCounter
            probe
            last' ← getAllocationCounter
            pure (fromIntegral (first' - last') ∷ Integer)
      few ← measure 100
      many ← measure 20000
      many `shouldSatisfy` (< 4 * few)

  describe "a region with no supported tile" $ do
    it "has no plan, whichever axis puts it outside" $ do
      let far = 2 ^ (59 ∷ Int)
      forM_ [RegionCoord far 0 0, RegionCoord 0 far 0, RegionCoord 0 0 far, RegionCoord 0 0 (negate far - 1)] $ \region' →
        isNothing (planRegionKnowledgeCells region') `shouldBe` True

  describe "regions across an edge" $ do
    it "assemble the cell answers of every region a closure reaches" $ do
      let w = worldOf (groundScene "edge" 4 (11, 21) (0, 5) 5 (PatchSpec 13 2 1 4 SpecAir : caveRow 2 1 14 18))
          cut = seal w [((16, 2, 1), rock)] fresh
          provider = retainedProvider cut
          ask tile = must (observedValue (queryCell (worldEnv w) provider tile))
      forM_ [0, 1] $ \rx → do
        let plan = cellPlan (RegionCoord rx 0 0)
        case assembleRegionKnowledge plan (map ask (planTiles plan)) of
          Nothing → expectationFailure "the plan's answers did not assemble"
          Just compressed →
            [c | x ← [16 * toInteger rx .. 16 * toInteger rx + 15], y ← [0 .. 15], z ← [0 .. 31], let c = (x, y, z), regionKnowledgeAt compressed (tileOf c) /= Just (ask (tileOf c))]
              `shouldBe` []

  describe "replay" $ do
    it "refuses a name no closure could have given" $ do
      let w = tunnel
          cut = seal w [((4, 2, 2), rock)] fresh
          zeroed = \case
            RebuiltNode _ tile held → RebuiltNode (Revision 0) tile held
            other → other
          forge (key, record) = case (key, record) of
            (KeyArea _, RecArea hi node) → (key, RecArea hi (zeroed node))
            _ → (key, record)
      case retainedFromRecords (retainedHeader cut) (map forge (retainedRecords cut)) of
        Left (MalformedRecord _) → pure ()
        other → expectationFailure (show other)
      -- a name with no record is a replaced one
      case retainedFromRecords (retainedHeader cut) [(k, r) | (k, r) ← retainedRecords cut, not (isLink k)] of
        Left _ → pure ()
        Right _ → expectationFailure "areas naming no record replayed"

    it "refuses an area outside the supported coordinates" $ do
      let w = tunnel
          cut = seal w [((4, 2, 2), rock)] fresh
          records = retainedRecords cut
          header = retainedHeader cut
      case [(key, hi, node) | (key@(KeyArea _), RecArea hi node) ← records] of
        (key, (_, y, z), node) : _ → do
          let forged = RecArea (maxBound, y, z) node
              records' = [if k == key then (k, forged) else (k, r) | (k, r) ← records]
          retainedFromRecords header records' `shouldBe` Left (MalformedRecord key)
        [] → expectationFailure "the closure wrote no area"
      replayed cut `shouldBe` cut

  describe "histories" $ do
    it "agree with the flood over explored rooms joined by two passages" $
      histories
        buriedRooms
        [Dig (2, 5, 3), Dig (2, 5, 2)]
        [ Replace [((4, 2, 1), rock)]
        , Replace [((4, 8, 1), rock)]
        , Replace [((4, 2, 1), Air)]
        , Replace [((4, 8, 1), ramp)]
        , Dig (4, 5, 1)
        ]
        2
        `shouldBe` []
    it "agree with the flood over ramp levels beside a shaft that is open to the sky" $
      histories
        openStack
        [Replace [((4, 2, 1), rock)]]
        [ Replace [((4, 2, 1), rock)]
        , Replace [((4, 2, 1), Air)]
        , Replace [((4, 2, 2), ramp)]
        , Replace [((3, 2, 1), rock)]
        , Replace [((3, 2, 1), ramp)]
        , Dig (5, 2, 1)
        , Narrow (4, 2, 1) 3
        ]
        2
        `shouldBe` []
    it "agree with the flood after every operation of every history over a tunnel" $
      histories
        tunnel
        []
        [ Replace [((4, 2, 2), rock)]
        , Replace [((4, 2, 2), Air)]
        , Replace [((2, 2, 2), rock), ((3, 2, 2), ramp)]
        , Replace [((4, 2, 2), ramp)]
        , Dig (3, 3, 2)
        , Dig (4, 2, 2)
        , Narrow (4, 2, 2) 3
        ]
        3
        `shouldBe` []
    it "agree with the flood over stacked ramps beside a shaft" $
      histories
        stacked
        []
        [ Replace [((4, 2, 3), rock)]
        , Replace [((4, 2, 3), Air)]
        , Replace [((3, 2, 3), rock)]
        , Replace [((3, 2, 3), ramp)]
        , Dig (5, 2, 3)
        , Narrow (4, 2, 3) 3
        ]
        3
        `shouldBe` []
    it "agree with the flood under open sky" $
      histories
        shaftWorld
        [Replace [((2, 2, 2), rock)]]
        [ Replace [((2, 2, 2), rock)]
        , Replace [((2, 2, 2), Air)]
        , Replace [((3, 2, 1), rock)]
        , Replace [((4, 2, 1), ramp)]
        , Dig (3, 2, 1)
        , Dig (4, 3, 1)
        ]
        2
        `shouldBe` []

cellPlan ∷ RegionCoord → KnowledgePlan
cellPlan = fromMaybe (error "the region is outside the world") . planRegionKnowledgeCells

finished ∷ Header → Backing → Candidate
finished header = either (error . ("unfinished: " <>) . show) id . closureCandidate header . backingProvider

-- | The private records after each step of a preparation under an allowance, the last first.
steppedBackings ∷ World → Env → Retained → [(Cell3, Cell)] → Allowance → [Backing]
steppedBackings w env ret cells allow =
  case beginClosure env (retainedHeader ret) (retainedProvider ret) (allowanceOf (envLimits env)) (entriesFor w ret cells) of
    Right (ClosureBegun writes) → go [] (applyWork writes emptyBacking)
    other → error ("not begun: " <> show other)
  where
    go held backing = case stepClosure env (retainedHeader ret) (retainedProvider ret) (backingProvider backing) allow of
      Right (ClosureAdvanced writes) → go (backing : held) (applyWork writes backing)
      Right ClosureFinished → backing : held
      other → error ("step: " <> show other)

-- | The writes of the single step taken from some private records.
stepWrites ∷ Env → Header → Provider → Backing → Allowance → Int
stepWrites env header provider backing allow = case stepClosure env header provider (backingProvider backing) allow of
  Right (ClosureAdvanced writes) → length writes
  other → error ("step: " <> show other)
{-# NOINLINE stepWrites #-}

-- | The private records after one step of a preparation.
stepped ∷ World → Retained → Allowance → Backing → IO Backing
stepped w ret allow backing = case stepClosure (worldEnv w) (retainedHeader ret) (retainedProvider ret) (backingProvider backing) allow of
  Right (ClosureAdvanced writes) → pure (applyWork writes backing)
  other → error ("step: " <> show other)

phaseOf ∷ Backing → Stored.Phase
phaseOf backing = case Map.lookup WorkProgress backing of
  Just (Stored.WorkState progress) → Stored.progressPhase progress
  other → error ("no control record: " <> show other)

rewriting ∷ Backing → Bool
rewriting backing = case phaseOf backing of
  Stored.Runs _ _ → True
  _ → False

-- | The private records after one unit of a preparation.
unitFrom ∷ World → Retained → Backing → Backing
unitFrom w ret backing =
  case fst (stepClosureWithin 1 (worldEnv w) (retainedHeader ret) (retainedProvider ret) (backingProvider backing) (full w)) of
    Right (ClosureAdvanced writes) → applyWork writes backing
    other → error ("unit: " <> show other)

-- | The private records of a preparation just before the first stretch of runs it rewrites.
beforeRuns ∷ World → Retained → [(Cell3, Cell)] → Backing
beforeRuns w ret cells =
  case beginClosure (worldEnv w) (retainedHeader ret) (retainedProvider ret) (full w) (entriesFor w ret cells) of
    Right (ClosureBegun writes) → go (applyWork writes emptyBacking)
    other → error ("not begun: " <> show other)
  where
    go backing = case phaseOf backing of
      Stored.Runs Nothing Nothing → backing
      _ → go (unitFrom w ret backing)

-- | Where the rewrite stands after one unit: the column and the level its stretch ends at, computed.
stretched ∷ World → Retained → Backing → Maybe (Column, Int64)
stretched w ret backing = case phaseOf (unitFrom w ret backing) of
  Stored.Runs (Just at@(_, z)) _ → z `seq` Just at
  _ → Nothing

-- | The private records of a preparation stepped from some records until it is finished.
drained ∷ World → Retained → Backing → Backing
drained w ret backing = case stepClosure (worldEnv w) (retainedHeader ret) (retainedProvider ret) (backingProvider backing) (full w) of
  Right (ClosureAdvanced writes) → drained w ret (applyWork writes backing)
  Right ClosureFinished → backing
  other → error ("drain: " <> show other)

-- | Run an action that may allocate no more than so many bytes: nothing when it needs more.
within ∷ Int64 → IO a → IO (Maybe a)
within bytes action = do
  outcome ← try (setAllocationCounter bytes >> enableAllocationLimit >> action) `finally` disableAllocationLimit
  pure (either (\AllocationLimitExceeded → Nothing) Just outcome)

-- | The header and records with a chain of links of the given length put above the root of a class.
-- A history with a closure also gets the members a chain that deep must have been joined from.
chained ∷ Int → Node → Retained → Retained
chained links root ret = either (error . show) id (retainedFromRecords header records)
  where
    held = Map.fromList (retainedRecords ret)
    top = case Map.lookup (KeyLink root) held of
      Just (RecRoot r) → r
      other → error ("no root: " <> show other)
    above = [CellNode (mustColumn 90 90) (fromIntegral i) | i ← [1 .. links]]
    -- a root's size is the number of its class's records
    joined = fromIntegral (rootSize top) + links
    total = max joined (2 ^ (links + 1))
    padding
      | hRebuilt (retainedHeader ret) = [CellNode (mustColumn 91 91) (fromIntegral i) | i ← [1 .. total - joined]]
      | otherwise = []
    counted
      | hRebuilt (retainedHeader ret) = top {rootSize = fromIntegral total}
      | otherwise = top
    forged =
      Map.fromList $
        zip (map KeyLink (root : init above)) (map RecChild above)
          <> [(KeyLink (last above), RecRoot counted)]
          <> [(KeyLink node, RecChild (last above)) | node ← padding]
    records = Map.toList (Map.union forged held)
    header = (retainedHeader ret) {hBytes = sum [entryBytes k r | (k, r) ← records]}

-- | A chain of some hops below a column's run node, under a root of a given size.
forgedChain ∷ Column → Int64 → Word64 → [(RecordKey, Record)]
forgedChain column hops size =
  [(KeyLink (RunNode column (1000 + i)), if i == hops then RecRoot (Root size True) else RecChild (RunNode column (1001 + i))) | i ← [0 .. hops]]

-- | A header over forged records.
forgedHeader ∷ Bool → [(RecordKey, Record)] → Header
forgedHeader rebuilt records =
  (retainedHeader fresh)
    { hReplaced = True
    , hRebuilt = rebuilt
    , hAuthority = (hAuthority (retainedHeader fresh)) {authContent = Revision 10}
    , hBytes = sum [entryBytes k r | (k, r) ← records]
    }

isRun ∷ RecordKey → Bool
isRun (KeyRun _ _) = True
isRun _ = False

isLink ∷ RecordKey → Bool
isLink (KeyLink _) = True
isLink _ = False

componentAt ∷ World → Cell3 → ComponentKey
componentAt w c = case lookupVoid (worldConn w) (tileOf c) 0 of
  InComponent key → key
  other → error (show other)

parts ∷ World → Retained → ComponentKey → Set Node
parts w ret key = Set.fromList (must (observedValue (queryComponentParts (worldEnv w) (retainedProvider ret) key)))

-- | The cells of a component's surviving void: those of the component whose void shares volume
-- with the source's.
survivors ∷ World → Truth → ComponentKey → [Cell3]
survivors w truth key =
  [ c
  | c ← windowCellsOf w
  , lookupVoid (worldConn w) (tileOf c) 0 == InComponent key
  , voided (cellNowAt w truth c)
  , share (sourceCellAt w c) (cellNowAt w truth c)
  ]

expectedParts ∷ World → Truth → Retained → ComponentKey → Set Node
expectedParts w truth ret key = Set.fromList [node | c ← survivors w truth key, Just node ← [classOf w ret c]]

faces ∷ [FaceKind]
faces = [WallFace West, WallFace East, WallFace North, WallFace South, BottomFace, TopFace]

-- | Every face of a cell the boundary pages list, with whether what lies across is solid.
boundaryCellsOf ∷ World → Retained → ComponentKey → Set (Cell3, Int, Bool)
boundaryCellsOf w ret key = go boundaryStart
  where
    provider = retainedProvider ret
    go from = case must (observedValue (queryKnownBoundary (worldEnv w) provider key from)) of
      Nothing → Set.empty
      Just page → Set.union (Set.fromList (concatMap expand (pageFaces page))) (maybe Set.empty go (pageNext page))
    expand (Connectivity.BoundaryFace range face across)
      -- the tiles across are exactly those one step beyond the listed cells
      | Connectivity.AcrossTiles beyond _ ← across
      , Set.fromList (cellsIn beyond) /= Set.fromList (map (\c → beside c !! faceIndex) (cellsIn range)) =
          error ("across " <> show beyond <> " does not touch " <> show range <> " on " <> show face)
      | otherwise = [(c, faceIndex, isSolid across) | c ← cellsIn range]
      where
        faceIndex = length (takeWhile (/= face) faces)
    cellsIn range =
      [ (x, y, z)
      | x ← [Connectivity.rangeXLo range .. Connectivity.rangeXHi range - 1]
      , y ← [Connectivity.rangeYLo range .. Connectivity.rangeYHi range - 1]
      , z ← [Connectivity.rangeZLo range .. Connectivity.rangeZHi range - 1]
      ]
    isSolid (Connectivity.AcrossTiles _ Connectivity.AcrossSolid) = True
    isSolid _ = False

expectedBoundary ∷ World → Truth → ComponentKey → Set (Cell3, Int, Bool)
expectedBoundary w truth key =
  Set.fromList
    [ (c, index, inWorld n && not (voided (cellNowAt w truth n)))
    | c ← held
    , (index, n) ← zip [0 ..] (beside c)
    -- a face is listed unless the void continues across it into the same space
    , not (inWorld n && any (\space → Set.member c space && Set.member n space) truthSpaces && meet w truth c n)
    ]
  where
    truthSpaces = spaces w truth
    inWorld (_, _, z) = z < topEnd
    held = [c | c ← survivors w truth key, Set.member c (truthKnown truth)]
