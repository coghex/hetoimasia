-- | Examples for the corner family: checked masks, shape keys, their exact
-- quarter turns, the surface height, the convex pieces and the external
-- facets.
--
-- The expected surface is "Test.Terrain.CornerOracle", the approved formula,
-- which calls nothing from the engine. Every claim here is
-- about a result: heights and keys at all 4,624 reference inputs, the sign of
-- plane values at sample points, the area, orientation and closure of facets,
-- and the union of per-piece ray intervals against the reference's solid.
-- Enumeration order and timing are never asserted.
module Test.Terrain.Corner (spec) where

import Control.Monad (forM_)
import Data.Bits (bit, testBit)
import Data.List (nub, sort)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Hetoimasia.Terrain.Geometry
import Hetoimasia.Terrain.Shape
import Test.Hspec
import Test.Terrain.CornerOracle

-- * Construction

cornerMask ∷ Int → CornerMask
cornerMask value = either (error . show) id (mkCornerMask value)

-- | The occupied key of a nonzero mask.
occupied ∷ Int → ShapeKey
occupied value = fromMaybe (error "mask zero is air") (resolveCorner (cornerMask value))

-- | A mask with its corners moved one place, north-west to north-east to
-- south-east to south-west, written bit by bit.
movedOnce ∷ Int → Int
movedOnce value = sum [bit ((corner + 1) `mod` 4) | corner ← [0 .. 3], testBit value corner]

-- | A mask mirrored east to west: north-west and north-east exchange, and
-- south-west and south-east.
mirrored ∷ Int → Int
mirrored value = sum [bit to | (from, to) ← [(0, 1), (1, 0), (2, 3), (3, 2)], testBit value from]

-- | The eight symmetries of the square, as what each does to a mask and to a
-- footprint point.
symmetries ∷ [(Int → Int, (Rational, Rational) → (Rational, Rational))]
symmetries =
  [ (movedBy count . flipMask, (!! count) . iterate (\(x, y) → (1 - y, x)) . flipPoint)
  | count ← [0 .. 3]
  , (flipMask, flipPoint) ← [(id, id), (mirrored, \(x, y) → (1 - x, y))]
  ]

-- | The masks that are not planar: one, two opposite or three high corners.
cutMasks ∷ [Int]
cutMasks = [1, 2, 4, 8, 5, 10, 7, 11, 13, 14]

movedBy ∷ Int → Int → Int
movedBy count value = iterate movedOnce value !! count

-- | The 17 × 17 sample points of the reference, endpoints included.
grid ∷ [(Rational, Rational)]
grid = [(x, y) | x ← referenceCoordinates, y ← referenceCoordinates]

heightOf ∷ Maybe ShapeKey → Rational → Rational → Either GeometryError (Maybe Rational)
heightOf = surfaceHeight

-- * Vector helpers on the public 'V3'

dotV ∷ V3 → V3 → Rational
dotV (V3 a b c) (V3 d e f) = a * d + b * e + c * f

planeAt ∷ Plane → V3 → Rational
planeAt plane point = dotV (planeNormal plane) point - planeOffset plane

-- | The vector area of a polygon: half the sum of the cross products of
-- consecutive corners. Its direction is the outward normal for corners that
-- wind counter-clockwise seen from outside, and its length is the area.
vectorArea ∷ [V3] → V3
vectorArea corners = foldr add (V3 0 0 0) (zipWith crossHalf corners (drop 1 corners <> take 1 corners))
  where
    add (V3 a b c) (V3 d e f) = V3 (a + d) (b + e) (c + f)
    crossHalf (V3 a b c) (V3 d e f) = V3 ((b * f - c * e) / 2) ((c * d - a * f) / 2) ((a * e - b * d) / 2)

areaX, areaY, areaZ ∷ V3 → Rational
areaX (V3 a _ _) = a
areaY (V3 _ b _) = b
areaZ (V3 _ _ c) = c

-- * Reference integrals, by triangle area times mean vertex height

referenceAt ∷ Int → (Rational, Rational) → Rational
referenceAt value (x, y) = fromMaybe 0 (surfaceHeightReference value x y)

