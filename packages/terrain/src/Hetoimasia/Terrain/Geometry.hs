-- | The canonical unit-cell solid of every catalog shape, and its pure
-- membership and intersection semantics.
--
-- This module is the one geometric authority later consumers share: face
-- generation, cutaway coverage and picking all read the same 'Solid', so they
-- cannot drift into unrelated approximations. See the package README for the
-- full contract, the reference mapping and the rationale.
--
-- = Cell frame
--
-- A cell's local frame has X to the East, Y to the South (North is toward
-- negative Y) and Z up; the cell occupies @[0,1]³@ and its base is its tile's
-- elevation. 'cellWorldPoint' places a local point in tile space exactly.
--
-- = The solid of a shape
--
-- In the local frame let @N = y@, @E = 1 - x@, @S = 1 - y@ and @W = x@. The
-- closed solid of a shape is @0 <= z <= h(x, y)@ over the unit footprint
-- @0 <= x, y <= 1@, where @h = 1@ for identity 0 and otherwise @h@ is the minimum
-- of the expressions named by the shape's set bits (bit 1 North, 2 East, 4 South,
-- 8 West). Each is a full-width 45° ramp that is @0@ high on its own side and
-- @1@ high on the opposite side, so a set bit lowers its own side to the base,
-- where the neighbor one level lower meets it, and the solid is the intersection
-- of every ramp (the lower envelope): always a convex polytope with
-- piecewise-planar faces. A lowered side leaves a zero-thickness edge, which is
-- no face.
--
-- Identity 15, NESW, takes all four: its top is four sloping facets meeting in
-- the apex @(1/2, 1/2, 1/2)@, all four edges of its footprint are at the base,
-- it has no vertical wall of positive area, and it is not the full block of
-- identity 0 (the owner's D-49 amendment replaced the earlier flat-top alias).
-- The four base corners remain in the solid. No identity is derived from a
-- neighbor: removing a tile reshapes nothing.
--
-- The cell's empty space, the portion strictly above @h@, and the openings the
-- solid leaves on each cell face are the business of "Hetoimasia.Terrain.Opening",
-- which derives them from this module's 'Solid' so the two cannot disagree.
--
-- = Corner solids
--
-- A corner mask (see "Hetoimasia.Terrain.Shape") assigns each corner of the
-- footprint the height 0 or 1. The surface is folded along one diagonal and is
-- planar on each of the two triangles: a lone high or low corner is joined to
-- its two neighbours, two opposite high corners are separated by the line
-- joining the two lows, and every other mask is the same under either
-- diagonal. Its height is 'surfaceHeight'. A solid of a corner key is the
-- union of its 'convexPieces': one closed convex piece for each triangle with a
-- corner above the base, so a bank leaves half its footprint empty and a valley
-- is two wedges that touch along the crease. A side key has the one piece of
-- its 'Solid'.
--
-- A piece supplies its half-spaces through 'piecePlanes'. A ray meets the union
-- of its pieces over the union of its per-piece parameter intervals: the
-- intervals of two pieces that share a partition touch there, and entry and exit
-- belong to the union, not to a piece. The external facets, 'boundaryFaces',
-- leave out that internal partition and every face of no area, so clipping
-- cannot meet a phantom floor under the flat half of a bank. The query
-- 'surfaceHeight' still reports height zero there.
--
-- 'classifyKeyPoint' and 'castKeyRay' are the point and ray queries of a key of
-- either family, exact against the external boundary of the union. A side key
-- answers as 'classifyPoint' and 'castRay' do on its 'Solid'. For a corner key a
-- point on a partition between two pieces is 'Interior', not 'Boundary', and a
-- ray crossing one neither exits nor re-enters.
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

    -- * Solids and faces
  , Solid
  , solidShape
  , solidPlanes
  , solidVertices
  , solidFaces
  , shapeSolid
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
  , classifyPoint
  , classifyKeyPoint

    -- * Ray and segment queries
  , Ray
  , rayOrigin
  , rayDirection
  , mkRay
  , mkRayFromDoubles
  , Contact (..)
  , RayHit (..)
  , castRay
  , castKeyRay
  , castSegment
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
-- shape @s@ rotated by @t@ is the solid of @rotateShape t s@.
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

-- | A cell's canonical solid. Obtain one with 'shapeSolid'.
--
-- The type is positional, with plain accessor functions rather than record
-- fields: a field label exported from this module would let a client rewrite one
-- with record-update syntax and forge a solid that disagrees with its shape.
data Solid = Solid !ShapeId ![Plane] ![V3] ![Face]
  deriving stock (Eq, Show)

-- | The shape a solid was derived from.
solidShape ∷ Solid → ShapeId
solidShape (Solid shape _ _ _) = shape

-- | The bounding half-spaces, normals pointing out.
solidPlanes ∷ Solid → [Plane]
solidPlanes (Solid _ planes _ _) = planes

-- | The distinct vertices, in ascending order.
solidVertices ∷ Solid → [V3]
solidVertices (Solid _ _ vertices _) = vertices

-- | The faces of positive area, in canonical order.
solidFaces ∷ Solid → [Face]
solidFaces (Solid _ _ _ faces) = faces

-- | The canonical solid of a shape, with its half-spaces, distinct vertices and
-- faces of positive area in canonical order.
shapeSolid ∷ ShapeId → Solid
shapeSolid shape = solids !! shapeIdValue shape

solids ∷ [Solid]
solids = map build allShapeIds
  where
    build shape =
      let tagged = taggedPlanes shape
          planes = map snd tagged
          vertices = polytopeVertices planes
          faces =
            sortOn
              faceKind
              [ Face kind plane polygon
              | (kind, plane) ← tagged
              , Just polygon ← [facePolygon plane vertices]
              ]
       in Solid shape planes vertices faces

-- | The half-spaces of a shape, each tagged with the face kind it can bound.
taggedPlanes ∷ ShapeId → [(FaceKind, Plane)]
taggedPlanes shape =
  [ (WallFace West, Plane (V3 (-1) 0 0) 0)
  , (WallFace East, Plane (V3 1 0 0) 1)
  , (WallFace North, Plane (V3 0 (-1) 0) 0)
  , (WallFace South, Plane (V3 0 1 0) 1)
  , (BottomFace, Plane (V3 0 0 (-1)) 0)
  ]
    <> tops
  where
    -- Only identity 0 has a flat top; every other identity keeps one ramp per
    -- set bit, including identity 15 with all four.
    tops
      | null sides = [(TopFace, Plane (V3 0 0 1) 1)]
      | otherwise = [(TopFace, ramp side) | side ← sides]
    sides = shapeSides shape
    -- z <= y, z <= 1 - x, z <= 1 - y, z <= x.
    ramp North = Plane (V3 0 (-1) 1) 0
    ramp East = Plane (V3 1 0 1) 1
    ramp South = Plane (V3 0 1 1) 1
    ramp West = Plane (V3 (-1) 0 1) 0

-- | One closed convex piece of a shape's solid, with positive volume. Obtain
-- pieces with 'convexPieces'.
--
-- The type is positional, with a plain accessor function rather than a field
-- label, as 'Solid' is: a client cannot rewrite the planes of a piece. Each plane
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
-- positive volume. A side key has one piece, the convex solid of 'shapeSolid'.
-- A corner key has one piece for each triangle of its folded surface that rises
-- above the base, so a bank with one high corner has one, a valley has two, and
-- no piece lies under the flat half of a bank. The order carries no identity.
convexPieces ∷ ShapeKey → [ConvexPiece]
convexPieces key = Map.findWithDefault [] key pieceTable

pieceTable ∷ Map.Map ShapeKey [ConvexPiece]
pieceTable = Map.fromList [(key, build key) | key ← allShapeKeys]
  where
    build (SideKey shape) = [piece [(Just kind, plane) | (kind, plane) ← taggedPlanes shape]]
    build (CornerKey mask) = [piece (wedgePlanes w) | w ← cornerWedges mask, wedgeHasVolume w]
    wedgePlanes w =
      [(fmap WallFace side, plane) | (side, plane) ← wedgeWalls w]
        <> [(Just BottomFace, Plane (V3 0 0 (-1)) 0), (Just TopFace, wedgeTop w)]
    piece tagged = ConvexPiece tagged (polytopeVertices (map snd tagged))

-- | The faces on the external boundary of a key's solid, in canonical order
-- (top surfaces, the walls North, East, South, West, then the bottom), each with
-- its supporting plane and its corners counter-clockwise seen from outside. A
-- partition between two pieces is internal and is not returned, and neither is a
-- face of no area. The top faces of two pieces in one plane stay two faces.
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

-- | Whether a point of the closed piece lies on one of its external planes. A
-- piece has at most one partition, so a point on a face of no area is on a
-- face of positive area as well, and every such point is on the solid's
-- external boundary.
pieceOnSurface ∷ ConvexPiece → V3 → Bool
pieceOnSurface (ConvexPiece tagged _) point =
  any (\(kind, plane) → isJust kind && planeValue plane point == 0) tagged

-- | The exact height of a key's surface, normalized so the level is one, at a
-- footprint point @(x, y)@ of the closed unit square. A point outside the square
-- is refused for every key, air included; inside it, air (@Nothing@) has no
-- height. A side key's height is the top of its solid: 1 for identity 0 and
-- otherwise the lowest of the ramps its bits name, so identity 15 reports one
-- half at the centre. A corner key's height is that of its folded surface; the
-- flat half of a bank and the crease of a valley are height zero, which is a
-- height and not the absence of one.
surfaceHeight ∷ Maybe ShapeKey → Rational → Rational → Either GeometryError (Maybe Rational)
surfaceHeight key x y
  | x < 0 || x > 1 || y < 0 || y > 1 = Left OutsideCellSquare
  | otherwise = Right (fmap height key)
  where
    height (CornerKey mask) = cornerHeight mask x y
    height (SideKey shape) = case shapeSides shape of
      [] → 1
      sides → minimum (map ramp sides)
    ramp North = y
    ramp East = 1 - x
    ramp South = 1 - y
    ramp West = x

-- | The area of a face's projection on its kind's own plane: the footprint for
-- a top or bottom face, the wall's own plane for a wall. Exact.
faceFootprintArea ∷ Face → Rational
faceFootprintArea face = case faceKind face of
  WallFace _ → polygonArea (faceVertices face)
  _ → polygonArea [V3 x y 0 | V3 x y _ ← faceVertices face]

-- | How much of a cell side a shape's wall covers.
data Coverage = NoCoverage | PartialCoverage | FullCoverage
  deriving stock (Eq, Ord, Show)

-- | The exact area of a side's wall, in @[0, 1]@. A lowered side has none; an
-- opposite side of a single ramp is the full square.
sideCoverageArea ∷ ShapeId → Side → Rational
sideCoverageArea shape side =
  sum [faceFootprintArea face | face ← solidFaces (shapeSolid shape), faceKind face == WallFace side]

-- | 'sideCoverageArea' as none, partial or full coverage of the cell side.
sideCoverage ∷ ShapeId → Side → Coverage
sideCoverage shape side = case sideCoverageArea shape side of
  0 → NoCoverage
  1 → FullCoverage
  _ → PartialCoverage

-- | Where a point lies relative to a closed solid.
data PointClass = Interior | Boundary | Exterior
  deriving stock (Eq, Show)

-- | Interior when every half-space holds strictly, exterior when any is
-- violated, and boundary otherwise (a face, an edge or a vertex). The solid is
-- closed, so a boundary point belongs to it.
classifyPoint ∷ Solid → V3 → PointClass
classifyPoint solid point
  | any (> 0) values = Exterior
  | all (< 0) values = Interior
  | otherwise = Boundary
  where
    values = map (`planeValue` point) (solidPlanes solid)

-- | 'classifyPoint' for a key of either family. A side key is classified
-- against its 'Solid'. A corner key is classified against the union of its
-- pieces: exterior when no piece holds the point, boundary when it lies on a
-- piece's external plane, and interior otherwise, which includes a point on a
-- partition between two pieces.
classifyKeyPoint ∷ ShapeKey → V3 → PointClass
classifyKeyPoint (SideKey shape) point = classifyPoint (shapeSolid shape) point
classifyKeyPoint key@(CornerKey _) point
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

-- | The first contact of a ray, over @t >= 0@, with a solid, or 'Nothing' when
-- it misses.
--
-- A ray that touches the closed solid anywhere hits it. Ties are resolved by
-- fixed rules rather than by tolerance:
--
-- * An origin strictly inside hits at @t = 0@ with 'StartsInside'.
-- * An origin on the boundary that moves into the interior hits at @t = 0@
--   with 'Enters'; one that moves out, or along the boundary, 'Grazes'.
-- * A ray that enters through an edge or a vertex reports, among the faces
--   containing the entry point that it moves into, the first in canonical face
--   order ('FaceKind' order, then the order of the shape's ramps).
-- * A ray that lies in a face's plane never enters through that face; if it
--   also never enters the interior it 'Grazes', reporting the first face in
--   canonical order that contains the first contact point.
castRay ∷ Solid → Ray → Maybe RayHit
castRay solid (Ray origin direction) = cast solid origin direction Nothing

-- | The first contact of the segment from @start@ to @end@ (@t@ in @[0, 1]@),
-- by the same rules as 'castRay'. A segment of no length is refused.
castSegment ∷ Solid → V3 → V3 → Either GeometryError (Maybe RayHit)
castSegment solid start end
  | start == end = Left ZeroLengthDirection
  | otherwise = Right (cast solid start (end `minus` start) (Just 1))

-- | For each plane: the value at the origin and its rate along the direction.
planeRates ∷ [Plane] → V3 → V3 → [(Rational, Rational)]
planeRates planes origin direction = [(planeValue plane origin, dot (planeNormal plane) direction) | plane ← planes]

-- | The parameters, over @t >= 0@ and up to the limit if any, at which a ray is
-- inside every closed half-space of a bounded convex region: the first and the
-- last, or 'Nothing' when the ray misses it.
rayInterval ∷ [Plane] → V3 → V3 → Maybe Rational → Maybe (Rational, Rational)
rayInterval planes origin direction limit
  | any outsideParallel constraints = Nothing
  | enter > leave = Nothing
  | otherwise = Just (enter, leave)
  where
    constraints = planeRates planes origin direction
    outsideParallel (c, s) = s == 0 && c > 0
    entries = [negate c / s | (c, s) ← constraints, s < 0]
    exits = [negate c / s | (c, s) ← constraints, s > 0] <> maybe [] pure limit
    enter = maximum (0 : entries)
    leave = if null exits then enter else minimum exits

cast ∷ Solid → V3 → V3 → Maybe Rational → Maybe RayHit
cast solid origin direction limit = fmap hit (rayInterval (solidPlanes solid) origin direction limit)
  where
    constraints = planeRates (solidPlanes solid) origin direction
    inPlane = any (\(c, s) → s == 0 && c == 0) constraints
    hit (enter, leave) = RayHit enter point face contact
      where
        point = origin `plus` scaleBy enter direction
        startsInside = enter == 0 && all (\(c, _) → c < 0) constraints
        contact
          | startsInside = StartsInside
          | enter < leave && not inPlane = Enters
          | otherwise = Grazes
        containing = [candidate | candidate ← solidFaces solid, planeValue (facePlane candidate) point == 0]
        facing candidate = dot (planeNormal (facePlane candidate)) direction < 0
        face = case contact of
          StartsInside → Nothing
          Enters → listToMaybe (filter facing containing)
          Grazes → listToMaybe containing

-- | 'castRay' for a key of either family. A side key is cast against its
-- 'Solid'. A corner key is cast against the union of its pieces, with the same
-- rules applied to the closed union and not to a piece:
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
castKeyRay (SideKey shape) ray = castRay (shapeSolid shape) ray
castKeyRay key (Ray origin direction) = case sortOn fst (mapMaybe interval (convexPieces key)) of
  [] → Nothing
  (enter, firstLeave) : later → Just (hit enter (mergedEnd firstLeave later))
  where
    interval piece = rayInterval (piecePlanes piece) origin direction Nothing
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
