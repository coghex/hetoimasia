-- | Examples for the pockets of covered air of one chunk of a function source ("Hetoimasia.Terrain.Pockets").
--
-- Each answer is compared with a value the example states beside the ground that makes it ("Test.Terrain.GeneratedFixtures"),
-- never with a recipe's answer, and none asserts an order, a time or a step count. The one irregular chunk is compared with
-- a cell-by-cell flood of the stated ground by the suite's independent portal oracle ("Test.Terrain.ConnectivityOracle").
module Test.Terrain.Pockets (spec) where

import Control.Monad (forM_)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), contentsMask)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated (Below (..), GeneratedShape (..), GeneratorSpec (..), generatedShapeKey, packChunk)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Opening (CellOpenings, airOpenings, connectCells, keyOpenings)
import Hetoimasia.Terrain.Pockets
import Hetoimasia.Terrain.Shape (Side (..), cornerMaskValue, keyCorner)
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Content (..), Window (..), flood, openOn, samples)
import Test.Terrain.GeneratedFixtures

-- | A chunk's region.
type Region = (Integer, Integer, Integer)

-- | One pocket as an example states it: its first cell (x, y, level), whether it touches open sky, its cells as runs (x, y,
-- first level, one past the last level) and its openings (face, x, y, first level, one past the last, content).
data View = View
  { vFirst ∷ (Int, Int, Int)
  , vSky ∷ Bool
  , vRuns ∷ [(Int, Int, Int, Int)]
  , vOpenings ∷ [(FaceKind, Int, Int, Int, Int, FaceContent)]
  }
  deriving stock (Eq, Ord, Show)

-- | A pocket as an example states it.
pk ∷ (Int, Int, Int) → Bool → [(Int, Int, Int, Int)] → [(FaceKind, Int, Int, Int, Int, FaceContent)] → View
pk first sky runs openings = View first sky (sort runs) (sort openings)

viewOf ∷ Pocket → View
viewOf p =
  View
    (fromIntegral (pocketFirstX identity), fromIntegral (pocketFirstY identity), fromIntegral (pocketFirstLevel identity))
    (pocketTouchesSky p)
    (sort [(runX r, runY r, runLo r, runHi r) | r ← pocketRuns p])
    (sort [(openingFace o, openingX o, openingY o, openingLo o, openingHi o, openingContent o) | o ← pocketOpenings p])
  where
    identity = pocketId p

-- | The pockets of a chunk of a generator.
chunkAt ∷ Gen → Region → ChunkPockets
chunkAt gen (rx, ry, rz) = withSource (gSpec gen) $ \g →
  chunkPockets g (must (packChunk g (RegionCoord (fromInteger rx) (fromInteger ry) (fromInteger rz))))

-- | The pockets of a chunk, as views, in a fixed order.
pocketsOf ∷ Gen → Region → [View]
pocketsOf gen region = sort (map viewOf (pocketList (chunkAt gen region)))

-- | The pockets a chunk should have, in a fixed order.
pocketsAre ∷ [View] → [View]
pocketsAre = sort