-- | The area of the footprint where the reference height is positive.
referencePositiveArea ∷ Int → Rational
referencePositiveArea value =
  sum [1 / 8 | triangle ← referenceTriangles, any ((> 0) . referenceAt value) triangle]

-- | The volume under the reference height.
referenceVolume ∷ Int → Rational
referenceVolume value =
  sum [1 / 8 * sum (map (referenceAt value) triangle) / 3 | triangle ← referenceTriangles]

-- | The area under the reference height along one side of the cell. The height
-- is linear along a side, which is asserted at the midpoint.
referenceWall ∷ Int → Side → Rational
referenceWall value side = (h start + h end) / 2
  where
    (start, end) = case side of
      North → ((0, 0), (1, 0))
      East → ((1, 0), (1, 1))
      South → ((0, 1), (1, 1))
      West → ((0, 0), (0, 1))
    h = referenceAt value

-- * Rays and per-piece intervals

type Interval = (Rational, Rational)

-- | The parameters at which the line @origin + t * direction@ is inside every
-- half-space of a piece, or 'Nothing' when it never is.
pieceInterval ∷ ConvexPiece → V3 → V3 → Maybe Interval
pieceInterval piece origin direction = foldr clip (Just (Nothing, Nothing)) (piecePlanes piece) >>= bounded
  where
    clip _ Nothing = Nothing
    clip plane (Just (lo, hi))
      | rate == 0 = if start > 0 then Nothing else Just (lo, hi)
      | rate > 0 = Just (lo, Just (maybe limit (min limit) hi))
      | otherwise = Just (Just (maybe limit (max limit) lo), hi)
      where
        start = planeAt plane origin
        rate = dotV (planeNormal plane) direction
        limit = negate start / rate
    bounded (Just lo, Just hi) | lo <= hi = Just (lo, hi)
    bounded _ = Nothing

-- | The union of closed intervals, merging those that touch.
unionIntervals ∷ [Interval] → [Interval]
unionIntervals = reverse . foldl merge [] . sort
  where
    merge [] interval = [interval]
    merge ((lo, hi) : rest) (lo', hi')
      | lo' <= hi = (lo, max hi hi') : rest
      | otherwise = (lo', hi') : (lo, hi) : rest

pieceIntervals ∷ ShapeKey → V3 → V3 → [Interval]
pieceIntervals key origin direction = mapMaybe (\piece → pieceInterval piece origin direction) (convexPieces key)

-- | The first contact of a ray from @origin@ along @direction@ with a key's solid.
castFrom ∷ ShapeKey → V3 → V3 → Maybe RayHit
castFrom key origin direction = case mkRay origin direction of
  Right ray → castKeyRay key ray
  Left problem → error (show problem)

-- | What two hits must agree on when the facets differ in shape: the parameter,
-- the point, the contact, and the kind and outward normal of the face.
hitSummary ∷ Maybe RayHit → Maybe (Rational, V3, Contact, Maybe (FaceKind, V3))
hitSummary = fmap summary
  where
    summary hit =
      ( hitParameter hit
      , hitPoint hit
      , hitContact hit
      , fmap (\face → (faceKind face, planeNormal (facePlane face))) (hitFace hit)
      )

-- | The reference's solid: below its surface, above the base, over the square.
insideReference ∷ Int → V3 → Bool
insideReference value (V3 x y z) =
  x >= 0 && x <= 1 && y >= 0 && y <= 1 && z >= 0 && maybe False (z <=) (surfaceHeightReference value x y)

along ∷ V3 → V3 → Rational → V3
along (V3 a b c) (V3 d e f) t = V3 (a + t * d) (b + t * e) (c + t * f)

-- * The examples

spec ∷ Spec
spec = describe "Corner masks" $ do
  maskSpec
  keySpec
  rotationSpec
  heightSpec
  squareSpec
  pieceSpec
  planeSpec
  facetSpec
  clippingSpec
  keyQuerySpec

