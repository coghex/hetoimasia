-- | Examples for the canonical solids of the shape keys and their pure queries:
-- faces, rotation, side coverage, point membership and ray contact, and the
-- input checks.
--
-- Corner-surface heights, convex pieces and the reference comparison are the
-- business of "Test.Terrain.Corner". The expectations here are examples worked
-- by hand for the full block (mask 15) and the single-side slope (mask 12, the
-- surface @z = y@), and wall areas stated as a function of the mask bits alone,
-- which the library neither reads nor writes.
module Test.Terrain.Geometry (spec) where

import Control.Monad (forM_)
import Data.Bits (testBit)
import Data.List (nub, sort)
import Data.Maybe (fromMaybe, isJust)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Geometry
import Hetoimasia.Terrain.Opening (rotateFace)
import Hetoimasia.Terrain.Shape
import Test.Hspec
import Test.QuickCheck

type P = (Rational, Rational, Rational)

occupied ∷ Int → ShapeKey
occupied value = fromMaybe (error "mask zero is air") (resolveCorner (either (error . show) id (mkCornerMask value)))

-- | The full block, corner mask 15.
full ∷ ShapeKey
full = occupied 15

-- | Corner mask 12: the south-east and south-west corners high, so the surface
-- is @z = y@.
ramp ∷ ShapeKey
ramp = occupied 12

toP ∷ V3 → P
toP (V3 x y z) = (x, y, z)

point ∷ Rational → Rational → Rational → V3
point = V3

-- | The vector area of a polygon: half the sum of the cross products of
-- consecutive corners. Its direction is the outward normal for corners that
-- wind counter-clockwise seen from outside, and its length is the area.
vectorArea ∷ [P] → P
vectorArea corners = half (foldr add (0, 0, 0) (zipWith crossP corners (drop 1 corners <> take 1 corners)))
  where
    half (a, b, c) = (a / 2, b / 2, c / 2)
    crossP (a, b, c) (d, e, f) = (b * f - c * e, c * d - a * f, a * e - b * d)

add ∷ P → P → P
add (a, b, c) (d, e, f) = (a + d, b + e, c + f)

-- | The faces of a key gathered by kind, as sorted (kind, (corners, vector
-- area)) pairs: the distinct corners of the kind's facets and the sum of their
-- vector areas. Two triangulations of one folded surface compare equal.
faceSet ∷ ShapeKey → [(FaceKind, ([P], P))]
faceSet key =
  sort
    [ (kind, (sort (nub (concatMap (map toP . faceVertices) facets)), foldr (add . vectorArea . map toP . faceVertices) (0, 0, 0) facets))
    | kind ← nub (map faceKind faces)
    , let facets = [face | face ← faces, faceKind face == kind]
    ]
  where
    faces = boundaryFaces key

-- | The tests' own positive quarter turn of a local point, applied repeatedly:
-- East of the cell becomes South, so @(x, y)@ goes to @(1 - y, x)@.
quarter ∷ P → P
quarter (x, y, z) = (1 - y, x, z)

rotated ∷ Int → P → P
rotated count = (!! count) . iterate quarter

-- | A vector (an area, not a position) after a number of positive quarter turns:
-- the turn of the plane without its translation, @(x, y, z)@ to @(-y, x, z)@.
rotatedVector ∷ Int → P → P
rotatedVector count = (!! count) . iterate (\(x, y, z) → (negate y, x, z))

spec ∷ Spec
spec = describe "Geometry" $ do
  faceSpec
  rotationSpec
  coverageSpec
  membershipSpec
  raySpec
  inputSpec