-- | Every cell of the chunk answers as the pockets' runs, the sky level and the stated ground say: open sky at and above the
-- column's sky level, the space below under the lowest level of a source that states air there, otherwise the pocket whose runs hold the cell if it holds empty space, otherwise no empty space; and no
-- run holds a cell twice or a cell that is open sky or holds no empty space.
agrees ∷ Gen → (Integer → Integer → Integer) → Region → Expectation
agrees gen sky region@(rx, ry, rz) = do
  let answer = chunkAt gen region
      claimed = [((runX r, runY r, z), pocketId p) | p ← pocketList answer, r ← pocketRuns p, z ← [runLo r .. runHi r - 1]]
      members = Map.fromList claimed
      cells = [(x, y, z) | x ← [0 .. 15], y ← [0 .. 15], z ← [0 .. 31]]
      world (x, y, z) = (rx * 16 + toInteger x, ry * 16 + toInteger y, rz * 32 + toInteger z)
      isSky c = let (wx, wy, wz) = world c in wz >= sky wx wy
      holdsSpace c = let (wx, wy, wz) = world c in case gAt gen wx wy wz of
        CornerSolid _ mask → cornerMaskValue mask /= 15
        CornerExact contents → cornerMaskValue (contentsMask contents) /= 15
        Air → True
      isBelow c = let (_, _, wz) = world c in wz < genLowest (gSpec gen) && genBelow (gSpec gen) == BelowAir
      wanted c
        | isBelow c = Just InSpaceBelow
        | isSky c = Just OpenSky
        | holdsSpace c = InPocket <$> Map.lookup c members
        | otherwise = Just NoEmptySpace
  length claimed `shouldBe` Map.size members
  Map.keysSet members `shouldBe` Set.fromList [c | c ← cells, not (isBelow c), not (isSky c), holdsSpace c]
  [c | c@(x, y, z) ← cells, cellClass answer x y z /= wanted c] `shouldBe` []
  cellClass answer 16 0 0 `shouldBe` Nothing
  cellClass answer 0 0 32 `shouldBe` Nothing
  cellClass answer (-1) 0 0 `shouldBe` Nothing

-- | A pocket's face summary as an example reads it.
opensOf ∷ FaceContent → CellOpenings
opensOf FaceAir = airOpenings
opensOf (FaceSlope shape) = keyOpenings (generatedShapeKey shape)

spec ∷ Spec
spec = describe "Pockets of covered air" $ do
  classSpec
  shapesSpec
  skySpec
  facesSpec
  limitsSpec
  identitySpec
  irregularSpec

-- | A flat sky level for every column.
flatSky ∷ Integer → Integer → Integer → Integer
flatSky level _ _ = level

classSpec ∷ Spec
classSpec = describe "classes of cells" $ do
  let rockGen = shapeGen "solid rock under the sky" 0 64 (flatSky 40) (carved [])
      skyGen = shapeGen "open sky from the lowest level" 0 64 (flatSky 0) (carved [])
      boxGen = shapeGen "one box of covered air" (-32) 64 (flatSky 60) (\_ _ _ → air)
  it "gives a chunk of solid rock no pocket, and every cell no empty space" $ do
    pocketsOf rockGen (0, 0, 0) `shouldBe` []
    forM_ [(x, y, z) | x ← [0, 7, 15], y ← [0, 9, 15], z ← [0, 20, 31]] $ \(x, y, z) →
      cellClass (chunkAt rockGen (0, 0, 0)) x y z `shouldBe` Just NoEmptySpace
    agrees rockGen (flatSky 40) (0, 0, 0)
  it "gives a chunk of open sky no pocket, and every cell open sky" $ do
    pocketsOf skyGen (0, 0, 0) `shouldBe` []
    forM_ [(x, y, z) | x ← [0, 7, 15], y ← [0, 9, 15], z ← [0, 20, 31]] $ \(x, y, z) →
      cellClass (chunkAt skyGen (0, 0, 0)) x y z `shouldBe` Just OpenSky
    agrees skyGen (flatSky 0) (0, 0, 0)
  it "makes a chunk that is one box of covered air one pocket of 256 runs with openings on all six faces" $ do
    let line = [0 .. 15]
        runs = [(x, y, 0, 32) | x ← line, y ← line]
        openings =
          [(TopFace, x, y, 31, 32, FaceAir) | x ← line, y ← line]
            <> [(BottomFace, x, y, 0, 1, FaceAir) | x ← line, y ← line]
            <> [(WallFace North, x, 0, 0, 32, FaceAir) | x ← line]
            <> [(WallFace South, x, 15, 0, 32, FaceAir) | x ← line]
            <> [(WallFace West, 0, y, 0, 32, FaceAir) | y ← line]
            <> [(WallFace East, 15, y, 0, 32, FaceAir) | y ← line]
    pocketsOf boxGen (0, 0, 0) `shouldBe` [pk (0, 0, 0) False runs openings]
    agrees boxGen (flatSky 60) (0, 0, 0)

