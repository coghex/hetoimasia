-- | Replacing observed cells in the discovery model: the local detour test, the retained runs, the
-- identity and knowledge of the voids a replacement keeps or opens, and the replay of a history.
--
-- The oracle shares nothing with the model's certificate. It applies the same edits to the tagged
-- overlay of "Hetoimasia.Terrain.Changes" ('replaceCells', 'removeCell', 'narrowCell'), reads every cell
-- of an explicit finite window from that value, and floods the voids of the window cell by cell, joining
-- two where their exact openings overlap over positive area. It decides whether two cells' voids share
-- positive volume, or whether a cell gains solid, by sampling the surface heights of a 32 x 32 grid of
-- footprint points, where the model decides them exactly from the heights at the vertices of the eight
-- sectors of the footprint. Every outcome of the model is compared with it for both orders of a request,
-- every cell of the window after every operation is compared with the overlay, and a history is replayed
-- from its records.
module Test.Terrain.DiscoveryReplacement (spec) where

import Control.Monad (forM_, unless)
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word64)
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), MaterialId, cellShapeKey)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Geometry (FaceKind (..), surfaceHeight)
import Hetoimasia.Terrain.Opening (CellOpenings, airOpenings, cellComponents, connectCells, keyOpenings, openingArea, portalOpening, portalsOn)
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Shape (CornerMask, ShapeKey, Side (..), allShapeKeys, mkCornerMask)
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), Source, SourceSpec (..))
import Test.Hspec hiding (after, before)
import Test.Terrain.ConnectivityOracle (Cell3, Window (..))
import Test.Terrain.DiscoveryHarness (Rig (..), Scene (..), groundScene, newRig)
import Test.Terrain.Model (cellOf, mustSource, mustTile, topEnd)

-- ---------------------------------------------------------------------------
-- Worlds

-- | A world: the scene, the source and the model's environment.
data World = World
  { worldScene ∷ Scene
  , worldSource ∷ Source
  , worldEnv ∷ Env
  }

worldOf ∷ Scene → World
worldOf scene = World scene (mustSource (sceneSpec scene)) (rigEnv (newRig defaultDiscoveryLimits scene))

mask ∷ Int → CornerMask
mask = either (error . show) id . mkCornerMask

corner ∷ String → Int → Cell
corner material m = CornerSolid (cellMaterial material) (mask m)

-- | The identifier the source gives a material.
cellMaterial ∷ String → MaterialId
cellMaterial name = case cellOf name 15 of
  CornerSolid m _ → m
  _ → error "material"

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

-- | Stone below level 4 and open sky above it, over a window of x 12 to 19, which holds the boundary
-- between the regions of x 15 and x 16.
yard ∷ World
yard = worldOf (groundScene "yard" 4 (12, 20) (0, 6) 3 [])

-- | Two rooms of one level at level 2, x 1 to 4 and x 6 to 9, over y 1 to 13 and joined through the wall at
-- x 5 by the doorways given by their y. Everything else is stone, up to the top of the world.
rooms ∷ [Integer] → World
rooms doors = worldOf (Scene "rooms" built (Window (0, 11) (0, 15) (0, 5)) Nothing)
  where
    built =
      SourceSpec
        ["stone", "slab"]
        [CornerLayerSpec Nothing Nothing "stone" 15]
        ([PatchSpec x y 2 3 SpecAir | x ← [1 .. 4] <> [6 .. 9], y ← [1 .. 13]] <> [PatchSpec 5 y 2 3 SpecAir | y ← doors])

-- | Stone below level 4 with open sky above, a column of air at (4, 3), and at (3, 3): a ramp at level 0, air at level 1,
-- stone at level 2 and a ramp at level 3, all of one known source space through the column beside it.
ramps ∷ World
ramps = worldOf (Scene "ramps" built (Window (1, 7) (1, 6) (-1, 7)) (Just 4))
  where
    built =
      SourceSpec
        ["stone", "slab"]
        [CornerLayerSpec Nothing (Just 4) "stone" 15]
        [PatchSpec 4 3 0 4 SpecAir, PatchSpec 3 3 0 1 (SpecCorner "stone" 12), PatchSpec 3 3 1 2 SpecAir, PatchSpec 3 3 3 4 (SpecCorner "stone" 12)]

