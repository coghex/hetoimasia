-- | The canonical unit-cell solid of every corner shape key, and its pure
-- membership and intersection semantics.
--
-- This module is the one geometric authority later consumers share: face
-- generation, cutaway coverage and picking all read the same pieces, so they
-- cannot drift into unrelated approximations. See the package README for the
-- full contract, the reference mapping and the rationale.
--
-- = Cell frame
--
-- A cell's local frame has X to the East, Y to the South (North is toward
-- negative Y) and Z up; the cell occupies @[0,1]³@ and its base is its tile's
-- elevation. 'cellWorldPoint' places a local point in tile space exactly.
--
-- = The solid of a key
--
-- A corner mask (see "Hetoimasia.Terrain.Shape") assigns each corner of the
-- footprint the height 0 or 1. The footprint is divided into convex patches,
-- triangles or quadrilaterals, and the surface is planar on each. A mask whose
-- four corners lie in one plane (the full block, mask 15, and the single-side
-- slopes 3, 6, 9 and 12) is one patch over the whole square. Every other mask
-- has five: each side's midpoint is at the mean height of the side's corners,
-- and joining adjacent midpoints leaves a diamond and a triangle at each
-- corner. Each high corner therefore contributes a quarter of the cell's volume.
-- Its height is 'surfaceHeight', and every key reaches height one. A solid of a
-- key is the union of its 'convexPieces': one closed convex piece for each patch
-- with a corner above the base. The full block and each slope are one piece, a
-- single high corner is four, because the triangle opposite it is at the base
-- and leaves an eighth of the footprint empty, and every other key is five,
-- which is the most any key has. No key is derived from a neighbor: removing a
-- tile reshapes nothing.
--
-- The cell's empty space, the portion strictly above the surface, and the
-- openings the solid leaves on each cell face are the business of
-- "Hetoimasia.Terrain.Opening", which derives them from this module's pieces so
-- the two cannot disagree.
--
-- A piece supplies its half-spaces through 'piecePlanes'. A ray meets the union
-- of its pieces over the union of its per-piece parameter intervals: the
-- intervals of two pieces that share a partition (an internal cut between two
-- patches) touch there, and entry and exit
-- belong to the union, not to a piece. The external facets, 'boundaryFaces',
-- leave out that internal partition and every face of no area, so clipping
-- cannot meet a phantom floor under the flat corner of a bank. The query
-- 'surfaceHeight' still reports height zero there.
--
-- 'classifyKeyPoint' and 'castKeyRay' are the point and ray queries of a key,
-- exact against the external boundary of the union. A point on a partition
-- between two pieces is 'Interior', not 'Boundary', and a ray crossing one
-- neither exits nor re-enters.
--
-- = Exactness and conventions
--
-- Every value is an exact 'Rational'; there is no floating-point arithmetic
-- and so no tolerance. A contact is tangential exactly when its rational
-- parameter says so. The solid is /closed/: its boundary belongs to it, so two
-- cells that share a face, edge or vertex touch. 'classifyPoint' separates
-- 'Interior', 'Boundary' and 'Exterior'. Floating-point input is accepted only
-- through 'v3FromDoubles' and 'mkRayFromDoubles', which refuse non-finite
-- components.
--
-- State, ownership and lifetime: none. Every value is immutable and every
-- function pure.
module Hetoimasia.Terrain.Geometry
  ( -- * Points
    V3 (..)
  , GeometryError (..)
  , v3FromDoubles
  , cellWorldPoint
  , rotatePoint

    -- * Planes and faces
  , Plane (..)
  , FaceKind (..)
  , Face (..)
  , faceFootprintArea

    -- * Pieces and facets of a shape key
  , ConvexPiece
  , convexPieces
  , piecePlanes
  , boundaryFaces
  , surfaceHeight

    -- * Face coverage
  , Coverage (..)
  , sideCoverageArea
  , sideCoverage

    -- * Membership
  , PointClass (..)
  , classifyKeyPoint

    -- * Ray and segment queries
  , Ray
  , rayOrigin
  , rayDirection
  , mkRay
  , mkRayFromDoubles
  , Contact (..)
  , RayHit (..)
  , castKeyRay
  ) where

import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Internal.Corner
import Hetoimasia.Terrain.Internal.Polytope
import Hetoimasia.Terrain.Internal.Shape

-- | Why a geometric input was refused.
data GeometryError
  = -- | A floating-point component that is NaN or infinite.
    NonFiniteComponent
  | -- | A ray direction or a segment with no length.
    ZeroLengthDirection
  | -- | A footprint sample outside the closed unit square @[0,1]²@.
    OutsideCellSquare
  deriving stock (Eq, Show)