shapesSpec ∷ Spec
shapesSpec = describe "ground the pockets follow" $ do
  let at gen sky = \view → do
        pocketsOf gen (0, 0, 0) `shouldBe` pocketsAre view
        agrees gen sky (0, 0, 0)
      sealed = shapeGen "a sealed cave" 0 64 (flatSky 20) (carved [((x, y, z), air) | (x, y, z) ← [(5, 5, 5), (5, 5, 6), (6, 5, 5)]])
      mouth = shapeGen "a cave with a mouth" 0 64 (flatSky 20) (\x y z → if x == 3 && y == 3 && z >= 5 then air else rock)
      archSky x _ = if x == 3 || x == 9 then 3 else 20
      arch = shapeGen "an arch" 0 64 archSky (\x y z → if x >= 4 && x <= 8 && y == 5 && z >= 3 && z <= 4 then air else rock)
      overhangSky x _ = if x == 4 then 3 else 20
      overhang = shapeGen "an overhang" 0 64 overhangSky (\x y z → if x >= 5 && x <= 7 && y == 5 && z >= 3 && z <= 5 then air else rock)
      floating =
        shapeGen "floating rock" 0 64 (flatSky 20) $ \x y z →
          if x >= 6 && x <= 8 && y >= 6 && y <= 8 && z >= 8 then (if (x, y, z) == (7, 7, 10) then rock else air) else rock
      ceilinged =
        shapeGen "slope cells under a ceiling" 0 64 (flatSky 20) $
          carved [((5, 5, 5), Just RampS), ((5, 5, 6), Just RampS), ((9, 8, 5), air), ((9, 9, 5), Just RampS)]
      surface = shapeGen "a slope cell at the surface" 0 64 (flatSky 10) (carved [((5, 5, 9), Just RampS)])
      edges = shapeGen "caves that touch along an edge" 0 64 (flatSky 20) (carved [((x, y, z), air) | (x, y, z) ← [(5, 5, 5), (6, 6, 5), (10, 5, 5), (10, 6, 6)]])
      corner = shapeGen "caves that touch at a corner" 0 64 (flatSky 20) (carved [((x, y, z), air) | (x, y, z) ← [(5, 5, 5), (6, 6, 6)]])
  it "finds a sealed cave: its cells, no sky contact and no opening" $
    at sealed (flatSky 20) [pk (5, 5, 5) False [(5, 5, 5, 7), (6, 5, 5, 6)] []]
  it "finds a cave with a mouth: it touches the sky through the cell above its top" $
    at mouth (flatSky 20) [pk (3, 3, 5) True [(3, 3, 5, 20)] []]
  it "finds an arch: air under a bridge of rock touches the sky beside both of its ends, where the ground is lower" $
    at arch archSky [pk (4, 5, 3) True [(x, 5, 3, 5) | x ← [4 .. 8]] []]
  it "finds an overhang: air under rock touches the sky beside its open end only" $
    at overhang overhangSky [pk (5, 5, 3) True [(x, 5, 3, 6) | x ← [5 .. 7]] []]
  it "finds floating rock: the air around it is one pocket, in two runs where the rock is, touching the sky above" $
    at floating (flatSky 20) [pk (6, 6, 8) True ([(x, y, 8, 20) | x ← [6 .. 8], y ← [6 .. 8], (x, y) /= (7, 7)] <> [(7, 7, 8, 10), (7, 7, 11, 20)]) []]
  it "keeps stacked slopes whose openings do not meet apart, and joins a slope to the air it opens onto" $
    -- Two RampS cells stacked, which packing makes one run: the upper one has no opening on its bottom, so they are two
    -- pockets. A RampS cell opens fully to its north, so it is one pocket with the air to its north.
    at
      ceilinged
      (flatSky 20)
      [ pk (5, 5, 5) False [(5, 5, 5, 6)] []
      , pk (5, 5, 6) False [(5, 5, 6, 7)] []
      , pk (9, 8, 5) False [(9, 8, 5, 6), (9, 9, 5, 6)] []
      ]
  it "gives a slope cell at the surface a pocket that touches the sky" $
    at surface (flatSky 10) [pk (5, 5, 9) True [(5, 5, 9, 10)] []]
  it "keeps two caves that touch only along an edge apart" $
    at edges (flatSky 20) [pk (5, 5, 5) False [(5, 5, 5, 6)] [], pk (6, 6, 5) False [(6, 6, 5, 6)] [], pk (10, 5, 5) False [(10, 5, 5, 6)] [], pk (10, 6, 6) False [(10, 6, 6, 7)] []]
  it "keeps two caves that touch only at a corner apart" $
    at corner (flatSky 20) [pk (5, 5, 5) False [(5, 5, 5, 6)] [], pk (6, 6, 6) False [(6, 6, 6, 7)] []]