-- | The cell a scene's pairs are taken around: the pile and the doorways.
focusOf ∷ World → Cell3
focusOf w = case sceneName (worldScene w) of
  "yard" → (15, 2, 3)
  _ → (5, 3, 2)

-- | A corridor of three cells along x at level 2, y 3 (x 4 to 6), with a way round it that holds a contact of no area: a cell at
-- (5, 4) that touches the cell (4, 3) only along a vertical edge and joins the cell (6, 4), which joins the corridor's last cell.
edgeBypass ∷ World
edgeBypass = worldOf (Scene "edge" built (Window (2, 9) (1, 7) (0, 5)) Nothing)
  where
    built =
      SourceSpec
        ["stone", "slab"]
        [CornerLayerSpec Nothing Nothing "stone" 15]
        [PatchSpec x y 2 3 SpecAir | (x, y) ← [(4, 3), (5, 3), (6, 3), (5, 4), (6, 4)]]

-- | Stone to the top of the world, with the top two levels open at the given columns, and a passage at
-- the lower of them joining the columns, so that the passage's neighbourhood holds the top level of every
-- column beside it.
topShafts ∷ [Integer] → World
topShafts columns = worldOf (Scene "top" built (Window (1, 8) (2, 5) (-1, 4)) Nothing)
  where
    built =
      SourceSpec
        ["stone", "slab"]
        [CornerLayerSpec Nothing Nothing "stone" 15]
        ( [PatchSpec x 3 (topEnd - 2) topEnd SpecAir | x ← columns]
            <> [PatchSpec x 3 (topEnd - 2) (topEnd - 1) SpecAir | x ← [minimum columns .. maximum columns], x `notElem` columns]
        )

-- ---------------------------------------------------------------------------
-- Driving the model

allowance ∷ Env → Allowance
allowance = allowanceOf . envLimits

applied ∷ Candidate → Retained → Retained
applied candidate = either (error . show) id . applyCandidate candidate

entry ∷ World → Cell3 → Cell → CellReplacement
entry w (x, y, z) final = CellReplacement tile (cellAt (worldSource w) emptyChanges tile) final
  where
    tile = mustTile x y z

-- | An entry observing the cell the model resolves at the tile.
entryFrom ∷ World → Retained → Cell3 → Cell → CellReplacement
entryFrom w ret (x, y, z) final = CellReplacement tile (either (error . show) id (observedValue (queryResolvedCell (worldEnv w) (retainedProvider ret) tile))) final
  where
    tile = mustTile x y z

-- | An entry observing what the oracle's value holds at the tile now.
entryNow ∷ World → Changes → Cell3 → Cell → CellReplacement
entryNow w changes (x, y, z) final = CellReplacement tile (cellAt (worldSource w) changes tile) final
  where
    tile = mustTile x y z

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
oracleApply w changes entries = case replaceCells limitless (worldSource w) entries changes of
  Right o → replaceResult o
  Left e → error (show e)

-- | The cells of the window the oracle floods, and what each holds.
type Grid = Cell3 → Cell

cellsAround ∷ [Cell3] → [Cell3]
cellsAround centres = Set.toList (Set.fromList [(x + dx, y + dy, z + dz) | (x, y, z) ← centres, dx ← [-1, 0, 1], dy ← [-1, 0, 1], dz ← [-1, 0, 1], z + dz <= topEnd - 1])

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

-- | Whether the local detour test fails for a request over a value, by the rule of the design: the old and
-- the final voids of the window, each old component whose positive volume survives lies in one final
-- component, which reaches the sky when the old one did.
oracleMaySeal ∷ World → Changes → [CellReplacement] → Bool
oracleMaySeal w changes entries
  | null changing || not (any adds changing) = False
  | otherwise = not (all sound (Map.toList kept))
  where
    source = worldSource w
    tileOf e = let TileCoord x y z = replaceTile e in (toInteger (axisValue x), toInteger (axisValue y), toInteger (axisValue z))
    now c = let (x, y, z) = c in cellAt source changes (mustTile x y z)
    changing = [e | e ← entries, replaceFinal e /= replaceObserved e]
    adds e = oracleSolidAdded (replaceObserved e) (replaceFinal e)
    byCell = Map.fromList [(tileOf e, replaceFinal e) | e ← changing]
    window = cellsAround (map tileOf entries)
    oldFlood = oracleFlood window now
    final c = fromMaybe (now c) (Map.lookup c byCell)
    newFlood = oracleFlood window final
    kept =
      Map.fromListWith
        Set.union
        [ (o, Set.singleton f)
        | c ← window
        , Just o ← [Map.lookup c (fst oldFlood)]
        , Just f ← [Map.lookup c (fst newFlood)]
        , Map.notMember c byCell || oracleVoidsShare (now c) (final c)
        ]
    sound (o, fs) = Set.size fs <= 1 && (not (Set.member o (snd oldFlood)) || all (`Set.member` snd newFlood) (Set.toList fs))