faceSpec ∷ Spec
faceSpec = describe "the external faces of a key" $ do
  it "give the full block the six faces of the unit cube, each with its outward vector area" $
    faceSet full
      `shouldBe` sort
        [ (BottomFace, (sort [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], (0, 0, -1)))
        , (TopFace, (sort [(0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)], (0, 0, 1)))
        , (WallFace North, (sort [(0, 0, 0), (1, 0, 0), (1, 0, 1), (0, 0, 1)], (0, -1, 0)))
        , (WallFace East, (sort [(1, 0, 0), (1, 1, 0), (1, 1, 1), (1, 0, 1)], (1, 0, 0)))
        , (WallFace South, (sort [(1, 1, 0), (0, 1, 0), (0, 1, 1), (1, 1, 1)], (0, 1, 0)))
        , (WallFace West, (sort [(0, 1, 0), (0, 0, 0), (0, 0, 1), (0, 1, 1)], (-1, 0, 0)))
        ]
  it "give the single-side slope its sloping top, its full south wall and the two triangular side walls" $
    faceSet ramp
      `shouldBe` sort
        [ (BottomFace, (sort [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], (0, 0, -1)))
        , (TopFace, (sort [(0, 0, 0), (1, 0, 0), (1, 1, 1), (0, 1, 1)], (0, -1, 1)))
        , (WallFace East, (sort [(1, 0, 0), (1, 1, 0), (1, 1, 1)], (1 / 2, 0, 0)))
        , (WallFace South, (sort [(1, 1, 0), (0, 1, 0), (0, 1, 1), (1, 1, 1)], (0, 1, 0)))
        , (WallFace West, (sort [(0, 1, 0), (0, 0, 0), (0, 1, 1)], (-1 / 2, 0, 0)))
        ]
  it "give the full block six faces and each single-side slope five, one of each kind" $
    forM_ [(15, 6), (3, 5), (6, 5), (9, 5), (12, 5)] $ \(mask, count) → do
      let faces = boundaryFaces (occupied mask)
      length faces `shouldBe` count
      length (nub (map faceKind faces)) `shouldBe` count
  it "list faces in canonical order, top surfaces first and the bottom last" $
    forM_ allShapeKeys $ \key → do
      let kinds = map faceKind (boundaryFaces key)
      kinds `shouldBe` sort kinds
  it "wind counter-clockwise seen from outside" $
    forM_ allShapeKeys $ \key →
      forM_ (boundaryFaces key) $ \face →
        dotP (newell (map toP (faceVertices face))) (toP (planeNormal (facePlane face))) `shouldSatisfy` (> 0)
  it "reach height one for every key: some face corner is at the top of the cell" $
    forM_ allShapeKeys $ \key →
      maximum [z | face ← boundaryFaces key, V3 _ _ z ← faceVertices face] `shouldBe` 1
  where
    dotP (a, b, c) (d, e, f) = a * d + b * e + c * f
    -- The vector area of a polygon, by the shoelace sum of cross products.
    newell ∷ [P] → P
    newell corners =
      foldr add (0, 0, 0) (zipWith crossP corners (drop 1 corners <> take 1 corners))
    crossP (a, b, c) (d, e, f) = (b * f - c * e, c * d - a * f, a * e - b * d)

rotationSpec ∷ Spec
rotationSpec = describe "quarter turns of the geometry" $ do
  it "give the turned key the turned faces: corners turned with the cell, walls with their sides" $
    forM_ allShapeKeys $ \key →
      forM_ [0 .. 3] $ \count →
        faceSet (rotateKey (turns count) key)
          `shouldBe` sort [(rotateFace (turns count) kind, (sort (map (rotated count) corners), rotatedVector count area)) | (kind, (corners, area)) ← faceSet key]
  it "rotates points the way the key rotates, so one authority serves faces and picking" $
    forM_ allShapeKeys $ \key →
      forM_ [0 .. 3] $ \count →
        sort (nub [toP (rotatePoint (turns count) v) | face ← boundaryFaces key, v ← faceVertices face])
          `shouldBe` sort (nub [toP v | face ← boundaryFaces (rotateKey (turns count) key), v ← faceVertices face])
  it "restores a point after four turns and keeps the centre fixed" $ do
    let p = point (1 / 3) (2 / 7) (5 / 11)
    rotatePoint (turns 4) p `shouldBe` p
    rotatePoint (turns 1) (point (1 / 2) (1 / 2) 0) `shouldBe` point (1 / 2) (1 / 2) 0
  it "turns the slope rising to the south into the one rising to the west: a world key moves only its mask" $ do
    -- Mask 12 seen with one positive turn is mask 9: the south-east and south-west corners move to the south-west and north-west.
    rotateKey (turns 1) ramp `shouldBe` occupied 9
    faceSet (occupied 9) `shouldBe` sort [(rotateFace (turns 1) kind, (sort (map (rotated 1) corners), rotatedVector 1 area)) | (kind, (corners, area)) ← faceSet ramp]