skySpec ∷ Spec
skySpec = describe "sky contact" $ do
  let cell = carved [((x, y, z), air) | (x, y, z) ← [(5, 5, 10)]]
      lowerBeside x y = if x == 6 && y == 5 then 10 else 20
      -- the columns beyond the border are never asked
      near rx ry sky x y
        | x < rx * 16 - 1 || x > rx * 16 + 16 || y < ry * 16 - 1 || y > ry * 16 + 16 = error ("the sky level was asked of the column " <> show (x, y))
        | otherwise = sky x y
      acrossSky level x y = if x == 16 && y == 5 then level else 20
      acrossGen level = (shapeGen "a hollow beside a column across a face" 0 64 (near 0 0 (acrossSky level)) (carved [((15, 5, 10), air)]))
  it "gives a hollow open only toward a lower column in the same chunk sky contact" $ do
    let gen = shapeGen "a hollow beside a lower column" 0 64 lowerBeside cell
    pocketsOf gen (0, 0, 0) `shouldBe` [pk (5, 5, 10) True [(5, 5, 10, 11)] []]
    agrees gen lowerBeside (0, 0, 0)
  it "gives a hollow open only toward a lower column across a face sky contact, and no opening, without another chunk or the chunk function" $ do
    let gen = forbidding [(0, 0, 0)] (acrossGen 10)
    pocketsOf gen (0, 0, 0) `shouldBe` [pk (15, 5, 10) True [(15, 5, 10, 11)] []]
    agrees gen (near 0 0 (acrossSky 10)) (0, 0, 0)
  it "gives the same hollow beside a column that is covered at its level an opening and no sky contact" $ do
    let gen = forbidding [(0, 0, 0)] (acrossGen 11)
    pocketsOf gen (0, 0, 0) `shouldBe` [pk (15, 5, 10) False [(15, 5, 10, 11)] [(WallFace East, 15, 5, 10, 11, FaceAir)]]
    agrees gen (near 0 0 (acrossSky 11)) (0, 0, 0)
  it "gives a column beside whose sky level is outside the stated levels an opening, over the stated levels, and no sky contact" $
    forM_ [100, -5] $ \level → do
      let sky x y = if x == 16 && y == 5 then level else 40
          gen = shapeGen "a shaft beside a column with a loosely stated sky level" 0 64 sky (\x y z → if x == 15 && y == 5 && z >= 10 then air else rock)
      pocketsOf gen (0, 0, 0)
        `shouldBe` [pk (15, 5, 10) False [(15, 5, 10, 32)] [(WallFace East, 15, 5, 10, 32, FaceAir), (TopFace, 15, 5, 31, 32, FaceAir)]]
      agrees gen sky (0, 0, 0)