-- | A floating-point triple as an exact point, refusing NaN and infinity.
v3FromDoubles ∷ Double → Double → Double → Either GeometryError V3
v3FromDoubles x y z
  | any (\value → isNaN value || isInfinite value) [x, y, z] = Left NonFiniteComponent
  | otherwise = Right (V3 (toRational x) (toRational y) (toRational z))

-- | A cell-local point placed in tile space: the tile's exact integer
-- coordinates added to the local point. Nothing is converted to floating point,
-- so a point is exact at the extreme coordinates.
cellWorldPoint ∷ TileCoord → V3 → V3
cellWorldPoint (TileCoord x y z) (V3 a b c) =
  V3 (toRational (axisValue x) + a) (toRational (axisValue y) + b) (toRational (axisValue z) + c)

-- | Rotate a cell-local point about the cell's vertical centre axis by quarter
-- turns, in the compass sense of 'rotateSide': one positive turn takes North to
-- East, which takes local @(x, y)@ to @(1 - y, x)@. Z is unchanged. A solid of
-- key @k@ rotated by @t@ is the solid of @rotateKey t k@.
rotatePoint ∷ Turns → V3 → V3
rotatePoint count point@(V3 x y z) = case turnCount count of
  0 → point
  1 → V3 (1 - y) x z
  2 → V3 (1 - x) (1 - y) z
  _ → V3 y (1 - x) z

-- | The kind of a face. The derived order is the canonical face order used to
-- break ties: top surfaces, then the walls North, East, South, West, then the
-- bottom.
data FaceKind = TopFace | WallFace Side | BottomFace
  deriving stock (Eq, Ord, Show)

-- | One face of a solid: its kind, its supporting plane (normal pointing out)
-- and its corners in counter-clockwise order seen from outside.
data Face = Face
  { faceKind ∷ !FaceKind
  , facePlane ∷ !Plane
  , faceVertices ∷ ![V3]
  }
  deriving stock (Eq, Show)

-- | One closed convex piece of a key's solid, with positive volume. Obtain
-- pieces with 'convexPieces'.
--
-- The type is positional, with a plain accessor function rather than a field
-- label: a client cannot rewrite the planes of a piece. Each plane
-- carries the kind of face it can bound, or none when it is a partition shared
-- with another piece.
data ConvexPiece = ConvexPiece ![(Maybe FaceKind, Plane)] ![V3]
  deriving stock (Eq, Show)

-- | The bounding half-spaces of a piece, @normal · p <= offset@ with the normal
-- pointing out of the piece. A face of no area is still a plane here.
piecePlanes ∷ ConvexPiece → [Plane]
piecePlanes (ConvexPiece tagged _) = map snd tagged

-- | The faces of a piece that lie on the external boundary of the solid, in
-- canonical order. The partition a piece shares with another is not one.
pieceFaces ∷ ConvexPiece → [Face]
pieceFaces (ConvexPiece tagged vertices) =
  sortOn
    faceKind
    [ Face kind plane polygon
    | (Just kind, plane) ← tagged
    , Just polygon ← [facePolygon plane vertices]
    ]

-- | The closed convex pieces whose union is the solid of a key, each of
-- positive volume: one piece for each patch of its surface that rises above the
-- base, so at most five. The full block and each single-side slope have one, a
-- bank with one high corner has four, and two opposite high corners and a
-- three-high mask have five. No piece lies under the flat corner of a bank. The
-- order carries no identity.
convexPieces ∷ ShapeKey → [ConvexPiece]
convexPieces key = Map.findWithDefault [] key pieceTable

pieceTable ∷ Map.Map ShapeKey [ConvexPiece]
pieceTable = Map.fromList [(key, build key) | key ← allShapeKeys]
  where
    build (CornerKey mask) = [piece (patchPlanes p) | p ← cornerPatches mask, patchHasVolume p]
    patchPlanes p =
      [(fmap WallFace side, plane) | (side, plane) ← patchEdges p]
        <> [(Just BottomFace, Plane (V3 0 0 (-1)) 0), (Just TopFace, patchTop p)]
    piece tagged = ConvexPiece tagged (polytopeVertices (map snd tagged))

-- | The faces on the external boundary of a key's solid, in canonical order
-- (top surfaces, the walls North, East, South, West, then the bottom), each with
-- its supporting plane and its corners counter-clockwise seen from outside. A
-- partition between two pieces is internal and is not returned, and neither is a
-- face of no area. A key with more than one piece can have several faces of one
-- kind. A key with one piece has at most one face of each kind: six
-- for the full block and five for a single-side slope, whose wall under its low
-- edge has no area.
boundaryFaces ∷ ShapeKey → [Face]
boundaryFaces = map fst . externalFacets