-- | The oracle for a wall's area: the surface is linear along a side, so the
-- wall is the mean of its two corner heights, each 1 when the corner's mask bit
-- is set. Stated from the bits alone (north-west 1, north-east 2, south-east 4,
-- south-west 8).
wallArea ∷ Int → Side → Rational
wallArea mask side = (high a + high b) / 2
  where
    (a, b) = case side of
      North → (0, 1)
      East → (1, 2)
      South → (2, 3)
      West → (3, 0)
    high ∷ Int → Rational
    high bitNumber = if testBit mask bitNumber then 1 else 0

coverageSpec ∷ Spec
coverageSpec = describe "face coverage of the cell sides" $ do
  it "matches the area stated from the mask bits for every key and side" $
    forM_ [1 .. 15] $ \mask →
      map (sideCoverageArea (occupied mask)) allSides `shouldBe` map (wallArea mask) allSides
  it "classifies the coverage as none, partial or full" $
    forM_ [1 .. 15] $ \mask →
      map (sideCoverage (occupied mask)) allSides `shouldBe` map (coverageOf . wallArea mask) allSides
  it "covers every side of the full block in full" $
    map (sideCoverage full) allSides `shouldBe` replicate 4 FullCoverage
  it "has a fully covered side only where both its corners are high" $ do
    sideCoverage ramp South `shouldBe` FullCoverage
    sideCoverage ramp North `shouldBe` NoCoverage
    sideCoverage ramp East `shouldBe` PartialCoverage
  where
    coverageOf ∷ Rational → Coverage
    coverageOf 0 = NoCoverage
    coverageOf 1 = FullCoverage
    coverageOf _ = PartialCoverage

membershipSpec ∷ Spec
membershipSpec = describe "point membership" $ do
  forM_ examples $ \(name, key, p, expected) →
    it ("classifies " <> show (toP p) <> " in " <> name <> " as " <> show expected) $
      classifyKeyPoint key p `shouldBe` expected
  it "tells a shared face, edge and vertex between two cells apart from the interior of either" $ do
    -- The east face of one cell and the west face of its east neighbour are the same plane.
    classifyKeyPoint full (point 1 (1 / 2) (1 / 2)) `shouldBe` Boundary
    classifyKeyPoint full (point 0 (1 / 2) (1 / 2)) `shouldBe` Boundary
    classifyKeyPoint full (point 1 1 (1 / 2)) `shouldBe` Boundary
    classifyKeyPoint full (point 1 1 1) `shouldBe` Boundary
  it "keeps a lowered side's zero-thickness edge on the boundary, and the air above it outside" $ do
    classifyKeyPoint ramp (point (1 / 2) 0 0) `shouldBe` Boundary
    classifyKeyPoint ramp (point (1 / 2) 0 (1 / 1000)) `shouldBe` Exterior
  where
    examples ∷ [(String, ShapeKey, V3, PointClass)]
    examples =
      [ ("the full block", full, point (1 / 2) (1 / 2) (1 / 2), Interior)
      , ("the full block", full, point (1 / 2) (1 / 2) 1, Boundary)
      , ("the full block", full, point (1 / 2) (1 / 2) (1001 / 1000), Exterior)
      , ("the full block", full, point (1 / 2) (1 / 2) (-1 / 1000), Exterior)
      , ("the full block", full, point (-1 / 1000) (1 / 2) (1 / 2), Exterior)
      , ("the full block", full, point 5 5 5, Exterior)
      , ("mask 12", ramp, point (1 / 2) (1 / 2) (1 / 4), Interior)
      , ("mask 12", ramp, point (1 / 2) (1 / 2) (1 / 2), Boundary)
      , ("mask 12", ramp, point (1 / 2) (1 / 2) (3 / 4), Exterior)
      , ("mask 12", ramp, point (1 / 2) (1 / 10) (1 / 5), Exterior)
      , ("mask 12", ramp, point (1 / 2) 1 1, Boundary)
      ]

-- | Rational points around the unit cell on a grid fine enough to hit its
-- faces, edges and vertices, with a share of off-grid values.
genPoint ∷ Gen V3
genPoint = V3 <$> coordinate <*> coordinate <*> coordinate
  where
    coordinate = frequency [(4, (/ 4) . fromInteger <$> choose (-2, 6)), (1, (/ 7) . fromInteger <$> choose (-3, 10))]

