-- | Replacing cells: the pure model rebuilds the empty space a closure touched from the terrain, keeps the void that was known
-- known on every side, and answers what is known of every cell and which cells are one space as an independent flood does.
--
-- The oracle shares nothing with the model's records. It applies the same replacements to the terrain overlay of the
-- replacement contract, reads every cell of a bounded window from it, joins two cells' voids where their exact openings
-- overlap over positive area, and floods cell by cell from the cells that were known before and the open sky. The cells it
-- calls known are the connected spaces a known cell or the sky reaches now, and the spaces it finds are the classes a drained
-- model must hold.
module Test.Terrain.DiscoveryReplacement (spec) where

import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), Column, cellShapeKey, mkColumn)
import Hetoimasia.Terrain.Changes
import Hetoimasia.Terrain.Connectivity (Across (..), AcrossKind (..), BoundaryFace (..), CellRange (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Data.IORef (newIORef, readIORef, writeIORef)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Geometry (FaceKind (..), surfaceHeight)
import Hetoimasia.Terrain.Opening (airOpenings, cellComponents, connectCells, keyOpenings, openingArea, portalOpening, portalsOn)
import Hetoimasia.Terrain.Query (cellAt)
import Test.Terrain.ConnectivityFixtures (compiled, keyAt)
import Hetoimasia.Terrain.Shape (CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..), PatchSpec (..), Source, SourceSpec (..))
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Window (..), inWindow, windowCells)
import Test.Terrain.DiscoveryHarness (Scene (..), caveRow, countingProvider, groundScene, innerCells, newRig, rigEnv)
import Test.Terrain.Model (cellOf, mustSource, mustTile, topEnd)

-- ---------------------------------------------------------------------------
-- Worlds

data World = World
  { wScene ∷ Scene
  , wSource ∷ Source
  , wEnv ∷ Env
  }

worldOf ∷ Scene → World
worldOf scene = World scene (mustSource (sceneSpec scene)) (rigEnv (newRig defaultDiscoveryLimits scene))

-- | Stone below level 4 over 9 x 5 columns from level -2 to level 6, with the given patches.
world ∷ [PatchSpec] → World
world patches = worldOf (groundScene "exchange" 4 (0, 9) (0, 5) 6 patches)

-- | A world whose source is the given one and whose window the oracle never reads.
bareWorld ∷ SourceSpec → World
bareWorld spec' = worldOf (Scene "bare" spec' (Window (0, 5) (0, 5) (-2, 7)) (Just 4))

stone, slab ∷ Cell
stone = cellOf "stone" 0
slab = cellOf "slab" 0

air ∷ Cell
air = Air

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

allowance ∷ Env → Allowance
allowance = allowanceOf . envLimits

applied ∷ Candidate → Retained → Retained
applied candidate = either (error . show) id . applyCandidate candidate

-- ---------------------------------------------------------------------------
-- Driving the model

exchangeOn ∷ World → Retained → [(Cell3, Cell)] → Either Refusal ExchangeOutcome
exchangeOn w ret entries =
  stageReplacement (wEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w)) [(mustTile x y z, c) | ((x, y, z), c) ← entries]

-- | Exchange cells and apply the staged candidate.
exchange ∷ World → Retained → [(Cell3, Cell)] → (Retained, Candidate)
exchange w ret entries = case exchangeOn w ret entries of
  Right (ExchangeStaged candidate) → (applied candidate ret, candidate)
  other → error ("exchange " <> show (map fst entries) <> ": " <> show other)

exchanged ∷ World → Retained → [(Cell3, Cell)] → Retained
exchanged w ret = fst . exchange w ret

-- | Remove a whole cell and apply the staged candidate.
removeAt ∷ World → Retained → Cell3 → Retained
removeAt w ret (x, y, z) = case stageRemoval (wEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w)) (mustTile x y z) of
  Right (Staged candidate) → applied candidate ret
  other → error ("remove " <> show (x, y, z) <> ": " <> show other)

-- | One discovery batch, or 'Nothing' when no obligation is unfinished.
batch ∷ World → Retained → Maybe Retained
batch w ret = case stepDiscovery (wEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w)) of
  Right (Progress candidate _) → Just (applied candidate ret)
  Right Idle → Nothing
  other → error ("step: " <> show other)

drain ∷ World → Retained → Retained
drain w ret = maybe ret (drain w) (batch w ret)

knowledgeAt ∷ World → Retained → Cell3 → CellKnowledge
knowledgeAt w ret (x, y, z) = case observedValue (queryCell (wEnv w) (retainedProvider ret) (mustTile x y z)) of
  Right k → k
  Left e → error (show e)

voidAt ∷ World → Retained → Cell3 → VoidKnowledge
voidAt w ret = cellVoid . knowledgeAt w ret

solidAt ∷ World → Retained → Cell3 → SolidKnowledge
solidAt w ret = cellSolid . knowledgeAt w ret

contentAt ∷ World → Retained → Cell3 → Cell
contentAt w ret (x, y, z) = case observedValue (queryContent (wEnv w) (retainedProvider ret) (mustTile x y z)) of
  Right c → c
  Left e → error (show e)

authorityOf ∷ Retained → Authority
authorityOf = hAuthority . retainedHeader

-- ---------------------------------------------------------------------------
-- The oracle

limitless ∷ ChangeLimits
limitless = ChangeLimits 1000000

-- | What the oracle holds: the overlay after the edits, and the void cells known after them.
data Hist = Hist
  { histChanges ∷ Changes
  , histKnown ∷ Set Cell3
  }