-- ---------------------------------------------------------------------------
-- The certificate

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

-- | The final cells the requests of the matrix give a cell.
finals ∷ [Cell]
finals = [Air, stoneFull, slabFull, corner "stone" 12, corner "stone" 6, corner "stone" 3, corner "stone" 7, corner "stone" 13, corner "stone" 1, corner "stone" 5, corner "stone" 14]

orders ∷ [a] → [[a]]
orders [a, b] = [[a, b], [b, a]]
orders xs = [xs]

-- | The one outcome a request has, by the oracle: unchanged when every final cell equals its observed cell, else
-- refused for a detour or staged. The model must give exactly it in both orders.
agrees ∷ World → Changes → Retained → [CellReplacement] → Expectation
agrees w changes ret entries = do
  let expected
        | all (\e → replaceFinal e == replaceObserved e) entries = "unchanged"
        | oracleMaySeal w changes entries = "may-seal"
        | otherwise = "staged"
      outcomes = [classify (stage w ret order) | order ← orders entries]
  unless (all (== expected) outcomes) $
    expectationFailure (show [(replaceTile e, replaceFinal e) | e ← entries] <> ": the oracle says " <> expected <> ", the model " <> show outcomes)

spec ∷ Spec
spec = describe "Terrain, Discovery of replaced cells" $ do
  certificateSpecs
  historySpecs
  identitySpecs
  volumeSpecs
  ceilingSpecs
  integritySpecs

