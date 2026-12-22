-- | Replacing observed cells in the discovery model, over function ground: the outcome of a request, the
-- retained runs, the identity and knowledge of the voids a replacement keeps or opens, and the replay of a
-- history. Over a function source no request is put to the local detour test, and no example here is about it.
--
-- Every example that reads ground stands on one of five grounds, each stated once below as a function scene
-- ("Test.Terrain.DiscoveryHarness") and held with every chunk the examples' edits and queries need. No chunk
-- is processed: every example starts from the empty retained state, or from records it builds by hand. That
-- is sound for these grounds, where no untouched pocket of covered air connects across a chunk face, and an
-- edit's own connections are found by its obligation. One example, about a void born by an edit that has not
-- happened, builds no ground.
--
-- The oracle shares nothing with the model's forest. It applies the same edits to the tagged overlay of
-- "Hetoimasia.Terrain.Changes" ('replaceCells', 'removeCell', 'narrowCell') over the same held ground, reads
-- every cell of an explicit finite window from that value, and floods the voids of the window cell by cell
-- from the stated sky, joining two where their exact openings overlap over positive area. An edit or a read
-- of the oracle that answers 'Left' for the ground fails the example. It decides whether two cells' voids
-- share positive volume, or whether a cell gains solid, by sampling the surface heights of a 32 x 32 grid of
-- footprint points, where the model decides them exactly from the heights at the vertices of the eight
-- sectors of the footprint. Every cell of the window after every operation of a history is compared with the
-- overlay, and the history is replayed from its records.
module Test.Terrain.DiscoveryReplacement (spec) where

import Control.Monad (forM_)
import Data.List (permutations)
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word64)
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), CornerFill (..), MaterialId, cellShapeKey, mkCornerCell)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..))
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GroundFailure, HeldSource, holdChunk, holding, noChunks)
import Hetoimasia.Terrain.Geometry (FaceKind (..), surfaceHeight)
import Hetoimasia.Terrain.Opening (CellOpenings, airOpenings, cellComponents, connectCells, keyOpenings, openingArea, portalOpening, portalsOn)
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, ShapeKey, Side (..), allShapeKeys, mkCornerMask)
import Test.Hspec hiding (after, before)
import Test.Terrain.ConnectivityOracle (Cell3, Window (..))
import Test.Terrain.DiscoveryHarness (FnScene (..), fnGroundScene, planByRuns)
import Test.Terrain.Model (StatedGround (..), cellOf, mustTile, topEnd)
import Test.Terrain.StatedSource (Region, packedOf, withStatedSource)

-- ---------------------------------------------------------------------------
-- Worlds

-- | A world: the scene, its ground held for the oracle, and the model's environment over the same packed chunks,
-- under the default limits and under any others.
data World = ∀ s. World
  { worldScene ∷ FnScene
  , worldGround ∷ HeldSource s
  , worldEnv ∷ Env
  , worldUnder ∷ DiscoveryLimits → Env
  }

-- | A scene's world over the chunks of these regions. What an untouched cell holds below the ground's lowest
-- stated level, or at or above its sky, needs no chunk; what is /known/ of a cell can depend on the cells
-- beside it, so the regions include those of the neighbours the examples ask about.
worldOf ∷ [Region] → FnScene → World
worldOf regions scene = withStatedSource (fnSceneGround scene) $ \source →
  let packed = map (packedOf source) regions
      supplied = foldr (withChunk . groundChunk source) noGround packed
      under limits = mkFunctionEnv limits source supplied
   in World
        { worldScene = scene
        , worldGround = holding source (foldr holdChunk noChunks packed)
        , worldEnv = under defaultDiscoveryLimits
        , worldUnder = under
        }

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material m = CornerSolid (cellMaterial material) (mask m)

-- | Exact corner contents of one mask: stone high in the north-west, and slab in the south-east as high as the fill.
bank ∷ CornerFill → Cell
bank fill = either (error . show) id (mkCornerCell [(NorthWest, cellMaterial "stone", FullCorner), (SouthEast, cellMaterial "slab", fill)])

-- | The identifier the source gives a material.
cellMaterial ∷ String → MaterialId
cellMaterial name = case cellOf name 15 of
  CornerSolid m _ → m
  _ → error "material"

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

-- | A yard: stone below level 4 and open sky above it, over a window of x 12 to 19, which holds the boundary
-- between the regions of x 15 and x 16. Held with the chunks on every side of both, for the answers of whole regions.
yard ∷ World
yard =
  worldOf
    ([(x, 0, 0) | x ← [-1 .. 2]] <> [(x, y, 0) | x ← [0, 1], y ← [-1, 1]])
    (fnGroundScene "yard" 4 (12, 20) (0, 6) 3 [])

-- | A field: stone below level 4 over 7 x 7 columns, with open sky above. Held with the chunks on all four sides, for
-- the answers of a whole region.
field ∷ World
field = worldOf [(0, 0, 0), (-1, 0, 0), (1, 0, 0), (0, -1, 0), (0, 1, 0)] (fnGroundScene "field" 4 (0, 7) (0, 7) 4 [])

-- | Two ramps: stone below level 4 with open sky above, a column of air at (4, 3), and at (3, 3): a ramp at level 0, air
-- at level 1, stone at level 2 and a ramp at level 3, all of one known source space through the column beside it.
ramps ∷ World
ramps =
  worldOf
    [(0, 0, 0)]
    ( fnGroundScene
        "ramps"
        4
        (1, 7)
        (1, 6)
        5
        ([((4, 3, z), Nothing) | z ← [0 .. 3]] <> [((3, 3, 0), Just ("stone", 12)), ((3, 3, 1), Nothing), ((3, 3, 3), Just ("stone", 12))])
    )

-- | Two rooms and a doorway: rooms of one level at level 2, x 1 to 4 and x 6 to 9, over y 1 to 13, joined through the
-- wall at x 5 by the doorway at y 3. Everything else is stone at every supported level, so the sky is stated at the top
-- end of the levels.
rooms ∷ World
rooms =
  worldOf
    [(0, 0, 0)]
    FnScene
      { fnSceneName = "rooms"
      , fnSceneGround = StatedGround ["stone", "slab"] topEnd [(topEnd, "stone", 15)] (((5, 3, 2), Nothing) : [((x, y, 2), Nothing) | x ← [1 .. 4] <> [6 .. 9], y ← [1 .. 13]])
      , fnSceneWindow = Window (0, 11) (0, 15) (0, 5)
      }

-- | A step: granite below level 1 with one full block of it standing at (15, 15, 1), where four regions meet, and open sky
-- from level 2.
step' ∷ World
step' =
  worldOf
    [(x, y, 0) | x ← [0, 1], y ← [0, 1]]
    FnScene
      { fnSceneName = "step"
      , fnSceneGround = StatedGround ["granite", "gravel"] 2 [(1, "granite", 15), (2, "granite", 0)] [((15, 15, 1), Just ("granite", 15))]
      , fnSceneWindow = Window (13, 19) (13, 19) (0, 5)
      }

-- | The strike of the design over 'step'': the block loses a corner, and the cells east and south of it, in two other
-- regions, take the rubble, one of them as a corner partly filled.
strike ∷ [(Cell3, Cell)]
strike = [((15, 15, 1), corner "granite" 14), ((16, 15, 1), corner "gravel" 8), ((15, 16, 1), rubble 1)]

-- | Gravel at the north-east corner alone, as high as the fill.
rubble ∷ Int → Cell
rubble fill = either (error . show) id (mkCornerCell [(NorthEast, cellMaterial "gravel", PartialCorner fill)])

-- ---------------------------------------------------------------------------
-- Driving the model

allowance ∷ Env → Allowance
allowance = allowanceOf . envLimits

applied ∷ Candidate → Retained → Retained
applied candidate = either (error . show) id . applyCandidate candidate

-- | The answer of an edit or a read over held ground, or the failure of the example.
answered ∷ Either GroundFailure a → a
answered = either (\e → error ("held ground failed: " <> show e)) id

-- | What the overlay over the world's held ground holds at a cell.
overlayCell ∷ World → Changes → Cell3 → Cell
overlayCell World {worldGround = ground} changes (x, y, z) = answered (cellAt ground changes (mustTile x y z))

-- | An entry observing the cell of the untouched ground.
entry ∷ World → Cell3 → Cell → CellReplacement
entry w = entryNow w emptyChanges

-- | An entry observing the cell the model resolves at the tile.
entryFrom ∷ World → Retained → Cell3 → Cell → CellReplacement
entryFrom w ret (x, y, z) final = CellReplacement tile (either (error . show) id (observedValue (queryResolvedCell (worldEnv w) (retainedProvider ret) tile))) final
  where
    tile = mustTile x y z

-- | An entry observing what the oracle's value holds at the tile now.
entryNow ∷ World → Changes → Cell3 → Cell → CellReplacement
entryNow w changes cell@(x, y, z) final = CellReplacement (mustTile x y z) (overlayCell w changes cell) final