-- | The external facets of a key in 'boundaryFaces' order, each with the piece
-- it bounds, so that a point is on a facet exactly when it lies in that piece
-- and on the facet's plane.
externalFacets ∷ ShapeKey → [(Face, ConvexPiece)]
externalFacets key = Map.findWithDefault [] key facetTable

facetTable ∷ Map.Map ShapeKey [(Face, ConvexPiece)]
facetTable =
  Map.fromList
    [ (key, sortOn (faceKind . fst) [(face, piece) | piece ← convexPieces key, face ← pieceFaces piece])
    | key ← allShapeKeys
    ]

-- | Whether a point lies in the closed piece.
pieceContains ∷ ConvexPiece → V3 → Bool
pieceContains piece point = all (\plane → planeValue plane point <= 0) (piecePlanes piece)

-- | Whether a point of the closed piece lies on one of its external planes: a
-- side of the cell, the base or the surface. The solid reaches past none of
-- them there, so every such point is on the solid's external boundary, a point
-- on a face of no area included.
pieceOnSurface ∷ ConvexPiece → V3 → Bool
pieceOnSurface (ConvexPiece tagged _) point =
  any (\(kind, plane) → isJust kind && planeValue plane point == 0) tagged

-- | The exact height of a key's surface, normalized so the level is one, at a
-- footprint point @(x, y)@ of the closed unit square. A point outside the square
-- is refused for every key, air included; inside it, air (@Nothing@) has no
-- height. A key's height is that of its surface; the flat corner of a bank is
-- height zero, which is a height and not the absence of one.
surfaceHeight ∷ Maybe ShapeKey → Rational → Rational → Either GeometryError (Maybe Rational)
surfaceHeight key x y
  | x < 0 || x > 1 || y < 0 || y > 1 = Left OutsideCellSquare
  | otherwise = Right (fmap height key)
  where
    height (CornerKey mask) = cornerHeight mask x y

-- | The area of a face's projection on its kind's own plane: the footprint for
-- a top or bottom face, the wall's own plane for a wall. Exact.
faceFootprintArea ∷ Face → Rational
faceFootprintArea face = case faceKind face of
  WallFace _ → polygonArea (faceVertices face)
  _ → polygonArea [V3 x y 0 | V3 x y _ ← faceVertices face]

-- | How much of a cell side a shape's wall covers.
data Coverage = NoCoverage | PartialCoverage | FullCoverage
  deriving stock (Eq, Ord, Show)

-- | The exact area of a side's wall of a key's solid, in @[0, 1]@, summed over
-- the external wall facets of 'boundaryFaces'. A side the solid never reaches
-- has none; mask 15 covers every side in full.
sideCoverageArea ∷ ShapeKey → Side → Rational
sideCoverageArea key side =
  sum [faceFootprintArea face | face ← boundaryFaces key, faceKind face == WallFace side]

-- | 'sideCoverageArea' as none, partial or full coverage of the cell side.
sideCoverage ∷ ShapeKey → Side → Coverage
sideCoverage key side = case sideCoverageArea key side of
  0 → NoCoverage
  1 → FullCoverage
  _ → PartialCoverage

-- | Where a point lies relative to the closed solid of a key.
data PointClass = Interior | Boundary | Exterior
  deriving stock (Eq, Show)

-- | Where a point lies relative to the closed solid of a key, which is the
-- union of its pieces: exterior when no piece holds the point, boundary when it
-- lies on a piece's external plane, and interior otherwise, which includes a
-- point on a partition between two pieces. The solid is closed, so a boundary
-- point belongs to it.
classifyKeyPoint ∷ ShapeKey → V3 → PointClass
classifyKeyPoint key point
  | null holding = Exterior
  | any (`pieceOnSurface` point) holding = Boundary
  | otherwise = Interior
  where
    holding = filter (`pieceContains` point) (convexPieces key)

-- | A ray: an origin and a nonzero direction. Obtain one with 'mkRay'.
--
-- Positional, with plain accessor functions, so that no field label lets a client
-- rewrite the direction to zero with record-update syntax.
data Ray = Ray !V3 !V3
  deriving stock (Eq, Show)

-- | Where the ray starts.
rayOrigin ∷ Ray → V3
rayOrigin (Ray origin _) = origin

-- | The nonzero direction.
rayDirection ∷ Ray → V3
rayDirection (Ray _ direction) = direction

-- | A ray with a nonzero direction, refusing a zero direction.
mkRay ∷ V3 → V3 → Either GeometryError Ray
mkRay origin direction
  | direction == V3 0 0 0 = Left ZeroLengthDirection
  | otherwise = Right (Ray origin direction)