certificateSpecs ∷ Spec
certificateSpecs = describe "the local detour test" $ do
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
    agrees w emptyChanges fresh [source, pile]
  it "refuses the same exchange at the sole doorway and leaves the base as it was" $ do
    let w = rooms [3]
        source = entry w (2, 6, 1) (corner "stone" 7)
        door = entry w (5, 3, 2) stoneFull
    forM_ (orders [source, door]) $ \request → classify (stage w fresh request) `shouldBe` "may-seal"
    agrees w emptyChanges fresh [source, door]
  it "passes a source edit that only adds void whatever stands beside it" $ do
    let w = rooms [3]
        removal = entry w (5, 1, 2) Air
    classify (stage w fresh [removal]) `shouldBe` "staged"
  it "passes a doorway closed beside another and refuses both closed together, in either order" $ do
    let w = rooms [3, 4]
        near = entry w (5, 3, 2) stoneFull
        next = entry w (5, 4, 2) stoneFull
    classify (stage w fresh [near]) `shouldBe` "staged"
    classify (stage w fresh [next]) `shouldBe` "staged"
    forM_ (orders [near, next]) $ \request → classify (stage w fresh request) `shouldBe` "may-seal"
  it "takes the window of a matched unchanged entry too, so a detour beside it is seen" $ do
    let w = rooms [3, 5]
        closed = entry w (5, 3, 2) stoneFull
        beside = entry w (5, 5, 2) Air
    forM_ (orders [closed, beside]) $ \request → classify (stage w fresh request) `shouldBe` "staged"
    agrees w emptyChanges fresh [closed, beside]
  it "refuses a doorway closed beside a bypass outside the window, which only makes the test conservative" $ do
    let w = rooms [3, 12]
        door = entry w (5, 3, 2) stoneFull
    classify (stage w fresh [door]) `shouldBe` "may-seal"
    agrees w emptyChanges fresh [door]
  it "refuses the last opening to the sky and two top openings that only a filled cell joins" $ do
    let lone = topShafts [3]
        topCell = entry lone (3, 3, topEnd - 1) stoneFull
    classify (stage lone fresh [topCell]) `shouldBe` "may-seal"
    agrees lone emptyChanges fresh [topCell]
    let pair = topShafts [3, 5]
        link = entry pair (4, 3, topEnd - 2) stoneFull
    classify (stage pair fresh [link]) `shouldBe` "may-seal"
    agrees pair emptyChanges fresh [link]
  it "does not take a contact of no area for a detour" $ do
    let w = edgeBypass
        middle = entry w (5, 3, 2) stoneFull
    classify (stage w fresh [middle]) `shouldBe` "may-seal"
    agrees w emptyChanges fresh [middle]
    -- the same way round, joined over an area, is a detour
    let joined = worldOf (Scene "edge-joined" built (Window (2, 9) (1, 7) (0, 5)) Nothing)
        built =
          SourceSpec
            ["stone", "slab"]
            [CornerLayerSpec Nothing Nothing "stone" 15]
            [PatchSpec x y 2 3 SpecAir | (x, y) ← [(4, 3), (5, 3), (6, 3), (4, 4), (5, 4), (6, 4)]]
    classify (stage joined fresh [entry joined (5, 3, 2) stoneFull]) `shouldBe` "staged"
  it "answers like the oracle for every final cell at every cell of each scene, in both orders for pairs" $ do
    forM_ [yard, rooms [3], rooms [3, 4], rooms [3, 12]] $ \w → do
      let scene = worldScene w
          Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow scene
          cells = [(x, y, z) | x ← [x0 + 1 .. x1 - 2], y ← [y0 + 1 .. min (y1 - 2) (y0 + 6)], z ← [max (z0 + 1) 1 .. min (z1 - 2) 3]]
      forM_ cells $ \c → forM_ finals $ \final → agrees w emptyChanges fresh [entry w c final]
      -- and for every pair of cells in a patch of the scene where it matters, over a few final cells
      let (fx, fy, fz) = focusOf w
          patch = [(x, y, z) | x ← [fx - 1, fx, fx + 1], y ← [fy, fy + 1], z ← [fz - 1, fz, fz + 1]]
          near (ax, ay, az) (bx, by, bz) = (ax, ay, az) < (bx, by, bz) && max (abs (ax - bx)) (max (abs (ay - by)) (abs (az - bz))) <= 1
          pairs = [(a, b) | a ← patch, b ← patch, near a b]
      forM_ pairs $ \(a, b) → forM_ [(fa, fb) | fa ← [Air, stoneFull, corner "stone" 7], fb ← [Air, stoneFull]] $ \(fa, fb) →
        agrees w emptyChanges fresh [entry w a fa, entry w b fb]
  it "suspends on a record the provider has not supplied and never reads it as air or solid" $ do
    let w = rooms [3]
        door = entry w (5, 3, 2) stoneFull
        provider = (retainedProvider fresh) {fetchFloorRun = \c z → Unavailable (LookupFloor c z)}
    case stageReplacement (worldEnv w) (retainedHeader fresh) provider (allowance (worldEnv w)) [door] of
      Right (PlaceSuspended (LookupFloor _ _)) → pure ()
      other → expectationFailure (show other)
    -- a malformed or stale request is decided without any record
    case stageReplacement (worldEnv w) (retainedHeader fresh) provider (allowance (worldEnv w)) [] of
      Right PlaceInvalid → pure ()
      other → expectationFailure (show other)
  it "leaves a refused exchange's cells, knowledge and pending work as they were" $ do
    let w = rooms [3]
        base = removeAt w fresh (2, 6, 1)
        before' = (retainedHeader base, retainedRecords base)
        refused = [entryFrom w base (2, 6, 1) (corner "stone" 7), entryFrom w base (5, 3, 2) stoneFull]
    classify (stage w base refused) `shouldBe` "may-seal"
    (retainedHeader base, retainedRecords base) `shouldBe` before'
    pendingObligations (retainedHeader base) `shouldBe` 1
  it "reports a stale, unchanged or malformed request before it asks for a detour" $ do
    let w = rooms [3]
        door = entry w (5, 3, 2) stoneFull
        stale = door {replaceObserved = stoneFull}
        unchanged = (entry w (5, 3, 2) Air)
        malformed = door {replaceFinal = CornerSolid (cellMaterial "stone") (mask 0)}
    classify (stage w fresh [stale]) `shouldBe` "stale"
    classify (stage w fresh [unchanged]) `shouldBe` "unchanged"
    classify (stage w fresh [malformed]) `shouldBe` "invalid"
    classify (stage w fresh []) `shouldBe` "invalid"
    classify (stage w fresh [door, door]) `shouldBe` "invalid"
    classify (stage w fresh [door, entry w (1, 1, 2) Air, entry w (2, 2, 2) Air]) `shouldBe` "invalid"
    -- a stale partner makes a request that would be refused for a detour stale instead
    classify (stage w fresh [door, (entry w (1, 1, 2) stoneFull) {replaceObserved = stoneFull}]) `shouldBe` "stale"
    -- a request whose final cells equal the resolved ones changes nothing, with no obligation or revision
    classify (stage w fresh [unchanged, entry w (1, 1, 2) Air]) `shouldBe` "unchanged"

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
    Window (x0, x1) (y0, y1) (z0, z1) = sceneWindow (worldScene w)