hit ∷ ShapeKey → V3 → V3 → Maybe RayHit
hit key origin direction = either (const Nothing) (castKeyRay key) (mkRay origin direction)

hitOrFail ∷ ShapeKey → V3 → V3 → IO RayHit
hitOrFail key origin direction = case hit key origin direction of
  Just found → pure found
  Nothing → expectationFailure "the ray should hit" >> error "unreachable"

faceKindOf ∷ RayHit → Maybe FaceKind
faceKindOf = fmap faceKind . hitFace

raySpec ∷ Spec
raySpec = describe "ray queries" $ do
  it "hits the top of a full block from above, entering the top face" $ do
    found ← hitOrFail full (point (1 / 2) (1 / 2) 2) (point 0 0 (-1))
    hitParameter found `shouldBe` 1
    toP (hitPoint found) `shouldBe` (1 / 2, 1 / 2, 1)
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just TopFace
  it "hits a slope at its own height" $ do
    found ← hitOrFail ramp (point (1 / 2) (1 / 4) 2) (point 0 0 (-1))
    hitParameter found `shouldBe` 7 / 4
    toP (hitPoint found) `shouldBe` (1 / 2, 1 / 4, 1 / 4)
    faceKindOf found `shouldBe` Just TopFace
  it "enters a slope through its top, not through the lowered side's empty wall" $ do
    found ← hitOrFail ramp (point (1 / 2) (-1) (1 / 4)) (point 0 1 0)
    hitParameter found `shouldBe` 5 / 4
    toP (hitPoint found) `shouldBe` (1 / 2, 1 / 4, 1 / 4)
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just TopFace
  it "enters through a side wall" $ do
    found ← hitOrFail full (point (-1) (1 / 2) (1 / 2)) (point 1 0 0)
    hitParameter found `shouldBe` 1
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just (WallFace West)
  it "enters a full block from below through the bottom" $ do
    found ← hitOrFail full (point (1 / 2) (1 / 2) (-3)) (point 0 0 1)
    hitParameter found `shouldBe` 3
    faceKindOf found `shouldBe` Just BottomFace
  it "misses a ray that never comes near, and one parallel and outside" $ do
    hit full (point (1 / 2) (1 / 2) 2) (point 1 0 0) `shouldBe` Nothing
    hit full (point 3 3 3) (point 1 1 1) `shouldBe` Nothing
    hit full (point (1 / 2) (1 / 2) 2) (point 0 0 1) `shouldBe` Nothing
  it "starts inside with no face when the origin is interior" $ do
    found ← hitOrFail full (point (1 / 2) (1 / 2) (1 / 2)) (point 0 0 1)
    hitParameter found `shouldBe` 0
    hitContact found `shouldBe` StartsInside
    hitFace found `shouldBe` Nothing
  it "enters at t = 0 from an origin on the boundary that moves inward" $ do
    found ← hitOrFail full (point (1 / 2) (1 / 2) 1) (point 0 0 (-1))
    hitParameter found `shouldBe` 0
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just TopFace
  it "grazes at t = 0 from an origin on the boundary that moves outward" $ do
    found ← hitOrFail full (point (1 / 2) (1 / 2) 1) (point 0 0 1)
    hitParameter found `shouldBe` 0
    hitContact found `shouldBe` Grazes
    faceKindOf found `shouldBe` Just TopFace
  it "grazes a ray that runs along an edge, at its first contact point" $ do
    found ← hitOrFail full (point (-1) 0 1) (point 1 0 0)
    hitParameter found `shouldBe` 1
    toP (hitPoint found) `shouldBe` (0, 0, 1)
    hitContact found `shouldBe` Grazes
    -- The edge belongs to the top and the north wall; the top comes first.
    faceKindOf found `shouldBe` Just TopFace
  it "grazes a ray that lies in a face plane, never entering through that face" $ do
    found ← hitOrFail full (point (-1) (1 / 2) 1) (point 1 0 0)
    hitContact found `shouldBe` Grazes
    faceKindOf found `shouldBe` Just TopFace
  it "enters through a vertex by the first face, in canonical order, that it moves into" $ do
    found ← hitOrFail full (point (-1) (-1) 2) (point 1 1 (-1))
    hitParameter found `shouldBe` 1
    toP (hitPoint found) `shouldBe` (0, 0, 1)
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just TopFace
  it "enters through an edge by the first face, in canonical order, that it moves into" $ do
    -- The top-north edge belongs to the top and the north wall, and the ray moves into both.
    found ← hitOrFail full (point (1 / 2) (-1) 2) (point 0 1 (-1))
    hitParameter found `shouldBe` 1
    toP (hitPoint found) `shouldBe` (1 / 2, 0, 1)
    hitContact found `shouldBe` Enters
    faceKindOf found `shouldBe` Just TopFace
  it "agrees with point classification: the first non-exterior sample is never before the hit, and a miss has none" $
    property $ forAll ((,,) <$> elements allShapeKeys <*> genPoint <*> genDirection) $ \(key, origin, direction) →
      let samples = [(t, classifyKeyPoint key (origin `along` (t, direction))) | t ← map (/ 8) [0 .. 48]]
          touching = [t | (t, c) ← samples, c /= Exterior]
       in case hit key origin direction of
            Nothing → counterexample "a miss with a sample inside" (null touching)
            Just found →
              let earlier = [t | t ← touching, t < hitParameter found]
               in conjoin
                    [ counterexample "a sample precedes the hit" (null earlier)
                    , counterexample "the hit point is exterior" (classifyKeyPoint key (hitPoint found) /= Exterior)
                    , counterexample "the hit point is not on the ray" (hitPoint found === origin `along` (hitParameter found, direction))
                    , counterexample "no face for a boundary hit" (isJust (hitFace found) === (hitContact found /= StartsInside))
                    ]
  where
    along (V3 ox oy oz) (t, V3 dx dy dz) = V3 (ox + t * dx) (oy + t * dy) (oz + t * dz)