maskSpec ∷ Spec
maskSpec = describe "the checked mask" $ do
  it "accepts exactly 0 to 15 and reports the value it was given" $
    map (fmap cornerMaskValue . mkCornerMask) [0 .. 15] `shouldBe` map Right [0 .. 15]
  it "refuses a mask outside 0 to 15 with the value it was given" $
    forM_ [-1, 16, 255, 256, minBound, maxBound] $ \value →
      mkCornerMask value `shouldBe` Left (UnsupportedCornerMask value)
  it "shows a refusal as it was reported" $
    show (mkCornerMask 16) `shouldBe` "Left (UnsupportedCornerMask 16)"

keySpec ∷ Spec
keySpec = describe "shape keys" $ do
  it "resolves mask zero to air and every other mask to a key of its own" $ do
    resolveCorner (cornerMask 0) `shouldBe` Nothing
    let keys = [resolveCorner (cornerMask value) | value ← [1 .. 15]]
    all isJust keys `shouldBe` True
    length (nub keys) `shouldBe` 15
  it "enumerates the 15 occupied keys once each, one per nonzero corner mask" $ do
    length allShapeKeys `shouldBe` 15
    length (nub allShapeKeys) `shouldBe` 15
    sort allShapeKeys `shouldBe` sort (map occupied [1 .. 15])
  it "makes corner mask 15 the full block, whose height is 1 everywhere" $
    forM_ grid $ \(x, y) → heightOf (Just (occupied 15)) x y `shouldBe` Right (Just 1)
  it "associates every occupied key with its pieces and facets, found again through the key a mask resolves to" $ do
    let table = Map.fromList [(key, (convexPieces key, boundaryFaces key)) | key ← allShapeKeys]
    Map.size table `shouldBe` 15
    forM_ [1 .. 15] $ \value → do
      let (pieces, facets) = table Map.! occupied value
      pieces `shouldSatisfy` (not . null)
      facets `shouldSatisfy` (not . null)

rotationSpec ∷ Spec
rotationSpec = describe "quarter turns" $ do
  it "move each corner north-west to north-east to south-east to south-west" $
    forM_ [0 .. 15] $ \value →
      forM_ [0 .. 3] $ \count →
        fmap (rotateKey (turns count)) (resolveCorner (cornerMask value))
          `shouldBe` resolveCorner (cornerMask (movedBy count value))
  it "restore a key after four turns and compose by adding" $
    forM_ allShapeKeys $ \key → do
      rotateKey (turns 4) key `shouldBe` key
      rotateKey (turns 1) (rotateKey (turns 2) key) `shouldBe` rotateKey (turns 3) key
  it "keep the reference itself consistent with every turn and reflection of the square at every input" $
    [ (value, x, y)
    | value ← referenceMasks
    , (x, y) ← grid
    , (moveMask, movePoint) ← symmetries
    , let (x', y') = movePoint (x, y)
    , surfaceHeightReference (moveMask value) x' y' /= surfaceHeightReference value x y
    ]
      `shouldBe` []