-- | The cells whose void is known once the edits are applied and every obligation finished: the components
-- of a flood over the window that hold the open sky, the top of the world or a void known before that
-- still shares positive volume with itself.
oracleKnown ∷ World → Changes → Changes → Set Cell3 → Set Cell3
oracleKnown w before after previous = Set.fromList [c | (c, l) ← Map.toList labels, Set.member l known]
  where
    window = windowCellsOf w
    source = worldSource w
    cellIn changes (x, y, z) = cellAt source changes (mustTile x y z)
    (labels, sky) = oracleFlood window (cellIn after)
    seeds =
      Set.fromList
        [ l
        | (c@(_, _, z), l) ← Map.toList labels
        , maybe False (z >=) (sceneSky (worldScene w)) || Set.member l sky || (Set.member c previous && oracleVoidsShare (cellIn before c) (cellIn after c))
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
    source = worldSource w
    cellIn (x, y, z) = cellAt source changes (mustTile x y z)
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
    plan = planRegionKnowledgeOf env region runs
    answers = [either (error . show) id (observedValue (queryCell env provider tile)) | tile ← planTiles plan]
    assembled = assembleRegionKnowledge plan answers

-- | Apply an operation to the model and the oracle.
applyOp ∷ World → State → Op → State
applyOp w (State ret (Track changes known)) op = case op of
  Place cells →
    let entries = [entryNow w changes c final | (c, final) ← cells]
        changes' = oracleApply w changes entries
     in State (place w ret entries) (Track changes' (oracleKnown w changes changes' known))
  Remove c@(x, y, z) →
    let changes' = either (error . show) removeResult (removeCell limitless (worldSource w) (mustTile x y z) changes)
     in State (removeAt w ret c) (Track changes' (oracleKnown w changes changes' known))
  Narrow (x, y, z) m →
    let tile = mustTile x y z
        changes' = either (error . show) id (narrowCell limitless (worldSource w) tile (cellAt (worldSource w) changes tile) (mask m) changes)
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
  let source = worldSource w
      cells = windowCellsOf w
      columns = Set.toList (Set.fromList [(x, y) | (x, y, _) ← cells])
  -- every cell resolves as the overlay reads it
  let wrong = [(c, got, want) | c@(x, y, z) ← cells, let got = resolvedCell w ret c, let want = cellAt source changes (mustTile x y z), got /= want]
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

-- | A world of stone below level 4 over 7 x 7 columns, with open sky above.
field ∷ World
field = worldOf (groundScene "field" 4 (0, 7) (0, 7) 4 [])