stage ∷ World → Retained → [CellReplacement] → Either Refusal PlaceOutcome
stage w ret = stageReplacement (worldEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (worldEnv w))

staged ∷ World → Retained → [CellReplacement] → Candidate
staged w ret entries = case stage w ret entries of
  Right (PlaceStaged c) → c
  other → error ("not staged: " <> show other)

place ∷ World → Retained → [CellReplacement] → Retained
place w ret entries = applied (staged w ret entries) ret

-- | One discovery batch, or 'Nothing' when no obligation is unfinished.
batch ∷ Env → Retained → Maybe Retained
batch env ret = case stepDiscovery env (retainedHeader ret) (retainedProvider ret) (allowance env) of
  Right (Progress candidate _) → Just (applied candidate ret)
  Right Idle → Nothing
  other → error ("step: " <> show other)

drain ∷ Env → Retained → Retained
drain env ret = maybe ret (drain env) (batch env ret)

removeAt ∷ World → Retained → Cell3 → Retained
removeAt w ret (x, y, z) = case stageRemoval (worldEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (worldEnv w)) (mustTile x y z) of
  Right (Staged c) → applied c ret
  other → error ("remove: " <> show other)

-- ---------------------------------------------------------------------------
-- The oracle

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

-- | The overlay after a replacement, by the overlay's own operation.
oracleApply ∷ World → Changes → [CellReplacement] → Changes
oracleApply World {worldGround = ground} changes entries = case answered (replaceCells limitless ground entries changes) of
  Right o → replaceResult o
  Left e → error (show e)

-- | The cells of the window the oracle floods, and what each holds.
type Grid = Cell3 → Cell

-- | The height of the surface of a cell at a footprint point; air has none.
heightOf ∷ Cell → (Rational, Rational) → Rational
heightOf cell (x, y) = case surfaceHeight (cellShapeKey cell) x y of
  Right (Just h) → h
  _ → 0

samples ∷ [(Rational, Rational)]
samples = [((fromIntegral a + 0.5) / 32, (fromIntegral b + 0.5) / 32) | a ← [0 .. 31 ∷ Int], b ← [0 .. 31 ∷ Int]]