-- | A ray from floating-point components, refusing NaN and infinity before a
-- zero direction.
mkRayFromDoubles ∷ (Double, Double, Double) → (Double, Double, Double) → Either GeometryError Ray
mkRayFromDoubles (ox, oy, oz) (dx, dy, dz) = do
  origin ← v3FromDoubles ox oy oz
  direction ← v3FromDoubles dx dy dz
  mkRay origin direction

-- | How the first contact meets the solid.
data Contact
  = -- | The origin is strictly inside the solid; no face is entered.
    StartsInside
  | -- | The query passes from the exterior into the interior at the hit point,
    -- through the reported face.
    Enters
  | -- | The query touches the closed solid without entering its interior: at one
    -- boundary point (an edge or a vertex, or a surface seen edge-on), or along
    -- a stretch that lies inside a boundary plane. The reported face is the
    -- first, in canonical order, that contains the point.
    Grazes
  deriving stock (Eq, Show)

-- | The first contact of a ray or segment with a closed solid.
data RayHit = RayHit
  { hitParameter ∷ !Rational
  -- ^ @t@ with @hitPoint = origin + t * direction@; at least zero.
  , hitPoint ∷ !V3
  , hitFace ∷ !(Maybe Face)
  -- ^ The face entered or touched; 'Nothing' only for 'StartsInside'.
  , hitContact ∷ !Contact
  }
  deriving stock (Eq, Show)

-- | For each plane: the value at the origin and its rate along the direction.
planeRates ∷ [Plane] → V3 → V3 → [(Rational, Rational)]
planeRates planes origin direction = [(planeValue plane origin, dot (planeNormal plane) direction) | plane ← planes]

-- | The parameters, over @t >= 0@, at which a ray is inside every closed
-- half-space of a bounded convex region: the first and the last, or 'Nothing'
-- when the ray misses it.
rayInterval ∷ [Plane] → V3 → V3 → Maybe (Rational, Rational)
rayInterval planes origin direction
  | any outsideParallel constraints = Nothing
  | enter > leave = Nothing
  | otherwise = Just (enter, leave)
  where
    constraints = planeRates planes origin direction
    outsideParallel (c, s) = s == 0 && c > 0
    entries = [negate c / s | (c, s) ← constraints, s < 0]
    exits = [negate c / s | (c, s) ← constraints, s > 0]
    enter = maximum (0 : entries)
    leave = if null exits then enter else minimum exits

-- | The first contact of a ray, over @t >= 0@, with the closed solid of a key,
-- or 'Nothing' when it misses. The ray is cast against the union of the key's
-- pieces, with these rules applied to the closed union and not to a piece:
--
-- * The first contact is the earliest parameter at which any piece is met. An
--   origin strictly inside the union, a point on a partition included, is
--   'StartsInside' at @t = 0@.
-- * The contact is 'Enters' when the ray goes on into the interior of the union
--   from the first contact, which it does unless it lies in the plane of an
--   external facet there, or touches the union at that one parameter. The face
--   is the first facet of 'boundaryFaces' that contains the point and that the
--   ray moves against. Two facets in one plane are told apart by the polygon,
--   not by the plane.
-- * Otherwise it 'Grazes', reporting the first facet of 'boundaryFaces' that
--   contains the point.
--
-- A partition between pieces is no facet: a ray crossing one meets neither an
-- exit nor an entry, and a ray in its plane is inside the solid.
castKeyRay ∷ ShapeKey → Ray → Maybe RayHit
castKeyRay key (Ray origin direction) = case sortOn fst (mapMaybe interval (convexPieces key)) of
  [] → Nothing
  (enter, firstLeave) : later → Just (hit enter (mergedEnd firstLeave later))
  where
    interval piece = rayInterval (piecePlanes piece) origin direction
    -- The last parameter of the run of intervals that touch the first.
    mergedEnd leave ((start, end) : rest) | start <= leave = mergedEnd (max leave end) rest
    mergedEnd leave _ = leave
    hit enter leave = RayHit enter point face contact
      where
        point = origin `plus` scaleBy enter direction
        facets = externalFacets key
        contact
          | enter == 0 && classifyKeyPoint key origin == Interior = StartsInside
          | enter < leave && not (any slidesFrom facets) = Enters
          | otherwise = Grazes
        -- The ray lies in the facet's plane and along the facet from the hit.
        slidesFrom (candidate, piece) =
          dot (planeNormal (facePlane candidate)) direction == 0
            && planeValue (facePlane candidate) origin == 0
            && maybe False (\(start, end) → start <= enter && enter < end) (interval piece)
        containing =
          [ candidate
          | (candidate, piece) ← facets
          , planeValue (facePlane candidate) point == 0
          , pieceContains piece point
          ]
        facing candidate = dot (planeNormal (facePlane candidate)) direction < 0
        face = case contact of
          StartsInside → Nothing
          Enters → listToMaybe (filter facing containing)
          Grazes → listToMaybe containing