historySpecs ∷ Spec
historySpecs = describe "a history of ordinary edits and replacements" $ do
  it "keeps the cells, the runs, the replay and the knowledge of a pile exchange across a region boundary" $ do
    let w = yard
    st ← history w [Remove (13, 2, 3), Step 3, Narrow (14, 3, 3) 7, Place [((15, 2, 3), corner "stone" 7), ((16, 2, 4), stoneFull)], Step 2, Remove (17, 2, 3), Place [((15, 2, 3), corner "stone" 1)]]
    -- the regions either side of the boundary answer as the point queries do, with replacements pending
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
  it "gives a void that shares no volume with the one it replaces a fresh identity" $ do
    let w = field
    st ← history w [Narrow (3, 3, 3) 7, Step 4]
    let before = stateRetained st
    cellVoid (knowledgeOf w before (3, 3, 3)) `shouldBe` VoidKnown
    st1 ← history w [Narrow (3, 3, 3) 7, Step 4, Place [((3, 3, 3), corner "stone" 13)]]
    let after = stateRetained st1
        node = BornNode (authContent (hAuthority (retainedHeader after))) (mustTile 3 3 3)
    cellVoid (knowledgeOf w after (3, 3, 3)) `shouldBe` VoidUnknown
    nodeClass w after node `shouldBe` node
    knownVoids w (drain (worldEnv w) after) `shouldSatisfy` Set.member (3, 3, 3)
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
nodeClass w ret node = case observedValue (queryNodeClass (worldEnv w) (retainedProvider ret) node) of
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
        tight = rigEnv (newRig smallest (worldScene w))
    -- a run is cut at the levels that start a region, so the tallest it can be is the region it lies in (levels 5 to 32 here)
    forM_ [8, 20, 32] $ \hi → do
      let ret = withRun (fromInteger hi)
          (reads', writes') = measure ret
      reads' `shouldSatisfy` (<= worstPlaceReads)
      writes' `shouldSatisfy` (<= worstPlaceWrites)
      case stageReplacement tight (retainedHeader ret) (retainedProvider ret) (allowanceOf smallest) (request ret) of
        Right (PlaceStaged _) → pure ()
        other → expectationFailure ("the smallest configuration: " <> show other)
  it "stays within the figures of a pair and is refused with the resource when its allowance is one short" $ do
    let w = field
        base = foldl (\r c → removeAt w r c) fresh ([(x, 3, z) | x ← [2, 3, 4], z ← [3, 2, 1, 0]])
        request = [entryFrom w base (2, 3, 2) (corner "stone" 7), entryFrom w base (3, 3, 2) (corner "stone" 7)]
        env = worldEnv w
        run a = stageReplacement env (retainedHeader base) (retainedProvider base) a request
    case run (allowance env) of
      Right (PlaceStaged c) → do
        let report = candidateReport c
            reads' = reportReads report
            writes' = reportWrites report
        reads' `shouldSatisfy` (<= worstPlaceReads)
        writes' `shouldSatisfy` (<= worstPlaceWrites)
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

-- ---------------------------------------------------------------------------
-- The frontier, the integrity of an obligation and the facts of a trace