facesSpec ∷ Spec
facesSpec = describe "openings on the faces of a chunk" $ do
  it "reports an opening at the same positions from each of two chunks a cave crosses, across a side face" $ do
    let cave = [((x, 5, z), air) | x ← [15, 16], z ← [10, 11]]
        gen = shapeGen "a cave across the face between two chunks" 0 64 (flatSky 40) (carved cave)
    pocketsOf gen (0, 0, 0) `shouldBe` [pk (15, 5, 10) False [(15, 5, 10, 12)] [(WallFace East, 15, 5, 10, 12, FaceAir)]]
    pocketsOf gen (1, 0, 0) `shouldBe` [pk (0, 5, 10) False [(0, 5, 10, 12)] [(WallFace West, 0, 5, 10, 12, FaceAir)]]
    agrees gen (flatSky 40) (0, 0, 0)
    agrees gen (flatSky 40) (1, 0, 0)
  it "tells a positive overlap from line contact by the two faces' summaries alone, across the top of one chunk" $ do
    -- DipSW below PeakNW overlaps over a quarter of the face; DipNW below PeakNW meets it only along a line. Both chunks report
    -- an opening at the same position for both pairs.
    let cave = [((5, 5, 31), Just DipSW), ((5, 5, 32), Just PeakNW), ((8, 8, 31), Just DipNW), ((8, 8, 32), Just PeakNW)]
        gen = shapeGen "slope cells either side of a chunk's top face" 0 64 (flatSky 60) (carved cave)
        lower = pocketsOf gen (0, 0, 0)
        upper = pocketsOf gen (0, 0, 1)
    lower
      `shouldBe` pocketsAre
        [ pk (5, 5, 31) False [(5, 5, 31, 32)] [(TopFace, 5, 5, 31, 32, FaceSlope DipSW)]
        , pk (8, 8, 31) False [(8, 8, 31, 32)] [(TopFace, 8, 8, 31, 32, FaceSlope DipNW)]
        ]
    upper
      `shouldBe` pocketsAre
        [ pk (5, 5, 0) False [(5, 5, 0, 1)] [(BottomFace, 5, 5, 0, 1, FaceSlope PeakNW)]
        , pk (8, 8, 0) False [(8, 8, 0, 1)] [(BottomFace, 8, 8, 0, 1, FaceSlope PeakNW)]
        ]
    let tops = [(x, y, content) | v ← lower, (TopFace, x, y, _, _, content) ← vOpenings v]
        bottoms = [(x, y, content) | v ← upper, (BottomFace, x, y, _, _, content) ← vOpenings v]
        joinedBy (x, y, below) =
          [ not (null (connectCells (tile (toInteger x) (toInteger y) 31) (opensOf below) (tile (toInteger x) (toInteger y) 32) (opensOf above)))
          | (x', y', above) ← bottoms
          , (x', y') == (x, y)
          ]
    map joinedBy (sort tops) `shouldBe` [[True], [False]]
    agrees gen (flatSky 60) (0, 0, 0)
    agrees gen (flatSky 60) (0, 0, 1)
  it "gives a shaft that reaches the top face an opening there when the sky level is higher, and sky contact and no opening when it is the top" $ do
    let shaft sky = shapeGen "a shaft to the top of the chunk" 0 64 (flatSky sky) (\x y z → if x == 5 && y == 5 && z >= 20 then air else rock)
    pocketsOf (shaft 40) (0, 0, 0) `shouldBe` [pk (5, 5, 20) False [(5, 5, 20, 32)] [(TopFace, 5, 5, 31, 32, FaceAir)]]
    pocketsOf (shaft 32) (0, 0, 0) `shouldBe` [pk (5, 5, 20) True [(5, 5, 20, 32)] []]
    agrees (shaft 40) (flatSky 40) (0, 0, 0)
    agrees (shaft 32) (flatSky 32) (0, 0, 0)
  it "gives the same shaft at the supported ceiling sky contact and no opening, when the sky level and the highest level are one past it" $ do
    let ceiling' = 2 ^ (62 ∷ Int) ∷ Integer
        gen = shapeGen "a shaft at the supported ceiling" (ceiling' - 64) ceiling' (flatSky ceiling') (\x y z → if x == 5 && y == 5 && z >= ceiling' - 20 then air else rock)
        region = (0, 0, 2 ^ (57 ∷ Int) - 1)
    pocketsOf gen region `shouldBe` [pk (5, 5, 12) True [(5, 5, 12, 32)] []]
    agrees gen (flatSky ceiling') region
  it "gives a cave whose floor is the lowest level no opening on the chunk's bottom face" $ do
    let floorGen lowest = shapeGen "a cave on the lowest level" lowest 64 (flatSky 20) (\x y z → if x == 5 && y == 5 && z < 5 then air else rock)
    pocketsOf (floorGen 0) (0, 0, 0) `shouldBe` [pk (5, 5, 0) False [(5, 5, 0, 5)] []]
    pocketsOf (floorGen (-32)) (0, 0, 0) `shouldBe` [pk (5, 5, 0) False [(5, 5, 0, 5)] [(BottomFace, 5, 5, 0, 1, FaceAir)]]
    agrees (floorGen 0) (flatSky 20) (0, 0, 0)
    agrees (floorGen (-32)) (flatSky 20) (0, 0, 0)
  it "gives two caves on the lowest level over air an opening each at that level, on the chunk's edge and inside it, and keeps them apart" $
    forM_ [0, 3] $ \lowest → do
      let gen = airGen "two caves over air" lowest 64 (flatSky 20) (\x y z → if (x == 5 || x == 7) && y == 5 && z < 5 then air else rock)
          level = fromInteger lowest
      pocketsOf gen (0, 0, 0) `shouldBe` [pk (x, 5, level) False [(x, 5, level, 5)] [(BottomFace, x, 5, level, level + 1, FaceAir)] | x ← [5, 7]]
      agrees gen (flatSky 20) (0, 0, 0)

limitsSpec ∷ Spec
limitsSpec = describe "the limits of the supported columns" $ do
  it "gives a chunk at the east limit no opening and no sky contact across it" $ do
    let x = 2 ^ (62 ∷ Int) - 1 ∷ Integer
        gen = shapeGen "a cave at the east limit" 0 64 (flatSky 20) (carved [((x, 5, 10), air)])
        region = (2 ^ (58 ∷ Int) - 1, 0, 0)
    pocketsOf gen region `shouldBe` [pk (15, 5, 10) False [(15, 5, 10, 11)] []]
    agrees gen (flatSky 20) region
  it "gives a chunk at the west limit no opening and no sky contact across it" $ do
    let x = negate (2 ^ (62 ∷ Int)) ∷ Integer
        gen = shapeGen "a cave at the west limit" 0 64 (flatSky 20) (carved [((x, 5, 10), air)])
        region = (negate (2 ^ (58 ∷ Int)), 0, 0)
    pocketsOf gen region `shouldBe` [pk (0, 5, 10) False [(0, 5, 10, 11)] []]
    agrees gen (flatSky 20) region

identitySpec ∷ Spec
identitySpec = describe "identity of a pocket" $ do
  let cells =
        [(4, 3, 4), (4, 3, 5), (5, 3, 5), (6, 3, 5), (7, 3, 5), (7, 2, 5)]
          <> [(7, 12, 5), (7, 13, 5), (6, 13, 5), (5, 13, 5), (4, 13, 5)]
      -- the same ground in every chunk
      repeating = shapeGen "the same caves in every chunk" 0 64 (flatSky 20) (\x y z → if (x `mod` 16, y `mod` 16, z) `elem` cells then air else rock)
  it "is the stated region and first cell: the lowest level, then y, then x" $ do
    let ids = map pocketId (pocketList (chunkAt repeating (0, 0, 0)))
    sort ids `shouldBe` [PocketId (RegionCoord 0 0 0) 4 3 4, PocketId (RegionCoord 0 0 0) 5 12 7]
  it "lists a pocket's runs by level, then y, then x, so the first run holds its first cell" $
    forM_ (pocketList (chunkAt repeating (0, 0, 0))) $ \p → do
      let order r = (runLo r, runY r, runX r)
      map order (pocketRuns p) `shouldBe` sort (map order (pocketRuns p))
      map order (take 1 (pocketRuns p))
        `shouldBe` [(fromIntegral (pocketFirstLevel (pocketId p)), fromIntegral (pocketFirstY (pocketId p)), fromIntegral (pocketFirstX (pocketId p)))]
  it "is the same each time the chunk is packed, and whatever other chunks are packed first" $ do
    let first = chunkAt repeating (0, 0, 0)
        again = withSource (gSpec repeating) $ \g →
          let others = holdAll g [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
           in others `seq` chunkPockets g (pack g (0, 0, 0))
    map viewOf (pocketList again) `shouldBe` map viewOf (pocketList first)
    map pocketId (pocketList again) `shouldBe` map pocketId (pocketList first)
  it "differs between the pockets of one chunk, and between the same ground in two chunks" $ do
    let both = [pocketId p | region ← [(0, 0, 0), (1, 0, 0)], p ← pocketList (chunkAt repeating region)]
    length both `shouldBe` 4
    Set.size (Set.fromList both) `shouldBe` 4
    pocketsOf repeating (0, 0, 0) `shouldBe` pocketsOf repeating (1, 0, 0)
    agrees repeating (flatSky 20) (0, 0, 0)
    agrees repeating (flatSky 20) (1, 0, 0)

-- ---------------------------------------------------------------------------
-- The irregular chunk

irregularSpec ∷ Spec
irregularSpec = describe "an irregular chunk" $
  it "has the pockets, sky contact and face openings of a cell-by-cell flood of its ground by the portal oracle" $ do
    let maskOf shape = cornerMaskValue (keyCorner (generatedShapeKey shape))
        contentAt (x, y, z) = case irregularGround x y z of
          Nothing → CAir
          Just FullBlock → CBlock
          Just shape → CShape (maskOf shape)
        -- covered cells of the chunk, for the flood; open sky is a wall to it
        coveredContent c@(x, y, z)
          | z >= irregularSky x y = Nothing
          | otherwise = Just (contentAt c)
        components = flood coveredContent (Window (0, 16) (0, 16) (0, 32))
        groups = Map.elems (Map.fromListWith (<>) [(component, [c]) | (c, component) ← Map.toList components])
        step (x, y, z) face = case face of
          TopFace → (x, y, z + 1)
          BottomFace → (x, y, z - 1)
          WallFace North → (x, y - 1, z)
          WallFace South → (x, y + 1, z)
          WallFace West → (x - 1, y, z)
          WallFace East → (x + 1, y, z)
        faces = [TopFace, WallFace North, WallFace East, WallFace South, WallFace West, BottomFace]
        opensOn c face = any (openOn (contentAt c) face) samples
        touchesSky cells = or [opensOn c face | c ← cells, face ← faces, let (nx, ny, nz) = step c face, nz >= irregularSky nx ny]
        onFace (x, y, z) face = case face of
          TopFace → z == 31
          BottomFace → z == 0
          WallFace North → y == 0
          WallFace South → y == 15
          WallFace West → x == 0
          WallFace East → x == 15
        covered (nx, ny, nz) = nz >= 0 && nz < irregularSky nx ny
        faceContent' c = case contentAt c of
          CShape mask → case [shape | shape ← [minBound .. maxBound], maskOf shape == mask] of
            shape : _ → FaceSlope shape
            [] → error "a mask no shape has"
          _ → FaceAir
        openingsOf cells =
          Set.fromList
            [ (face, x, y, z, faceContent' c)
            | c@(x, y, z) ← cells
            , face ← faces
            , onFace c face
            , covered (step c face)
            , opensOn c face
            ]
        wanted = sort [(Set.fromList cells, touchesSky cells, openingsOf cells) | cells ← groups]
        answer = pocketList (chunkAt irregular (0, 0, 0))
        got =
          sort
            [ ( Set.fromList [(toInteger (runX r), toInteger (runY r), toInteger z) | r ← pocketRuns p, z ← [runLo r .. runHi r - 1]]
              , pocketTouchesSky p
              , Set.fromList
                  [ (openingFace o, toInteger (openingX o), toInteger (openingY o), toInteger z, openingContent o)
                  | o ← pocketOpenings p
                  , z ← [openingLo o .. openingHi o - 1]
                  ]
              )
            | p ← answer
            ]
    -- the stated ground must be worth the comparison: it has pockets, some touching the sky and some with face openings
    length wanted `shouldSatisfy` (> 1)
    any (\(_, sky, _) → sky) wanted `shouldBe` True
    any (\(_, _, openings) → not (Set.null openings)) wanted `shouldBe` True
    got `shouldBe` (wanted ∷ [(Set.Set Cell3, Bool, Set.Set (FaceKind, Integer, Integer, Integer, FaceContent))])
    agrees irregular irregularSky (0, 0, 0)