heightSpec ∷ Spec
heightSpec = describe "the surface height" $ do
  it "covers 16 masks × 17 × 17 = 4,624 reference inputs" $
    length [(value, x, y) | value ← referenceMasks, (x, y) ← grid] `shouldBe` 4624
  it "equals the reference exactly at every input, empty included" $
    [ (value, x, y, got, want)
    | value ← referenceMasks
    , (x, y) ← grid
    , let got = heightOf (resolveCorner (cornerMask value)) x y
          want = Right (surfaceHeightReference value x y)
    , got /= want
    ]
      `shouldBe` []
  it "has no height for air at any point of the square" $
    forM_ grid $ \(x, y) → heightOf Nothing x y `shouldBe` Right Nothing
  it "is 1 - y throughout mask 3, and level at a half over the diamond of masks 5 and 10" $ do
    forM_ grid $ \(x, y) → heightOf (Just (occupied 3)) x y `shouldBe` Right (Just (1 - y))
    forM_ [(x, y) | (x, y) ← grid, abs (x - 1 / 2) + abs (y - 1 / 2) <= 1 / 2] $ \(x, y) →
      forM_ [5, 10] $ \value → heightOf (Just (occupied value)) x y `shouldBe` Right (Just (1 / 2))
  it "gives every mask the centre height, volume, open bottom and level top of its row, whatever the turn or reflection" $
    forM_ rows $ \(row, centre, volume, openBottom, levelTop) →
      forM_ symmetries $ \(moveMask, _) → do
        let value = moveMask row
            key = occupied value
            facets = boundaryFaces key
            footprint = sum . map faceFootprintArea
        (value, heightOf (Just key) (1 / 2) (1 / 2)) `shouldBe` (value, Right (Just centre))
        (value, referenceVolume value) `shouldBe` (value, volume)
        (value, 1 - footprint [f | f ← facets, faceKind f == BottomFace]) `shouldBe` (value, openBottom)
        (value, footprint [f | f ← facets, faceKind f == TopFace, all (\(V3 _ _ z) → z == 1) (faceVertices f)]) `shouldBe` (value, levelTop)
  it "equals the height at which a vertical ray enters the solid of every key, where the solid has thickness" $
    [ (value, x, y, got, want)
    | value ← [1 .. 15]
    , (x, y) ← grid
    , Just want ← [surfaceHeightReference value x y]
    , want > 0
    , let got = fmap (\hit → let V3 _ _ z = hitPoint hit in z) (castFrom (occupied value) (V3 x y 2) (V3 0 0 (-1)))
    , got /= Just want
    ]
      `shouldBe` []
  where
    -- The approved table, one mask of each class: the mask, then the four figures.
    rows ∷ [(Int, Rational, Rational, Rational, Rational)]
    rows =
      [ (1, 1 / 4, 1 / 4, 1 / 8, 0)
      , (3, 1 / 2, 1 / 2, 0, 0)
      , (5, 1 / 2, 1 / 2, 0, 0)
      , (7, 3 / 4, 3 / 4, 0, 1 / 8)
      , (15, 1, 1, 0, 1)
      ]

squareSpec ∷ Spec
squareSpec = describe "a sample outside the closed unit square" $ do
  let outside =
        [(-1 / 100, 1 / 2), (101 / 100, 1 / 2), (1 / 2, -1 / 100), (1 / 2, 101 / 100), (-1, -1), (2, 2)]
      inside = [(0, 0), (1, 0), (0, 1), (1, 1), (0, 1 / 2), (1, 1 / 2), (1 / 2, 0), (1 / 2, 1)]
  it "is refused for air and for every occupied key, before the air case" $
    forM_ (Nothing : map Just allShapeKeys) $ \key →
      forM_ outside $ \(x, y) → heightOf key x y `shouldBe` Left OutsideCellSquare
  it "is accepted at the endpoints of both axes" $ do
    forM_ inside $ \(x, y) → do
      heightOf Nothing x y `shouldBe` Right Nothing
      heightOf (Just (occupied 7)) x y `shouldSatisfy` either (const False) isJust

pieceSpec ∷ Spec
pieceSpec = describe "convex pieces" $ do
  it "give each planar mask one piece over the whole square, a single high corner four, and every other mask five" $ do
    forM_ [3, 6, 9, 12, 15] $ \value → do
      let key = occupied value
      length (convexPieces key) `shouldBe` 1
      -- The one piece stands on the whole square: a single bottom facet of area one.
      [faceFootprintArea face | face ← boundaryFaces key, faceKind face == BottomFace] `shouldBe` [1]
    forM_ [1, 2, 4, 8] $ \value → length (convexPieces (occupied value)) `shouldBe` 4
    forM_ [5, 10, 7, 11, 13, 14] $ \value → length (convexPieces (occupied value)) `shouldBe` 5
  it "have positive volume: some point lies strictly inside every plane of every piece" $
    forM_ [occupied value | value ← [1 .. 15]] $ \key →
      forM_ (convexPieces key) $ \piece →
        [() | p ← interior, all (\plane → planeAt plane p < 0) (piecePlanes piece)] `shouldSatisfy` (not . null)
  where
    interior = [V3 (a / 16) (b / 16) (c / 16) | a ← [1 .. 15], b ← [1 .. 15], c ← [1 .. 15]]

-- | Sample heights in eighths, from below the base to above the level.
levels ∷ [Rational]
levels = [fromIntegral k / 8 | k ← [-1 .. 16 ∷ Int]]