integritySpecs ∷ Spec
integritySpecs = describe "obligations and the facts a replacement reads" $ do
  it "names the obligations a refused request needs, not a larger figure" $ do
    let w = field
        one = rigEnv (newRig limitedFrontier (worldScene w))
        base = removeAt w fresh (1, 1, 3)
        request = [entryFrom w base (3, 3, 5) (corner "stone" 12)]
    pendingObligations (retainedHeader base) `shouldBe` 1
    stageReplacement one (retainedHeader base) (retainedProvider base) (allowanceOf limitedFrontier) request
      `shouldBe` Left (CapacityBlocked CapacityObligations 2 1)
    -- one of two entries changes only a material, so one obligation is needed
    let placed = place w fresh [entry w (3, 3, 5) (corner "stone" 12)]
        both = [entryFrom w placed (3, 3, 5) (corner "slab" 12), entryFrom w placed (4, 3, 5) (corner "stone" 12)]
        roomy = rigEnv (newRig limitedFrontier (worldScene w))
    stageReplacement roomy (retainedHeader placed) (retainedProvider placed) (allowanceOf limitedFrontier) both
      `shouldBe` Left (CapacityBlocked CapacityObligations 2 1)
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
  it "lists no more facts than the ceiling, on success and on a late suspension, over two disjoint windows of distinct runs" $ do
    let w = field
        centres = [(2, 3, 5), (6, 3, 5)] ∷ [Cell3]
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
        facts (ReadSet rs fl _ _ _) = length rs + length fl
    length window `shouldBe` 54
    case run (retainedProvider ret) of
      (Right (PlaceStaged c), trace) → do
        facts trace `shouldSatisfy` (<= worstPlaceReads)
        reportReads (candidateReport c) `shouldSatisfy` (<= worstPlaceReads)
        -- both chains were walked to their roots, and every window cell is a floor answer
        length [() | (KeyLink _, _) ← readRecords trace] `shouldBe` 130
        length (readFloors trace) `shouldBe` 54
      other → expectationFailure (show other)
    -- the second chain is withheld after 89 answered link reads
    let withheld = KeyLink (RunNode (columnAt' 6 3) 1024)
        provider = (retainedProvider ret) {fetchRecord = \k → if k == withheld then Unavailable (LookupRecord k) else fetchRecord (retainedProvider ret) k}
    case run provider of
      (Right (PlaceSuspended key), trace) → do
        key `shouldBe` LookupRecord withheld
        facts trace `shouldSatisfy` (<= worstPlaceReads)
        -- the same trace with the run records the floor answers derive would be over the ceiling
        facts trace + length (readFloors trace) `shouldSatisfy` (> worstPlaceReads)
      other → expectationFailure (show other)
  it "removes a cell between two air runs of other voids within the smallest allowance, with the three longest chains walked" $ do
    let w = field
        col = columnAt' 3 3
        -- long chains of the kind union by size builds (a root of 2^62 members is 62 hops away), which one more join lengthens by one
        chain c = [(KeyLink (RunNode c (1000 + i)), if i == 62 then RecRoot (Root (2 ^ (62 ∷ Int)) False) else RecChild (RunNode c (1001 + i))) | i ← [0 .. 62]]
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
        tight = rigEnv (newRig smallest (worldScene w))
        -- the floor beyond the upper neighbour is not one the removal may need: the provider has not supplied it
        withheld = (retainedProvider ret) {fetchFloorRun = \c z → if c == col && z == 4 then Unavailable (LookupFloor c z) else fetchFloorRun (retainedProvider ret) c z}
    case stageRemovalTraced tight (retainedHeader ret) withheld (allowanceOf smallest) (mustTile 3 3 2) of
      (Right (Staged c), _) → do
        reportReads (candidateReport c) `shouldSatisfy` (<= worstNarrowReads)
        -- and the three voids are one class once it is applied
        let joined = applied c ret
            classOf c' = nodeClass w joined (RunNode c' 1000)
        map classOf chainCols `shouldSatisfy` (\cs → all (== head' cs) cs)
      other → expectationFailure (show other)
  it "removes a cell that starts its run, beside air runs below and above it, within the smallest allowance, with the three longest chains walked, at the start of a region and inside one" $ forM_ [20, 32] $ \z → do
    -- before any replacement: the cut at level 32 keeps the air run below it from joining the new run, so its void is joined to the fresh run's
    let w = worldOf (groundScene "tall" 40 (0, 7) (0, 7) 24 [])
        col = columnAt' 3 3
        -- 64 links to a root, the longest chain a history holds: 65 records from the node named
        chain start c = (KeyLink start, RecChild (RunNode c 1000)) : [(KeyLink (RunNode c (1000 + i)), if i == 63 then RecRoot (Root 70 True) else RecChild (RunNode c (1001 + i))) | i ← [0 .. 63]]
        runs =
          [ (KeyRun col (z - 12), RecRun z)
          , (KeyRun col z, RecMaskRun (z + 1) (mask 7))
          , (KeyRun col (z + 1), RecRun (z + 8))
          ]
        records = runs <> chain (RunNode col (z - 12)) (columnAt' 5 5) <> chain (CellNode col z) (columnAt' 6 6) <> chain (RunNode col (z + 1)) (columnAt' 7 7)
        header = (retainedHeader fresh) {hBytes = sum [entryBytes k r | (k, r) ← records]}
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
        tight = rigEnv (newRig smallest (worldScene w))
    case stageRemovalTraced tight (retainedHeader ret) (retainedProvider ret) (allowanceOf smallest) (mustTile 3 3 (toInteger z)) of
      (Right (Staged c), _) → reportReads (candidateReport c) `shouldSatisfy` (<= worstNarrowReads)
      (other, _) → expectationFailure ("not staged at " <> show z <> ": " <> take 300 (show other))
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
        tight = rigEnv (newRig smallest (worldScene w))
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
        tight = rigEnv (newRig smallest (worldScene w))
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