-- | The cells whose void is known: those in a connected space that holds a previously known cell that still
-- has a void, or that the open sky reaches.
knownFlood ∷ World → Changes → Set Cell3 → Set Cell3
knownFlood w changes previous = go Set.empty seeds
  where
    scene = wScene w
    window = sceneWindow scene
    source = wSource w
    cellOf' (x, y, z) = cellAt source changes (mustTile x y z)
    openingsAt c = maybe airOpenings keyOpenings (cellShapeKey (cellOf' c))
    hasVoid c = not (null (cellComponents (openingsAt c)))
    -- two cells of air are open over the whole of every face between them; any other pair is decided by the exact openings
    joined a@(ax, ay, az) b@(bx, by, bz)
      | cellOf' a == Air && cellOf' b == Air = True
      | otherwise = not (null (connectCells (mustTile ax ay az) (openingsAt a) (mustTile bx by bz) (openingsAt b)))
    topOpen c = any ((> 0) . openingArea . portalOpening) (portalsOn TopFace (openingsAt c))
    seeds = [c | c@(_, _, z) ← windowCells window, hasVoid c, Set.member c previous || maybe False (z >=) (sceneSky scene) || (z == topEnd - 1 && topOpen c)]
    neighbours (x, y, z) = [n | n ← [(x + 1, y, z), (x - 1, y, z), (x, y + 1, z), (x, y - 1, z), (x, y, z + 1), (x, y, z - 1)], inWindow window n, hasVoid n]
    go seen [] = seen
    go seen (c : rest)
      | Set.member c seen = go seen rest
      | otherwise = go (Set.insert c seen) ([n | n ← neighbours c, joined c n] <> rest)

-- | The previously known void cells whose void survives an edit: a cell that kept its content, or whose new void shares volume
-- with the old (some point of the top face is open in both). A cell whose void was filled or replaced by one that shares none is
-- not a known cell any more.
survivors ∷ World → Changes → Changes → Set Cell3 → Set Cell3
survivors w oldChanges newChanges = Set.filter keep
  where
    source = wSource w
    keep (x, y, z) =
      let tile = mustTile x y z
          old = cellAt source oldChanges tile
          new = cellAt source newChanges tile
       in old == new || topOverlap old new
    -- the surfaces are piecewise planar with every fold on a half or a diagonal of the footprint, so each of the sixteen triangles the
    -- diagonals of its four quarters cut has one plane: the voids share volume iff at the centroid of some triangle both are open
    topOverlap a b = any (\(x, y) → open' a x y && open' b x y) centroids
    open' cell x y = case surfaceHeight (cellShapeKey cell) x y of
      Right Nothing → True
      Right (Just h) → h < 1
      Left _ → False
    centroids =
      [ ((cx + ax + bx) / 3, (cy + ay + by) / 3)
      | i ← [0, 1 ∷ Integer]
      , j ← [0, 1 ∷ Integer]
      , let x0 = fromIntegral i / 2
            y0 = fromIntegral j / 2
            cx = x0 + 1 / 4
            cy = y0 + 1 / 4
            corners = [(x0, y0), (x0 + 1 / 2, y0), (x0 + 1 / 2, y0 + 1 / 2), (x0, y0 + 1 / 2)]
      , ((ax, ay), (bx, by)) ← zip corners (drop 1 corners <> take 1 corners)
      ]

start ∷ World → Hist
start w = Hist emptyChanges (knownFlood w emptyChanges Set.empty)

-- | The oracle's step for an exchange: the overlay's own conditional exchange, then the flood.
histExchange ∷ World → Hist → [(Cell3, Cell)] → Hist
histExchange w (Hist changes known) entries = Hist changes' (knownFlood w changes' (survivors w changes changes' known))
  where
    source = wSource w
    changes' = replaceResult (either (error . show) id (replaceCells limitless source [CellReplacement tile (cellAt source changes tile) final | ((x, y, z), final) ← entries, let tile = mustTile x y z] changes))

histRemove ∷ World → Hist → Cell3 → Hist
histRemove w (Hist changes known) (x, y, z) = Hist changes' (knownFlood w changes' (survivors w changes changes' known))
  where
    changes' = either (error . show) removeResult (removeCell limitless (wSource w) (mustTile x y z) changes)

-- | The connected spaces of the oracle's terrain over the whole window, by the flood alone: each void cell with the space it is in.
spacesOf ∷ World → Changes → Map.Map Cell3 Int
spacesOf w changes = go Map.empty 0 cells
  where
    scene = wScene w
    window = sceneWindow scene
    source = wSource w
    cells = windowCells window
    cellOf' (x, y, z) = cellAt source changes (mustTile x y z)
    openingsAt c = maybe airOpenings keyOpenings (cellShapeKey (cellOf' c))
    hasVoid c = not (null (cellComponents (openingsAt c)))
    joined a@(ax, ay, az) b@(bx, by, bz)
      | cellOf' a == Air && cellOf' b == Air = True
      | otherwise = not (null (connectCells (mustTile ax ay az) (openingsAt a) (mustTile bx by bz) (openingsAt b)))
    neighbours (x, y, z) = [n | n ← [(x + 1, y, z), (x - 1, y, z), (x, y + 1, z), (x, y - 1, z), (x, y, z + 1), (x, y, z - 1)], inWindow window n, hasVoid n]
    go seen _ [] = seen
    go seen k (c : rest)
      | not (hasVoid c) || Map.member c seen = go seen k rest
      | otherwise = go (flood seen k [c]) (k + 1) rest
    flood seen _ [] = seen
    flood seen k (c : rest)
      | Map.member c seen = flood seen k rest
      | otherwise = flood (Map.insert c k seen) k ([n | n ← neighbours c, joined c n] <> rest)

-- | The cells whose model class and flood space disagree: the cells are grouped by both and the groupings compared.
spaceMismatches ∷ World → Retained → Hist → [String]
spaceMismatches w ret hist =
  [ "classes differ: " <> show (take 4 clash)
  | let grouped = [(c, classOf w ret c, spaces Map.! c) | c ← cells]
        firstOfSpace = Map.fromListWith (\_ old → old) [(x, (c, a)) | (c, a, x) ← reverse grouped]
        firstOfClass = Map.fromListWith (\_ old → old) [(a, (c, x)) | (c, a, x) ← reverse grouped]
        clash =
          [ (c, "model", a, "space", x, "space-mates are in", fst (firstOfSpace Map.! x), show (snd (firstOfSpace Map.! x)))
          | (c, a, x) ← grouped
          , snd (firstOfSpace Map.! x) /= a
          ]
            <> [ (c, "model", a, "space", x, "class-mates are in", fst (firstOfClass Map.! a), show (snd (firstOfClass Map.! a)))
               | (c, a, x) ← grouped
               , snd (firstOfClass Map.! a) /= x
               ]
  , not (null clash)
  ]
  where
    spaces = spacesOf w (histChanges hist)
    cells = [c | c ← Map.keys spaces, c `elem` innerCells (wScene w)]

-- | The root node of the class of the void of a cell.
classOf ∷ World → Retained → Cell3 → Maybe Node
classOf w ret (x, y, z) = case observedValue (queryClass (wEnv w) (retainedProvider ret) (mustTile x y z) 0) of
  Right n → n
  Left e → error (show e)

-- | The unfinished obligations the header counts are the obligation records that are not consumed markers.
pendingMismatches ∷ Retained → [String]
pendingMismatches ret =
  [ "pending " <> show (pendingObligations (retainedHeader ret)) <> ", records say " <> show unfinished
  | let unfinished = fromIntegral (length [() | (KeyTodo _, RecTodo (Todo _ d)) ← retainedRecords ret, d /= 0])
  , unfinished /= pendingObligations (retainedHeader ret)
  ]

-- | The whole-component readers against the flood: a source component's survivors are the cells of its void that the terrain still
-- holds over positive volume (the cells it kept and the cells whose new void shares volume with the old); it is known exactly when it
-- has a survivor and every survivor is, and its parts name the class of every survivor, whatever else the final terrain holds there.
readerMismatches ∷ World → Retained → Hist → [String]
readerMismatches w ret hist =
  concat
    [ [show key <> ": queryComponentKnown " <> show got <> ", flood " <> show want | got /= Right want]
        <> [show key <> ": parts " <> show gotParts <> " lack the classes of the survivors " <> show wantParts | not (all (\p → p `elem` either (const []) id gotParts) wantParts)]
    | (key, cs) ← Map.toList byKey
    , let survivorCells = [c | c ← cs, survives c]
          want = not (null survivorCells) && all (`Set.member` histKnown hist) survivorCells
          got = observedValue (queryComponentKnown (wEnv w) (retainedProvider ret) key)
          wantParts = Set.toList (Set.fromList [n | c ← survivorCells, Just n ← [classOf w ret c]])
          gotParts = observedValue (queryComponentParts (wEnv w) (retainedProvider ret) key)
    ]
  where
    source = wSource w
    spec' = sceneSpec (wScene w)
    window = sceneWindow (wScene w)
    survives c = not (Set.null (survivors w emptyChanges (histChanges hist) (Set.singleton c))) && hasVoid (cellAt source (histChanges hist) (tileOf c))
    tileOf (x, y, z) = mustTile x y z
    hasVoid cell = cell == Air || not (null (cellComponents (maybe airOpenings keyOpenings (cellShapeKey cell))))
    byKey =
      Map.fromListWith (<>)
        [ (key, [c])
        | c ← windowCells window
        , hasVoid (cellAt source emptyChanges (tileOf c))
        , Just key ← [keyAt (compiled spec') c]
        ]

-- | Every inner cell whose content or void knowledge differs from the oracle's.
mismatches ∷ World → Retained → Hist → [String]
mismatches w ret hist =
  concat
    [ [show c <> ": content " <> show got <> ", oracle " <> show want | got /= want]
        <> [show c <> ": void " <> show (voidAt w ret c) <> ", oracle known " <> show (Set.member c known) | (voidAt w ret c == VoidKnown) /= Set.member c known]
    | c@(x, y, z) ← innerCells (wScene w)
    , let got = contentAt w ret c
          want = cellAt (wSource w) (histChanges hist) (mustTile x y z)
          known = histKnown hist
    ]
    <> (if pendingObligations (retainedHeader ret) == 0 then spaceMismatches w ret hist <> readerMismatches w ret hist else [])
    <> pendingMismatches ret

histNarrow ∷ World → Hist → Cell3 → CornerMask → Maybe Hist
histNarrow w (Hist changes known) (x, y, z) mask = case narrowCell limitless (wSource w) tile current mask changes of
  Right changes' → Just (Hist changes' (knownFlood w changes' (survivors w changes changes' known)))
  Left _ → Nothing
  where
    tile = mustTile x y z
    current = cellAt (wSource w) changes tile

-- | The scripted history: each step an exchange, a removal or a narrowing, applied to the model and the oracle together, the
-- model drained after every step.
data Step' = Swap [(Cell3, Cell)] | Remove Cell3 | Narrow Cell3 CornerMask
  deriving stock (Eq, Show)

-- | The invariant of every operation: the records it published replay to the same state, before the work it queued is drained and after.
replayed ∷ String → Retained → Retained
replayed what ret = case retainedFromRecords (retainedHeader ret) (retainedRecords ret) of
  Left e → error (what <> ": the published records do not replay: " <> show e <> "\n" <> unlines (map show (retainedRecords ret)))
  Right again
    | retainedRecords again == retainedRecords ret → ret
    | otherwise → error (what <> ": replay differs")

play ∷ World → [Step'] → (Retained, Hist)
play = playWith True

-- | The same history with the work every step queued left pending, as a caller that does not drain between operations leaves it.
playUndrained ∷ World → [Step'] → (Retained, Hist)
playUndrained = playWith False

playWith ∷ Bool → World → [Step'] → (Retained, Hist)
playWith draining w steps0 = go [] (fresh, start w) steps0
  where
    settle r = if draining then drain w r else r
    go _ acc [] = acc
    go done acc (st : rest) = let (r, h) = step done acc st in go (done <> [st]) (replayed (show (done <> [st])) r, h) rest
    -- whether the step changes anything is decided by the oracle's own overlay, then the model must agree
    step done (ret, hist) (Swap entries) =
      let hist' = histExchange w hist entries
          changes = histChanges hist' /= histChanges hist
       in case exchangeOn w ret entries of
            Right (ExchangeStaged c) | changes → (settle (replayed ("after " <> show done <> " staged " <> show entries) (applied c ret)), hist')
            Right ExchangeUnchanged | not changes → (ret, hist)
            other → error ("exchange " <> show (map fst entries) <> ": " <> show other <> " (oracle changes: " <> show changes <> ")")
    step done (ret, hist) (Remove cell@(x, y, z)) =
      let hist' = histRemove w hist cell
          changes = histChanges hist' /= histChanges hist
       in case stageRemoval (wEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w)) (mustTile x y z) of
            Right (Staged c) | changes → (settle (replayed ("after " <> show done <> " staged " <> show cell) (applied c ret)), hist')
            Right NoChange | not changes → (ret, hist)
            other → error ("remove " <> show cell <> ": " <> show other <> " (oracle changes: " <> show changes <> ")")
    step done (ret, hist) (Narrow cell@(x, y, z) mask) = case (stageNarrowing (wEnv w) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w)) (mustTile x y z) mask, histNarrow w hist cell mask) of
      (Right (NarrowStaged c), Just hist') → (settle (replayed ("after " <> show done <> " staged " <> show cell) (applied c ret)), hist')
      (Right NarrowRefused, Nothing) → (ret, hist)
      (other, _) → error ("narrow " <> show cell <> ": " <> show other)

-- ---------------------------------------------------------------------------
-- Worlds of the examples

-- | A sealed row of air from x = 1 to 7 at y = 2, level 0, that the open sky reaches through a shaft above its
-- first cell: every cell of it is known from the start.
openRow ∷ World
openRow = world (caveRow 2 0 1 7 <> [PatchSpec 1 2 1 4 shaft])

-- | The same row with the passage at x = 4 left stone: a known chamber to the west and a sealed one to the east.
gapRow ∷ World
gapRow = world (caveRow 2 0 1 3 <> caveRow 2 0 5 7 <> [PatchSpec 1 2 1 4 shaft])

-- | A sealed row from x = 1 to 7 and, beside its first cell, a shaft from the sky that stops one cell short of it.
sealedRow ∷ World
sealedRow = world (caveRow 2 0 1 7 <> [PatchSpec 1 3 1 4 shaft])

-- | Solid rock with a shaft that the open sky reaches, ending above (5, 1, 2).
rock ∷ World
rock = world [PatchSpec 5 1 3 4 shaft]

shaft ∷ CellSpec
shaft = SpecAir

-- ---------------------------------------------------------------------------
-- The examples

spec ∷ Spec
spec = describe "Replacing cells" $ do
  closureSpec
  severedSpec
  splitSpec
  editedSpec
  pairSpec
  boundarySpec
  exposureSpec
  revisionSpec
  boundedSpec
  regionSpec
  renewalSpec
  replaySpec
  stepsSpec
  reviewSpec
  historySpec

closureSpec ∷ Spec
closureSpec = describe "a closed passage between known chambers" $ do
  let w = openRow
      (closed, candidate) = exchange w fresh [((4, 2, 0), stone)]
      hist = histExchange w (start w) [((4, 2, 0), stone)]
  it "keeps both chambers known and agrees with the oracle at once: the rebuild completes discovery where it was made" $ do
    mismatches w closed hist `shouldBe` []
    [voidAt w closed c | c ← [(2, 2, 0), (3, 2, 0), (5, 2, 0), (6, 2, 0)]] `shouldBe` replicate 4 VoidKnown
    voidAt w closed (4, 2, 0) `shouldBe` NoVoidHere
    pendingObligations (retainedHeader closed) `shouldBe` 0
  it "makes the two chambers two classes" $ do
    classOf w closed (3, 2, 0) `shouldNotBe` classOf w closed (5, 2, 0)
  it "advances content once and neither knowledge nor anything else a closure does not change" $ do
    (candidateTerrain candidate, candidateKnowledge candidate) `shouldBe` (True, False)
    authContent (authorityOf closed) `shouldBe` Revision 1
  it "reopens the passage: the restored cell is known space again and the chambers are one class" $ do
    let (reopened, again) = exchange w closed [((4, 2, 0), air)]
    candidateTerrain again `shouldBe` True
    mismatches w reopened (histExchange w hist [((4, 2, 0), air)]) `shouldBe` []
    voidAt w reopened (4, 2, 0) `shouldBe` VoidKnown
    classOf w reopened (3, 2, 0) `shouldBe` classOf w reopened (5, 2, 0)

severedSpec ∷ Spec
severedSpec = describe "a passage closed while its discovery is pending" $ do
  let w = gapRow
      opened = removeAt w fresh (4, 2, 0)
      closed = exchanged w opened [((4, 2, 0), stone)]
  it "consumes the obligation the closure covers: the sealed chamber stays unknown and no work is left" $ do
    pendingObligations (retainedHeader opened) `shouldBe` 1
    pendingObligations (retainedHeader closed) `shouldBe` 0
    mismatches w closed (start w) `shouldBe` []
    voidAt w closed (6, 2, 0) `shouldBe` VoidUnknown
    voidAt w closed (2, 2, 0) `shouldBe` VoidKnown
  it "discovers the sealed chamber when the passage is opened again and its work is done" $ do
    let reopened = drain w (removeAt w closed (4, 2, 0))
    mismatches w reopened (histRemove w (start w) (4, 2, 0)) `shouldBe` []
    voidAt w reopened (6, 2, 0) `shouldBe` VoidKnown

splitSpec ∷ Spec
splitSpec = describe "an unknown source component cut in two" $ do
  let w = sealedRow
      cut = (4, 2, 0)
      (closed, candidate) = exchange w fresh [(cut, stone)]
      hist0 = histExchange w (start w) [(cut, stone)]
      join' = removeAt w closed (1, 3, 0)
      hist1 = histRemove w hist0 (1, 3, 0)
  it "leaves both parts unknown, in two classes" $ do
    (candidateTerrain candidate, candidateKnowledge candidate) `shouldBe` (True, False)
    mismatches w closed hist0 `shouldBe` []
    [voidAt w closed c | c ← [(2, 2, 0), (6, 2, 0)]] `shouldBe` [VoidUnknown, VoidUnknown]
    classOf w closed (2, 2, 0) `shouldNotBe` classOf w closed (6, 2, 0)
  it "discovers the part that is joined to known space and not the other" $ do
    let done = drain w join'
    mismatches w done hist1 `shouldBe` []
    [voidAt w done (x, 2, 0) | x ← [1, 2, 3]] `shouldBe` replicate 3 VoidKnown
    [voidAt w done (x, 2, 0) | x ← [5, 6, 7]] `shouldBe` replicate 3 VoidUnknown
  it "joins the parts again when the cell is restored, and finds the whole component known" $ do
    let done = drain w join'
        restored = exchanged w done [(cut, air)]
    mismatches w restored (histExchange w hist1 [(cut, air)]) `shouldBe` []
    [voidAt w restored (x, 2, 0) | x ← [1 .. 7]] `shouldBe` replicate 7 VoidKnown

editedSpec ∷ Spec
editedSpec = describe "an edited void cut in two" $ do
  let w = rock
      carve = [Remove (4, 1, z) | z ← [-1, 0, 1, 2]]
      (carved, hist0) = play w carve
      cut = (4, 1, 0)
      closed = exchanged w carved [(cut, stone)]
      hist1 = histExchange w hist0 [(cut, stone)]
      opened = drain w (removeAt w closed (5, 1, 2))
      hist2 = histRemove w hist1 (5, 1, 2)
  it "starts as one sealed unknown run" $ do
    mismatches w carved hist0 `shouldBe` []
    [voidAt w carved (4, 1, z) | z ← [-1, 0, 1, 2]] `shouldBe` replicate 4 VoidUnknown
  it "leaves two unknown pieces after the cut" $ do
    mismatches w closed hist1 `shouldBe` []
    classOf w closed (4, 1, -1) `shouldNotBe` classOf w closed (4, 1, 1)
  it "discovers the piece the opening reaches and not the other" $ do
    mismatches w opened hist2 `shouldBe` []
    [voidAt w opened (4, 1, z) | z ← [1, 2]] `shouldBe` [VoidKnown, VoidKnown]
    voidAt w opened (4, 1, -1) `shouldBe` VoidUnknown
  it "keeps both pieces of a known run known when it is cut" $ do
    let (known, histK) = play w (carve <> [Remove (5, 1, 2)])
        cutK = exchanged w known [(cut, stone)]
    mismatches w cutK (histExchange w histK [(cut, stone)]) `shouldBe` []
    [voidAt w cutK (4, 1, z) | z ← [-1, 1, 2]] `shouldBe` replicate 3 VoidKnown
    classOf w cutK (4, 1, -1) `shouldNotBe` classOf w cutK (4, 1, 1)

pairSpec ∷ Spec
pairSpec = describe "two cells exchanged together" $ do
  let w = openRow
  it "gives the same candidate in either order" $ do
    let a = ((3, 2, 0), stone)
        b = ((4, 2, 0), stone)
    exchangeOn w fresh [a, b] `shouldBe` exchangeOn w fresh [b, a]
  it "resolves a face the two cells share from their final cells" $ do
    let settled = exchanged w fresh [((3, 2, 0), stone), ((4, 2, 0), stone)]
    mismatches w settled (histExchange w (start w) [((3, 2, 0), stone), ((4, 2, 0), stone)]) `shouldBe` []
  it "closes one cell and opens its neighbour as one candidate" $ do
    let w' = sealedRow
        pair = [((4, 2, 0), stone), ((4, 3, 0), air)]
        settled = exchanged w' fresh pair
    mismatches w' settled (histExchange w' (start w') pair) `shouldBe` []
    voidAt w' settled (4, 3, 0) `shouldBe` VoidUnknown
  it "refuses a request that names a tile twice, names none or names three" $ do
    exchangeOn w fresh [((3, 2, 0), stone), ((3, 2, 0), slab)] `shouldBe` Right ExchangeInvalid
    exchangeOn w fresh [] `shouldBe` Right ExchangeInvalid
    exchangeOn w fresh [((3, 2, 0), stone), ((4, 2, 0), stone), ((5, 2, 0), stone)] `shouldBe` Right ExchangeInvalid

boundarySpec ∷ Spec
boundarySpec = describe "the upper boundary" $ do
  let edge = bareWorld (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [])
      top = topEnd - 1
  it "reaches the exterior through an open top and not through a sealed one" $ do
    let opened = exchanged edge fresh [((0, 0, top), air)]
        sealed = exchanged edge fresh [((0, 0, top - 2), air)]
    voidAt edge opened (0, 0, top) `shouldBe` VoidKnown
    voidAt edge sealed (0, 0, top - 2) `shouldBe` VoidUnknown

exposureSpec ∷ Spec
exposureSpec = describe "the solid that borders a closed cell" $ do
  let w = world [PatchSpec 3 2 (-2) 4 shaft]
      closedCell = (3, 2, 0)
      settled = exchanged w fresh [(closedCell, stone)]
  it "is known against a known void, and unknown once the only void that exposed it is filled" $ do
    solidAt w fresh (4, 2, 0) `shouldBe` SolidKnown
    solidAt w settled (4, 2, 0) `shouldBe` SolidUnknown
  it "stays known where another known void still exposes it" $ do
    solidAt w settled (4, 2, 1) `shouldBe` SolidKnown
  it "keeps a part cut off from the sky known, in a class of its own" $ do
    let hist = histExchange w (start w) [((3, 2, 1), stone)]
        cutOff = exchanged w fresh [((3, 2, 1), stone)]
    mismatches w cutOff hist `shouldBe` []
    [voidAt w cutOff (3, 2, z) | z ← [-2, 0, 2]] `shouldBe` replicate 3 VoidKnown
    classOf w cutOff (3, 2, -2) `shouldNotBe` classOf w cutOff (3, 2, 2)

revisionSpec ∷ Spec
revisionSpec = describe "the revision rule" $ do
  let w = openRow
  it "changes nothing, and advances nothing, when every final cell is the cell the model holds" $ do
    exchangeOn w fresh [((4, 2, 0), air)] `shouldBe` Right ExchangeUnchanged
    let closed = exchanged w fresh [((4, 2, 0), stone)]
    exchangeOn w closed [((4, 2, 0), stone)] `shouldBe` Right ExchangeUnchanged
  it "advances content once for a change of material alone and no knowledge" $ do
    let closed = exchanged w fresh [((4, 2, 0), stone)]
        (next, candidate) = exchange w closed [((4, 2, 0), slab)]
    (candidateTerrain candidate, candidateKnowledge candidate) `shouldBe` (True, False)
    authContent (authorityOf next) `shouldBe` Revision 2
    voidAt w next (6, 2, 0) `shouldBe` VoidKnown
  it "advances knowledge when void becomes known that was not" $ do
    let g = gapRow
        (_, opening) = exchange g fresh [((4, 2, 0), air)]
    (candidateTerrain opening, candidateKnowledge opening) `shouldBe` (True, True)

boundedSpec ∷ Spec
boundedSpec = describe "a cut through space of huge extent" $ do
  let reads' depth = let t = snd (stageReplacementTraced (wEnv w) (retainedHeader fresh) (retainedProvider fresh) (allowance (wEnv w)) [(mustTile 2 2 (negate (depth `div` 2)), stone)]) in (length (traceRecords t), length (traceFloors t), length (traceOrdered t))
        where
          w = longShaft depth
      closed depth = exchanged (longShaft depth) fresh [((2, 2, negate (depth `div` 2)), stone)]
  it "is charged the same whatever the extent" $ do
    reads' 1000000000000 `shouldBe` reads' 1000
    let figures depth = case exchangeOn (longShaft depth) fresh [((2, 2, negate (depth `div` 2)), stone)] of
          Right (ExchangeStaged c) → (reportWrites (candidateReport c), reportUpdates (candidateReport c), length (candidateWrites c))
          other → error (show other)
    figures 1000000000000 `shouldBe` figures 1000
  it "gives the part under the joined end the knowledge of the end and the rest none" $ do
    let w = longShaft 1000000000000
        done = drain w (removeAt w (closed 1000000000000) (2, 3, -3))
    voidAt w done (2, 2, -3) `shouldBe` VoidKnown
    voidAt w done (2, 2, negate 500000000000 + 1) `shouldBe` VoidKnown
    voidAt w done (2, 2, negate 500000000000 - 1) `shouldBe` VoidUnknown
    voidAt w done (2, 2, negate 1000000000000) `shouldBe` VoidUnknown

regionSpec ∷ Spec
regionSpec = describe "a region's knowledge" $ do
  let w = sealedRow
      cut = exchanged w fresh [((4, 2, 0), stone)]
      done = removeAt w cut (1, 3, 0)
      (carved, _) = play rock [Remove (4, 1, 1), Remove (4, 1, 2), Swap [((4, 1, 2), slab)]]
  it "equals the answer of every cell, with a cut component and with exact runs" $ do
    regionMismatches w cut (RegionCoord 0 0 0) `shouldBe` []
    regionMismatches w done (RegionCoord 0 0 0) `shouldBe` []
    regionMismatches rock carved (RegionCoord 0 0 0) `shouldBe` []

renewalSpec ∷ Spec
renewalSpec = describe "a void made again where one was closed" $ do
  let w = rock
  it "is unknown and a class of its own when a removal makes it again in sealed space" $ do
    let known = fst (play w [Remove (4, 1, 2), Remove (5, 1, 2)])
        closed = exchanged w (exchanged w known [((4, 1, 2), stone)]) [((5, 1, 2), stone)]
        carved = removeAt w closed (4, 1, 2)
    voidAt w known (4, 1, 2) `shouldBe` VoidKnown
    voidAt w (drain w carved) (4, 1, 2) `shouldBe` VoidUnknown
    let (ret, hist) = play w [Remove (4, 1, 2), Remove (5, 1, 2), Swap [((4, 1, 2), stone)], Swap [((5, 1, 2), stone)], Remove (4, 1, 2)]
    mismatches w ret hist `shouldBe` []
  it "is unknown and a class of its own when a narrowing makes it again in sealed space" $ do
    let steps = [Remove (4, 1, 2), Remove (5, 1, 2), Swap [((4, 1, 2), stone)], Swap [((5, 1, 2), stone)], Narrow (4, 1, 2) (maskOf 7)]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
    voidAt w ret (4, 1, 2) `shouldBe` VoidUnknown
  it "keeps a restored source cell's class apart from the void that was made over it" $ do
    let open' = world [PatchSpec 4 2 0 1 shaft]
        steps = [Swap [((4, 2, 0), cornerOf stone 7)], Remove (4, 2, 1), Remove (4, 2, 2), Remove (4, 2, 3), Swap [((4, 2, 0), air)]]
        (ret, hist) = play open' steps
    mismatches open' ret hist `shouldBe` []

replaySpec ∷ Spec
replaySpec = describe "replay from the records and the immutable source" $ do
  let w = sealedRow
      cut = exchanged w fresh [((4, 2, 0), stone)]
      done = drain w (removeAt w cut (1, 3, 0))
      rebuilt ret = retainedFromRecords (retainedHeader ret) (retainedRecords ret)
  it "rebuilds the same state after the closure and the work after it, with the same answers" $ do
    forM' [cut, done, exchanged w done [((4, 2, 0), air)]] $ \ret →
      case rebuilt ret of
        Left e → expectationFailure (show e)
        Right again → do
          retainedRecords again `shouldBe` retainedRecords ret
          [voidAt w again (x, 2, 0) | x ← [1 .. 7]] `shouldBe` [voidAt w ret (x, 2, 0) | x ← [1 .. 7]]
          [classOf w again (x, 2, 0) | x ← [1 .. 7]] `shouldBe` [classOf w ret (x, 2, 0) | x ← [1 .. 7]]
          pendingObligations (retainedHeader again) `shouldBe` pendingObligations (retainedHeader ret)
  it "refuses a class the header has not allocated, a piece off its grid and a record of the wrong kind" $ do
    let h = retainedHeader cut
        records = retainedRecords cut
        forged = [(k, v) | (k, v) ← records, not (isLink k)]
        isLink (KeyLink (ClassNode _)) = True
        isLink _ = False
    rebuilt cut `shouldSatisfy` isRight'
    retainedFromRecords h {hNextClass = 0} records `shouldSatisfy` isLeft'
    retainedFromRecords h forged `shouldSatisfy` isLeft'
    retainedFromRecords h ((KeyMember (columnOf 4 2) 0 5, RecRun 6) : records) `shouldSatisfy` isLeft'
  it "refuses an exact run that holds air and a membership overlapping another" $ do
    let h = retainedHeader cut
        col = columnOf 4 2
        node = ClassNode 0
        base = [(KeyLink node, RecRoot (Root 1 False))]
    retainedFromRecords h {hNextClass = 1, hBytes = 0} [(KeyRun col 0, RecExactRun 1 Air)] `shouldSatisfy` isLeft'
    retainedFromRecords h {hNextClass = 1} (base <> [(KeyMember col 0 0, RecMember 4 node), (KeyMember col 0 2, RecMember 6 node)]) `shouldSatisfy` isLeft'
  where
    isLeft' = either (const True) (const False)
    isRight' = either (const False) (const True)

stepsSpec ∷ Spec
stepsSpec = describe "private steps" $ do
  let w = sealedRow
      entries = [(mustTile 4 2 0, stone)]
      big = allowance (wEnv w)
      small = big {allowWrites = 4, allowReads = 16}
      candidateOf allow = case stageReplacement (wEnv w) (retainedHeader fresh) (retainedProvider fresh) allow entries of
        Right (ExchangeStaged c) → c
        other → error (show other)
  it "complete to the same candidate whatever the size of a step" $ do
    candidateWrites (candidateOf small) `shouldBe` candidateWrites (candidateOf big)
    candidateNext (candidateOf small) `shouldBe` candidateNext (candidateOf big)
  it "complete a many-piece cut to the same candidate whatever the size of a step" $ do
    let r = rampWorld
        pair = [(mustTile 3 2 5, stone), (mustTile 3 2 9, stone)]
        run allow = case stageReplacement (wEnv r) (retainedHeader fresh) (retainedProvider fresh) allow pair of
          Right (ExchangeStaged c) → c
          other → error (show other)
    candidateWrites (run small) `shouldBe` candidateWrites (run big)
    candidateNext (run small) `shouldBe` candidateNext (run big)
  it "report the figures an unfundable first primitive needed, and stage nothing" $ do
    case stageReplacement (wEnv w) (retainedHeader fresh) (retainedProvider fresh) big {allowReads = 0} entries of
      Left (CapacityBlocked CapacityReads needed available) → (needed > 0, available) `shouldBe` (True, 0)
      other → expectationFailure (show other)
    case stageReplacement (wEnv w) (retainedHeader fresh) (retainedProvider fresh) big {allowWrites = 0} entries of
      Left (CapacityBlocked CapacityWrites needed available) → (needed, available) `shouldBe` (1, 0)
      other → expectationFailure (show other)
  it "suspend on a record the provider has not supplied, and hold what they had" $ do
    let withheld = unorderedProvider (\k → Unavailable k) (\c z → Unavailable (KeyRun c z))
    case stageReplacement (wEnv w) (retainedHeader fresh) withheld big entries of
      Right (ExchangeSuspended _) → pure ()
      other → expectationFailure (show other)
  it "leave the base readable and unchanged when a preparation is dropped" $ do
    case beginReplacement (wEnv w) (retainedHeader fresh) entries of
      PreparedProgress p → case stepReplacement (wEnv w) (retainedHeader fresh) (retainedProvider fresh) big {allowWrites = 3} p of
        Right (PreparedProgress _) → (retainedRecords fresh, retainedHeader fresh) `shouldBe` ([], retainedHeader fresh)
        other → expectationFailure (show other)
      other → expectationFailure (show other)

forM' ∷ [a] → (a → Expectation) → Expectation
forM' xs f = mapM_ f xs

columnOf ∷ Integer → Integer → Column
columnOf x y = either (error . show) id (mkColumn x y)

-- | Every cell of a region whose compressed answer differs from 'queryCell'.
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
          want = either (const Nothing) Just (observedValue (queryCell (wEnv w) provider tile))
    , got /= want || got == Nothing
    ]
  where
    provider = retainedProvider ret
    runs = Map.fromListWith (flip (<>)) [(col, [(lo, hi, v)]) | (KeyRun col lo, record) ← retainedRecords ret, Just (hi, v) ← [valueOf record]]
    valueOf (RecRun hi) = Just (hi, RunTag ReplaceAir)
    valueOf (RecMaskRun hi m) = Just (hi, RunTag (ReplaceMask m))
    valueOf (RecExactRun hi c) = Just (hi, RunExact c)
    valueOf _ = Nothing
    plan = planRegionKnowledgeOf (wEnv w) region (providerLive provider) runs
    answers = [either (error . show) id (observedValue (queryCell (wEnv w) provider tile)) | tile ← planTiles plan]
    assembled = assembleRegionKnowledge plan answers

-- | A layer of closed ramps from level 0 to 16, stacked one per level, under a layer of stone and the sky from level 20, with a
-- shaft through the ramps at (3, 2): the shaft joins the levels of the layer into one class.
rampWorld ∷ World
rampWorld =
  worldOf
    ( Scene
        "ramps"
        ( SourceSpec
            ["stone", "slab"]
            [LayerSpec Nothing (Just 0) "stone" 0, LayerSpec (Just 0) (Just 16) "slab" 1, LayerSpec (Just 16) (Just 20) "stone" 0]
            [PatchSpec 3 2 0 16 shaft]
        )
        (Window (2, 6) (1, 4) (-1, 23))
        (Just 20)
    )

-- | A sealed shaft of the given depth and one from the sky beside its top.
longShaft ∷ Integer → World
longShaft depth =
  bareWorld
    ( SourceSpec
        ["stone", "slab"]
        [LayerSpec Nothing (Just 4) "stone" 0]
        [PatchSpec 2 2 (negate depth) (-2) shaft, PatchSpec 2 3 (-2) 4 shaft]
    )

-- | Every history of up to three steps over a small alphabet of closures, restorations and joins, played against the oracle:
-- after the last step the model, drained, holds what the oracle's flood holds, whatever the order.
historySpec ∷ Spec
historySpec = describe "every short history" $ do
  let sealedAlphabet = [Swap [((x, 2, 0), c)] | x ← [3, 4, 6], c ← [stone, air]] <> [Remove (1, 3, 0), Remove (2, 3, 0), Remove (4, 2, 0), Remove (6, 2, 0), Swap [((7, 4, 0), slab)]]
      histories alphabet = concat [sequence (replicate n alphabet) | n ← [1 .. 3]]
  it "keeps a sealed row's knowledge and classes equal to the flood's" $ do
    let w = sealedRow
        failures = [(h, m) | h ← histories sealedAlphabet, let (ret, hist) = play w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 failures `shouldBe` []
  it "keeps a carved shaft's knowledge and classes equal to the flood's" $ do
    let w = rock
        alphabet = [Remove (4, 1, z) | z ← [-1, 0, 1, 2]] <> [Swap [((4, 1, z), c)] | z ← [0, 1], c ← [stone, air]] <> [Remove (5, 1, 2)] <> [Narrow (4, 1, z) (maskOf 7) | z ← [0, 1]] <> [Swap [((4, 1, z), cornerOf stone 7)] | z ← [0, 1]] <> [Swap [((4, 1, 0), slab)]]
        failures = [(h, m) | h ← histories alphabet, let (ret, hist) = play w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 failures `shouldBe` []
  it "keeps a shaft through stacked ramps equal to the flood's: the levels the shaft joins stay joined through the part still joined to it" $ do
    let w = rampWorld
        alphabet = [Swap [((3, 2, z), c)] | z ← [4, 9], c ← [stone, air]] <> [Remove (3, 2, z) | z ← [16, 17, 18, 19]] <> [Swap [((4, 2, 6), stone)], Remove (4, 2, 9)]
          <> [Swap [((3, 2, a), stone), ((3, 2, b), c)] | (a, b) ← [(5, 6), (9, 10), (5, 9)], c ← [stone, air]]
        failures = [(h, m) | n ← [1, 2], h ← sequence (replicate n alphabet), let (ret, hist) = play w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 failures `shouldBe` []
  it "keeps a ramp column beside a shaft and a carved column equal to the flood's" $ do
    let w = worldOf (Scene "ramp column" (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 3 2 0 16 shaft, PatchSpec 4 2 0 16 (SpecSolid "stone" 1)]) (Window (2, 6) (1, 4) (-1, 17)) Nothing)
        alphabet = [Swap [((3, 2, z), c)] | z ← [4, 8, 12], c ← [stone, air]] <> [Remove (5, 2, z) | z ← [5, 8, 11]] <> [Swap [((5, 2, z), stone)] | z ← [5, 8]] <> [Remove (4, 2, 8)]
        failures run = [(h, m) | h ← histories alphabet, let (ret, hist) = run w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 (failures play) `shouldBe` []
  it "keeps narrowed levels beside a sky shaft equal to the flood's" $ do
    let w = world [PatchSpec 5 2 (-2) 4 shaft]
        alphabet = [Narrow (4, 2, z) (maskOf 11) | z ← [0, 1, 2]] <> [Swap [((5, 2, z), stone)] | z ← [0, 1]] <> [Swap [((4, 2, z), stone)] | z ← [0, 2]] <> [Swap [((4, 2, 1), air)]]
        failures run = [(h, m) | h ← histories alphabet, let (ret, hist) = run w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 (failures play) `shouldBe` []
  it "keeps an open row's knowledge and classes equal to the flood's" $ do
    let w = openRow
        alphabet = [Swap [((x, 2, 0), c)] | x ← [3, 4, 5], c ← [stone, air]] <> [Remove (4, 3, 0), Remove (4, 2, 0), Remove (3, 2, 0), Swap [((7, 4, 0), slab)]]
        failures = [(h, m) | h ← histories alphabet, let (ret, hist) = play w h, let m = mismatches w (drain w ret) hist, not (null m)]
    take 3 failures `shouldBe` []


-- ---------------------------------------------------------------------------
-- Small helpers

maskOf ∷ Int → CornerMask
maskOf = either (error . show) id . mkCornerMask

cornerOf ∷ Cell → Int → Cell
cornerOf cell m = case cell of
  Solid material _ → CornerSolid material (maskOf m)
  CornerSolid material _ → CornerSolid material (maskOf m)
  Air → error "air has no material"

reviewSpec ∷ Spec
reviewSpec = describe "states a review reached" $ do
  it "restores a cell between three filled neighbours as an unknown void of its own" $ do
    let (ret, hist) = play openRow [Swap [((3, 2, 0), stone)], Swap [((5, 2, 0), stone)], Swap [((4, 2, 0), stone)], Remove (4, 2, 0)]
    voidAt openRow ret (4, 2, 0) `shouldBe` VoidUnknown
    mismatches openRow ret hist `shouldBe` []
    pendingObligations (retainedHeader ret) `shouldBe` 0
    replays ret
  it "keeps a pending inspection and an unknown void when only the material of a narrowed cell changes" $ do
    let edge = bareWorld (SourceSpec ["stone", "slab"] [LayerSpec Nothing Nothing "stone" 0] [])
        c = (0, 0, topEnd - 1)
        narrowed = case stageNarrowing (wEnv edge) (retainedHeader fresh) (retainedProvider fresh) (allowance (wEnv edge)) (mustTile 0 0 (topEnd - 1)) (maskOf 7) of
          Right (NarrowStaged cand) → applied cand fresh
          other → error (show other)
        swapped = exchanged edge narrowed [(c, cornerOf slab 7)]
    voidAt edge swapped c `shouldBe` voidAt edge narrowed c
    pendingObligations (retainedHeader swapped) `shouldBe` pendingObligations (retainedHeader narrowed)
  it "gives a renewed void of a retained full block a class of its own" $ do
    let w = rock
        c = (4, 1, 0)
        once = removeAt w fresh c
        again = removeAt w (exchanged w once [(c, slab)]) c
    classOf w again c `shouldNotBe` classOf w once c
    replays again
  it "stages the same edit through the record map and through the retained value once the last rebuilt class is closed again" $ do
    let w = rock
        opened = exchanged w fresh [((4, 1, 0), air)]
        closed = exchanged w opened [((4, 1, 0), cornerOf stone 15)]
        viaMap = recordProvider (retainedHeader closed) (Map.fromList (retainedRecords closed))
        stageVia p = case stageRemoval (wEnv w) (retainedHeader closed) p (allowance (wEnv w)) (mustTile 2 1 0) of
          Right (Staged cand) → retainedRecords (applied cand closed)
          other → error (show other)
    stageVia viaMap `shouldBe` stageVia (retainedProvider closed)
  it "refuses a class allocation past the last identity and takes the last one" $ do
    let w = rock
        header' n = (retainedHeader fresh) {hNextClass = n}
        at n = either (error . show) id (retainedFromRecords (header' n) [])
        atMax = at maxBound
        isStaged = \r → case r of Right (Staged _) → True; _ → False
    isStaged (stageRemoval (wEnv w) (retainedHeader atMax) (retainedProvider atMax) (allowance (wEnv w)) (mustTile 4 1 0)) `shouldBe` False
    let almost = at (maxBound - 1)
    isStaged (stageRemoval (wEnv w) (retainedHeader almost) (retainedProvider almost) (allowance (wEnv w)) (mustTile 4 1 0)) `shouldBe` True
  it "refuses a membership over a full block, with the bytes right" $ do
    let w = sealedRow
        cut = exchanged w fresh [((4, 2, 0), stone)]
        h = retainedHeader cut
        records = retainedRecords cut
        classNode = case [n | (_, RecMember _ n) ← records] of n : _ → n; [] → ClassNode 0
        rs = Map.toList (Map.fromList ((KeyMember (columnOf 4 2) 0 0, RecMember 1 classNode) : records))
    retainedFromRecords (h {hBytes = sum [entryBytes k r | (k, r) ← rs]}) rs `shouldSatisfy` either (const True) (const False)
  it "reports the reads and the peak scratch of the step that finishes a replacement" $ do
    let w = sealedRow
        (_, cand) = exchange w fresh [((4, 2, 0), stone)]
        report = candidateReport cand
    (reportReads report > 0, reportAttemptedReads report >= reportReads report, reportScratchBytes report > 0) `shouldBe` (True, True, True)
  it "reports a consumed marker the head passes as no second retirement" $ do
    let w2 = rock
        isolated = removeAt w2 fresh (7, 3, 0)
        both = removeAt w2 isolated (4, 1, 2)
        second = exchanged w2 both [((4, 1, 2), stone)]
        retiredBy ret = case stepDiscovery (wEnv w2) (retainedHeader ret) (retainedProvider ret) (allowance (wEnv w2)) of
          Right (Progress c _) → reportRetired (candidateReport c) + retiredBy (applied c ret)
          _ → 0
    retiredBy second `shouldBe` fromIntegral (pendingObligations (retainedHeader second))
  it "counts every deletion of a candidate in its payload" $ do
    let w = rock
        (opened, _) = exchange w fresh [((4, 1, 0), cornerOf stone 1)]
        (_, closing) = exchange w opened [((4, 1, 0), stone)]
    reportDeltaBytes (candidateReport closing) `shouldSatisfy` (>= 128 + 3 * 48)
  it "refuses a membership over a tagged full block and a chain that ends in a family template" $ do
    let w = sealedRow
        cut = exchanged w fresh [((4, 2, 0), stone)]
        h = retainedHeader cut
        records = retainedRecords cut
        classNode = case [n | (_, RecMember _ n) ← records] of n : _ → n; [] → ClassNode 0
        forge h' extra = let rs = Map.toList (Map.fromList (extra <> records)) in retainedFromRecords (h' {hBytes = sum [entryBytes k r | (k, r) ← rs]}) rs
        col = columnOf 6 2
    forge h [(KeyRun col 0, RecMaskRun 1 (maskOf 15)), (KeyMember col 0 0, RecMember 1 classNode)] `shouldSatisfy` either (const True) (const False)
    forge h [(KeyRun col 0, RecMaskRun 1 (maskOf 7)), (KeyMember col 0 0, RecMember 1 classNode)] `shouldSatisfy` either (const False) (const True)
    forge (h {hNextClass = hNextClass h + 2})
      [ (KeyRun col 0, RecRun 1)
      , (KeyMember col 0 0, RecMember 1 (ClassNode (hNextClass h)))
      , (KeyLink (ClassNode (hNextClass h)), RecChild (ClassNode (hNextClass h + 1)))
      , (KeyLink (ClassNode (hNextClass h + 1)), RecFamily 4 False)
      ]
      `shouldSatisfy` either (const True) (const False)
  it "traces the calls the provider was asked, and not the records its floor answers filled in" $ do
    let w = rock
        narrowed = case stageNarrowing (wEnv w) (retainedHeader fresh) (retainedProvider fresh) (allowance (wEnv w)) (mustTile 4 1 0) (maskOf 7) of
          Right (NarrowStaged c) → applied c fresh
          other → error (show other)
        (_, tr) = stageReplacementTraced (wEnv w) (retainedHeader narrowed) (retainedProvider narrowed) (allowance (wEnv w)) [(mustTile 4 1 0, cornerOf stone 7)]
    [k | (k@(KeyRun _ _), _) ← traceRecords tr] `shouldBe` []
    length (traceFloors tr) `shouldSatisfy` (>= 1)
  it "reports the reads of a replacement the same whatever the size of its steps" $ do
    let w = sealedRow
        run allow = case stageReplacementTraced (wEnv w) (retainedHeader fresh) (retainedProvider fresh) allow [(mustTile 4 2 0, stone)] of
          (Right (ExchangeStaged c), tr) → (reportReads (candidateReport c), length (traceRecords tr) + length (traceFloors tr) + length (traceOrdered tr))
          other → error (show other)
        big = allowance (wEnv w)
    fst (run big {allowReads = 50, allowWrites = 50}) `shouldBe` snd (run big {allowReads = 50, allowWrites = 50})
    fst (run big {allowReads = 1, allowWrites = 1}) `shouldBe` snd (run big {allowReads = 1, allowWrites = 1})
    -- the private working records go to the backing and are charged as writes of the step that wrote them: a step's scratch is its own
    let scratch allow = case stageReplacement (wEnv w) (retainedHeader fresh) (retainedProvider fresh) allow [(mustTile 4 2 0, stone)] of
          Right (ExchangeStaged c) → reportScratchBytes (candidateReport c)
          other → error (show other)
    scratch big {allowReads = 1, allowWrites = 1} `shouldSatisfy` (> 0)
    scratch big {allowReads = 1, allowWrites = 1} `shouldSatisfy` (<= scratch big)
  it "makes a mask-11 void over a sealed known mask-14 cavity a new unknown space, not a survivor of the cavity" $ do
    let w = world (caveRow 2 0 1 3 <> [PatchSpec 1 2 1 4 shaft, PatchSpec 4 2 0 1 (SpecCorner "stone" 14)])
        (ret, hist) = play w [Swap [((3, 2, 0), stone)], Swap [((4, 2, 0), cornerOf stone 11)]]
        (sealedFirst, _) = play w [Swap [((3, 2, 0), stone)]]
        (_, reshape) = exchange w sealedFirst [((4, 2, 0), cornerOf stone 11)]
        cavity = maybe (error "no component") id (keyAt (compiled (sceneSpec (wScene w))) (4, 2, 0))
    voidAt w sealedFirst (4, 2, 0) `shouldBe` VoidKnown
    mismatches w ret hist `shouldBe` []
    voidAt w ret (4, 2, 0) `shouldBe` VoidUnknown
    -- the cavity is no survivor of its component: the component's one part is the chamber still joined to the sky, and the new void is
    -- no part of it
    fmap (map Just) (observedValue (queryComponentParts (wEnv w) (retainedProvider ret) cavity)) `shouldBe` Right [classOf w ret (2, 2, 0)]
    classOf w ret (4, 2, 0) `shouldNotBe` classOf w ret (2, 2, 0)
    observedValue (queryComponentKnown (wEnv w) (retainedProvider ret) cavity) `shouldBe` Right True
    -- the knowledge it lost is no advance, and the unknown void it holds has its inspection waiting
    candidateKnowledge reshape `shouldBe` False
    pendingObligations (retainedHeader ret) `shouldBe` 0
    replays ret
  it "lists the void of a restored one-cell source cavity as a part of its component" $ do
    let edge = bareWorld (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 0 0 (topEnd - 1) topEnd shaft])
        key = maybe (error "no component") id (keyAt (compiled (sceneSpec (wScene edge))) (0, 0, topEnd - 1))
        (ret, hist) = play edge [Swap [((0, 0, topEnd - 1), stone)], Remove (0, 0, topEnd - 1)]
    voidAt edge ret (0, 0, topEnd - 1) `shouldBe` VoidKnown
    observedValue (queryComponentKnown (wEnv edge) (retainedProvider ret) key) `shouldBe` Right True
    fmap length (observedValue (queryComponentParts (wEnv edge) (retainedProvider ret) key)) `shouldBe` Right 1
    mismatches edge ret hist `shouldBe` []
  it "keeps an untouched shaft's levels in one class when a cut is added beside it" $ do
    let w = world (caveRow 2 0 1 4 <> [PatchSpec 1 2 1 4 shaft, PatchSpec 4 2 1 4 shaft])
        (ret, hist) = play w [Swap [((2, 2, 0), stone)], Swap [((4, 2, 2), stone)]]
        westClasses = [classOf w ret (1, 2, z) | z ← [0 .. 3]]
    length (Set.toList (Set.fromList westClasses)) `shouldBe` 1
    mismatches w ret hist `shouldBe` []
    replays ret
  it "keeps a known source ramp known and replayable through a change of its material and back" $ do
    let edge = bareWorld (SourceSpec ["stone", "slab"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 0 0 (topEnd - 1) topEnd (SpecSolid "stone" 1)])
        c = (0, 0, topEnd - 1)
        (ret, hist) = play edge [Swap [(c, cellOf "slab" 1)]]
        (full, hist2) = play edge [Swap [(c, stone)], Swap [(c, cellOf "slab" 1)], Swap [(c, cellOf "stone" 1)]]
    voidAt edge ret c `shouldBe` VoidKnown
    pendingObligations (retainedHeader ret) `shouldBe` 0
    mismatches edge ret hist `shouldBe` []
    voidAt edge full c `shouldBe` VoidKnown
    mismatches edge full hist2 `shouldBe` []
    replays full
  it "keeps the one known level of a narrowed run known when the run is cut elsewhere" $ do
    let w = rock
        narrowAll = [Narrow (4, 1, z) (maskOf 11) | z ← [0 .. 8]]
        (sealed, hist1) = play w (narrowAll <> [Swap [((5, 1, 4), stone)]])
        (ret, hist) = play w (narrowAll <> [Swap [((5, 1, 4), stone)], Swap [((4, 1, 8), stone)]])
    voidAt w sealed (4, 1, 4) `shouldBe` VoidKnown
    mismatches w sealed hist1 `shouldBe` []
    voidAt w ret (4, 1, 4) `shouldBe` VoidKnown
    mismatches w ret hist `shouldBe` []
  it "keeps the unfinished work of a level of a narrowed run that does not open into the level that was restored" $ do
    let w = rock
        both = foldl (\r z → case stageNarrowing (wEnv w) (retainedHeader r) (retainedProvider r) (allowance (wEnv w)) (mustTile 4 1 z) (maskOf 11) of Right (NarrowStaged c) → applied c r; other → error (show other)) fresh [0, 1]
        restored = exchanged w both [((4, 1, 1), stone)]
        state ret n = observedValue (queryObligation (wEnv w) (retainedHeader ret) (retainedProvider ret) n)
    state both 0 `shouldBe` Right (Just Unseen)
    state restored 0 `shouldBe` Right (Just Unseen)
  it "describes the boundary of the known parts of a component a replacement cut, page by page" $ do
    let faceCells = map boundaryCells
        pagesOf w ret key = go boundaryStart (100 ∷ Int)
          where
            go _ 0 = error "boundary paging did not finish"
            go from fuel = case observedValue (queryKnownBoundary (wEnv w) (retainedProvider ret) key from) of
              Right (Just page) → pageFaces page <> maybe [] (\next → go next (fuel - 1)) (pageNext page)
              other → error (show (const () <$> Just other))
        keyOf w = maybe (error "no component") id (keyAt (compiled (sceneSpec (wScene w))) (1, 2, 0))
        xs faces = [(rangeXLo r, rangeXHi r) | r ← faceCells faces]
        open' = openRow
        (twoKnown, _) = play open' [Swap [((4, 2, 0), stone)]]
        sealed' = sealedRow
        (mixed, _) = play sealed' [Swap [((4, 2, 0), stone)], Remove (1, 3, 0)]
        (neitherKnown, _) = play sealed' [Swap [((4, 2, 0), stone)]]
        both = pagesOf open' twoKnown (keyOf open')
        west = pagesOf sealed' mixed (keyOf sealed')
    -- two known chambers: faces of both, none inside the filled cell, and the filled cell is what lies across the faces beside it
    both `shouldSatisfy` (not . null)
    [(a, b) | (a, b) ← xs both, a < 4 && b > 4] `shouldBe` []
    any (\f → case boundaryAcross f of AcrossTiles r AcrossSolid → rangeXLo r == 4; _ → False) both `shouldBe` True
    any (\(a, _) → a >= 5) (xs both) `shouldBe` True
    -- one known chamber and one that is not: only the known one is described
    west `shouldSatisfy` (not . null)
    all (\(_, b) → b <= 4) (xs west) `shouldBe` True
    pagesOf sealed' neitherKnown (keyOf sealed') `shouldBe` []
  it "keeps a level known after the opening that made it known is sealed, and when the end of its mask run is filled" $ do
    let w = rock
        steps = [Narrow (4, 1, z) (maskOf 11) | z ← [0, 1, 2]] <> [Remove (5, 1, 2), Swap [((5, 1, 2), stone)], Swap [((4, 1, 0), stone)]]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
  it "includes the run before a neighbour's scan when it ends inside it" $ do
    let w = world [PatchSpec 5 1 (-1) 4 shaft]
        steps = [Swap [((5, 1, -1), stone), ((5, 1, 0), stone)]] <> [Remove (4, 1, z) | z ← [0, 1, 2]] <> [Swap [((4, 1, 1), stone)]]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
  it "keeps the pending discovery of one chamber when another chamber's edit is made" $ do
    let w = sealedRow
        closed = exchanged w fresh [((4, 2, 0), stone)]
        opened = removeAt w closed (1, 3, 0)
        east = exchanged w opened [((6, 2, 0), stone)]
    pendingObligations (retainedHeader east) `shouldBe` pendingObligations (retainedHeader opened)
    voidAt w east (2, 2, 0) `shouldBe` VoidUnknown
    let (ret, hist) = play w [Swap [((4, 2, 0), stone)], Remove (1, 3, 0), Swap [((6, 2, 0), stone)]]
    mismatches w ret hist `shouldBe` []
  it "consumes only the obligations a rebuild settled: a distant material change leaves a pending passage pending" $ do
    let w = openRow
        reopened = removeAt w (exchanged w fresh [((4, 2, 0), stone)]) (4, 2, 0)
        distant = exchanged w reopened [((7, 4, 0), slab)]
    pendingObligations (retainedHeader distant) `shouldBe` pendingObligations (retainedHeader reopened)
    mismatches w (drain w distant) (histExchange w (histRemove w (histExchange w (start w) [((4, 2, 0), stone)]) (4, 2, 0)) [((7, 4, 0), slab)]) `shouldBe` []
  it "answers the whole-component readers for a component whose one cell became an edited cell" $ do
    let edge = bareWorld (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 0 0 (topEnd - 1) topEnd shaft])
        key = maybe (error "no component") id (keyAt (compiled (sceneSpec (wScene edge))) (0, 0, topEnd - 1))
        changed = exchanged edge fresh [((0, 0, topEnd - 1), cornerOf stone 7)]
    observedValue (queryComponentKnown (wEnv edge) (retainedProvider changed) key) `shouldBe` Right True
    fmap length (observedValue (queryComponentParts (wEnv edge) (retainedProvider changed) key)) `shouldBe` Right 1
  it "drains and replays an ordinary removal of a cell a replacement filled in source air" $ do
    let w = openRow
        (ret, hist) = play w [Swap [((4, 2, 0), stone)], Remove (4, 2, 0)]
    mismatches w ret hist `shouldBe` []
    pendingObligations (retainedHeader ret) `shouldBe` 0
    replays ret
  it "splits the membership of a rebuilt run whole at either end and in the middle" $ do
    let w = rock
        three = [Swap [((4, 1, -1), cornerOf stone 1), ((4, 1, 0), cornerOf stone 1)], Swap [((4, 1, 1), cornerOf stone 1)]]
    forM' [(4, 1, -1), (4, 1, 0), (4, 1, 1)] $ \cell → do
      let (ret, hist) = play w (three <> [Remove cell])
      mismatches w ret hist `shouldBe` []
      replays ret
  it "advances knowledge when a narrowing widens a rebuilt known void, and when a replacement uncovers solid under a known one" $ do
    let w = world [PatchSpec 3 2 (-2) 4 shaft]
        (known, _) = play w [Swap [((3, 2, 0), cornerOf stone 7)]]
    case stageNarrowing (wEnv w) (retainedHeader known) (retainedProvider known) (allowance (wEnv w)) (mustTile 3 2 0) (maskOf 3) of
      Right (NarrowStaged c) → candidateKnowledge c `shouldBe` True
      other → expectationFailure (show other)
    let (_, widened) = exchange w known [((3, 2, 0), air)]
        (full, _) = play w [Swap [((3, 2, 0), air)]]
        (_, filled) = exchange w full [((3, 2, 0), cornerOf stone 7)]
    candidateKnowledge widened `shouldBe` True
    candidateKnowledge filled `shouldBe` False
  it "neither rebuilds nor advances anything when only the material of a block beside a pending removal changes" $ do
    let w = gapRow
        queued = removeAt w fresh (4, 2, 0)
        (next, candidate) = exchange w queued [((4, 3, 0), slab)]
    (candidateTerrain candidate, candidateKnowledge candidate) `shouldBe` (True, False)
    pendingObligations (retainedHeader next) `shouldBe` pendingObligations (retainedHeader queued)
    authKnowledge (authorityOf next) `shouldBe` authKnowledge (authorityOf queued)
  it "leaves a source component with no cell unknown to every whole-component reader" $ do
    let edge = bareWorld (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 0 0 (topEnd - 1) topEnd shaft])
        key = maybe (error "no component") id (keyAt (compiled (sceneSpec (wScene edge))) (0, 0, topEnd - 1))
        prov ret = retainedProvider ret
        filled = exchanged edge fresh [((0, 0, topEnd - 1), stone)]
    observedValue (queryComponentKnown (wEnv edge) (prov fresh) key) `shouldBe` Right True
    observedValue (queryComponentKnown (wEnv edge) (prov filled) key) `shouldBe` Right False
    observedValue (queryComponentParts (wEnv edge) (prov filled) key) `shouldBe` Right []
  it "joins every level of a shaft carved through stacked ramps, then cuts it, as the flood does" $ do
    let w = rampNoShaft
        steps = [Remove (3, 2, z) | z ← [0 .. 19]] <> [Swap [((3, 2, 8), stone)]]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
  it "keeps the levels a shaft no longer joins as classes of their own, one family record whatever the extent" $ do
    let w = rampWorld
        steps = [Swap [((3, 2, z), stone), ((3, 2, z + 1), stone)] | z ← [2, 4 .. 12]]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
    replays ret
  it "tells every answer the provider gave a step, whatever its size, as an independent count of its requests does" $ do
    let w = sealedRow
    calls ← newIORef (0 ∷ Int)
    let counted = countingProvider calls (retainedProvider fresh)
        run allow = stageReplacementTraced (wEnv w) (retainedHeader fresh) counted allow [(mustTile 4 2 0, stone)]
    (outcome, t) ← pure (run (allowance (wEnv w)))
    outcome `shouldSatisfy` (\o → case o of Right (ExchangeStaged _) → True; _ → False)
    n ← readIORef calls
    -- the counting provider counts the exact and floor requests; the ordered ones are the rest of the trace
    n `shouldBe` length (traceRecords t) + length (traceFloors t)
    writeIORef calls 0
    (outcome', t') ← pure (run ((allowance (wEnv w)) {allowReads = 3, allowWrites = 5}))
    outcome' `shouldSatisfy` (\o → case o of Right (ExchangeStaged _) → True; _ → False)
    n' ← readIORef calls
    n' `shouldBe` length (traceRecords t') + length (traceFloors t')
  it "names the figures a live history needs, above those of one with no replacement" $ do
    let w = rock
        live = fst (play w [Swap [((7, 3, 0), stone)], Swap [((7, 3, 0), air)]])
        tiny = (allowance (wEnv w)) {allowReads = 1}
        figure ret = case stageRemoval (wEnv w) (retainedHeader ret) (retainedProvider ret) tiny (mustTile 4 1 2) of
          Left (CapacityBlocked CapacityReads needed _) → needed
          other → error (show other)
    figure live - figure fresh `shouldBe` liveEditReads
  it "gives a void made again at a closed position a new identity in a history that holds a replacement" $ do
    let w = rock
        live = fst (play w [Swap [((7, 3, 0), stone)], Swap [((7, 3, 0), air)]])
        first = removeAt w live (4, 1, 2)
        closed = exchanged w first [((4, 1, 2), stone)]
        again = removeAt w closed (4, 1, 2)
    classOf w first (4, 1, 2) `shouldSatisfy` (/= Nothing)
    classOf w again (4, 1, 2) `shouldSatisfy` (/= Nothing)
    classOf w again (4, 1, 2) `shouldNotBe` classOf w first (4, 1, 2)
    voidAt w (drain w again) (4, 1, 2) `shouldBe` VoidUnknown
  it "keeps the sequence of an obligation a replacement consumed, and issues the next one after it" $ do
    let w = openRow
        queued = removeAt w fresh (4, 3, 0)
        consumed = exchanged w queued [((4, 3, 0), stone)]
        seqState ret n = observedValue (queryObligation (wEnv w) (retainedHeader ret) (retainedProvider ret) n)
        next = removeAt w consumed (3, 3, 0)
    seqState queued 0 `shouldBe` Right (Just Unseen)
    seqState consumed 0 `shouldBe` Right (Just Expanded)
    seqState next 0 `shouldBe` Right (Just Expanded)
    seqState next 1 `shouldBe` Right (Just Unseen)
    -- two obligations of separate spaces: the replacement consumes only the one of the space it touches
    let w2 = rock
        isolated = removeAt w2 fresh (7, 3, 0)
        both = removeAt w2 isolated (4, 1, 2)
        second = exchanged w2 both [((4, 1, 2), stone)]
        seqState2 ret n = observedValue (queryObligation (wEnv w2) (retainedHeader ret) (retainedProvider ret) n)
    seqState2 second 0 `shouldBe` Right (Just Unseen)
    seqState2 second 1 `shouldBe` Right (Just Expanded)
    pendingObligations (retainedHeader (drain w2 second)) `shouldBe` 0
  it "refuses a membership no run holds, a void index the cell lacks and a forged class, each with the bytes right" $ do
    let w = sealedRow
        cut = exchanged w fresh [((4, 2, 0), stone)]
        h = retainedHeader cut
        records = retainedRecords cut
        withBytes rs = h {hBytes = sum [entryBytes k r | (k, r) ← rs]}
        classNode = head' [n | (_, RecMember _ n) ← records]
        head' xs = case xs of x : _ → x; [] → ClassNode 0
        forge extra = let rs = Map.toList (Map.fromList (extra <> records)) in retainedFromRecords (withBytes rs) rs
    forge [(KeyMember (columnOf 7 4) 0 0, RecMember 3 classNode)] `shouldSatisfy` isLeft'
    forge [(KeyMember (columnOf 1 2) 1 0, RecMember 1 classNode)] `shouldSatisfy` isLeft'
    forge [(KeyLink (ClassNode 99), RecRoot (Root 1 True))] `shouldSatisfy` isLeft'
    retainedFromRecords (withBytes records) records `shouldSatisfy` isRight'
  it "answers the same through both providers and refuses a void index the cell lacks" $ do
    let w = sealedRow
        cut = exchanged w fresh [((4, 2, 0), stone)]
        viaRecords = recordProvider (retainedHeader cut) (Map.fromList (retainedRecords cut))
        classVia p c = observedValue (queryClass (wEnv w) p (mustTile 2 2 0) c)
    classVia viaRecords 0 `shouldBe` classVia (retainedProvider cut) 0
    [classVia (retainedProvider cut) i | i ← [1, -1]] `shouldBe` [Right Nothing, Right Nothing]
    let air' = removeAt w fresh (4, 3, 0)
    [observedValue (queryClass (wEnv w) (retainedProvider air') (mustTile 4 3 0) i) | i ← [1, -1]] `shouldBe` [Right Nothing, Right Nothing]
  it "keeps two chambers one class by the first of two routes and parts them by the second, known and unknown" $ do
    forM' [twoRoutes True, twoRoutes False] $ \w → do
      let (first, hist1) = play w [Swap [((4, 2, 0), stone)]]
          (second, hist2) = play w [Swap [((4, 2, 0), stone)], Swap [((4, 3, 0), stone)]]
      mismatches w first hist1 `shouldBe` []
      mismatches w second hist2 `shouldBe` []
      classOf w first (2, 2, 0) `shouldBe` classOf w first (6, 2, 0)
      classOf w second (2, 2, 0) `shouldNotBe` classOf w second (6, 2, 0)
      replays second
  it "keeps an isolated replacement corner's root when a distant ramp is changed and then filled" $ do
    let edge = bareWorld (SourceSpec ["stone", "slab"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 0 0 (topEnd - 1) topEnd (SpecSolid "stone" 1)])
        c = (0, 0, topEnd - 1)
        (ret, _) = play edge [Swap [((2, 2, 0), cornerOf stone 7)], Swap [(c, cellOf "slab" 1)], Swap [(c, stone)]]
    observedValue (queryClass (wEnv edge) (retainedProvider ret) (mustTile 2 2 0) 0) `shouldSatisfy` either (const False) (maybe False (const True))
    replays ret
  it "records a cell restored between filled neighbours in the class it joined, beside sealed space above it" $ do
    let (ret, hist) = play openRow [Swap [((3, 2, 0), stone)], Swap [((5, 2, 0), stone)], Swap [((4, 2, 0), stone)], Remove (4, 2, 1), Remove (4, 2, 0)]
    voidAt openRow ret (4, 2, 0) `shouldBe` VoidUnknown
    voidAt openRow ret (4, 2, 1) `shouldBe` VoidUnknown
    mismatches openRow ret hist `shouldBe` []
    replays ret
  it "keeps a neighbouring column's source ramps apart wherever an earlier closure ended their pieces" $ do
    let w = rampWorld
        steps = [Swap [((3, 2, 8), stone)]] <> [Remove (5, 2, z) | z ← [5 .. 11]] <> [Swap [((5, 2, 8), stone)]]
    forM' [play w steps, playUndrained w steps] $ \(ret, hist) → do
      mismatches w (drain w ret) hist `shouldBe` []
      replays ret
  it "keeps a ramp column's classes apart where a closure of the shaft beside it ended their pieces, and a run removed beside it is cut" $ do
    let w = worldOf (Scene "ramp column" (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [PatchSpec 3 2 0 16 shaft, PatchSpec 4 2 0 16 (SpecSolid "stone" 1)]) (Window (2, 6) (1, 4) (-1, 17)) Nothing)
        steps = [Swap [((3, 2, 8), stone)]] <> [Remove (5, 2, z) | z ← [5 .. 11]] <> [Swap [((5, 2, 8), stone)]]
    forM' [play w steps, playUndrained w steps] $ \(ret, hist) → do
      mismatches w (drain w ret) hist `shouldBe` []
      replays ret
  it "keeps the known level of a rebuilt run known through the seal of its opening and the fill of the run's end" $ do
    let w = world [PatchSpec 5 2 (-2) 4 shaft]
        narrowAll = [Narrow (4, 2, z) (maskOf 11) | z ← [0 .. 3]]
        steps = narrowAll <> [Swap [((5, 2, 1), stone)], Swap [((4, 2, 3), stone)]]
        (ret, hist) = play w steps
    mismatches w ret hist `shouldBe` []
    replays ret
  it "keeps the class a rebuilt run shares with a shaft when the level beside it is opened again" $ do
    let w = world [PatchSpec 5 2 (-2) 4 shaft]
        (ret, hist) = play w [Narrow (4, 2, 1) (maskOf 11), Narrow (4, 2, 2) (maskOf 11), Swap [((5, 2, 1), stone)], Swap [((4, 2, 1), air)]]
    mismatches w ret hist `shouldBe` []
    replays ret
  it "completes a cut whose working state far exceeds a step's scratch, in steps whose scratch stays within their allowance" $ do
    let w = rampWorld
        pair = [(mustTile 3 2 5, stone), (mustTile 3 2 9, stone)]
        tight = (allowance (wEnv w)) {allowScratchBytes = 4096, allowWrites = 4, allowReads = 16}
        outcome = stageReplacementTraced (wEnv w) (retainedHeader fresh) (retainedProvider fresh) tight pair
    case fst outcome of
      Right (ExchangeStaged c) → reportScratchBytes (candidateReport c) `shouldSatisfy` (<= 4096)
      other → expectationFailure (show other)
  it "refuses a preparation whose private backing does not fit the store's capacity, and names the figures" $ do
    let w = sealedRow
        nearlyFull = (retainedHeader fresh) {hBytes = limitRetainedBytes (envLimits (wEnv w)) - 4000}
    case stageReplacement (wEnv w) nearlyFull (retainedProvider fresh) (allowance (wEnv w)) [(mustTile 4 2 0, stone)] of
      Left (CapacityBlocked CapacityRetainedBytes needed available) → (needed, available) `shouldSatisfy` (\(n, a) → n > a)
      other → expectationFailure (show other)
  it "restores two levels of one member to their sources in one request" $ do
    let w = rampWorld
        other = cellOf "stone" 1
        (ret, hist) =
          play
            w
            [ Swap [((4, 2, 4), stone), ((4, 2, 5), stone)]
            , Swap [((4, 2, 4), other), ((4, 2, 5), other)]
            , Swap [((4, 2, 4), cellOf "slab" 1), ((4, 2, 5), cellOf "slab" 1)]
            ]
    mismatches w ret hist `shouldBe` []
    replays ret
  it "leaves a narrowed level that no portal joins to the edit as it was, known or not" $ do
    let edge = bareWorld (SourceSpec ["stone"] [LayerSpec Nothing Nothing "stone" 0] [])
        top = topEnd - 1
        narrowAt r z = case stageNarrowing (wEnv edge) (retainedHeader r) (retainedProvider r) (allowance (wEnv edge)) (mustTile 0 0 z) (maskOf 11) of
          Right (NarrowStaged c) → applied c r
          other → error (show other)
        both = foldl narrowAt fresh [top - 1, top]
        restored = exchanged edge both [((0, 0, top - 1), stone)]
        state r n = observedValue (queryObligation (wEnv edge) (retainedHeader r) (retainedProvider r) n)
    voidAt edge restored (0, 0, top) `shouldBe` voidAt edge both (0, 0, top)
    state restored 1 `shouldBe` Right (Just Unseen)
    pendingObligations (retainedHeader restored) `shouldBe` 1
  it "finishes the inspection of a narrowed level whose class the rebuild made" $ do
    let w = rock
        opened = drain w (removeAt w fresh (5, 1, 0))
        narrowed = case stageNarrowing (wEnv w) (retainedHeader opened) (retainedProvider opened) (allowance (wEnv w)) (mustTile 4 1 0) (maskOf 11) of
          Right (NarrowStaged c) → applied c opened
          other → error (show other)
        filled = exchanged w narrowed [((5, 1, 0), stone)]
    pendingObligations (retainedHeader narrowed) `shouldBe` 1
    pendingObligations (retainedHeader filled) `shouldBe` 0
  it "counts a record the provider had not supplied as an attempt and not as an answer, across a suspension and its resumption" $ do
    let w = sealedRow
        big = allowance (wEnv w)
        withheld = unorderedProvider (\k → Unavailable k) (\c z → Unavailable (KeyRun c z))
    case beginReplacement (wEnv w) (retainedHeader fresh) [(mustTile 4 2 0, stone)] of
      PreparedProgress p0 → case stepReplacementTraced (wEnv w) (retainedHeader fresh) withheld big p0 of
        (Right (PreparedSuspended _ p1), t1) → do
          let go p acc = case stepReplacementTraced (wEnv w) (retainedHeader fresh) (retainedProvider fresh) big p of
                (Right (PreparedStaged c), t) → (c, acc <> t)
                (Right (PreparedProgress p'), t) → go p' (acc <> t)
                other → error (show (fst other))
              (cand, tr) = go p1 t1
              answers = length (traceRecords tr) + length (traceFloors tr) + length (traceOrdered tr)
          (reportReads (candidateReport cand), reportAttemptedReads (candidateReport cand)) `shouldBe` (answers, answers + 1)
        other → expectationFailure (show (fst other))
      other → expectationFailure (show other)
  it "refuses a piece that names a void index a source cell does not have" $ do
    let w = openRow
        cut = exchanged w fresh [((4, 2, 0), stone)]
        h = retainedHeader cut
        records = retainedRecords cut
        forged = [(KeyPiece key z y x 1, v) | (KeyPiece key z y x 0, v) ← take 1 [r | r@(KeyPiece {}, _) ← records]]
        rs = Map.toList (Map.fromList (forged <> records))
    forged `shouldSatisfy` (not . null)
    retainedFromRecords (h {hBytes = sum [entryBytes k r | (k, r) ← rs]}) rs `shouldSatisfy` isLeft'
  where
    replays ret = case retainedFromRecords (retainedHeader ret) (retainedRecords ret) of
      Left e → expectationFailure (show e)
      Right again → retainedRecords again `shouldBe` retainedRecords ret
    isLeft' = either (const True) (const False)
    isRight' = either (const False) (const True)

-- | Two chambers joined by a passage and by a bypass beside it; the first has a shaft to the sky when @known@.
twoRoutes ∷ Bool → World
twoRoutes known = world (caveRow 2 0 1 7 <> caveRow 3 0 3 5 <> [PatchSpec 1 2 1 4 shaft | known])

-- | The stacked ramps of 'rampWorld' with no shaft through them.
rampNoShaft ∷ World
rampNoShaft =
  worldOf
    ( Scene
        "ramps"
        (SourceSpec ["stone", "slab"] [LayerSpec Nothing (Just 0) "stone" 0, LayerSpec (Just 0) (Just 16) "slab" 1, LayerSpec (Just 16) (Just 20) "stone" 0] [])
        (Window (2, 6) (1, 4) (-1, 23))
        (Just 20)
    )