planeSpec ∷ Spec
planeSpec = describe "plane signs" $ do
  it "put a point strictly inside a piece's footprint and below the reference height below every plane of that piece" $
    [ (value, x, y, z)
    | value ← [1 .. 15]
    , (x, y) ← grid
    , x > 0 && x < 1 && y > 0 && y < 1 && not (onReferenceCut (x, y))
    , z ← levels
    , z > 0
    , Just h ← [surfaceHeightReference value x y]
    , z < h
    , let p = V3 x y z
          holding = [piece | piece ← convexPieces (occupied value), all (\plane → planeAt plane p < 0) (piecePlanes piece)]
    , length holding /= 1
    ]
      `shouldBe` []
  it "put a point on or below the reference height, above the base, inside the closed union" $
    [ (value, x, y, z)
    | value ← [1 .. 15]
    , (x, y) ← grid
    , z ← levels
    , z > 0
    , Just h ← [surfaceHeightReference value x y]
    , z <= h
    , let p = V3 x y z
    , not (any (\piece → all (\plane → planeAt plane p <= 0) (piecePlanes piece)) (convexPieces (occupied value)))
    ]
      `shouldBe` []
  it "put a point above the reference height, or below the base, positive on at least one plane of every piece" $
    [ (value, x, y, z)
    | value ← [1 .. 15]
    , (x, y) ← grid
    , z ← levels
    , Just h ← [surfaceHeightReference value x y]
    , z > h || z < 0
    , let p = V3 x y z
    , any (\piece → not (any (\plane → planeAt plane p > 0) (piecePlanes piece))) (convexPieces (occupied value))
    ]
      `shouldBe` []

facetSpec ∷ Spec
facetSpec = describe "external facets" $ do
  forM_ [1 .. 15] $ \value → describe ("corner mask " <> show value) $ do
    let key = occupied value
        facets = boundaryFaces key
        areaOf kind component = sum [component (vectorArea (faceVertices f)) | f ← facets, faceKind f == kind]
    it "lie on their planes and wind counter-clockwise seen from outside" $
      forM_ facets $ \facet → do
        forM_ (faceVertices facet) $ \v → planeAt (facePlane facet) v `shouldBe` 0
        dotV (vectorArea (faceVertices facet)) (planeNormal (facePlane facet)) `shouldSatisfy` (> 0)
    it "face up for tops, down for the bottom and outward on a cell side for walls" $
      forM_ facets $ \facet → do
        let area = vectorArea (faceVertices facet)
            onSide f = all f (faceVertices facet)
        case faceKind facet of
          TopFace → areaZ area `shouldSatisfy` (> 0)
          BottomFace → do
            (areaX area, areaY area) `shouldBe` (0, 0)
            areaZ area `shouldSatisfy` (< 0)
          WallFace North → do
            onSide (\(V3 _ y _) → y == 0) `shouldBe` True
            (areaX area, areaZ area) `shouldBe` (0, 0)
            areaY area `shouldSatisfy` (< 0)
          WallFace South → do
            onSide (\(V3 _ y _) → y == 1) `shouldBe` True
            (areaX area, areaZ area) `shouldBe` (0, 0)
            areaY area `shouldSatisfy` (> 0)
          WallFace East → do
            onSide (\(V3 x _ _) → x == 1) `shouldBe` True
            (areaY area, areaZ area) `shouldBe` (0, 0)
            areaX area `shouldSatisfy` (> 0)
          WallFace West → do
            onSide (\(V3 x _ _) → x == 0) `shouldBe` True
            (areaY area, areaZ area) `shouldBe` (0, 0)
            areaX area `shouldSatisfy` (< 0)
    it "cover the footprint where the reference is positive, with the top and the bottom each" $ do
      areaOf TopFace areaZ `shouldBe` referencePositiveArea value
      negate (areaOf BottomFace areaZ) `shouldBe` referencePositiveArea value
    it "give each wall the area under the reference along its side" $
      forM_ [North, East, South, West] $ \side → do
        let component = case side of
              North → negate . areaY
              South → areaY
              East → areaX
              West → negate . areaX
        areaOf (WallFace side) component `shouldBe` referenceWall value side
    it "close the surface and enclose exactly the volume under the reference" $ do
      foldr
        (\f (V3 a b c) → let V3 d e g = vectorArea (faceVertices f) in V3 (a + d) (b + e) (c + g))
        (V3 0 0 0)
        facets
        `shouldBe` V3 0 0 0
      sum [dotV (firstCorner f) (vectorArea (faceVertices f)) | f ← facets] / 3
        `shouldBe` referenceVolume value
  describe "the sides of the reference" $ do
    it "are linear: the height at a side's midpoint is the mean of its ends" $
      forM_ [(v, s) | v ← [1 .. 15], s ← [North, East, South, West]] $ \(v, s) → do
        let (a, b, m) = case s of
              North → ((0, 0), (1, 0), (1 / 2, 0))
              East → ((1, 0), (1, 1), (1, 1 / 2))
              South → ((0, 1), (1, 1), (1 / 2, 1))
              West → ((0, 0), (0, 1), (0, 1 / 2))
        referenceAt v m `shouldBe` (referenceAt v a + referenceAt v b) / 2
    it "give the bank of mask 1 a half on the north and west, and none on the east and south" $
      [referenceWall 1 s | s ← [North, East, South, West]] `shouldBe` [1 / 2, 0, 0, 1 / 2]
  where
    firstCorner facet = case faceVertices facet of
      v : _ → v
      [] → V3 0 0 0