genDirection ∷ Gen V3
genDirection =
  (V3 <$> component <*> component <*> component) `suchThat` (/= V3 0 0 0)
  where
    component = (/ 2) . fromInteger <$> choose (-4, 4)

inputSpec ∷ Spec
inputSpec = describe "inputs" $ do
  it "refuses a ray with no direction" $
    mkRay (point 0 0 0) (point 0 0 0) `shouldBe` Left ZeroLengthDirection
  it "refuses a non-finite floating-point component, in the origin or the direction" $ do
    mkRayFromDoubles (nan, 0, 0) (0, 0, 1) `shouldBe` Left NonFiniteComponent
    mkRayFromDoubles (0, 0, 0) (0, infinity, 1) `shouldBe` Left NonFiniteComponent
    mkRayFromDoubles (0, 0, 0) (0, 0, negate infinity) `shouldBe` Left NonFiniteComponent
    v3FromDoubles 0 nan 0 `shouldBe` Left NonFiniteComponent
    v3FromDoubles infinity 0 0 `shouldBe` Left NonFiniteComponent
  it "reports a non-finite component before a zero direction" $
    mkRayFromDoubles (nan, 0, 0) (0, 0, 0) `shouldBe` Left NonFiniteComponent
  it "converts finite floating-point input exactly" $ do
    v3FromDoubles 0.5 0.25 (-2) `shouldBe` Right (point (1 / 2) (1 / 4) (-2))
    fmap rayOrigin (mkRayFromDoubles (0.5, 0.5, 2) (0, 0, -1)) `shouldBe` Right (point (1 / 2) (1 / 2) 2)
    fmap rayDirection (mkRayFromDoubles (0.5, 0.5, 2) (0, 0, -1)) `shouldBe` Right (point 0 0 (-1))
    fmap (fmap hitParameter . castKeyRay full) (mkRayFromDoubles (0.5, 0.5, 2) (0, 0, -1)) `shouldBe` Right (Just 1)
  it "places a cell-local point in tile space exactly, at the extreme coordinates" $ do
    let axisOf = either (error . show) id . axisFromInteger
        far = TileCoord (axisOf 4611686018427387903) (axisOf (-4611686018427387904)) (axisOf 0)
    cellWorldPoint far (point 1 (1 / 2) (1 / 4))
      `shouldBe` point 4611686018427387904 (-9223372036854775807 / 2) (1 / 4)
  where
    nan = 0 / 0 ∷ Double
    infinity = 1 / 0 ∷ Double