-- | The surface heights of every shape key at the 'samples', found once.
sampledHeights ∷ Lazy.Map (Maybe ShapeKey) [Rational]
sampledHeights = Lazy.fromList [(key, [heightOf' key p | p ← samples]) | key ← Nothing : map Just allShapeKeys]
  where
    heightOf' key (x, y) = case surfaceHeight key x y of
      Right (Just h) → h
      _ → 0

-- | The heights of a cell at the 'samples'.
heightsOf ∷ Cell → [Rational]
heightsOf cell = sampledHeights Lazy.! cellShapeKey cell

-- | Whether the solid of the second cell rises above the surface of the first over some sampled point.
oracleSolidAdded ∷ Cell → Cell → Bool
oracleSolidAdded old final = or (zipWith (>) (heightsOf final) (heightsOf old))

-- | Whether the voids of two cells share a sampled point.
oracleVoidsShare ∷ Cell → Cell → Bool
oracleVoidsShare a b = or (zipWith (\ha hb → ha < 1 && hb < 1) (heightsOf a) (heightsOf b))

openingsOf ∷ Cell → CellOpenings
openingsOf = maybe airOpenings keyOpenings . cellShapeKey

-- | The connected voids of a grid over a window of cells: the component of every cell with a void, and the
-- components that reach the sky (the top cell of the world, open above).
oracleFlood ∷ [Cell3] → Grid → (Map.Map Cell3 Int, Set Int)
oracleFlood window grid = (labels, sky)
  where
    inWindow = Set.fromList window
    hasVoid c = not (null (cellComponents (openingsOf (grid c))))
    voids = filter hasVoid window
    joined a@(ax, ay, az) b@(bx, by, bz) = not (null (connectCells (mustTile ax ay az) (openingsOf (grid a)) (mustTile bx by bz) (openingsOf (grid b))))
    near (x, y, z) = [n | n ← [(x + 1, y, z), (x - 1, y, z), (x, y + 1, z), (x, y - 1, z), (x, y, z + 1), (x, y, z - 1)], Set.member n inWindow, hasVoid n]
    labels = foldl label Map.empty voids
    label acc c
      | Map.member c acc = acc
      | otherwise = grow (Map.size (Map.fromList [(l, ()) | l ← Map.elems acc])) [c] acc
    grow _ [] acc = acc
    grow n (c : rest) acc
      | Map.member c acc = grow n rest acc
      | otherwise = grow n ([m | m ← near c, joined c m] <> rest) (Map.insert c n acc)
    sky =
      Set.fromList
        [ l
        | c@(_, _, z) ← voids
        , z == topEnd - 1
        , any ((> 0) . openingArea . portalOpening) (portalsOn TopFace (openingsOf (grid c)))
        , Just l ← [Map.lookup c labels]
        ]

-- ---------------------------------------------------------------------------
-- The outcome of a request

classify ∷ Either Refusal PlaceOutcome → String
classify r = case r of
  Right PlaceInvalid → "invalid"
  Right PlaceStale → "stale"
  Right PlaceUnchanged → "unchanged"
  Right MaySeal → "may-seal"
  Right (PlaceStaged _) → "staged"
  Right (PlaceSuspended _) → "suspended"
  Left e → "refused " <> show e

stoneFull, slabFull ∷ Cell
stoneFull = corner "stone" 15
slabFull = corner "slab" 15

orders ∷ [a] → [[a]]
orders = permutations

-- | A provider that answers only what a trace holds.
fromTrace ∷ Header → ReadSet → Provider
fromTrace header trace =
  (recordProvider header mempty)
    { fetchRecord = \k → maybe (Unavailable (LookupRecord k)) (maybe Absent Found) (lookup k (readRecords trace))
    , fetchFloorRun = \c z → maybe (Unavailable (LookupFloor c z)) (maybe Absent Found) (lookup (c, z) (readFloors trace))
    }

spec ∷ Spec
spec = describe "Terrain, Discovery of replaced cells" $ do
  outcomeSpecs
  historySpecs
  identitySpecs
  volumeSpecs
  ceilingSpecs
  integritySpecs

outcomeSpecs ∷ Spec
outcomeSpecs = describe "the outcome of a request" $ do
  it "lets an open flat yard take a pile that reaches one full cell, across a region boundary, in either order" $ do
    let w = yard
        source = entry w (15, 2, 3) (corner "stone" 7)
        pile = entry w (16, 2, 4) stoneFull
    forM_ (orders [source, pile]) $ \request → do
      c <- case stage w fresh request of
        Right (PlaceStaged c) → pure c
        other → expectationFailure (show other) >> error "stop"
      let report = candidateReport c
      reportReads report `shouldSatisfy` (<= worstPlaceReads)
      reportWrites report `shouldSatisfy` (<= worstPlaceWrites)
  it "suspends on a record the provider has not supplied and never reads it as air or solid" $ do
    let w = rooms
        door = entry w (5, 3, 2) stoneFull
        provider = (retainedProvider fresh) {fetchFloorRun = \c z → Unavailable (LookupFloor c z)}
    case stageReplacement (worldEnv w) (retainedHeader fresh) provider (allowance (worldEnv w)) [door] of
      Right (PlaceSuspended (LookupFloor _ _)) → pure ()
      other → expectationFailure (show other)
    -- a malformed or stale request is decided without any record
    case stageReplacement (worldEnv w) (retainedHeader fresh) provider (allowance (worldEnv w)) [] of
      Right PlaceInvalid → pure ()
      other → expectationFailure (show other)
  it "reports a stale, unchanged or malformed request" $ do
    let w = rooms
        door = entry w (5, 3, 2) stoneFull
        stale = door {replaceObserved = stoneFull}
        unchanged = (entry w (5, 3, 2) Air)
        malformed = door {replaceFinal = CornerSolid (cellMaterial "stone") (mask 0)}
    classify (stage w fresh [stale]) `shouldBe` "stale"
    classify (stage w fresh [unchanged]) `shouldBe` "unchanged"
    classify (stage w fresh [malformed]) `shouldBe` "invalid"
    classify (stage w fresh []) `shouldBe` "invalid"
    classify (stage w fresh [door, door]) `shouldBe` "invalid"
    let others = [entry w (1, 1, 2) Air, entry w (2, 2, 2) Air]
    forM_ [[door, entry w (1, 1, 2) Air, door], [door] <> others <> [entry w (3, 3, 2) Air], [door] <> others <> [entry w (3, 3, 2) Air] <> error "the tail is never read", cycle (door : others)] $ \request →
      classify (stage w fresh request) `shouldBe` "invalid"
    -- a stale partner makes a request stale whatever its other entries are
    forM_ (orders [door, (entry w (1, 1, 2) stoneFull) {replaceObserved = stoneFull}, entry w (2, 2, 2) stoneFull]) $ \request →
      classify (stage w fresh request) `shouldBe` "stale"
    -- exact corner contents are compared whole and checked at every corner
    let banked = place w fresh [entry w (5, 3, 2) (bank (PartialCorner 2))]
    classify (stage w banked [CellReplacement (mustTile 5 3 2) (bank (PartialCorner 3)) Air]) `shouldBe` "stale"
    classify (stage w banked [entryFrom w banked (5, 3, 2) (bank (PartialCorner 2))]) `shouldBe` "unchanged"
    classify (stage w fresh [door {replaceFinal = either (error . show) id (mkCornerCell [(NorthWest, cellMaterial "stone", FullCorner), (NorthEast, cellMaterial "lava", FullCorner)])}]) `shouldBe` "invalid"
    -- a request whose final cells equal the resolved ones changes nothing, with no obligation or revision
    classify (stage w fresh (unchanged : others)) `shouldBe` "unchanged"
    -- a request of one changed entry and matched unchanged ones is staged, in any order, and names the changed tile alone
    forM_ (orders (door : others)) $ \request → candidateEdited (staged w fresh request) `shouldBe` [mustTile 5 3 2]
  it "strikes a block and lays its rubble in two other regions as one candidate, whatever the order, replayed from what it read" $ do
    let w = step'
        request = [entry w c final | (c, final) ← strike]
        whole = staged w fresh request
        header = retainedHeader fresh
        traced provider entries = stageReplacementTraced (worldEnv w) header provider (allowance (worldEnv w)) entries
    forM_ (orders request) $ \entries → do
      staged w fresh entries `shouldBe` whole
      let (outcome, trace) = traced (retainedProvider fresh) entries
      outcome `shouldBe` Right (PlaceStaged whole)
      fst (traced (fromTrace header trace) entries) `shouldBe` outcome
    Set.fromList (candidateEdited whole) `shouldBe` Set.fromList [mustTile x y z | ((x, y, z), _) ← strike]
    -- three shapes change: three obligations, and one advance of the content
    let struck = applied whole fresh
        contentOf r = let Revision n = authContent (hAuthority (retainedHeader r)) in n
    (pendingObligations (retainedHeader struck), contentOf struck) `shouldBe` (3, contentOf fresh + 1)
    _ ← history w [Place strike, Step 2, Place [((15, 16, 1), Air), ((16, 15, 1), block 9), ((15, 15, 1), Air)]]
    -- a change of one fill and one material among three entries keeps the shapes, what is known of them and the pending work
    let same = [entryFrom w struck (15, 15, 1) (corner "granite" 14), entryFrom w struck (16, 15, 1) (corner "granite" 8), entryFrom w struck (15, 16, 1) (rubble 2)]
        refilled = staged w struck same
        after = applied refilled struck
        kept r = (authKnowledge (hAuthority (retainedHeader r)), pendingObligations (retainedHeader r), [(knowledgeOf w r c, observedValue (queryCellClass (worldEnv w) (retainedProvider r) (mustTile x y z))) | (c@(x, y, z), _) ← strike])
    Set.fromList (candidateEdited refilled) `shouldBe` Set.fromList [mustTile 16 15 1, mustTile 15 16 1]
    (kept after, contentOf after) `shouldBe` (kept struck, contentOf struck + 1)
    -- a fill observed before that change makes the whole request stale
    forM_ (orders same) $ \entries → classify (stage w after entries) `shouldBe` "stale"
  where
    block = corner "granite"

-- ---------------------------------------------------------------------------
-- Histories

-- | An operation of a history.
data Op
  = -- | A replacement of the cells, each observing what the oracle's value holds at the tile.
    Place [(Cell3, Cell)]
  | Remove Cell3
  | Narrow Cell3 Int
  | -- | Discovery batches, as many as the number says.
    Step Int
  deriving stock (Show)

-- | The oracle's state after a prefix: the overlay and the cells whose void is known once every
-- obligation is finished.
data Track = Track Changes (Set Cell3)

-- | The model's state and the oracle's.
data State = State Retained Track

stateRetained ∷ State → Retained
stateRetained (State ret _) = ret

windowCellsOf ∷ World → [Cell3]
windowCellsOf w = [(x, y, z) | x ← [x0 .. x1 - 1], y ← [y0 .. y1 - 1], z ← [z0 .. z1 - 1]]
  where
    Window (x0, x1) (y0, y1) (z0, z1) = fnSceneWindow (worldScene w)

-- | The cells whose void is known once the edits are applied and every obligation finished: the components
-- of a flood over the window that hold the open sky, the top of the world or a void known before that
-- still shares positive volume with itself.
oracleKnown ∷ World → Changes → Changes → Set Cell3 → Set Cell3
oracleKnown w before after previous = Set.fromList [c | (c, l) ← Map.toList labels, Set.member l known]
  where
    window = windowCellsOf w
    (labels, sky) = oracleFlood window (overlayCell w after)
    seeds =
      Set.fromList
        [ l
        | (c@(_, _, z), l) ← Map.toList labels
        , z >= statedSky (fnSceneGround (worldScene w)) || Set.member l sky || (Set.member c previous && oracleVoidsShare (overlayCell w before c) (overlayCell w after c))
        ]
    known = seeds

-- | Whether a point of a cell's own face is open, on the face coordinates of "Test.Terrain.ConnectivityOracle": @(y, z)@
-- on East and West, @(x, z)@ on North and South, @(x, y)@ on Top and Bottom. A wall is open above the surface at
-- its edge, the top face where the surface is below the top and the bottom face where it is at the base.
openAt ∷ Cell → FaceKind → (Rational, Rational) → Bool
openAt cell face (u, v) = case face of
  WallFace East → v > h 1 u
  WallFace West → v > h 0 u
  WallFace North → v > h u 0
  WallFace South → v > h u 1
  TopFace → h u v < 1
  -- a crease at the base is a line with no area: the whole neighbourhood of the sample must be at the base
  BottomFace → all (\(du, dv) → h (u + du) (v + dv) == 0) [(0, 0), (d, d), (d, -d), (-d, d), (-d, -d)]
  where
    h x y = heightOf cell (x, y)
    d = 1 / 128

-- | The faces of a cell and the offset of the neighbour each looks at, with the face of the neighbour that meets it.
faceSteps ∷ [(FaceKind, FaceKind, Cell3 → Cell3)]
faceSteps =
  [ (WallFace East, WallFace West, \(x, y, z) → (x + 1, y, z))
  , (WallFace West, WallFace East, \(x, y, z) → (x - 1, y, z))
  , (WallFace South, WallFace North, \(x, y, z) → (x, y + 1, z))
  , (WallFace North, WallFace South, \(x, y, z) → (x, y - 1, z))
  , (TopFace, BottomFace, \(x, y, z) → (x, y, z + 1))
  , (BottomFace, TopFace, \(x, y, z) → (x, y, z - 1))
  ]

-- | The solid cells known, given the void cells known: a solid is known when its own void is, or when some sampled point of
-- a shared face is open to a known void on the other side and closed on its own.
oracleKnownSolid ∷ World → Changes → Set Cell3 → Set Cell3
oracleKnownSolid w changes known = Set.fromList [c | c ← windowCellsOf w, solid (cellIn c), solidKnown c]
  where
    cellIn = overlayCell w changes
    solid cell = isJust (cellShapeKey cell)
    inWindow = Set.fromList (windowCellsOf w)
    solidKnown c =
      (cellHasVoid (cellIn c) && Set.member c known)
        || or
          [ True
          | (mine, theirs, step) ← faceSteps
          , let n = step c
          , Set.member n inWindow
          , Set.member n known
          , any (\p → openAt (cellIn n) theirs p && not (openAt (cellIn c) mine p)) samples
          ]

-- | Every cell of a region whose compressed answer differs from the point answer.
regionMismatches ∷ World → Retained → RegionCoord → [String]
regionMismatches w ret region@(RegionCoord rx ry rz) = case assembled of
  Nothing → ["the plan's answers do not assemble"]
  Just rk →
    [ show (x, y, z) <> ": region " <> show got <> ", queryCell " <> show want
    | x ← [16 * toInteger rx .. 16 * toInteger rx + 15]
    , y ← [16 * toInteger ry .. 16 * toInteger ry + 15]
    , z ← [32 * toInteger rz .. 32 * toInteger rz + 31]
    , let tile = mustTile x y z
          got = regionKnowledgeAt rk tile
          want = either (const Nothing) Just (observedValue (queryCell env provider tile))
    , got /= want || got == Nothing
    ]
  where
    env = worldEnv w
    provider = retainedProvider ret
    runs = Map.fromListWith (flip (<>)) [(col, [(lo, hi, run)]) | (KeyRun col lo, record) ← retainedRecords ret, Just (hi, run) ← [recordRun record]]
    plan = planByRuns env region runs
    answers = [either (error . show) id (observedValue (queryCell env provider tile)) | tile ← planTiles plan]
    assembled = assembleRegionKnowledge plan answers

-- | Apply an operation to the model and the oracle.
applyOp ∷ World → State → Op → State
applyOp w@World {worldGround = ground} (State ret (Track changes known)) op = case op of
  Place cells →
    let entries = [entryNow w changes c final | (c, final) ← cells]
        changes' = oracleApply w changes entries
     in State (place w ret entries) (Track changes' (oracleKnown w changes changes' known))
  Remove c@(x, y, z) →
    let changes' = either (error . show) removeResult (answered (removeCell limitless ground (mustTile x y z) changes))
     in State (removeAt w ret c) (Track changes' (oracleKnown w changes changes' known))
  Narrow c@(x, y, z) m →
    let tile = mustTile x y z
        changes' = either (error . show) id (answered (narrowCell limitless ground tile (overlayCell w changes c) (mask m) changes))
        env = worldEnv w
        ret' = case stageNarrowing env (retainedHeader ret) (retainedProvider ret) (allowance env) tile (mask m) of
          Right (NarrowStaged cand) → applied cand ret
          other → error ("narrow: " <> show other)
     in State ret' (Track changes' (oracleKnown w changes changes' known))
  Step n → State (iterate (\r → fromMaybe r (batch (worldEnv w) r)) ret !! n) (Track changes known)

-- | What the model knows of a cell.
knowledgeOf ∷ World → Retained → Cell3 → CellKnowledge
knowledgeOf w ret (x, y, z) = case observedValue (queryCell (worldEnv w) (retainedProvider ret) (mustTile x y z)) of
  Right k → k
  Left e → error (show e)

knownVoids ∷ World → Retained → Set Cell3
knownVoids w ret = Set.fromList [c | c ← windowCellsOf w, cellVoid (knowledgeOf w ret c) == VoidKnown]

knownSolids ∷ World → Retained → Set Cell3
knownSolids w ret = Set.fromList [c | c ← windowCellsOf w, cellSolid (knowledgeOf w ret c) == SolidKnown]

resolvedCell ∷ World → Retained → Cell3 → Cell
resolvedCell w ret (x, y, z) = case observedValue (queryResolvedCell (worldEnv w) (retainedProvider ret) (mustTile x y z)) of
  Right c → c
  Left e → error (show e)

-- | The checks every state of every history passes: the cells and the runs the model holds equal the overlay's,
-- the records replay to the same value, and the knowledge once finished equals the oracle's.
checkState ∷ World → State → Expectation
checkState w (State ret (Track changes known)) = do
  let cells = windowCellsOf w
      columns = Set.toList (Set.fromList [(x, y) | (x, y, _) ← cells])
  -- every cell resolves as the overlay reads it
  let wrong = [(c, got, want) | c ← cells, let got = resolvedCell w ret c, let want = overlayCell w changes c, got /= want]
  wrong `shouldBe` []
  -- the runs the Changes-facing readers list are the overlay's
  forM_ columns $ \(x, y) → do
    let column = columnOf x y
    [r | (c, r) ← retainedRemovals ret, c == column] `shouldBe` removedIntervals changes column
    [(r, p) | (c, r, p) ← retainedReplacements ret, c == column] `shouldBe` replacementRuns changes column
    [(r, c') | (c, r, c') ← retainedExactRuns ret, c == column] `shouldBe` exactRuns changes column
  -- the records replay to the same value, the same knowledge and the same unfinished work
  case retainedFromRecords (retainedHeader ret) (retainedRecords ret) of
    Left e → expectationFailure ("the records do not replay: " <> show e)
    Right replayed → do
      replayed `shouldBe` ret
      [knowledgeOf w replayed c | c ← cells] `shouldBe` [knowledgeOf w ret c | c ← cells]
      [resolvedCell w replayed c | c ← cells] `shouldBe` [resolvedCell w ret c | c ← cells]
  -- once every obligation is finished, the void and the solid known are the oracle's, in every cell of the window
  let finished = drain (worldEnv w) ret
  knownVoids w finished `shouldBe` known
  knownSolids w finished `shouldBe` oracleKnownSolid w changes known
  where
    columnOf x y = case mustTile x y 0 of TileCoord cx cy _ → Column cx cy

-- | Run a history and check the state after every operation, the initial one included.
history ∷ World → [Op] → IO State
history w ops = do
  let start = State fresh (Track emptyChanges (oracleKnown w emptyChanges emptyChanges Set.empty))
  checkState w start
  go start ops
  where
    go st [] = pure st
    go st (op : rest) = do
      let st' = applyOp w st op
      checkState w st'
      go st' rest

carve ∷ [Cell3] → [Op]
carve = map Remove

historySpecs ∷ Spec
historySpecs = describe "a history of ordinary edits and replacements" $ do
  it "keeps the cells, the runs, the replay and the knowledge of a pile exchange across a region boundary" $ do
    let w = yard
    st ← history w [Remove (13, 2, 3), Step 3, Narrow (14, 3, 3) 7, Place [((15, 2, 3), corner "stone" 7), ((16, 2, 4), stoneFull)], Step 2, Remove (17, 2, 3), Place [((15, 2, 3), corner "stone" 1)], Place [((12, 4, 3), bank FullCorner)]]
    -- the regions either side of the boundary answer as the point queries do, with replacements pending; the narrowed cell (14, 3, 3)
    -- and the exact one (12, 4, 3) are each the last level of their column's ground
    forM_ [RegionCoord 0 0 0, RegionCoord 1 0 0] $ \region → regionMismatches w (stateRetained st) region `shouldBe` []
  it "keeps a known void known and gains knowledge only when a known void widens" $ do
    let w = field
    st ← history w [Remove (3, 3, 3), Step 4]
    let known0 = knowledgeOf w (stateRetained st) (3, 3, 3)
    cellVoid known0 `shouldBe` VoidKnown
    let revision r = authKnowledge (hAuthority (retainedHeader r))
        before = stateRetained st
    st1 ← history w [Remove (3, 3, 3), Step 4, Place [((3, 3, 3), corner "stone" 7)]]
    let partial = stateRetained st1
    cellVoid (knowledgeOf w partial (3, 3, 3)) `shouldBe` VoidKnown
    revision partial `shouldBe` revision before
    candidateKnowledgeOf w partial [((3, 3, 3), corner "stone" 1)] `shouldBe` True
    candidateKnowledgeOf w partial [((3, 3, 3), corner "stone" 15)] `shouldBe` False
  it "keeps a known void known, under the class it had, when a reshape exchanges which corner is low" $ do
    let w = field
        classAt ret = observedValue (queryCellClass (worldEnv w) (retainedProvider ret) (mustTile 3 3 3))
    st ← history w [Narrow (3, 3, 3) 7, Step 4]
    let before = stateRetained st
    cellVoid (knowledgeOf w before (3, 3, 3)) `shouldBe` VoidKnown
    -- the void the new shape opens over its own low corner is known at once, through the space the two share
    candidateKnowledgeOf w before [((3, 3, 3), corner "stone" 13)] `shouldBe` True
    st1 ← history w [Narrow (3, 3, 3) 7, Step 4, Place [((3, 3, 3), corner "stone" 13)]]
    let after = stateRetained st1
    cellVoid (knowledgeOf w after (3, 3, 3)) `shouldBe` VoidKnown
    classAt after `shouldBe` classAt before
  it "keeps the identity of a void through a joint restoration in one run, and of its untouched suffix" $ do
    let w = field
        column = [(2, 3, z) | z ← [3, 2, 1, 0]]
        beside = [(3, 3, z) | z ← [3, 2, 1, 0]]
    st ← history w (carve (column <> beside) <> [Step 40, Place [((2, 3, 1), stoneFull), ((2, 3, 2), stoneFull)]])
    let ret = stateRetained st
        col = columnOf' 2 3
        runs = [(lo, record) | (KeyRun c lo, record) ← retainedRecords ret, c == col]
    map fst runs `shouldBe` [0, 3]
    knowledgeOf w ret (2, 3, 0) `shouldBe` knowledgeOf w ret (2, 3, 3)
    nodeClass w ret (RunNode col 0) `shouldBe` nodeClass w ret (RunNode col 3)
    case lookup 3 runs of
      Just record → recordRun record `shouldBe` Just (4, RunValue BodyAir (Just (RunNode col 0)))
      Nothing → expectationFailure "the untouched suffix has no run"
    -- ordinary edits join the fragments again, and the history stays equal to the overlay's
    st3 ← history w (carve (column <> beside) <> [Step 40, Place [((2, 3, 1), stoneFull), ((2, 3, 2), stoneFull)], Remove (2, 3, 2), Remove (2, 3, 1), Step 40])
    -- the voids opened again keep their own runs, joined to the one they bridge in the forest
    runsOf' (stateRetained st3) col `shouldBe` [(0, 1), (1, 2), (2, 3), (3, 4)]
    regionMismatches w (stateRetained st3) (RegionCoord 0 0 0) `shouldBe` []
  it "does not let a void opened again at a filled position read the record of the old void" $ do
    let w = field
        fill = Place [((3, 3, 3), stoneFull)]
        carveAgain = Remove (3, 3, 3)
    forM_ [[Remove (3, 3, 3), Step 4, fill, carveAgain], [Remove (3, 3, 3), Step 4, fill, Place [((3, 3, 3), Air)]]] $ \ops → do
      st ← history w ops
      let ret = stateRetained st
          node = BornNode (authContent (hAuthority (retainedHeader ret))) (mustTile 3 3 3)
      cellVoid (knowledgeOf w ret (3, 3, 3)) `shouldBe` VoidUnknown
      nodeClass w ret node `shouldBe` node
      cellVoid (knowledgeOf w (drain (worldEnv w) ret) (3, 3, 3)) `shouldBe` VoidKnown
  it "gives stacked ramps distinct voids until discovery joins them" $ do
    let w = field
        col = columnAt' 3 3
    st ← history w [Place [((3, 3, 1), corner "stone" 12), ((3, 3, 3), corner "stone" 12)]]
    let ret = stateRetained st
        origins = [origin | (KeyRun c _, record) ← retainedRecords ret, c == col, Just (_, RunValue body (Just origin)) ← [recordRun record], body /= BodySource]
        revision = authContent (hAuthority (retainedHeader ret))
    -- each ramp's void is born by the edit, under its own cell
    origins `shouldBe` [BornNode revision (mustTile 3 3 1), BornNode revision (mustTile 3 3 3)]
    map (nodeClass w ret) origins `shouldBe` origins
    map (cellVoid . knowledgeOf w ret) [(3, 3, 1), (3, 3, 3)] `shouldBe` [VoidUnknown, VoidUnknown]
  it "keeps the void of a cell that reads its source air under the node it held when a partial solid is removed" $ do
    let w = field
        tile = mustTile 3 3 5
    st ← history w [Place [((3, 3, 5), stoneFull)], Place [((3, 3, 5), corner "stone" 7)], Remove (3, 3, 5)]
    let ret = stateRetained st
    -- the partial solid's void was born unknown, and the removal keeps it so until discovery joins it
    [recordRun record | (KeyRun c 5, record) ← retainedRecords ret, c == columnAt' 3 3] `shouldBe` [Just (6, RunValue BodySource (Just (BornNode (Revision 2) tile)))]
    cellVoid (knowledgeOf w ret (3, 3, 5)) `shouldBe` VoidUnknown
    cellVoid (knowledgeOf w (drain (worldEnv w) ret) (3, 3, 5)) `shouldBe` VoidKnown
  it "gives a void opened with none to keep a birth of its own, beside air that names another" $ do
    let w = field
        col = columnAt' 2 3
        carved = carve ([(2, 3, z) | z ← [3, 2, 1, 0]] <> [(3, 3, z) | z ← [3, 2, 1, 0]]) <> [Step 40]
    st ← history w (carved <> [Place [((2, 3, 1), stoneFull), ((2, 3, 2), stoneFull)], Place [((2, 3, 2), Air)], Remove (2, 3, 1)])
    [(lo, hi) | (KeyRun c lo, record) ← retainedRecords (stateRetained st), c == col, Just (hi, _) ← [recordRun record]] `shouldBe` [(0, 1), (1, 2), (2, 3), (3, 4)]
  it "joins nothing the removal does not absorb: a restored level leaves the runs above it under their own nodes" $ do
    let w = ramps
        col = columnAt' 3 3
    st ← history w [Place [((3, 3, 0), Air), ((3, 3, 3), Air)], Place [((3, 3, 2), Air)], Place [((3, 3, 1), stoneFull)], Remove (3, 3, 1)]
    let ret = stateRetained st
    -- level 3 keeps the known source space it held, before discovery runs and after the records replay
    cellVoid (knowledgeOf w ret (3, 3, 3)) `shouldBe` VoidKnown
    cellVoid (knowledgeOf w ret (3, 3, 2)) `shouldBe` VoidUnknown
    length [() | (KeyRun c _, _) ← retainedRecords ret, c == col] `shouldSatisfy` (>= 3)
  it "keeps the node of a void that survives an ordinary removal after a replacement, and adds no link for it" $ do
    let w = field
        tile = mustTile 3 3 2
    st ← history w [Place [((3, 3, 2), corner "stone" 7)], Remove (3, 3, 2)]
    let ret = stateRetained st
    [recordRun record | (KeyRun c 2, record) ← retainedRecords ret, c == columnAt' 3 3] `shouldBe` [Just (3, RunValue BodyAir (Just (BornNode (Revision 1) tile)))]
    [k | (k@(KeyLink _), _) ← retainedRecords ret] `shouldBe` []
    cellVoid (knowledgeOf w ret (3, 3, 2)) `shouldBe` VoidUnknown
  it "does not give a reopened cell the void of the air run below it" $ do
    let w = field
        col = columnAt' 3 3
    st ← history w [Remove (3, 3, 3), Remove (3, 3, 2), Remove (4, 3, 3), Remove (4, 3, 2), Step 8, Place [((3, 3, 3), stoneFull)], Remove (3, 3, 3)]
    [(lo, recordRun record) | (KeyRun c lo, record) ← retainedRecords (stateRetained st), c == col]
      `shouldBe` [(2, Just (3, RunValue BodyAir Nothing)), (3, Just (4, RunValue BodyAir (Just (BornNode (Revision 6) (mustTile 3 3 3)))))]
  it "keeps the origin of a void that survives an ordinary removal beside an air run that names another" $ do
    let w = field
        col = columnAt' 3 3
    st ← history w [Place [((3, 3, 2), Air), ((3, 3, 3), corner "stone" 12)], Remove (3, 3, 3)]
    let ret = stateRetained st
        revision = Revision 1
    [(lo, recordRun record) | (KeyRun c lo, record) ← retainedRecords ret, c == col]
      `shouldBe` [ (2, Just (3, RunValue BodyAir (Just (BornNode revision (mustTile 3 3 2)))))
                 , (3, Just (4, RunValue BodyAir (Just (BornNode revision (mustTile 3 3 3)))))
                 ]
  it "reads a full source cell as having no void whatever a replayed source-only run names" $ do
    let w = field
        tile = mustTile 3 3 2
        record = RecRunWith 3 (RunValue BodySource (Just (BornNode (Revision 1) tile)))
        header = (retainedHeader fresh) {hReplaced = True, hAuthority = (hAuthority (retainedHeader fresh)) {authContent = Revision 1}, hBytes = entryBytes (KeyRun (columnAt' 3 3) 2) record}
        ret = either (error . show) id (retainedFromRecords header [(KeyRun (columnAt' 3 3) 2, record)])
    resolvedCell w ret (3, 3, 2) `shouldBe` stoneFull
    cellVoid (knowledgeOf w ret (3, 3, 2)) `shouldBe` NoVoidHere
  it "projects runs that differ only in the void they name as the overlay's single run" $ do
    let w = field
    _ ← history w [Place [((3, 3, 2), Air), ((3, 3, 3), Air)]]
    _ ← history w [Place [((3, 3, 5), corner "stone" 7), ((3, 3, 6), corner "stone" 7)]]
    pure ()
  it "keeps a restored cell at either end of the world as one run with the cell beside it" $ do
    let w = field
        both z = [z, z + 1]
    forM_ [(reverse (both (negate topEnd)), negate topEnd), (both (topEnd - 2), topEnd - 2)] $ \(zs, low) → do
      let ret = foldl (\r z → place w r [entry w (3, 3, z) slabFull]) fresh zs
          runs = [(lo, hi) | (KeyRun c lo, record) ← retainedRecords ret, c == columnAt' 3 3, Just (hi, _) ← [recordRun record]]
      retainedFromRecords (retainedHeader ret) (retainedRecords ret) `shouldBe` Right ret
      runs `shouldBe` [(fromInteger low, fromInteger low + 2)]
  it "splits a run at a replaced level, keeps the node of both parts and coalesces them again when the level is restored" $ do
    let w = field
        carved = carve ([(2, 3, z) | z ← [3, 2, 1, 0]] <> [(3, 3, z) | z ← [3, 2, 1, 0]]) <> [Step 40]
        col = columnAt' 2 3
        runsAt ret = [(lo, recordRun record) | (KeyRun c lo, record) ← retainedRecords ret, c == col]
    base ← history w carved
    split ← history w (carved <> [Place [((2, 3, 2), corner "stone" 7)]])
    map fst (runsAt (stateRetained split)) `shouldBe` [0, 2, 3]
    case lookup 3 (runsAt (stateRetained split)) of
      Just (Just (4, RunValue BodyAir (Just node))) → node `shouldBe` RunNode col 0
      other → expectationFailure ("the upper part: " <> show other)
    restored ← history w (carved <> [Place [((2, 3, 2), corner "stone" 7)], Place [((2, 3, 2), Air)]])
    runsAt (stateRetained restored) `shouldBe` runsAt (stateRetained base)
  it "keeps each of three edits of one column made together: a split of its run, a level restored to its source cell and a solid above it" $ do
    let w = field
        carved = carve ([(2, 3, z) | z ← [3, 2, 1, 0]] <> [(3, 3, z) | z ← [3, 2, 1, 0]]) <> [Step 40]
        three = [((2, 3, 1), corner "stone" 7), ((2, 3, 2), stoneFull), ((2, 3, 5), slabFull)]
    base ← stateRetained <$> history w carved
    let candidates = [staged w base [entryFrom w base c final | (c, final) ← cells] | cells ← orders three]
    forM_ candidates (`shouldBe` staged w base [entryFrom w base c final | (c, final) ← three])
    _ ← history w (carved <> [Place three, Step 3, Remove (2, 3, 2)])
    pure ()
  it "holds a run for a level that returns to its source cell only to name the void it opens" $ do
    let w = field
        col = columnAt' 3 3
    st ← history w [Place [((3, 3, 5), stoneFull)], Remove (3, 3, 5)]
    let ret = stateRetained st
        revision = authContent (hAuthority (retainedHeader ret))
    [recordRun record | (KeyRun c 5, record) ← retainedRecords ret, c == col] `shouldBe` [Just (6, RunValue BodySource (Just (BornNode revision (mustTile 3 3 5))))]
    retainedRemovals ret `shouldBe` []
    retainedReplacements ret `shouldBe` []
    retainedExactRuns ret `shouldBe` []
    cellVoid (knowledgeOf w ret (3, 3, 5)) `shouldBe` VoidUnknown
    cellVoid (knowledgeOf w (drain (worldEnv w) ret) (3, 3, 5)) `shouldBe` VoidKnown
  it "makes nothing that only a replacement makes in a history of removals and narrowings" $ do
    let w = field
    st ← history w [Remove (3, 3, 3), Narrow (2, 2, 3) 7, Remove (3, 3, 2), Narrow (4, 4, 3) 1, Step 40, Remove (3, 3, 1)]
    let ret = stateRetained st
    hReplaced (retainedHeader ret) `shouldBe` False
    [k | (k, record) ← retainedRecords ret, not (storable k record)] `shouldBe` []
  it "keeps exact corner contents through placements, a narrowing, a removal and a restoration, joined only where they are equal" $ do
    let w = field
        half = bank (PartialCorner 8)
    st ← history w [Place [((3, 3, 4), half), ((3, 3, 5), half)], Step 1, Place [((3, 3, 5), bank FullCorner)], Narrow (3, 3, 4) 4, Place [((3, 3, 3), half)], Step 2, Remove (3, 3, 5), Place [((3, 3, 3), stoneFull), ((3, 3, 4), Air)]]
    retainedExactRuns (stateRetained st) `shouldBe` []
  it "advances content alone for a change of fill or material on the same corners: the void, its knowledge and the pending work stay" $ do
    let w = field
        facts ret = (authKnowledge (hAuthority (retainedHeader ret)), pendingObligations (retainedHeader ret), knowledgeOf w ret (3, 3, 4), observedValue (queryCellClass (worldEnv w) (retainedProvider ret) (mustTile 3 3 4)))
        contentOf ret = authContent (hAuthority (retainedHeader ret))
    forM_ [[], [Step 4]] $ \steps → do
      let start = [Place [((3, 3, 4), bank (PartialCorner 1))]] <> steps
      before ← stateRetained <$> history w start
      forM_ [bank FullCorner, corner "stone" 5] $ \final → do
        after ← stateRetained <$> history w (start <> [Place [((3, 3, 4), final)]])
        facts after `shouldBe` facts before
        contentOf after `shouldBe` (let Revision n = contentOf before in Revision (n + 1))
  it "keeps pending discovery through an ordinary edit and replays it" $ do
    let w = field
    st ← history w [Place [((3, 3, 4), stoneFull)], Remove (1, 1, 3), Place [((5, 5, 4), corner "stone" 5)], Step 1, Remove (4, 4, 3)]
    pendingObligations (retainedHeader (stateRetained st)) `shouldSatisfy` (> 0)
  where
    columnOf' = columnAt'
    runsOf' ret col = [(lo, hi) | (KeyRun c lo, record) ← retainedRecords ret, c == col, Just (hi, _) ← [recordRun record]]

columnAt' ∷ Integer → Integer → Column
columnAt' x y = case mustTile x y 0 of TileCoord cx cy _ → Column cx cy

-- | Whether the first format could hold a record.
storable ∷ RecordKey → Record → Bool
storable key record = case (key, record) of
  (_, RecRunWith _ _) → False
  (KeyLink node, _) → notBorn node
  (_, RecChild node) → notBorn node
  _ → True
  where
    notBorn node = case node of BornNode _ _ → False; _ → True

-- | Whether staging a replacement against a state advances the knowledge revision.
candidateKnowledgeOf ∷ World → Retained → [(Cell3, Cell)] → Bool
candidateKnowledgeOf w ret cells = candidateKnowledge (staged w ret [entryFrom w ret c final | (c, final) ← cells])

nodeClass ∷ World → Retained → Node → Node
nodeClass w = nodeClassIn (worldEnv w)

nodeClassIn ∷ Env → Retained → Node → Node
nodeClassIn env ret node = case observedValue (queryNodeClass env (retainedProvider ret) node) of
  Right root → root
  Left e → error (show e)

-- ---------------------------------------------------------------------------
-- Identity

identitySpecs ∷ Spec
identitySpecs = describe "the header and the records of a replacement" $ do
  it "records no replacement until one is staged and names a void a replacement opens by its birth" $ do
    let w = field
        ret0 = fresh
        ret1 = place w ret0 [entry w (3, 3, 4) (corner "stone" 12)]
    hReplaced (retainedHeader ret0) `shouldBe` False
    hReplaced (retainedHeader ret1) `shouldBe` True
    authContent (hAuthority (retainedHeader ret1)) `shouldBe` authContentNext (retainedHeader ret0)
    retainedExactRuns ret1 `shouldSatisfy` (not . null)
  it "refuses a state that holds what a replacement makes under a header that records none" $ do
    let w = field
        ret = place w fresh [entry w (3, 3, 4) (corner "stone" 12)]
    retainedFromRecords ((retainedHeader ret) {hReplaced = False}) (retainedRecords ret) `shouldSatisfy` (\r → case r of Left (MalformedRecord _) → True; _ → False)
  where
    authContentNext h = let Revision n = authContent (hAuthority h) in Revision (n + 1)

-- ---------------------------------------------------------------------------
-- The volume relations

-- | Every cell of the catalog of one material.
catalog ∷ [Cell]
catalog = Air : [corner "stone" m | m ← [1 .. 15]]

cellHasVoid ∷ Cell → Bool
cellHasVoid = not . null . cellComponents . openingsOf

volumeSpecs ∷ Spec
volumeSpecs = describe "the volume two cells share" $ do
  it "keeps the known void of a cell exactly when the final void shares positive volume with it, and gains when it widens" $ do
    let w = field
        c = (3, 3, 5)
        tile = mustTile 3 3 5
        widens x y = or (zipWith (<) (heightsOf y) (heightsOf x))
    forM_ catalog $ \x → do
      -- the cell over open sky holds x, which keeps the known void of the sky when it has one
      let held = if x == Air then fresh else place w fresh [entry w c x]
      forM_ [y | y ← catalog, y /= x] $ \y → case stage w held [CellReplacement tile x y] of
        Right (PlaceStaged cand) → do
          let next = applied cand held
              kept = cellHasVoid x && oracleVoidsShare x y
              expected
                | not (cellHasVoid y) = NoVoidHere
                | kept = VoidKnown
                | otherwise = VoidUnknown
          (show (x, y), cellVoid (knowledgeOf w next c)) `shouldBe` (show (x, y), expected)
          (show (x, y), candidateKnowledge cand) `shouldBe` (show (x, y), kept && widens x y)
        other → expectationFailure (show (x, y) <> ": " <> show other)

-- ---------------------------------------------------------------------------
-- Ceilings

ceilingSpecs ∷ Spec
ceilingSpecs = describe "the resources of a replacement" $ do
  it "does not depend on the height of the run it splits, and is held by the smallest valid configuration" $ do
    let w = field
        col = columnAt' 3 3
        -- a run of the given height over source air, as the records of a header that holds only it
        withRun hi =
          let record = RecRun hi
              hdr = (retainedHeader fresh) {hBytes = entryBytes (KeyRun col 5) record}
           in either (error . show) id (retainedFromRecords hdr [(KeyRun col 5, record)])
        request ret = [entryFrom w ret (3, 3, 7) stoneFull]
        measure ret = case stage w ret (request ret) of
          Right (PlaceStaged c) → (reportReads (candidateReport c), reportWrites (candidateReport c))
          other → error (show other)
        smallest =
          either
            (error . show)
            id
            ( mkDiscoveryLimits
                DiscoverySpec
                  { specBatchUpdates = 1
                  , specInspectedRecords = toInteger worstNarrowReads
                  , specDeltaRecords = toInteger worstNarrowWrites
                  , specDeltaBytes = toInteger minimumDeltaBytes
                  , specScratchBytes = toInteger minimumScratchBytes
                  , specPendingObligations = 1
                  , specRetainedBytes = toInteger minimumRetainedBytes
                  , specBoundaryFaces = toInteger minimumBoundaryFaces
                  }
            )
        tight = worldUnder w smallest
    forM_ [20, 1000000, topEnd - 1] $ \hi → do
      let ret = withRun (fromInteger hi)
          (reads', writes') = measure ret
      reads' `shouldSatisfy` (<= worstPlaceReads)
      writes' `shouldSatisfy` (<= worstPlaceWrites)
      case stageReplacement tight (retainedHeader ret) (retainedProvider ret) (allowanceOf smallest) (request ret) of
        Right (PlaceStaged _) → pure ()
        other → expectationFailure ("the smallest configuration: " <> show other)
  it "stays within the figures of two or three cells and is refused with the resource when its allowance is one short" $ forM_ [2, 3] $ \cells → do
    let w = field
        base = foldl (\r c → removeAt w r c) fresh ([(x, 3, z) | x ← [2, 3, 4], z ← [3, 2, 1, 0]])
        request = take cells [entryFrom w base (x, 3, 2) (corner "stone" 7) | x ← [2, 3, 4]]
        env = worldEnv w
        run a = stageReplacement env (retainedHeader base) (retainedProvider base) a request
    case run (allowance env) of
      Right (PlaceStaged c) → do
        let report = candidateReport c
            reads' = reportReads report
            writes' = reportWrites report
        reads' `shouldSatisfy` (<= placeReadsOf cells)
        writes' `shouldSatisfy` (<= placeWritesOf cells)
        reportDeltaBytes report `shouldSatisfy` (<= placeDeltaBytesOf cells)
        reportScratchBytes report `shouldSatisfy` (<= placeScratchOf cells)
        reportPendingAfter report - pendingObligations (retainedHeader base) `shouldBe` fromIntegral cells
        retainedBytes (applied c base) `shouldSatisfy` (<= retainedBytes base + placeDeltaBytesOf cells)
        forM_ [(CapacityDeltaBytes, \n a → a {allowDeltaBytes = n}, reportDeltaBytes report), (CapacityScratchBytes, \n a → a {allowScratchBytes = n}, reportScratchBytes report)] $ \(resource, under, used) → do
          classify (run (under used (allowance env))) `shouldBe` "staged"
          case run (under (used - 1) (allowance env)) of
            Left (CapacityBlocked blocked _ _) → blocked `shouldBe` resource
            other → expectationFailure ("one byte short: " <> show other)
        case run ((allowance env) {allowReads = reads'}) of
          Right (PlaceStaged _) → pure ()
          other → expectationFailure ("the exact read allowance failed: " <> show other)
        case run ((allowance env) {allowReads = reads' - 1}) of
          Left (CapacityBlocked CapacityReads _ _) → pure ()
          other → expectationFailure ("one read short: " <> show other)
        case run ((allowance env) {allowWrites = writes'}) of
          Right (PlaceStaged _) → pure ()
          other → expectationFailure ("the exact write allowance failed: " <> show other)
        case run ((allowance env) {allowWrites = writes' - 1}) of
          Left (CapacityBlocked CapacityWrites _ _) → pure ()
          other → expectationFailure ("one write short: " <> show other)
      other → expectationFailure (show other)
  it "holds up to three cells to figures linear in them, a pair's and one cell's what they were" $ do
    -- for each cell: 27 cell lookups, 65 records of a root lookup, two flanking runs and four confirmed; three runs and an obligation
    [(placeReadsOf n, placeWritesOf n) | n ← [1, 2, 3]] `shouldBe` [(98, 4), (196, 8), (294, 12)]
    (worstPlaceReads, worstPlaceWrites) `shouldBe` (196, 8)
    -- the header's 128 bytes and 256 a write; the lookups at 256 bytes, the 704 of the writes, and 64 bytes a row and 512 of a flood
    [(placeDeltaBytesOf n, placeScratchOf n) | n ← [2, 3]] `shouldBe` [(2176, 52480), (3200, 78464)]

-- ---------------------------------------------------------------------------
-- The frontier, the integrity of an obligation and the facts of a trace

integritySpecs ∷ Spec
integritySpecs = describe "obligations and the facts a replacement reads" $ do
  it "names the obligations a refused request needs, not a larger figure" $ do
    let w = field
        one = worldUnder w limitedFrontier
        base = removeAt w fresh (1, 1, 3)
        request = [entryFrom w base (3, 3, 5) (corner "stone" 12)]
    pendingObligations (retainedHeader base) `shouldBe` 1
    stageReplacement one (retainedHeader base) (retainedProvider base) (allowanceOf limitedFrontier) request
      `shouldBe` Left (CapacityBlocked CapacityObligations 2 1)
    -- one of two entries changes only a material, so one obligation is needed
    let placed = place w fresh [entry w (3, 3, 5) (corner "stone" 12)]
        both = [entryFrom w placed (3, 3, 5) (corner "slab" 12), entryFrom w placed (4, 3, 5) (corner "stone" 12)]
        roomy = worldUnder w limitedFrontier
    stageReplacement roomy (retainedHeader placed) (retainedProvider placed) (allowanceOf limitedFrontier) both
      `shouldBe` Left (CapacityBlocked CapacityObligations 2 1)
    stageReplacement roomy (retainedHeader placed) (retainedProvider placed) (allowanceOf limitedFrontier) (both <> [entryFrom w placed (5, 5, 5) (corner "stone" 12)])
      `shouldBe` Left (CapacityBlocked CapacityObligations 3 1)
  it "refuses a replacement at an exhausted queue sequence" $ do
    let w = field
        env = worldEnv w
        exhausted = (retainedHeader fresh) {hHead = maxBound, hTail = maxBound}
        request = [entry w (3, 3, 5) (corner "stone" 12)]
    stageReplacement env exhausted (retainedProvider fresh) (allowance env) request `shouldBe` Left AuthorityOverflow
  it "refuses an obligation that names a cell no edit holds in a history that holds no replacement, and finishes it after one" $ do
    let w = field
        tile = mustTile 3 3 3
        todo = RecTodo (Todo tile 1)
        header replaced = (retainedHeader fresh) {hTail = 1, hBytes = entryBytes (KeyTodo 0) todo, hReplaced = replaced}
        retained replaced = either (error . show) id (retainedFromRecords (header replaced) [(KeyTodo 0, todo)])
        step r = stepDiscovery (worldEnv w) (retainedHeader r) (retainedProvider r) (allowance (worldEnv w))
    step (retained False) `shouldBe` Left (Corrupt (ObligationNotEdited tile))
    case step (retained True) of
      Right (Progress _ _) → pure ()
      other → expectationFailure (show other)
  it "lists no more facts than the ceiling, on success and on a late suspension, over three disjoint windows of distinct runs" $ do
    let w = field
        centres = [(2, 3, 5), (6, 3, 5), (2, 6, 5)] ∷ [Cell3]
        window = [(x, y, z) | (cx, cy, cz) ← centres, x ← [cx - 1 .. cx + 1], y ← [cy - 1 .. cy + 1], z ← [cz - 1 .. cz + 1]]
        -- a cell that rises above another's surface while it gains void elsewhere and keeps volume with it
        (old, new) = case [(x, y) | x ← catalog, x /= Air, cellHasVoid x, y ← catalog, y /= x, oracleSolidAdded x y, or (zipWith (<) (heightsOf y) (heightsOf x)), oracleVoidsShare x y] of
          pair : _ → pair
          [] → error "no reshape in the catalog"
        chain col = [(KeyLink (RunNode col (1000 + i)), if i == 64 then RecRoot (Root 70 True) else RecChild (RunNode col (1001 + i))) | i ← [0 .. 64]]
        -- every window cell holds a run of its own: an air run naming its own void, or at a centre the old cell on the chain
        runAt (x, y, z)
          | (x, y, z) `elem` centres = (KeyRun (columnAt' x y) (fromInteger z), RecRunWith (fromInteger z + 1) (RunValue (BodyExact old) (Just (RunNode (columnAt' x y) 1000))))
          | otherwise = (KeyRun (columnAt' x y) (fromInteger z), RecRunWith (fromInteger z + 1) (RunValue BodyAir (Just (BornNode (Revision 1) (mustTile x y z)))))
        records = map runAt window <> concat [chain (columnAt' x y) | (x, y, _) ← centres]
        header = (retainedHeader fresh) {hReplaced = True, hAuthority = (hAuthority (retainedHeader fresh)) {authContent = Revision 10}, hBytes = sum [entryBytes k r | (k, r) ← records]}
        ret = either (error . show) id (retainedFromRecords header records)
        request = [entryFrom w ret c new | c ← centres]
        run provider = stageReplacementTraced (worldEnv w) (retainedHeader ret) provider (allowance (worldEnv w)) request
        facts (ReadSet rs fl _ _ _ _) = length rs + length fl
        -- a run is a fact once, as the floor answer that found it: its record, which that answer derives, is not listed too
        runFacts trace = [key | (key@(KeyRun _ _), _) ← readRecords trace]
    length window `shouldBe` 81
    case run (retainedProvider ret) of
      (Right (PlaceStaged c), trace) → do
        facts trace `shouldSatisfy` (<= placeReadsOf 3)
        reportReads (candidateReport c) `shouldSatisfy` (<= placeReadsOf 3)
        reportScratchBytes (candidateReport c) `shouldSatisfy` (<= placeScratchOf 3)
        -- the three chains were walked to their roots
        length [() | (KeyLink _, _) ← readRecords trace] `shouldBe` 195
        runFacts trace `shouldBe` []
      other → expectationFailure (show other)
    -- one chain is withheld part of the way along
    let withheld = KeyLink (RunNode (columnAt' 6 3) 1024)
        provider = (retainedProvider ret) {fetchRecord = \k → if k == withheld then Unavailable (LookupRecord k) else fetchRecord (retainedProvider ret) k}
    case run provider of
      (Right (PlaceSuspended key), trace) → do
        key `shouldBe` LookupRecord withheld
        facts trace `shouldSatisfy` (<= placeReadsOf 3)
        runFacts trace `shouldBe` []
      other → expectationFailure (show other)
  it "removes a cell between two air runs of other voids within the smallest allowance, with the three longest chains walked" $ do
    let w = field
        env = worldEnv w
        col = columnAt' 3 3
        -- long chains of the kind union by size builds (a root of 2^62 members is 62 hops away), which one more join lengthens by one;
        -- the class is hidden, so each record names the next and the root the first, and the class's records form one ring
        chain c =
          [ (KeyLink (member i), RecLink (if i == 62 then LinkRoot (Root (2 ^ (62 ∷ Int)) False) else LinkChild (member (i + 1))) (Ring (Just (member ((i + 1) `mod` 63))) 0))
          | let member i = RunNode c (1000 + i)
          , i ← [0 .. 62]
          ]
        chainCols = [columnAt' 5 5, columnAt' 6 6, columnAt' 7 7]
        -- the ramp lies over source stone, so removing it opens a void that joins both neighbours' voids
        runs =
          [ (KeyRun col 1, RecRunWith 2 (RunValue BodyAir (Just (RunNode (columnAt' 5 5) 1000))))
          , (KeyRun col 2, RecRunWith 3 (RunValue (BodyExact (corner "stone" 12)) (Just (RunNode (columnAt' 6 6) 1000))))
          , (KeyRun col 3, RecRunWith 4 (RunValue BodyAir (Just (RunNode (columnAt' 7 7) 1000))))
          ]
        records = runs <> concatMap chain chainCols
        header = (retainedHeader fresh) {hReplaced = True, hAuthority = (hAuthority (retainedHeader fresh)) {authContent = Revision 10}, hBytes = sum [entryBytes k r | (k, r) ← records]}
        ret = either (error . show) id (retainedFromRecords header records)
        smallest =
          either
            (error . show)
            id
            ( mkDiscoveryLimits
                DiscoverySpec
                  { specBatchUpdates = 1
                  , specInspectedRecords = toInteger worstNarrowReads
                  , specDeltaRecords = toInteger worstNarrowWrites
                  , specDeltaBytes = toInteger minimumDeltaBytes
                  , specScratchBytes = toInteger minimumScratchBytes
                  , specPendingObligations = 1
                  , specRetainedBytes = 50331648
                  , specBoundaryFaces = toInteger minimumBoundaryFaces
                  }
            )
        tight = worldUnder w smallest
        -- the floor beyond the upper neighbour is not one the removal may need: the provider has not supplied it
        withheld = (retainedProvider ret) {fetchFloorRun = \c z → if c == col && z == 4 then Unavailable (LookupFloor c z) else fetchFloorRun (retainedProvider ret) c z}
    case stageRemovalTraced tight (retainedHeader ret) withheld (allowanceOf smallest) (mustTile 3 3 2) of
      (Right (Staged c), _) → do
        reportReads (candidateReport c) `shouldSatisfy` (<= worstNarrowReads)
        -- and the three voids are one class once it is applied
        let joined = applied c ret
            classOf c' = nodeClassIn env joined (RunNode c' 1000)
        map classOf chainCols `shouldSatisfy` (\cs → all (== head' cs) cs)
      other → expectationFailure (show other)
  it "names the retained bytes a request needs on top of a nearly full base" $ do
    let w = field
        smallest =
          either
            (error . show)
            id
            ( mkDiscoveryLimits
                DiscoverySpec
                  { specBatchUpdates = 1
                  , specInspectedRecords = 100000
                  , specDeltaRecords = 100000
                  , specDeltaBytes = 1048576
                  , specScratchBytes = 4194304
                  , specPendingObligations = 65536
                  , specRetainedBytes = toInteger minimumRetainedBytes
                  , specBoundaryFaces = 1024
                  }
            )
        tight = worldUnder w smallest
        records = [(KeyRun (columnAt' i 9) 0, RecRun 1) | i ← [0 .. 21]]
        header = (retainedHeader fresh) {hBytes = sum [entryBytes k r | (k, r) ← records]}
        ret = either (error . show) id (retainedFromRecords header records)
    -- 22 runs and the header hold 2,064 bytes; a void opened with a run that names it and an obligation add 256
    headerBytes + hBytes header `shouldBe` 2064
    stageReplacement tight (retainedHeader ret) (retainedProvider ret) (allowanceOf smallest) [entry w (3, 3, 3) Air]
      `shouldBe` Left (CapacityBlocked CapacityRetainedBytes 2320 minimumRetainedBytes)
    -- with the writes spent too, the refusal names the resource that stopped it
    stageReplacement tight (retainedHeader ret) (retainedProvider ret) ((allowanceOf smallest) {allowWrites = 1}) [entry w (3, 3, 3) Air]
      `shouldBe` Left (CapacityBlocked CapacityWrites worstPlaceWrites 1)
  it "stages an exchange that moves an override from one column to another when the base fills the retained bytes" $ do
    let w = field
        smallest =
          either
            (error . show)
            id
            ( mkDiscoveryLimits
                DiscoverySpec
                  { specBatchUpdates = 1
                  , specInspectedRecords = 100000
                  , specDeltaRecords = 100000
                  , specDeltaBytes = 1048576
                  , specScratchBytes = 4194304
                  , specPendingObligations = 65536
                  , specRetainedBytes = toInteger minimumRetainedBytes
                  , specBoundaryFaces = 1024
                  }
            )
        tight = worldUnder w smallest
        -- 22 plain runs and one exact override fill the header and the retained bytes exactly
        records = [(KeyRun (columnAt' i 9) 0, RecRun 1) | i ← [0 .. 21]] <> [(KeyRun (columnAt' 4 3) 3, RecRunWith 4 (RunValue (BodyExact slabFull) Nothing))]
        header = (retainedHeader fresh) {hReplaced = True, hBytes = sum [entryBytes k r | (k, r) ← records]}
        ret = either (error . show) id (retainedFromRecords header records)
        request = [entryFrom w ret (3, 3, 3) slabFull, entryFrom w ret (4, 3, 3) stoneFull]
    headerBytes + hBytes header `shouldBe` minimumRetainedBytes
    forM_ (orders request) $ \order → case stageReplacement tight (retainedHeader ret) (retainedProvider ret) (allowanceOf smallest) order of
      Right (PlaceStaged c) → retainedBytes (applied c ret) `shouldBe` minimumRetainedBytes
      other → expectationFailure (show other)
  it "refuses a state that names a void born by an edit that has not happened" $ do
    let born r = BornNode (Revision (r ∷ Word64)) (mustTile 3 3 2)
        auth = hAuthority (retainedHeader fresh)
        replayed record =
          let records = [record]
              header = (retainedHeader fresh) {hReplaced = True, hAuthority = auth {authContent = Revision 10}, hBytes = sum [entryBytes k v | (k, v) ← records]}
           in retainedFromRecords header records
        col = columnAt' 3 3
        refused = (\x → case x of Left (MalformedRecord _) → True; _ → False)
    replayed (KeyLink (born 11), RecRoot (Root 1 True)) `shouldSatisfy` refused
    replayed (KeyLink (RunNode col 7), RecChild (born 11)) `shouldSatisfy` refused
    replayed (KeyRun col 2, RecRunWith 3 (RunValue BodyAir (Just (born 11)))) `shouldSatisfy` refused
    replayed (KeyLink (born 10), RecRoot (Root 1 True)) `shouldSatisfy` (either (const False) (const True))
  where
    limitedFrontier =
      either
        (error . show)
        id
        ( mkDiscoveryLimits
            DiscoverySpec
              { specBatchUpdates = 1
              , specInspectedRecords = 100000
              , specDeltaRecords = 100000
              , specDeltaBytes = 1048576
              , specScratchBytes = 4194304
              , specPendingObligations = 1
              , specRetainedBytes = 50331648
              , specBoundaryFaces = 1024
              }
        )

-- | The first of a nonempty list, or a node that no list names.
head' ∷ [Node] → Node
head' (x : _) = x
head' [] = RunNode (columnAt' 0 0) 0