clippingSpec ∷ Spec
clippingSpec = describe "clipping against the union of the pieces" $ do
  it "meets the solid of every corner key along a line exactly where the reference solid is" $
    [ (value, through, direction, z, t)
    | value ← [1 .. 15]
    , direction ← [V3 1 0 0, V3 0 1 0, V3 1 1 0, V3 1 (-1) 0]
    , through ← [(1 / 2, 1 / 2), (1 / 4, 3 / 4), (3 / 4, 1 / 4), (1 / 2, 1 / 4)]
    , z ← [1 / 8, 1 / 4, 1 / 2, 3 / 4, 1]
    , let V3 dx dy _ = direction
          origin = V3 (fst through - dx) (snd through - dy) z
          intervals = unionIntervals (pieceIntervals (occupied value) origin direction)
    , t ← [fromIntegral k / 64 | k ← [0 .. 128 ∷ Int]]
    , any (\(lo, hi) → lo <= t && t <= hi) intervals /= insideReference value (along origin direction t)
    ]
      `shouldBe` []
  it "recovers one entry and one exit across the internal cuts, along both diagonals of every mask that has them" $
    forM_ cutMasks $ \value →
      forM_ [(V3 (-1) (-1) (1 / 8), V3 1 1 0), (V3 (-1) 2 (1 / 8), V3 1 (-1) 0)] $ \(origin, direction) → do
        let crossed = pieceIntervals (occupied value) origin direction
        length crossed `shouldSatisfy` (> 1)
        (value, length (unionIntervals crossed)) `shouldBe` (value, 1)
  it "meets a vertical line in the segment from the base to the height, or in no more than a point" $
    [ (value, x, y, got)
    | value ← [1 .. 15]
    , (x, y) ← grid
    , let got = unionIntervals (pieceIntervals (occupied value) (V3 x y (-1)) (V3 0 0 1))
          want = case surfaceHeightReference value x y of
            Just h | h > 0 → [(1, 1 + h)]
            _ → []
    , if want == [] then any (\(lo, hi) → lo /= hi) got else got /= want
    ]
      `shouldBe` []

keyQuerySpec ∷ Spec
keyQuerySpec = describe "point and ray queries of a key" $ do
  it "classify every corner key as the reference solid does, a point of the solid being interior or boundary" $
    take
      5
      [ (value, point, got)
      | value ← [1 .. 15]
      , point@(V3 x y z) ← probePoints
      -- The reference counts the base under a height of zero, which the engine leaves empty.
      , z /= 0 || x < 0 || x > 1 || y < 0 || y > 1 || maybe True (> 0) (surfaceHeightReference value x y)
      , let got = classifyKeyPoint (occupied value) point
      , (got /= Exterior) /= insideReference value point
      ]
      `shouldBe` []
  it "see past the empty corner of a bank to the floor below, and stop on the bank inside it, in every turn and reflection" $
    forM_ symmetries $ \(moveMask, movePoint) → do
      let key = occupied (moveMask 1)
          (ox, oy) = movePoint (7 / 8, 7 / 8)
          (bx, by) = movePoint (5 / 8, 5 / 8)
          -- A descending ray over the bank and then over a full block one level down.
          contactBelow x y = case castFrom key (V3 x y 2) (V3 0 0 (-1)) of
            Just hit → ("bank", hitPoint hit)
            Nothing → ("floor", maybe (V3 x y (-9)) hitPoint (castFrom (occupied 15) (V3 x y 3) (V3 0 0 (-1))))
      forM_ [0, 1 / 8] $ \z → classifyKeyPoint key (V3 ox oy z) `shouldBe` Exterior
      castFrom key (V3 ox oy 0) (V3 0 0 1) `shouldBe` Nothing
      contactBelow ox oy `shouldBe` ("floor", V3 ox oy 1)
      contactBelow bx by `shouldBe` ("bank", V3 bx by (1 / 8))
  it "enter a shape through the face the ray reaches first, with that face's normal, and graze along a level one" $ do
    -- Mask 5 is level at a half over its diamond and rises to its north-west and south-east corners.
    let key = occupied 5
        gap = V3 (1 / 2) (1 / 2) (3 / 4)
        level = V3 (1 / 2) (1 / 2) (1 / 2)
    classifyKeyPoint key gap `shouldBe` Exterior
    hitSummary (castFrom key gap (V3 1 1 0))
      `shouldBe` Just (3 / 8, V3 (7 / 8) (7 / 8) (3 / 4), Enters, Just (TopFace, V3 (-1) (-1) 1))
    hitSummary (castFrom key gap (V3 (-1) (-1) 0))
      `shouldBe` Just (3 / 8, V3 (1 / 8) (1 / 8) (3 / 4), Enters, Just (TopFace, V3 1 1 1))
    hitSummary (castFrom key gap (V3 0 0 (-1))) `shouldBe` Just (1 / 4, level, Enters, Just (TopFace, V3 0 0 1))
    hitSummary (castFrom key level (V3 1 1 0)) `shouldBe` Just (0, level, Grazes, Just (TopFace, V3 0 0 1))
  it "see no surface on the internal cuts of any mask" $
    forM_ cutMasks $ \value →
      forM_ [(x, y) | x ← [1 / 4, 3 / 4], y ← [1 / 4, 3 / 4], referenceAt value (x, y) > 0] $ \(x, y) → do
        let onCut = V3 x y (referenceAt value (x, y) / 2)
        classifyKeyPoint (occupied value) onCut `shouldBe` Interior
        hitSummary (castFrom (occupied value) onCut (V3 0 0 1)) `shouldBe` Just (0, onCut, StartsInside, Nothing)
  it "meet each corner key exactly where the union of its pieces is met, from the first parameter" $
    take
      5
      [ (value, origin, direction, got)
      | value ← [1 .. 15]
      , origin ← rayOrigins
      , direction ← directions
      , let got = fmap hitParameter (castFrom (occupied value) origin direction)
            -- The helper clips a whole line; a ray keeps the part from zero on.
            ahead = [(max 0 lo, hi) | (lo, hi) ← unionIntervals (pieceIntervals (occupied value) origin direction), hi >= 0]
            want = case ahead of
              (lo, _) : _ → Just lo
              [] → Nothing
      , got /= want
      ]
      `shouldBe` []
  where
    -- Eighths and halves reach the creases, the apex and the base of every key.
    probeCoordinates = [-1 / 2, 0, 1 / 8, 1 / 4, 1 / 2, 3 / 4, 1, 3 / 2]
    probePoints = [V3 x y z | x ← probeCoordinates, y ← probeCoordinates, z ← probeCoordinates]
    rayOrigins = [V3 x y z | x ← [-1 / 2, 1 / 4, 1 / 2, 1], y ← [-1 / 2, 1 / 4, 1 / 2, 1], z ← [-1 / 2, 0, 1 / 4, 1 / 2, 1, 3 / 2]]
    directions = [V3 dx dy dz | dx ← [-1, 0, 1], dy ← [-1, 0, 1], dz ← [-1, 0, 1], (dx, dy, dz) /= (0, 0, 0)]
