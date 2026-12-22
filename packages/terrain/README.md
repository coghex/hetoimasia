# hetoimasia-terrain

Checked terrain tile identity, the canonical geometry of every terrain shape,
and the pure source, storage and query kernel of the terrain arena arc (epic
#636). TRA-1 supplied pure coordinates, region keys, the 15 corner shapes with
exact rotation, and the one geometric authority that face generation, cutaway
coverage and picking will share; TRA-13 added the exact empty-space openings and
their connections between neighboring cells. TRA-2 adds the immutable layered source, the
packed sparse resident-detail representation and the retained-removal overlay
with the queries over them, TRA-3 the pure residency and admission model
over them, TRA-18 the bounded symbolic compiler of the source's empty-space
connectivity, and TRA-19 the pure model of compressed player knowledge and resumable
discovery after removal. It is a data, query and decision kernel, not a world store:
transactional ownership, revisions and live offload (TRA-4), Lua copying
(TRA-5), input, camera, rendering and arena assembly belong to later slices.

| Module | Purpose |
| --- | --- |
| `Hetoimasia.Terrain.Coordinate` | Checked tile identity, region/local decomposition, cutaway |
| `Hetoimasia.Terrain.Shape` | The corner masks and the 15 shape keys, wall directions, quarter turns, view facings |
| `Hetoimasia.Terrain.Geometry` | The canonical unit-cell solid, face coverage, membership and ray queries, and the convex pieces, external facets and surface height of every shape key |
| `Hetoimasia.Terrain.Opening` | The exact empty components of a cell, their portals on the six faces, and the connections between neighbors |
| `Hetoimasia.Terrain.Connectivity` | The exact, bounded, resumable compilation of a source's empty-space connectivity: component families, canonical keys, ranges, portal relations, compressed boundaries, initial upper-Z exterior |
| `Hetoimasia.Terrain.Discovery` | The pure discovery model: retained removed runs, a connectivity forest with known/unknown classes, paired removal-plus-obligation candidates, bounded resumable discovery batches, knowledge queries, replay from records, validated limits and allowances |
| `Hetoimasia.Terrain.Discovery.Stored` | The constructors of a closure's private records, for a store's codec, whose values are used as it builds them |
| `Hetoimasia.Terrain.Cell` | Authored materials, the air-or-solid cell value, half-open Z intervals, columns |
| `Hetoimasia.Terrain.Source` | The declarative layered source: definition, validation, limits and byte accounting |
| `Hetoimasia.Terrain.Generated` | The function source: the caller's material type, stated levels, sky-level and chunk functions, packing a chunk, reading it from held chunks, and held ground with no type parameter (`HeldGround`) |
| `Hetoimasia.Terrain.Pockets` | The pockets of covered air of one packed chunk of a function source: open sky, pockets, their identities, sky contact and face openings |
| `Hetoimasia.Terrain.Changes` | Retained replacements: tagged air and corner-mask runs, whole-cell removal, conditional narrowing, merge and restore |
| `Hetoimasia.Terrain.Query` | Cell, complete column-range and highest-occupied queries over source plus changes |
| `Hetoimasia.Terrain.Palette` | The 12-bit material palette and the 17-bit tagged packed cell |
| `Hetoimasia.Terrain.Segment` | One known segment of at most 32 levels in uniform, runs or dense encoding |
| `Hetoimasia.Terrain.Resident` | Sparse resident detail: explicit coverage, materialization, discard, accounting |
| `Hetoimasia.Terrain.Residency` | The pure residency and admission model: validated limits, banks, admission, eviction, edit reservations, scheduling |

`Hetoimasia.Terrain.Internal.*` are private implementation modules; the package
does not expose them, and the suite proves a client cannot import them.

## Dependencies and ownership

The library depends on `base`, `containers`, `array` (a GHC boot library, for
the unboxed segment payloads) and `deepseq` (`>=1.5.1 && <1.6`, a GHC boot library, for
forcing a generated source's materials) alone. It imports no other local
package, so no Lua host, window, GLFW, renderer, GPU, runtime or concrete game
reaches it, and it reads no file and no asset. The independent math package is
not used: its Float vectors and right-handed rotation do not fit exact integer
identity or the compass-defined turns below (see
[Quarter turns](#quarter-turns)). A later consumer converts to its own
camera-relative floating point from the exact values this package returns.

Terrain state does not live here. Every value is immutable and every function
is pure, so there is no owner, writer, thread, lifetime, reset or disposal to
document: constructing, translating or decomposing a coordinate allocates no
terrain volume, scans no column and holds no resource. The same holds for the
source, the changes, the palette, the segments and the resident detail below:
each is a value a later service owns, and every operation returns a new value
and leaves the old one valid, so a refusal always preserves the previous one.
No module starts a thread or a process.

## Coordinates

A tile coordinate is three signed 64-bit axis values. The supported range on
each axis is `[-2^62, 2^62 - 1]` (`-4611686018427387904` to
`4611686018427387903`).

- `AxisCoord`'s constructor is private. `axisFromInteger`, `tileCoord`,
  `offsetAxis` and `translateTile` compute in `Integer` and return
  `Left (AxisOutOfRange n)` carrying the exact refused value. Nothing wraps,
  truncates or saturates, and no floating-point value is a tile identity.
- `tileCoord x y z` reports the first axis out of range in the order X, Y, Z.
- `tileDelta from to` is the exact difference. With both operands in the
  supported range it lies in `[-(2^63 - 1), 2^63 - 1]`, so it always fits an
  `Int64` and needs no wider type; `translateTile` of that delta from `from`
  gives back `to`. Differences are therefore available exactly before any
  camera-relative float conversion, which belongs to TRA-7.
- `cellWorldPoint` places a cell-local point in tile space as exact rationals.

### Regions

A region key covers 16 columns on X, 16 on Y and 32 levels on Z. These are index
calculations only; a region is an accounting key and is never an allocated
16 x 16 x 32 array.

`decomposeTile` uses floor division with nonnegative local remainders, so:

| Axis | Coordinate | Region | Local |
| --- | --- | --- | --- |
| X or Y | `-1` | `-1` | `15` |
| X or Y | `-16` | `-1` | `0` |
| X or Y | `-17` | `-2` | `15` |
| Z | `-1` | `-1` | `31` |
| Z | `-32` | `-1` | `0` |
| Z | `-33` | `-2` | `31` |

`composeTile` is the inverse and computes in `Integer`, refusing a result outside
the supported range. `RegionCoord` holds bare `Int64` keys, so a hand-built key
can name a region that holds no supported tile; `composeTile` refuses it.
`LocalCoord` has a private constructor and `mkLocalCoord` refuses an offset
outside `0..15`, `0..15`, `0..31`.

### Cutaway

A cell `(x, y, z)` occupies the unit footprint and begins at elevation `z`.
Whole-cell cutaway level `k` includes the cells with `z <= k` (`cutawayIncludes`)
and its clipping plane is at elevation `k + 1` (`cutawayPlaneElevation`, an exact
`Integer`, so it may be `2^62`).

## Shapes

Every terrain cell is air or a corner solid: a material and a corner mask `1..15`.
Mask 0 has no solid and is air. The catalog is closed and has no other family; a
stored word of the retired side family is refused, never mapped (see
[Cell value and palette](#cell-value-and-palette)).

### Quarter turns

Rotation moves the wall directions and the corners. **One positive quarter turn
takes North to East to South to West to North** (`rotateSide`, for wall
directions) **and each set corner north-west to north-east to south-east to
south-west**, the left rotation of the four-bit mask (`rotateKey`). This is a
compass mapping, never inferred from an angle sign: with North toward -Y, East
toward +X and Z as elevation the axes are left-handed compared with the math
package's "a quarter turn about +Z takes +X to +Y", so reusing that package's
`rotation` sign would reverse the facing order. Four turns restore the starting
key, mask 15 is fixed, the diagonal masks 5 and 10 exchange under a single turn
and a rotation preserves the number of set corners. `turns` normalizes any count,
including a negative one, to `0..3`.

A local point turns with its shape: `rotatePoint (turns 1)` takes `(x, y, z)` to
`(1 - y, x, z)`.

### View facings and stable world keys

The world key never changes when a view changes facing. Only the key a view
selects does (`rotateKey (facingTurns facing)`; `inverseTurns` undoes it).
`ViewFacing` carries the reference's names in the reference's order, and
`facingTurns` gives the positive quarter turns each applies:

| Facing | Turns | The north-east corner (mask 2) becomes |
| --- | --- | --- |
| `FaceSouth` | 0 | north-east (2) |
| `FaceWest` | 3 | north-west (1) |
| `FaceNorth` | 2 | south-west (8) |
| `FaceEast` | 1 | south-east (4) |

This is checked against the reference's own view mapping (below) for all 15
masks in all four facings.

### Corner masks and shape keys

A `CornerMask` is `0..15`. Each set bit is a corner of the cell that reaches
the next level, with X east and Y south: north-west 1, north-east 2, south-east
4, south-west 8. `mkCornerMask` refuses any other value with
`UnsupportedCornerMask`, and is never normalized to air. The constructor is
private.

A `ShapeKey` identifies one occupied shape: the key `resolveCorner` returns for a
nonzero mask, and `keyCorner` gives the mask back. Mask 0 has no solid and
resolves to `Nothing`, which is air. `allShapeKeys` lists the 15 occupied keys
once each, in mask order; the order carries no identity, so a consumer keys its
tables by `ShapeKey`. Mask 15 is the full block.

### Exact corner contents

A `Cell` is `Air`, `CornerSolid material mask`, or `CornerExact contents`.
`Corner` names the four corners in mask-bit order (`NorthWest`, `NorthEast`,
`SouthEast`, `SouthWest`, weights 1, 2, 4 and 8). A raised corner holds one
`MaterialId` and a `CornerFill`: `FullCorner` or `PartialCorner n` for a code
`1..15`. The game decides what a code means; terrain stores and compares it
exactly and converts nothing. An unraised corner holds nothing.

**Contents and shape are separate.** The raised corners alone make the mask,
so they alone decide the `ShapeKey`, the geometry, the openings and everything
else derived from the shape. Two cells that raise the same corners have the same
shape whatever their corners hold, and a material or fill change on the same
corners leaves the shape unchanged while making a different, unequal cell.

**One form for each value.** `mkCornerCell` takes distinct assignments of a
corner, a material and a fill. No assignment gives `Air`. One material full at
every raised corner gives that material's `CornerSolid`, a single raised
corner included. Anything else, mixed materials or any partial fill, is
`CornerExact`, whose `CornerContents` has a private constructor: no other path
makes one, so a `CornerExact` is never air and never a value a `CornerSolid`
could state. A corner assigned twice (`DuplicateCorner`) or a partial code
outside `1..15` (`InvalidFill`) is refused, the first such entry in the order
given. `mkCornerCellWithMask` also refuses a supplied mask that does not raise
exactly the assigned corners (`InconsistentMask`).

**Reads.** `cornerAt` reads any corner of any cell: `Nothing` when unraised, and
the material with its fill otherwise (every raised corner of a `CornerSolid` is
full). `cellCorners` lists the raised corners in mask-bit order, which
`mkCornerCell` takes back to the same cell; `contentsCorners` and
`contentsMask` read `CornerContents`. `cellOccupant` answers `Nothing` for air
and otherwise the shape key with an `Occupant`: `UniformMaterial` for a
`CornerSolid`, `PerCornerMaterials` for exact contents. Nothing chooses one
material to stand for several: a consumer that needs one, a renderer for
example, decides explicitly what to do with `PerCornerMaterials`.

**Where they are taken.** Function ground takes exact contents in every pure
operation; a recipe takes them in none (`groundTakesExactCorners`); storage has no
ground and keeps them whole.

- *Over a function source*, `replaceCells` and `narrowCell` take them as observed
  and final cells, every read answers them whole, from an overlay or from a list of
  runs, and discovery stages, reads, stores and restores them. An observation
  matches only the same material and fill at every corner.
- *Over a recipe*, a request with exact contents in any observed or final cell is
  refused whole (`InvalidReplacement`, `InvalidNarrowing`, `PlaceInvalid`), a pair
  included. `columnRuns`, `columnRunsOf` and `highestOccupiedOf` refuse with
  `ExactCornersInRuns` at a run holding them that they reach. `cellAt` and
  `highestOccupied` have no refusal to answer: they return the value as it is held,
  with no promise that a recipe supports it. `removeCell` clears such a cell to air
  as it clears any other. Discovery refuses a supplied record holding them as
  malformed, read by key, in order (`MalformedRecord`) or as a floor (`BadFloor`),
  and refuses a preparation's private records holding them.
- *Resident detail* follows its ground: a function source's materialization stores
  them whole and a recipe's is refused whole (see
  [Exact contents in a segment](#exact-contents-in-a-segment)).
- *Storage*: `changesFromRuns`, `addChangeRuns`, `packChanges` and a
  `ChangesBuilder` keep them exactly, whatever ground will read them.
  `retainedFromRecords` does too, unless the history is one only a recipe has (it
  holds a closure, or names a compiled component's or a closure's void), where such
  a run is `MalformedRecord`. `validRun` says a run is well formed, not that a
  ground takes it.

A source and a generator state one material and a mask, so they cannot express
exact contents. The 17-bit packed cell holds one
material, so `packCell` and `internCell` refuse them (`ExactCornersNotPacked`), and
so does every store that packs a cell. **The live service takes them only in a
function arena opened to accept them** (see
[its contract](../terrain-runtime/README.md#exact-corner-contents-in-a-function-arena)),
and so does [Lua](../lua-engine/README.md#exact-corner-contents): there reads,
replacements and narrowings carry them whole. In any other arena an edit naming
them is refused before any reservation, and a load that meets them is refused whole
before any detail of them is built (`materializeReusingOrdinary`) and publishes nothing;
its column and surface answers hold only ordinary cells, and its charges cover no
other. Nothing names one material for several, and the 2D terrain plan refuses a level that
holds them (`CellExactContents` in `hetoimasia-terrain-render-2d`). Air,
corner solids, mask zero, ordinary cell layout and every packed format are
unchanged.

## Geometry

`Hetoimasia.Terrain.Geometry` is the shared geometric authority. A later
consumer must read a shape's faces, coverage and intersections from this module
rather than approximate them, so rendering, cutaway coverage and picking cannot
disagree.

### Frame and solid

A cell's local frame has X east, Y south (North is toward -Y) and Z up. The cell
occupies `[0, 1]^3` and its base is its tile's elevation. A key's solid is the
closed region `0 <= x <= 1`, `0 <= y <= 1`, `0 <= z <= h(x, y)` under the
surface of [Corner solids](#corner-solids); mask 15 has `h = 1` and is the full
block. A lowered corner leaves a zero-thickness edge, which is no face, and no key
is reshaped when a neighboring tile is removed.

`boundaryFaces` gives the exact external facets. A `Face` has a kind (`TopFace`,
`WallFace side`, `BottomFace`), its plane with the normal pointing out of the
solid, and its corners counter-clockwise seen from outside. Facets are listed in
canonical order: top surfaces, then the walls North, East, South, West, then the
bottom.

### Face coverage

`sideCoverageArea key side` is the exact area of a cell side's wall, and
`sideCoverage` classifies it as none, partial or full. This is what a later face
generator needs to decide which neighbor-facing walls can be hidden: a side is
fully covered only where both corners on it are high, and mask 15 covers every
side in full. The top faces together cover the whole footprint wherever the
solid reaches it, and the bottom face covers the footprint under the solid
(`faceFootprintArea`).

### Membership

`classifyKeyPoint` distinguishes `Interior`, `Boundary` (on a face, an edge or a
vertex) and `Exterior`. The solid is closed:
its boundary belongs to it, so two cells that share a face, edge or vertex touch,
and a lowered side's zero-thickness edge is on the boundary while the air above it
is exterior.

### Rays and segments

`castKeyRay` takes a ray (an origin and a nonzero direction, `t >= 0`) and
returns the first contact: the parameter, the point, the face and how it met the
solid.

| Contact | Meaning |
| --- | --- |
| `StartsInside` | The origin is strictly interior; no face is entered |
| `Enters` | The query passes from the exterior into the interior at the point |
| `Grazes` | The query touches the closed solid without entering its interior within the queried extent |

Tie-breaking is by fixed rules, not tolerance:

- An origin strictly inside hits at `t = 0` with `StartsInside`.
- An origin on the boundary that moves inward `Enters` at `t = 0`; one that moves
  outward or along the boundary `Grazes`.
- A query that enters through an edge or a vertex reports, among the faces that
  contain the entry point and that it moves into, the first in canonical face
  order. A top surface therefore wins over a wall, and a wall over the bottom.
- A query that lies in a face's plane never enters through that face; if it never
  enters the interior it `Grazes`, reporting the first face, in canonical order,
  that contains the first contact point. This covers a ray along an edge, along a
  ridge, along a face, and one that touches only a vertex.

### Corner solids

A corner key's footprint is divided into convex patches, triangles or
quadrilaterals, and its surface is planar on each, with exact rational planes.
The height at each corner is 0 or 1 according to the mask bit. A mask whose four
corners lie in one plane, the full block (15) and the single-side slopes (3, 6, 9
and 12), is one patch over the whole square. For every other mask the midpoint of
each side is at the mean height of the side's two corners, and joining adjacent
midpoints leaves five planar patches: a diamond, and a triangle at each corner.
The surface is continuous across the cuts, and one high corner contributes exactly
a quarter of the cell: a key's volume, like its height at the centre, is a quarter
for each high corner.

With a, b, c and d the heights of the north-west, north-east, south-east and
south-west corners, the height on the diamond and on the north-west triangle
(`x + y <= 1/2`) is as below; the other triangles are the same formula turned.

```text
(a+b+c+d)/4 + (x-1/2)(b+c-a-d)/2 + (y-1/2)(c+d-a-b)/2
a + (b-a)x + (d-a)y
```

| Mask | Height at the centre | Volume | Open bottom | Top at height 1 |
| --- | --- | --- | --- | --- |
| 0 (air) | none | 0 | 1 | 0 |
| 1, one high corner | 1/4 | 1/4 | 1/8 | 0 |
| 3, a slope | 1/2 | 1/2 | 0 | 0 |
| 5, two opposite high corners | 1/2 | 1/2 | 0 | 0 |
| 7, one low corner | 3/4 | 3/4 | 0 | 1/8 |
| 15, the full block | 1 | 1 | 0 | 1 |

Turns and reflections of a mask have the same figures. Mask 1 is at the base on the
triangle opposite its high corner, masks 5 and 10 are level at 1/2 on the diamond,
and mask 7 is level at the top on the triangle at its middle high corner.

Stored cells hold masks, not geometry, so the packed cells and the store format do
not depend on these shapes. Connections, discovered space and other state derived
from them do: an arena prepared under an earlier geometry is not converted, and a
caller that adopts this one prepares its terrain again in a fresh arena.

| Function | Result |
| --- | --- |
| `surfaceHeight key x y` | The exact normalized height at a point of the closed unit square, `Nothing` for air |
| `convexPieces key` | The closed convex pieces of positive volume whose union is the solid |
| `piecePlanes piece` | The piece's half-spaces `n . p <= d`, normals pointing out |
| `boundaryFaces key` | The external facets, each with its plane and corners counter-clockwise from outside |

A key has one piece for each patch with a corner above the base, so **at most
five**: one for the full block or a single-side slope, four for a single high
corner, and five for every other mask. The full block has six facets and each
single-side slope five, since the wall under its low edge has no area. No piece
lies under the flat corner of a bank (a key with a single high corner), so a ray
cannot meet a phantom floor there, and `surfaceHeight` still reports zero. The
pieces of a cell that is not planar are kept separate, so the partition two of
them share is internal: it is in no facet, and neither is a face of no area.

`classifyKeyPoint key point` and `castKeyRay key ray` are the point and ray
queries of a key. A key answers against the union of its pieces, exactly and
with no tolerance, and only its external boundary is a surface: a partition between two pieces is neither `Boundary` nor a face, and the
base under the flat corner of a bank is exterior. A vertical ray at (7/8, 7/8)
through mask 1 therefore reaches whatever lies below the cell, and one at
(5/8, 5/8) meets the bank at height 1/8.

- A point is `Exterior` when no piece holds it, `Boundary` when it lies on an
  external plane of a piece that holds it, and `Interior` otherwise, which
  includes a point on a partition.
- `castKeyRay` applies the contact rules above to the closed union. The first
  contact is the earliest parameter at which any piece is met. `StartsInside`
  is an origin that is `Interior`, a point on a partition included. `Enters`
  is a ray that goes on into the interior from the first contact, which it does
  unless it lies in the plane of an external facet there or touches the union
  at that one parameter; its face is the first facet of `boundaryFaces` that
  contains the point and that the ray moves against. `Grazes` reports the first
  facet of `boundaryFaces` that contains the point. Facets that share a plane are
  told apart by their polygons. The face is a facet of `boundaryFaces`.
- A ray that crosses a partition meets neither an exit nor a re-entry, and a ray
  in a partition's plane is inside the solid.

The engine owns the geometric contact and no hit policy: whether a contact counts
as a pick, a shadow or a collision is the application's. A consumer that needs a
line's whole extent inside the union can still read it from `piecePlanes`.

| Input | Result |
| --- | --- |
| A point outside `[0, 1]^2`, for any key or air | `Left OutsideCellSquare`, decided before the air case |
| Air at a point inside the square | `Right Nothing` |
| The flat corner of a bank | `Right (Just 0)` |
| A mask outside `0..15` | `Left (UnsupportedCornerMask n)` |

### Exactness and invalid input

All geometry is exact `Rational` arithmetic. There is no floating-point
rounding, so **there is no numerical tolerance**: two contacts coincide exactly
when their rational parameters are equal, and boundary and edge-contact decisions
are decided exactly. Floating-point input is accepted only through
`v3FromDoubles` and `mkRayFromDoubles`, which refuse a NaN or infinite component
with `NonFiniteComponent` (before reporting a zero direction) and convert finite
values exactly. A ray with no direction, and a segment of no length, are refused
with `ZeroLengthDirection`. Integer tile identity stays exact at the extreme
coordinates because `cellWorldPoint` adds the exact integer coordinates to the
local point as rationals.

## Openings and connections

`Hetoimasia.Terrain.Opening` is where empty space can pass. It derives everything
from the same closed convex pieces (`convexPieces`) as the geometry above, so a
portal, a point query and a ray query cannot disagree; it owns no state and does
not traverse a world, inspect residency or turn missing data into air.
`keyOpenings` gives the openings of every occupied `ShapeKey`. `openingsKey` names
the key the openings came from (`Nothing` only for air), so a solid cell is never
mistaken for air.

- *The empty region.* An occupied key's empty region is the unit-cell space
  outside the union of the closed convex pieces of its solid: the space above the
  surface, except that the flat corner of a bank has no piece and is open
  down to the base; mask 15 has none. Every other key has
  exactly one connected component (the region lies above a graph, so every point
  is joined straight up to the top face, whose open part is connected).
  Membership is nonetheless explicit
  (`cellComponents`, `componentPortals`, `portalComponent`) so no consumer assumes
  a cell has at most one component, and the connection inside a cell is exactly
  "two portals of one component".
- *Portals.* A `Portal` is the part of a cell face through which a component is
  open: an exact `Opening` region (`openingPieces` as convex pieces without a
  common interior, `openingArea`, `openingContains`) on one of the six faces
  (`TopFace`, `WallFace side`, `BottomFace`). Face coordinates are `(y, z)` on
  East and West, `(x, z)` on North and South and `(x, y)` on top and bottom, each
  in `[0, 1]`, so a shared face has the same coordinates from either cell. A key's
  horizontal face opening is its portion with `z > h`; its top opening is where
  `h < 1`. Only a single-high bank has a bottom opening of positive area: the
  triangle opposite its high corner, of area 1/8 (for mask 1, the vertices
  `(1, 1)`, `(1, 1/2)` and `(1/2, 1)`). Each face is open exactly where the height
  function leaves it above the solid, and mask 15 is sealed on every face. Full air
  (`airOpenings`) is one component open over all six faces; it is not a shape.
- *How an opening is computed.* The opening of a face is the unit square less the
  union of the sections, by that face's plane, of the solid's closed convex
  pieces. A piece's section is the convex hull of its vertices on the plane, and
  can be a polygon, a segment or a point. The polygons are subtracted as convex
  pieces. The result is one representation of a region, not a canonical form:
  compare regions by area and containment. A hull of all the solid's vertices on
  the plane would cover the segment between two opposite high corners; the
  union leaves the top open between them.
- *The open bottom of a key.* The exact polygons, in local `(x, y)`, are
  `concatMap (openingPieces . portalOpening) (portalsOn BottomFace (keyOpenings key))`,
  and `openingContains` on each opening decides membership, the solid's own rim
  excluded. Use `airOpenings` for air. A full block under mask 1 shows that triangle of
  its top and joins nothing; air under it connects over the same 1/8.
- *Connections.* `placePortals` puts a cell's portals on a tile, `connectPortals`
  joins two placed portals and `connectCells` all the portals two neighboring
  tiles share, whichever family either key belongs to. Two components connect
  exactly when their portals are on opposite faces of one world plane and overlap
  over **positive area**, computed exactly after placement in world coordinates; the result names both components, the face
  and the common region (`connectionArea`, `connectionRegion`). Scalar areas are
  never compared: an N ramp beside another N ramp across X shares an opening of
  area 1/2, but an N beside an S shares 1/4 although each opens 1/2, and an
  adjoining full block seals it. Edge-only and point-only contact has area zero
  and never connects, there is no tolerance, and only the six face directions
  connect, so diagonal neighbors, which touch along an edge or at a corner, are
  never linked. A cell carrying a solid material is not automatically a sealed
  cube: whether it seals a face is the portal's business alone. A path can
  therefore turn through the empty region above a ramp into a diagonally situated
  cavity, and be stopped by a sealed neighbor or by a ramp whose open side faces
  away.
- *Rotation.* `rotateOpenings` follows `rotateKey`, so a corner key's openings turn
  with it; four turns restore the original and full air is unchanged. A camera facing selects the turned openings
  and never rewrites the authored shape identity or a connection. World placement
  adds the tile's exact integer coordinates to the local points, so it is exact at
  the supported extremes and across negative region seams.
- *Boundary convention.* The closed-solid convention is unchanged: a boundary point
  belongs to the solid and is not air. `openingContains` is true to it: a face point
  is in an opening exactly when no closed piece of the solid contains the
  corresponding cell point, which is what `classifyKeyPoint` calls
  `Exterior`. The sections of every piece by the face (the ridge,
  the base edge, the top edge and the corners, even where a
  section has no area) are excluded, while the cell face's own edges, and the artificial seams between an
  opening's convex pieces, are air wherever the solid is not. The pieces
  (`openingPieces`) are closed polygons that serve `openingArea`, and a zero-width
  contact never connects.

## Layered source

The layered source is frozen and unsupported. It remains available to existing content.
The terrain suite uses function sources and no longer tests layered recipes.

A `SourceSpec` is plain data: a list of unique authored material identifiers, a
sorted list of non-overlapping half-open `[z_min, z_max)` layers shared by every
column, and a list of `(x, y, z_min, z_max, value)` patches that override the
base with air or a material and corner mask. A level no layer or patch covers is air.
An omitted layer lower end is the lowest supported level and an omitted upper end
is one past the highest, so the last supported cell is covered. There is no
callback, Lua value, random stream or game-specific generator, and soil over
stone is an ordinary pair of layers a caller supplies (the suite's fixture is
stone `[-inf, -3)` under soil `[-3, 1)`, with thickness and identifiers as
parameters of the same mechanism).

`mkSource` validates the whole definition and returns a `Source` or the first
refusal; no partial source exists. It refuses an overlapping layer
(`OverlappingLayers`) and a layer that begins before its predecessor
(`LayersOutOfOrder`: the format requires sorted layers), overlapping patches in
one column, an invalid interval, a coordinate outside the supported range, a
duplicate or unknown material, an invalid material identifier, a corner mask
outside `0..15` (`InvalidCornerMask`) and an oversized definition. Creating a source
instantiates no column and no buried cell; it stores the authored records only.

A layer or patch names its shape by corner mask: `CornerLayerSpec` and
`SpecCorner` take a corner mask `0..15`, a nonzero mask is a `CornerSolid` cell
and mask zero is air. A corner-zero record is validated like any other (interval, order, overlap
and declared material) and counts as an authored run; its cells read as `Air`,
join the air beside them in a column read, are never reported by
`highestOccupied` and connect and discover exactly as air does. An out-of-range
mask refuses the whole definition.

### Half-open limits

The supported range is `[-2^62, 2^62 - 1]`. A `ZRange` is `[lo, hi)` with `lo` a
supported level and `hi` at most one past the highest, `2^62`, so the last
supported cell is reachable by a layer, a patch or a range request. A lower end
outside the range (`LowerOutOfRange`), an exclusive end above `2^62`
(`UpperOutOfRange`) and an empty or inverted interval (`EmptyInterval`, `lo >=
hi`) are each refused, never clamped. The checks run in that order, so
`[2^62, 2^62 + 1)` reports its lower end.

### Material identifiers

A `MaterialId` is nonempty text of at most **64 UTF-8 bytes** with no control
character (Unicode category Cc) and no surrogate code point. Counting is in bytes:
32 two-byte characters fit, 33 do not. `mkMaterialId` is the only way to make
one.

### Limits and conservative accounting

`defaultSourceLimits` is the approved initial bound: **256 KiB** (262,144 bytes)
and **8,192 authored runs** per definition. An *authored run* is every layer and
every patch; materials are not runs. A source also holds at most **4,095
materials**, the non-air indices of the 12-bit palette. The accounting is
fixed and conservative; it is an admission figure, not heap or process memory:

| Item | Charge |
| --- | --- |
| Definition | 64 bytes once |
| Each material | 16 bytes plus its UTF-8 identifier length |
| Each layer | 24 bytes |
| Each patch | 40 bytes |

Counts are taken by traversals that stop one past a bound, and the total is an
`Integer`, so a limit is decided before any record is validated or stored and an
oversized or endless definition costs work bounded by the limit.

## Queries

`Hetoimasia.Terrain.Query` answers from a `Source` and a `Changes` only
(`emptyChanges` for the source alone), so a query consults retained changes
whether or not any cell is resident and does not depend on request order. Its
functions are the methods of `Ground`, which a recipe `Source` and a function
source with its held chunks (`HeldSource`, see [Function source](#function-source))
both instantiate; over a recipe each answer is the value described here. `HeldGround` is that second
kind with its source's type parameter hidden, and answers as it does.

- `cellAt` answers the cell exactly as it is held: `Air`, `CornerSolid material
  mask` or `CornerExact contents` (see [Exact corner contents](#exact-corner-contents)).
  `cellShapeKey` gives a stored cell the `ShapeKey` the geometry table lists for
  it (`Nothing` for air), from its raised corners alone.
- `columnRuns` answers a complete finite half-open range of one column as
  coalesced runs: the runs cover the whole interval, air included, with no gap
  and no two adjacent equal runs. A range longer than `limitRangeLevels` (8,192
  initially) or an answer with more than `limitReturnedRuns` (1,024 initially)
  is refused with `RangeTooLarge` or `TooManyRuns`; it is never truncated, and
  the run count is decided by pulling at most one run past the limit. Every run of
  an answer is built before it returns and keeps nothing of the overlay or of the
  list of runs. A run whose cell is air or a corner solid, one an exact run gives
  included, takes at most `returnedRunBytes` (96). A run whose cell is `CornerExact`
  takes at most `returnedExactRunBytes` (120): its list cell, run, range and cell,
  whose corners are four shared names and one word of fills, measured with four
  distinct partial corners. Both leave out only the material names, which are shared.
- `highestOccupied` answers the highest solid cell as an `Occupied`, or
  `Nothing` for an empty column. An `Occupied` is a level (`occupiedLevel`)
  and the cell exactly as it is held (`occupiedCell`). Its constructor is
  private: `mkOccupied` makes one from a level and a cell, `Nothing` for air.
  The `Occupant` (`occupiedOccupant`: the uniform material, or the exact
  contents of every corner) and the tagged `ShapeKey` (`occupiedShape`) are
  what `cellOccupant` gives for that cell, so they can never disagree with it.
- `columnRunsOf` and `highestOccupiedOf` are those two answers from a list of disjoint runs over checked ranges (`ZRange`) instead of an overlay, holding no run once passed:
  `columnRunsOf` takes them ascending and `highestOccupiedOf` highest first. `highestOccupiedOf` walks down from the top (the ceiling, or the highest level of the source), answers at
  the first solid cell it reaches, never forces the list past the run that settles it, and asks a source for no ground below the answer. For
  `highestOccupiedOf` with `Just` a level,
  levels at or above it that no run covers are air, and with `Nothing` the source is read at every level.
  `highestOccupiedOf` answers what `highestOccupied` of the overlay of those runs does, with one difference: over a recipe, a run holding exact
  corner contents that settles the answer is refused with `ExactCornersInRuns`, where `highestOccupied` returns the value. `columnRuns` and
  `columnRunsOf` over a recipe refuse alike. No read over a function source does.

Every query steps from one interval boundary to the next across the source's
layers, the column's patches and its replacement runs, so a long stretch of air,
solid or replaced cells is one step however many levels it spans: cost follows the
intervals met, never the levels between them, and no cell is allocated for them.

## Function source

`Hetoimasia.Terrain.Generated` makes untouched ground from a pure function the
caller supplies, beside the recipe. Both are read through the one interface
`Ground` of `Hetoimasia.Terrain.Query` (`cellAt`, `columnRuns`, `columnRunsOf`,
`highestOccupied`, `highestOccupiedOf`, and `materialize` of the resident
detail), with the retained changes applied on top the same way, and the three
edits of retained changes take either ([Retained replacements](#retained-replacements)). A chunk is the
region: 16 × 16 columns and 32 levels. The query limits are unchanged and no cap,
bank or budget figure is added.

### What a caller supplies

`withGenerated` takes a `GeneratorSpec m` and a continuation, and makes the source for it:

| Field | Meaning |
| --- | --- |
| `genMaterialName` | One total mapping from the caller's material type `m` (`Bounded`, `Enum`, consecutive, `NFData`) to material identifiers, by the identifier rules of a recipe's materials. The declared materials are every value of `m`, in the type's order, so the list never depends on what a chunk emits. |
| `genBelowMaterial` | The one material of every cell below `genLowest`, as a full block. |
| `genLowest`, `genHighest` | Below the lowest level everything is the named material; at and above the highest everything is air. The lowest is a supported level and the highest a supported level or one past the highest (an exclusive endpoint); the lowest is not above the highest. |
| `genSkyLevel` | For a column, the level at and above which that column is air. |
| `genChunk` | For a chunk and one of its columns (local x and y), the column's stretches. Packing applies it to the region once and the 256 columns share the function that gives, so what they have in common can be built at that application. |

Making a source calls neither function. The continuation receives the source under a type
parameter `s` it cannot name, which `withGenerated` makes fresh for each source: the source,
the chunks it packs, the chunks held and the held source all carry it, so a chunk packed by
one source does not type-check against another's reads. A source lives as long as something
holds it; a value kept past the continuation hides the parameter, as
[held ground](#held-ground-with-no-type-parameter) does.

### Return form

A column of a chunk is a list of `Stretch`es from the chunk's bottom up: `AirStretch thickness` or
`SolidStretch thickness material shape`, the thickness an unsigned count of
levels. Air above the last stretch is implied. Disorder, overlap and a negative
thickness cannot be written, and air may be anywhere: under an arch, in a buried
pocket, around floating rock. A material is a value of the caller's type and a shape a
`GeneratedShape`, which holds exactly the full block and the 14 slopes, so a generator
that names a material its type lacks or a shape `GeneratedShape` lacks does not compile.

### Failures

| Where | Failure | When |
| --- | --- | --- |
| `withGenerated` | `GeneratedTooManyMaterials` | More than 4,095 materials; counted before any is named |
| | `GeneratedInvalidMaterialId`, `GeneratedDuplicateMaterialId` | The mapping yields an invalid or a repeated identifier, at that position of the type's values |
| | `GeneratedBelowMaterialUnlisted` | The below material's `Enum` position is outside the declared list |
| | `GeneratedLowestOutside`, `GeneratedHighestOutside`, `GeneratedLowestAboveHighest` | A lowest level that is not a supported level, a highest beyond one past the highest supported level, or the lowest above the highest |
| `packChunk` | `ChunkOutsideSupported` | The region is outside the supported levels or columns |
| (each names the column, in column order, the first one failing) | `SkyOutsideLevels` | The column's sky level is below the lowest or above the highest level |
| | `StretchesPastTop` | The stretches pass the chunk's 32 levels |
| | `ContradictsLevels` | Anything but the named full block below the lowest level, the air above the last stretch included, or a solid at or above the highest level |
| | `SolidAboveSky` | A solid at or above the column's sky level |
| | `MaterialUnlisted` | A stretch's material has an `Enum` position outside the declared list |
| a read | `ChunkNeeded region` | The read needs a chunk the caller does not hold |
| | `SkyLevelOutside column` | The read reached a level between the stated levels, and the column's sky level is outside them |

A chunk that fails yields no cell, and none of it reads as air. The kernel catches
nothing: `packChunk` forces every value of the function's answer it visits, each material
to normal form, one comparison per column and no separate pass, so a function that throws
among them raises when the result of `packChunk` is evaluated and never later, out of a
packed chunk. It visits the columns in order up to the first that fails, and a column's
stretches up to the first failure found at a stretch (`StretchesPastTop`, `ContradictsLevels`,
`MaterialUnlisted`; `SolidAboveSky` is found after the column's last stretch). Nothing after
that failure is evaluated, so it settles the result before a later value that would throw.
A solid stretch of no thickness adds no cell, and its material is still forced. The
sky-level function is not part of the chunk: reads and `chunkPockets` call it too, and such
a call can raise after a chunk packed. Turning an exception into a typed error belongs to
the service that calls the function.

### A service's reads

A service that holds chunks for its callers uses five more pure exports, none of which changes an answer above:

* `dropChunk region chunks` stops holding one chunk; nothing changes when none is held for the region.
* `readsSky source lo hi` says whether a read of a column's levels `[lo, hi)` meets the stated levels, the only reads whose answer can
  depend on the column's sky level. `askedChunks source column sky lo hi` lists, ascending, the regions such a read asks for given
  that sky level: those of its levels inside the stated levels and below the sky level.
* `withSkyLevel sky held` reads a held source with that sky level for every column and never calls the sky-level function; a read
  of one column answers what it answers when the function gives that level for it.
* `chunkGround held` reads every column's stated levels from its held chunk alone and never calls the sky-level function: below the
  lowest level the below material, at or above the highest air, every other level the chunk's. It answers what the source answers,
  because a packed chunk already holds air at and above every column's sky level.
* `materializeReusing` materializes over a held source keeping the resident cells it is merged with as they are, and asks the source
  only for the levels no resident segment holds, so a load needs no chunk its own levels do not. `materializeReusingOrdinary` does the
  same for a caller whose reservations cover ordinary cells only: exact corner contents in a level read (`ExactCornersNotPacked`) or in
  a segment it would keep (`ResidentHoldsExact`) refuse the whole call before any of their detail is decoded or built.

### Held ground with no type parameter

A held source carries the type parameter of its source, which a value kept outside the
source's continuation cannot name. `HeldGround` hides it: one value that a draw input or a
regional copy can hold.

* `heldGround source chunks` makes one. It is a `Ground` whose reads answer
  `Either GroundFailure`, and each answers what it answers over `chunkGround (holding source chunks)`:
  every column from its held chunk and the stated levels alone. With no sky level to go by, a
  highest-occupied read starts at the highest stated level and needs every chunk from there
  down to the first solid cell, chunks of plain air included.
* `statedSky sky ground` is the same ground read with that sky level for every column, as
  `withSkyLevel` reads: no chunk at or above the level is needed. The level is the caller's
  promise, and one outside the stated levels answers `SkyLevelOutside` where a read depends on it.
* `heldGroundLevels ground` gives the lowest and the highest stated level.

No read through a `HeldGround` calls the sky-level function or the chunk function. The value is
immutable, owns no thread or resource, and keeps its source and the chunks it was given alive
for as long as it is held.

### Size

A packed chunk is one unboxed byte array: for each column a 32-bit word marking the levels
where its runs start and a 16-bit offset to its codes, then a 16-bit code for each run, 0
for air and, for a solid, its material's position in the declared list times 16 plus its
corner mask. It holds no heap object for a run or a cell, no material identifier and
nothing of the function. A read of one column decodes that column's word and the codes it
reads, and a run is one step whatever its length.

`packedChunkBytes chunk` is what a chunk is accounted at, read from the array's length
without a walk: 88 bytes for the chunk's record, which holds its region, and the array's
header, with the two words a profiling runtime adds to each of those headers, and the
array's `1,536 + 2 × R` bytes in whole 8-byte words, `R` the chunk's runs over all its
columns; that is `1,624 + 8 × ⌈R / 4⌉`. The record's fields are unlifted, so this layout
does not depend on optimization, and the charge covers it in either runtime. It covers everything the chunk alone keeps alive.
The source's declared materials and their identifiers, which every chunk of the source
shares and its reads decode through, are outside it. `maxPackedChunkBytes`, 18,008 bytes,
is the charge of a chunk whose every column holds 32 runs, the most a column can hold, and
no chunk `packChunk` accepts is charged more.

Packing a chunk takes, beside what the game's functions allocate for their answers, one
work buffer of 17,920 bytes, the largest array a chunk can have, and a walk of a fixed
number of words, however many stretches a column's answer holds, while the columns are
walked. To finish, it copies the buffer's used part into a new array of exactly that
length, which is the returned chunk; the buffer and the chunk are both live until the
copy is done, and the buffer is garbage after it. Each is at most `maxPackedChunkBytes`.
The returned chunk has no spare capacity: it is never the buffer shortened in place, so
its charge covers everything it keeps alive.

### What each read asks for

`packChunk` is the one place the chunk function runs, and the caller decides where; the
memory packing takes there is in [Size](#size) above.
A read takes `holding source chunks`, a `HeldSource`, and calls no function that makes
chunks:

- A cell below the lowest level, at or above the highest or at or above its
  column's sky level is answered with no chunk. A retained run that fixes its own cell
  (an exact cell, or air) needs none either; one that limits the ground's own corners
  needs the chunk.
- A column read asks only for the chunks its range meets below the sky level and
  inside the stated levels, going up, and refuses a range over `limitRangeLevels`
  before asking for any. Equal runs on both sides of a chunk boundary are one run before
  `limitReturnedRuns` applies.
- A highest-occupied read starts at the sky level (or at the highest retained run
  above it), goes down one run and one chunk at a time, and stops at the first solid
  cell, or at the level just below the lowest, where the named material answers (when the
  lowest is the lowest supported level there is none, and an empty column has no highest
  cell); it asks for no chunk it does not read. A removal of that cell moves the answer one
  level down. Given its retained runs as a list (`highestOccupiedOf`, highest run first; the
  list read of a column's runs stays ascending), it walks down from the top over the runs
  and the ground between them and answers at the first solid cell. Over either source kind
  it keeps nothing of a run or a gap it has passed, only the run in hand and the level it is
  at, never forces the list past the run that settles the answer, and calls no function for
  a level below the answer, nor the sky level where a run at or above the highest level
  settles it.
- A change above the highest or the sky level, and a removal below the lowest level, read
  back as changed: the stated levels limit untouched ground only.
- `materialize` makes known exactly the levels it is asked for, from the same reads, and
  returns nothing when one of them needs a chunk that is not held.
- An edit of retained changes (`removeCell`, `narrowCell`, `replaceCells`) takes a
  `HeldSource` as it takes a recipe. A refusal decided from the request alone reads no
  ground: `InvalidNarrowing`, and `InvalidReplacement`, which is decided from the request
  and the declared materials. Any other edit reads at most the cell now at each tile it
  names and the ground's own cell there (`cellAt` with `emptyChanges`), and each of those
  reads asks for a chunk only where `cellAt` asks for one. So an edit asks for no chunk but
  the chunks of the tiles it names, and for none when the stated levels, or a sky level
  inside them, settle the ground's own cell at every tile it names. Where a tile's chunk is
  not held and its ground's own cell is not settled that way, the edit may name the chunk
  even when a retained run fixes the cell now: a caller holds the chunk of a tile it edits.
- An edit answers the `GroundFailure` its read of a cell meets, as `cellAt` does:
  `ChunkNeeded` naming a chunk of a tile it names that is not held (with that chunk held,
  the same call answers or names another chunk it lacks), or `SkyLevelOutside` naming the
  column, when it reaches a level between the stated levels in a column whose sky level is
  outside them; it never reads that level as air. A replacement that holds a stale
  observation and lacks the chunk of its other tile may answer either `StaleReplacement` or
  the failure. An edit stays pure and total and builds nothing in part.

State, ownership and lifetime: none. A `GeneratedSource` and a `PackedChunk` are
immutable; the caller owns the `Chunks` it holds, and a chunk is held only by the source that
packed it, by its type. The recipe compiler's connectivity is not provided over a function
source: its input type is the recipe `Source`, which a function source is not. Discovery is
([over a function source](#over-a-function-source)): it reads the pockets of one chunk's
covered air, below, in place of compiled components.

### Pockets of covered air

`chunkPockets source chunk` (`Hetoimasia.Terrain.Pockets`) answers for one packed chunk of a
function source. Positions in the answer are offsets within the chunk: local x and y 0 to 15
and levels 0 to 31.

**Classes.** The stated levels and the sky-level function alone class every cell, with no
chunk. A cell at or above its column's sky level is *open sky* (air); a cell below the lowest
level is the named full block; every other cell is *covered*, and the chunk function decides
what it holds. The bounds come first: a cell at or above the highest level is open sky, and a
column whose sky level is outside the stated levels is covered between them, for this
analysis only (an ordinary read keeps its `SkyLevelOutside`).

**Pocket.** A covered cell's empty space is what `Opening` gives its content: all of an air
cell, the part above the surface of a slope cell, none of a full block. A slope cell's empty
space is covered air exactly as an air cell's is, and every shape `GeneratedShape` names has at
most one. Two covered cells' empty spaces are in one *pocket* exactly when a chain of
face-neighbouring covered cells of the chunk joins them, each consecutive pair's portals
overlapping over positive area as `Opening` defines; contact along an edge or at a point never
connects. Spaces that connect only through open sky, or only through another chunk, are
separate pockets. Every fact comes from `Opening`; nothing is decided by shape.

**The answer.** `pocketList` gives each pocket: its `pocketRuns` (consecutive levels of one
column are one run, however many), `pocketId`, `pocketTouchesSky` and `pocketOpenings`.
`cellClass x y level` gives a cell's class: `OpenSky`, `NoEmptySpace` or `InPocket` with the
pocket that holds its empty space.

**Identity.** A pocket's `PocketId` is its chunk's region and its first cell in ascending order
of level, then y, then x. It depends on the source's untouched ground for that chunk alone, so
it is the same each time the chunk is packed, whatever else is held, loaded or changed. It is a
fixed-size value with equality and an order.

**Sky contact.** A pocket touches open sky when one of its cells has a portal of positive area
on a face whose neighbouring cell is open sky: the cell above, or a cell beside it in a column
whose sky level is lower, inside the chunk or across one of its faces. The sky-level function
answers for a column across a face, so no neighbouring chunk is needed. A cell at the top of the
chunk has open sky above it when its column's sky level is at most the chunk's top, at the
supported ceiling too, where no cell above is built.

**Face openings.** A pocket has an opening on a face of the chunk wherever one of its cells has
a portal of positive area on that face and the cell across it is covered. For each of the six
faces the answer gives the positions of the openings as runs (`FaceRun`: the cell's column, its
levels, and what it holds there, air or which slope), so a caller holding two neighbouring
chunks' answers decides with `Opening`'s rule alone, exactly and without either chunk's cells,
which of their pockets connect across the shared face. Across a face, an open-sky cell gives
sky contact and no opening; the named full block, and a column outside the supported columns,
give neither; a column whose sky level is outside the stated levels counts as covered between
them, so it gives an opening and never sky contact (its own chunk never packs).

**Scope and cost.** The answer is a pure function of the source and the one packed chunk:
stored changes play no part, and no other chunk is needed. It calls the sky-level function for
the chunk's 256 columns and the 64 columns that border it, never the chunk function. It is
total: every packed chunk has an answer when the sky-level function returns an integer for each
column asked; the kernel catches nothing, and exception handling belongs to the service. It
works run by run. The covered cells of one run that hold empty space are one unit when their
kind joins itself upward (air, and every slope whose top and bottom openings overlap), so a run
of air is never walked level by level; a run of any other slope is one unit per level, because
its cells do not join each other (two stacked `RampS` cells are two pockets). Its work and the
size of its answer are bounded by the chunk's size alone: at most one unit per covered cell,
one run of a pocket per unit, and one opening run per unit and face. No cap, bank or budget
figure is added.

State, ownership and lifetime: none. Every value is immutable and every function pure.

## Retained replacements

The three edits, `removeCell`, `narrowCell` and `replaceCells`, take any ground of
`Ground` (`Hetoimasia.Terrain.Query`). Over a recipe `Source` each answers its value as
it always has. Over a function source with its held chunks (`HeldSource`) each answers
its value or a `GroundFailure`, as `cellAt` does, and every rule of this section holds
with *the source cell* of a level read as the ground's own cell there (what `cellAt`
answers with `emptyChanges`: the named material as a full block below the lowest stated
level, air at or above the highest, air at or above the column's sky level when that is
inside the stated levels, and the held chunk's cell otherwise), and the materials *the
source declares* read as the function source's (`generatedMaterials`; `groundMaterials`
of either). So a removal below the lowest level changes the cell, and a solid placed
above the sky level or the highest level is retained as an exact run. What an edit reads
and what a failure of the ground answers are in
[What each read asks for](#what-each-read-asks-for).

`Changes` holds, per column, a sorted, disjoint set of half-open level runs. A run
is tagged `ReplaceAir` or `ReplaceMask` with a nonzero corner mask, or it is an
*exact* run holding one solid cell (`exactRuns`). Adjacent runs holding equal
values coalesce, an exact run across a source boundary included; an edit inside a
run splits it and changes no other level. It is not an operation log. A mask run
limits each of its levels to that mask of the level's own source material, so a
run across a material boundary reads each level with its own material, and a
level whose source cell is air stays air under a tag. An exact run reads its own
cell at every level it covers: a solid inside a source-air span or above the
source's top, a material the source has at that level, a mask it lacks, or exact
corner contents, which no tag states and which are therefore always an exact run,
over source air too. Runs whose contents differ in one material or fill never join. Every read of a cell, column range, surface or materialization resolves
the same effective cell.

One rule retains the final cell of `replaceCells`, and of a removal or narrowing
of a level an exact run holds, over the source cell of its level: no run when
they are equal, the air tag for air, the mask tag for a corner solid of the
source's own material at that level, and an exact run otherwise. Equal contents
therefore have one form, and a level restored to its source cell has no run. A
removal or narrowing of any other level writes its air or mask tag as it always
has. An exact run an edit makes keeps the source's own identifier for each material it names.

`replaceCells limits ground entries changes` is the conditional exchange. An entry
is a tile, the cell the caller observed there and the exact final cell: air, a
solid of a material the source declares (`sourceMaterials` of a recipe) with a corner mask
`1..15`, or, over a function source, exact corner contents of materials it declares. The entries are a set of one to three
distinct tiles over a function source (`maxReplacedCells`), or of one or two over a recipe (`maxRecipeReplacedCells`); their
order changes neither the outcome nor the result, and a longer list is refused after one entry past the cap is read. The outcomes are:

| Condition | Result |
| --- | --- |
| No entry, more than the ground takes, two naming one tile, a corner solid with mask 0 as an observed or final cell, a final cell naming an undeclared material at any corner, or, over a recipe, exact corner contents in any observed or final cell | `InvalidReplacement`, decided from the request alone |
| Some observed cell differs from the current cell in mask, or in any corner's material or fill, an observed undeclared material included | `StaleReplacement`; no cell changes |
| The finished result, the value passed in included, would hold more runs than the limit | `ReplaceTooManyRuns` |
| Every comparison passes | `ReplaceOutcome`: every cell applies together; `replaceChanged` is false, and the result is the value passed in, when no final cell differs from its observed cell |

Every refusal leaves the previous value untouched.

`removeCell` removes the whole cell, whatever it held (a ramp, a narrowed or an
exact cell included), reshapes no neighbour and gives the level the air tag, except
that a level an exact run held over a source cell that is air holds no run.
Removing
air or a cell already removed returns `removeChanged = False` and the very value
that was passed in.

`narrowCell limits ground tile expected target changes` is the conditional edit.
The expected cell is a corner solid with a nonzero mask or, over a function source,
exact corner contents. The target must be a strict subset of the observed corners, and
the result (`narrowedCell` names it) keeps the material and fill of every corner left: air for
target 0, a corner solid when one material is full at each, exact contents otherwise, including an exact cell in a source-air span or
of a material other than the source's. A level takes a mask tag only where the mask
of its source cell is the whole result. `narrowedCell` is a rule over values, whatever the ground.
A pair that is no narrowing, or an exact expected cell over a recipe, is
`InvalidNarrowing`, decided before the current cell is read. A well-formed pair
whose expected cell differs from the current one in mask or in any corner's material or fill, a
removed cell and a repeated request included, is `StaleObservation`. A result over
the limit is `NarrowTooManyRuns`. Every refusal leaves the previous value
untouched, and a success always changes the cell.

`ChangeLimits` bounds, and `changeIntervalCount` and `changesBytes` count, the
retained runs of every kind. `changesBytes` accounts 48 bytes per column entry,
16 per air run and 24 per mask or exact run: two endpoints and one payload word
holding the kind, a palette material index and a shape value, or for exact corner
contents four 16-bit lanes, each a corner's 12-bit palette index and 4-bit fill code. `changeIntervalBytes`,
`changeColumnBytes` and `runsMeetingLevels` (`levels / 2 + 1`) describe an overlay
of air runs only, as every removal-only client builds one; `replacementRunBytes`
and `replacementRunsMeetingLevels` (one per level) bound any overlay.
A reader holds changes *packed*, with no map node: 16 bytes an air run, 24 a mask
or exact run, 32 a column and at most `packedOverlayBytes` once, so within
`changesBytes` and that; the palette is shared. `packChanges` sizes the value
exactly, and so does `finishChanges` of a `ChangesBuilder` (`newChangesBuilder`),
copying arrays left partly unused and holding both until it returns, while
`finishChangesAtCapacity` copies nothing and its value holds up to the capacities.
`packChanges` and a builder refuse (`PackError`) runs not grouped by column,
ascending and disjoint, more than the capacity and a cell naming, at any corner, a material the palette lacks. A
capacity above 2^30, or run capacities of 2^32 words or more between them (two an
air run, three another), is refused before anything is allocated, and finishing a
builder ends it (`PackFinished` for a later write or finish). A packed value
answers as the map form does and compares equal to it, and reading it builds no
map. Editing one builds the map form of what it touches, which these figures do
not cover.

`removedIntervals` and `removedColumns` report the air runs alone, so no level that
reads solid is ever listed, and a client that rebuilds changes from them with
`changesFromIntervals` never reads a narrowed or exact level as removed.
`replacementRuns` reports the air and mask runs, `exactRuns` the exact ones, and
`replacedColumns` every column holding a run of any kind. `changesFromReplacements`
builds tagged runs only, so a client that rebuilds changes from `replacementRuns`
checks `hasExactCells` first.

- `ChangeRun` is one run of either kind: `Tagged` (air or a corner mask) or `Exact` (one cell, exact corner contents included).
- `changesFromRuns` rebuilds an overlay from `ChangeRun`s with their columns and ranges, and refuses more runs than the limit; `addChangeRuns` adds a batch to an overlay and refuses nothing.
- `runRetained` (`Hetoimasia.Terrain.Discovery`) is the `ChangeRun` a discovery run value retains, or `Nothing` for one that only names a void.
- `bodyRetained` (`Hetoimasia.Terrain.Discovery`) is the same for a run's body alone.

`mergeChanges` is the union an offload needs for overlays that hold no exact run:
symmetric, associative and idempotent, with `emptyChanges` as identity, and a level
replaced by both overlays keeps the corners both leave set (air wins, masks meet
bitwise). An operand that holds an exact run is refused with
`MergeHoldsExactCells`; no union of exact cells is defined. `emptyChanges` is a
fresh session. The revision counter, admission reservation and cancellation
arbitration around a commit belong to the service that owns the overlay.

## Source connectivity

The connectivity compiler for layered sources is frozen and unsupported. It remains available
to existing content. The terrain suite no longer tests it.

`Hetoimasia.Terrain.Connectivity` compiles a validated `Source` into the exact
connectivity of its empty space: which air spaces connect, which are initially
exterior, and a canonical identity for every connected component. It is pure and
CPU-only, instantiates no column, air cell or buried solid cell, and does not
open an arena, discover sealed space, hold knowledge or apply edits (TRA-19 to
TRA-22 do). Preparing connectivity needs only the source: the immutable result
is what a later service keeps beside it.

### What is exact

Two empty spaces connect exactly when a chain of cells joins them in which every
consecutive pair shares a face and their portals on it overlap over positive
area, as [Openings and connections](#openings-and-connections) defines (mask 15
the full block; only a single-high bank has a bottom opening of positive area). Edge and point contact never connects, there is
no tolerance and no blanket 26-neighbour rule, so a real diagonal path through
shaped voids exists exactly where a face-by-face chain does. The compiler never
asks about bounding boxes, shape bits or rendered alpha. It derives every fact
from `Opening`: which pairs of the 16 content kinds (air and the 15 corner masks)
connect along each axis (a table of 3 axes x 16 x 16 = 768 entries, forced first), whether a kind has any void and whether its top face
opens, by asking about a representative pair of tiles.

### Representation: boxes, parameters and classes

The compiler cuts each axis where the source can change: every layer and patch
boundary and the cell below it, every patch column with its face neighbours on X
and Y, and the supported extremes (the upper endpoint `2^62` kept separately, and
the topmost level isolated). The cuts make a lattice whose boxes each hold one
kind of content, so a box is described by its kind and extents, never by its
cells. A box with void is a *node*; a full block is no node.

A node has no parameter on an axis along which its cells connect. An axis along
which they do not keeps the cell's coordinate as a *parameter* of the component.
A covered uniform layer of mask 12, the ramp that rises to the south, is therefore
one node whose components are indexed by row and by level (the south face is sealed
and the north face open, so rows never join, and a ramp does not open at the
bottom, so levels never join); the same layer of mask 9, rising to the west, is
indexed by column and level; a plane family of
connected shapes by level alone. A parameter spanning many members never claims
those members are mutually connected.

Two nodes that share a whole face and connect across it form one *class* and are
a *portal relation*. The join identifies the nodes' parameters, and removes a
parameter when one side has none: an air shaft that joins a vast range of repeated
layers removes their level parameter, so the shaft costs a few nodes and
relations, not one per level. A full-block patch splits a channel into fragments
the cuts already separate. A component is a class plus the values of its
remaining parameters. The lattice is refined at each patch column so that every
relation joins whole faces; a relation that would join part of a box would be a
defect, and the compiler refuses it as `Inconsistent` instead of guessing.

The lattice is a product of the per-axis cuts, so its size grows with the number
of distinct patch columns and boundaries, polynomially, never with an interval's
span or the number of identical members. That is the cost this design accepts: a
source with many scattered patches in default void-bearing content exceeds the
node, relation or work limit and is refused with the typed `source_complexity`
refusal below, and no dense fallback exists. The required fixtures (the flat
source, world-spanning and shafted air, all-16 cavities, and the huge ramp,
channel and layer families with their patches) fit the approved defaults.

### Identity, lookup and queries

`ComponentKey` is the origin of the class's first box in (z, y, x) order and the
parameter values the class keeps. It depends on the validated source and the
member's parameters alone, never on chunk-load order, query order or how the
preparation was divided into quanta, and the module promises no public encoding
and no equivalence between differently authored but semantically equal recipes.
`lookupVoid` addresses a void of a cell, so it stays correct for a future shape
with more than one; a full block answers `NoVoid` explicitly, never air and
never unknown, and an index the cell lacks answers `NoSuchVoid`. The compiler
addresses one void per cell and refuses (`Unsupported`) a catalog with more.
`componentRanges`, `componentRelations` and `componentBoundary` describe a
component by the boxes of its class, with its parameters applied: a boundary is a
set of rectangles of cells with the face and what lies across (a limit, solid
tiles or tiles of another component), at most six per box, so later discovery can
look up a component's or range's boundary without enumerating exposed tiles.

### Initial exterior

A component is initially exterior exactly when it connects through positive-area
openings to the upper Z boundary, unobstructed sky included. The X and Y limits
and the lower Z limit open nothing: a covered air slab that spans the horizontal
limits stays sealed, a full block at the highest cell supplies no opening, and a
shape's actual top portal reaches the outside. The classification is symbolic (a
topmost node is exterior when its kind's top face opens) and floods no sky and
allocates no boundary cell. Sealed components stay sealed whatever is queried or
resident; the result is initial metadata, not a discovered-tile set.

### Bounded, resumable preparation

`startPreparation` returns a suspended `Preparation`; `resumePreparation q` runs
at most `q` counted steps and returns `Pending`, `Complete` or `Refused`. A
refusal exposes no partial index, dropping a `Preparation` discards it with no
effect on any other value, and there are no threads, I/O or clocks. A request for
zero, a negative count or more than the configured quantum is refused, never
clamped. Fair scheduling, cancellation acknowledgment and the release of shared
admission reservations belong to the later service.

| Resource | Initial approved bound |
| --- | --- |
| Complete compiled connectivity per arena | 16 MiB |
| Peak compilation, including its result | 48 MiB |
| Structural nodes | 65,536 |
| Portal relations | 262,144 |
| Total compilation work | 8,388,608 counted steps |
| One preparation quantum | at most 1,024 steps |

A MiB is `2^20` bytes. The limits go through `mkConnectivityLimits`, whose
constructor and fields are private (as for the residency limits): each field has a
documented range (bytes in `[1, 2^40]`, nodes and relations in `[1, 2^32]`, work in
`[1, 2^48]`, the quantum in `[1, 1024]`, the peak at least the result), and a
figure outside it is refused by field with a `LimitError`, never clamped and never
reported as `source_complexity`.

A *step* is one of: forcing one entry of the 867-entry connection table (one exact
portal comparison), adding one authored layer, patch column or patch interval to
the cuts, classifying one lattice box, testing one node against one neighbour (and
recording the relation, at most three union-find operations of at most `log2 nodes`
hops), folding one mark or node into the canonical result, or assembling it. Each is
a constant number of operations on containers the limits bound, so no step scans a
coordinate extent, an unbounded container or an arbitrary recipe. Coordinates are
`Int64` inside `[-2^62, 2^62]` or `Integer`; extents are compared without
subtraction (`2^62 - (-2^62)` overflows `Int64`), and every sum that could leave a
limit is formed in `Integer` and compared first. The lattice is refused up front,
with the work it implies, when it alone exceeds the remaining work.

Bytes are conservative admission figures, not heap or RSS, charged before the
allocation or work they pay for: the constants `headerResultBytes` (512),
`cutResultBytes` (48), `nodeResultBytes` (160), `memberResultBytes` (40),
`classResultBytes` (96) and `relationResultBytes` (64) for the retained result, and
`nodeTempBytes` (512) for the union-find state and marks that exist until
canonicalization ends. The peak is the result plus those temporaries at any
moment. The connection table is a constant shared by the process and is charged as
work, not as bytes. A valid source whose connectivity needs more than a limit is
refused with a typed `Refusal` naming the `Resource` (result bytes, peak bytes,
structural nodes, portal relations or work steps) and the needed and limit
figures; the later integration maps any such refusal to the Lua domain code
`source_complexity`.

### What is charged to whom

The source definition (at most 256 KiB and 8,192 authored runs, enforced by
`mkSource`) is shared immutable input. Its bytes stay governed by
`sourceDefinitionBytes` and the existing independent source limit; they are
excluded from this compiler's result and peak figures (declaring a thousand more
materials changes none of them, and a test pins that), and this slice invents no
resident-bank charge for them: any charge for the retained source itself is the
arena-admission integration's choice. Only newly derived metadata is accounted:
the terrain service charges its own compile account, beside the resident, edit and
render banks: the temporaries of the one compilation active per session up to its peak
while they exist, then the compiled result and what the arena derives from it for the
arena's life. This module creates no bank, service, semaphore or session owner.

### State, owner and lifetime

None. A `Connectivity` is built whole and never mutated; a `Preparation` is a
suspended pure computation; nothing here has an owner, thread, queue, reset or
disposal.

## Discovery and knowledge

`Hetoimasia.Terrain.Discovery` (TRA-19) models what the player has discovered of
the empty space, over the immutable source plus retained replacements: removed cells,
cells narrowed to a corner mask and cells exchanged for exact cells. It is a pure
model of records, bounded candidate deltas and queries. It performs no I/O,
starts no thread, keeps no mutable registry and has no Lua, graphics or game
dependency. The page codec and copy-on-write store (TRA-20, in
[`hetoimasia-terrain-runtime`](../terrain-runtime/README.md#the-temporary-store-tra-20))
consume this model's records through its public types: it encodes
`RecordKey`/`Record` into pages and plans a `Candidate`'s writes as one bounded
transaction; this package gained only `mkComponentKey`, the inverse of a component
key's origin and parameters, so a decoded record names its component. The file and
asynchronous I/O (TRA-21) and the live owner that holds the committed value and
publishes candidates (TRA-22) are later slices; nothing here is a terrain
service, a file backend or a persistent-save promise.

### Three separate meanings

* **Terrain** is what a cell holds: the source plus the replacements this model
  retains, in the tagged form of [retained replacements](#retained-replacements).
  A removal or a narrowing only enlarges empty space (clearing corner bits never
  raises a cell's surface), so a source component stays a connected subset of the
  larger space after either. A [replacement](#replacing-cells) can add solid. Its entry accepts it
  only when a local detour test shows the space it touches stays connected; a
  [closure](#closures) rebuilds the space for one that fails the test.
  `retainedReplacements` reads every retained tagged run, air or mask, in the tagged form
  of `Changes`; `retainedExactRuns` reads the exact ones; `retainedRemovals` returns the air runs alone for the consumers
  that read every interval as air, and a mask run is in none of them. A `Changes`
  built through `removeCell`, `narrowCell` or `changesFromIntervals` is not this
  model's authority.
* **Residency** is which detail is materialized. Loading, eviction, camera
  motion and cutaway changes grant no knowledge, and knowledge never pins detail.
  Generic fog is presentation only: it never changes occupancy, a logical query
  or connectivity.
* **Knowledge** belongs to a connected class of empty space and is retained by
  compressed identity. Known **solid** and known **void** are separate facts: the
  solid face of a ramp is known when it is exposed to known empty space, the
  empty space above the ramp only when its own class is known. `queryCell`
  returns the two facts and `presentation` maps them to ordinary, fully unknown
  and known-solid/unknown-void.

### Initial knowledge

The initial known set is exactly the compiled source's exterior classification
(`Connectivity.isExterior`: connection through positive-area openings to the
upper Z boundary). It is derived from the compiled source without flooding sky,
preloading an exterior cave or using a fixed Z threshold; the lookup reads the
class's representative only, never the members of a class, so its cost does not grow
with the source's structure. Every other component
starts unknown and a sealed space stays unknown whatever is queried, resident or
raw-edited.

### Over a function source

`mkFunctionEnv limits source ground` is the environment over a [function source](#function-source).
It calls none of the source's functions. Ground is the caller's: the chunks it has packed and
supplies (`withChunk`, `noGround`), each wrapped once by `groundChunk` with its
[pockets](#pockets-of-covered-air). The environment is tied to the source's brand only inside it,
and it shares no bytes with the store (`envSharedBytes` is 0).

| A read of | Needs |
| --- | --- |
| a cell the stated levels or its column's sky level settle | no chunk |
| a cell an air run or an exact run covers | no chunk |
| any other cell, or the pockets of a chunk | that chunk |

An analysed chunk keeps sky levels. `groundChunk` asks the sky level of each of the chunk's 256 columns and of each of the 64
columns across its four sides that lies in the supported coordinates, once each, and the pocket analysis reads those same levels. For
each it keeps the level, when it is inside the stated levels, or a mark that it is outside them, in one word: 320 words in an unboxed
array, whatever the function answers, and never the function's own number. Evaluating the chunk whole (`NFData`) asks every level, so
every call of the sky-level function, and any exception of it, happens where the caller evaluates the chunk. A bordering column no face
of the chunk needs is asked too, and a function that throws for it fails the analysis.

`mkFunctionEnvWithSkies limits source skies ground` is the same environment taking no sky level from the source: no operation over it
calls the source's sky-level function or its chunk function. A column's level is the one given in `skies` (the first, where a column
is named twice), or else the one a supplied chunk keeps for it, as one of its own columns or one across its sides. A column a chunk
marks as outside the stated levels answers as such a column does over `mkFunctionEnv`. An operation that reads a tile between the
stated levels whose column has neither suspends naming the tile's chunk (`LookupChunk`) and stages nothing, as a chunk not supplied
suspends it; once that chunk is supplied the level is there. A lacking level is never read as a level, so a tile is never taken as
covered for lack of one. A tile below the lowest stated level or at or above the highest asks for none. With the levels and chunks
it reads supplied, every operation answers what it answers over `mkFunctionEnv`, its read set included. `queryCell` of a tile needs
the levels of the tile's column and of the four beside it, and of no other.

A read of a chunk that was not supplied suspends the operation naming it (`LookupChunk`), and
nothing is staged: `EditSuspended`, `NarrowSuspended`, `PlaceSuspended` and `MissingRecord`.
A batch that needs one returns `Stalled` with no candidate, even when inspections before it
finished; run again from the same header with the chunk supplied, it gives the fully supplied
result. Ground reads are not provider reads: they are traced (`readChunks`) and charge no figure.
A replacement validates its final materials against the source's declared materials before it
reads anything.

The void of an untouched cell is open sky (`SkyNode`) or its chunk's pocket (`PocketNode`):

* Open sky is known. It has no record, nothing links to it, and it is never joined: a class
  that meets it is made known instead, as one that reaches the world's upper boundary is.
* A pocket with no record is known exactly when it touches the sky. A connection to a covered
  cell joins that cell's pocket, unless the other void is open sky (an untouched open-sky cell's,
  or one a replacement left in open sky): that connection only makes the pocket known, and the
  two keep their classes. Pockets join each other only through the edits that reach them, so a
  dig into a cave discovers the pocket on its side of a chunk face, not the one across it.
* A replacement is never `MaySeal` and `beginClosure` begins no preparation; the voids it leaves
  keep their nodes, so a block across a pocket leaves both sides one class. A void it leaves in
  open sky stays open sky: a run that names no node at an untouched open-sky position reads as
  open sky. So the void is known at once, with no knowledge advance and no record, and two such
  voids are one space. The cost: it stays open sky, and known, even once placed solid boxes it in.
* There is no compiled component: `queryComponentKnown`, `queryComponentParts` and
  `queryKnownBoundary` answer `UnknownComponent`, and `planRegionKnowledgeOf` plans cell by cell
  (`planRegionKnowledgeCells`; a region outside the supported coordinates has no tile).
* A record may name a pocket, never open sky. Replay checks a pocket's name by its shape alone
  (`pocketNameValid`: a supported region, a first cell inside the chunk).

### Processing a chunk

`stageChunk env header provider allowance region` processes one chunk of a function source,
staged like an edit; `stageChunkTraced` also returns its read set. It reads the chunk's ground
(missing, it suspends naming the chunk: `ChunkSuspended`) and changes no terrain. Over a recipe
it is refused (`ChunkOverRecipe`), and nothing over a recipe changes.

* **What is remembered.** A chunk is recorded as processed (`KeyProcessed`) exactly when one of its
  pockets has an opening on one of its six faces, or it was wanted; the record keeps which faces
  have openings. Any other chunk stores nothing, however often it is processed, and a chunk
  already recorded changes nothing (`ChunkUnchanged`, no candidate).
* **Which faces are compared.** The face two chunks share is compared when both are recorded and
  both open on it. The chunk processed later compares it, once, decided at staging from its six
  neighbours' records. A neighbour not recorded is never asked for. Comparing reads the
  neighbour's ground; missing, the work suspends naming it, and supplying it processes nothing in it.
* **What a comparison does.** Two pockets, one of each chunk, connect across the face when their
  openings at the same position overlap over positive area by the rule of
  `Hetoimasia.Terrain.Opening`, decided from the two chunks' pocket answers alone. For each
  connecting pair: both known, nothing is written; one known, the other's class is made known and
  nothing is joined; neither known, the classes are joined. Only untouched ground decides which
  pockets connect: a block placed in an opening does not stop the join, and a stored edit starts none.
* **Asking for the chunk above or below.** After the comparisons, each pocket with an opening on
  the top or bottom face, where the chunk across is not recorded, is settled once: if its space is
  known then, that chunk becomes wanted (`KeyWanted`). A hidden pocket instead remembers the ask
  (`askUp`, `askDown` or both) in its link record, gaining a record if it had none, and the chunk
  is asked for when the class becomes known (below). The sides never ask.
* **Hidden space that becomes known.** Over a function source every link record of a hidden class
  names the next record of its class (`Ring`), so the records of a class form one ring; a class of
  one record names itself, and a root with no record is a ring of itself. Joining two hidden classes
  exchanges the two roots' nexts. A class becomes known in an edit obligation's inspection, a chunk
  obligation's comparison, or the staging of a removal or narrowing, each of which writes one
  obligation record in the same step. That obligation heads a list of members owed a visit: a reveal
  (a class made known, or joined to a known one) puts the hidden root's ring in front of the list,
  writing only the hidden root's record and the obligation record. A class with no record owes
  nothing, and no obligation is allocated for a list.
* **Visits.** While the obligation at the head of the queue holds an owed member, its next
  structural update belongs to the visit of the first one. A member that carries an ask takes a
  first update that writes the wanted record of each chunk it asks for that is neither processed nor
  wanted, and clears its asks. The last update (the only one for a member with no ask) clears the
  member's next and moves the obligation to the following member. A member is visited once. A visit
  reads no ground and never suspends on a chunk; a record the provider has not supplied stops the
  update with nothing changed, and the retained limit can stop it as it stops any update.
* **An obligation lives until its list is empty.** An obligation that holds owed members
  (`RecOwed`) stays queued while it does, its own work (`OwnEdit`, `OwnChunk`, or finished:
  `OwnDone`) kept to today's rules, and is retired when its list is empty and its own work is
  finished. It counts towards the limit on unfinished obligations, which stops only staging that
  must allocate one, and `queryObligation` reads it as `Pending`. A closure's marker
  (`RecTodo (Todo tile 0)`) is not this form.
* **Three states of a link record.** Over a function source a link record is exactly one of: in a
  hidden class, naming the next of its ring and perhaps carrying asks; in a known class and owed, on
  exactly one obligation's list, naming the next owed record or none at its end, and perhaps
  carrying asks; or in a known class and not owed, with no next and no ask. A step that rewrites a
  link record keeps its asks and its next, except a join of two hidden classes, a reveal and a
  visit. A next, an ask and an owed member belong only to a pocket, an air run, a narrowed cell's
  void and a born void.
* **Who checks what.** Over a function source every root lookup, in an update or a query, refuses
  as corrupt a hidden stored root that names no next, and a record it walked beneath one. A join and
  a reveal walk no ring, and a visit checks only its member: a link record of a function source's
  node kind, of a known class, with an ask only on a pocket. Queries never read a list. Replay
  alone checks rings and lists (below).
* **Wanted chunks.** A chunk has a wanted record exactly while it was asked for and is not recorded
  as processed. Processing a wanted chunk deletes the want and records the chunk, whatever it
  holds, so solid rock under a shaft's floor is asked for once and then remembered.
  `queryWanted` pages through the wanted chunks in ascending order of region; `queryChunk` answers
  one chunk: `ChunkUnrecorded`, `ChunkWanted` or `ChunkProcessed`.
* **The obligation.** A staged chunk with a face to compare or a pocket to settle leaves an
  obligation (`RecChunkTodo`) in the queue edits use, counted by the same limit. It keeps only its
  position: the faces left to compare and an index into the current face's pairs, then into the
  pockets to settle, both recomputed from ground. Faces are compared in a fixed order, so the faces
  left are those it compares from some face on. A position lies within what its list can hold:
  the cells of the face it compares (512 on a wall, 256 on the top or bottom), or fewer than 256
  for each face it settles; one with no face left and nothing to settle has no work of its own,
  and is retired unless it holds owed members. Replay, an update and `queryObligation` hold an obligation to these, and refuse any
  other as malformed, as they do one naming an unsupported region or both comparing and settling one
  face. `stepDiscovery` works it as an edit's: one
  structural update per connecting pair and per settled pocket (and one that retires a compared
  face with no pair), each inspected once against the state at that time; a missing chunk stalls
  the batch. `queryObligation` reads its state as an edit's.
* **Revisions.** Knowledge advances exactly when a class is made known. A candidate that only joins
  hidden classes, records a chunk or a want, visits a member or moves an obligation on advances the
  store revision alone.
* **Order.** For one set of processed chunks and one edit history in which each edit drains before
  the next is staged, once the queue has drained with everything supplied, what is known of every
  cell is the same whatever order the chunks were staged in and however batches were interleaved,
  and a chunk never staged is wanted in every order or in none. A chunk staged that stored nothing
  may be wanted in one order and not another. Processing each wanted chunk in turn until none is
  wanted ends, in every order, with the same knowledge and the same processed chunks. What a dig's
  staging makes known stays known and owed even if the cell is restored before its obligation
  runs; what only its inspection would find is found only through the openings the cell still has
  then.

Staging reads at most 8 records and writes at most 3; an update of a chunk obligation stays within
`worstEdgeReads` and `worstEdgeWrites`. A settlement that remembers an ask writes the pocket's link
record besides its obligation. Each update of a visit reads its obligation, its member, one root
lookup and at most four chunk records; the first writes at most three records, the last two. Each is held to the retained limit once, against what the
candidate leaves after it: a step that frees what it adds fits a full limit, and one refused names
the retained bytes it would leave and the limit, so that figure funds it. Supplied ground is not charged, and an update holds no
structure built from it: the pairs of a face are found by scanning the two chunks' openings. The
page-resident store (`hetoimasia-terrain-runtime`, WGS-24) holds every one of these records, the
processed and wanted chunks, the chunk obligations, the links that name a next or carry an ask and
the obligations that hold owed members, in its pages, and plans a chunk's processing
(`planChunk`) and a function source's discovery (`planDiscovery`) as this model stages them; its
[page format](../terrain-runtime/README.md#the-page-format) gives their bytes.

### Records, the forest and runs

All retained state is plain-data records under an ordered key and a small
resident header (`Header`: the authority, the oldest unfinished and next
obligation sequence, the accounted bytes, `hReplaced`, which the first
replacement sets and nothing clears, `hRebuilt`, which the first
[closure](#closures) sets and nothing clears, and `hConsumed`, the sequences in
the queue that a closure finished). There is no function value, pointer identity
or auxiliary heap index.

| Key | Record | Meaning |
| --- | --- | --- |
| `KeyRun column lo` | `RecRun hi` | an air run `[lo, hi)` of one column that names no node |
| `KeyRun column lo` | `RecMaskRun hi mask` | a run of cells each limited to a nonzero corner mask of its own source material, naming no node |
| `KeyRun column lo` | `RecRunWith hi run` | any other run |
| `KeyLink node` | `RecRoot (Root size known)` | a union-find root: members and whether the class is known |
| `KeyLink node` | `RecChild parent` | a member pointing toward its root |
| `KeyLink node` | `RecLink link ring` | a root or child over a function source that names a next or carries asks |
| `KeyTodo sequence` | `RecTodo (Todo tile done)` | one edit's unfinished connections; `done` 0 is one a closure finished, kept until the head passes it |
| `KeyArea lower` | `RecArea upper node` | a box of source cells whose voids a closure gave a class; only in a history that holds a closure |
| `KeyTodo sequence` | `RecChunkTodo (ChunkTodo region faces left at)` | a processed chunk's unfinished comparisons and settlements, by position |
| `KeyTodo sequence` | `RecOwed own first` | an obligation holding a list of members owed a visit, headed by `first` |
| `KeyProcessed region` | `RecProcessed faces` | a chunk recorded as processed, with the faces its pockets open on |
| `KeyWanted region` | `RecWanted` | a chunk asked for and not yet processed |

A `RunValue` is a body and, when the void of its levels is not the one its key
implies, the node that void keeps. The body is `BodyAir`, `BodyMask mask`,
`BodyExact cell` (the cell of every level, whatever the source holds there: a
solid, never air, with a nonzero mask for a corner solid) or `BodySource` (every
level reads its source cell, and the run exists only to name its void). The node
a key implies is `RunNode column lo` for an air run, `CellNode column level` for
any other level and the source component for a level that reads its source cell;
`runRecord` gives equal runs one form. A run that names a node covers one level,
except an air run, whose levels are one void, and a run under a name a closure gave.

Runs of a column are disjoint, and two that touch could not be one run: air with
air that is one void (in a history that holds no replacement, any two, since every
ordinary edit joins them), or equal runs that name no node, each of whose levels
has a void of its own. An edit splits, shrinks or merges runs as the overlay of
`Changes` does.

A `Node` is a source component (`SrcNode`, a canonical `ComponentKey` with its
row, column and level parameters), an air run (`RunNode`, named by the lowest
level it had when the node was made), the void of one narrowed or exact cell
(`CellNode`, named by its column and level) or a void a replacement named by its
birth (`BornNode`: the content revision of the edit that opened it and its cell,
which never wrap, so no two voids share one). A void that survives a replacement
keeps the node it had, in whatever run now holds it. A void with no old void to
keep is named by its birth, and so is one an ordinary removal or narrowing opens
with none to join once a replacement has been made, because a void can die and
its position be opened again, and the void opened there must not read the record
of the old one. A closure names each class it rebuilds `RebuiltNode`: its content
revision, the lowest tile of the class in (z, y, x) order and whether the class
was known. It writes that class's root record, and a later closure that replaces
the class deletes it. In a history that holds a closure `queryNodeClass` answers a
name only while some void belongs to the name's class, and refuses it otherwise
(`RetiredNode`): it then answers only against a version that held it. A name of the
class holds a void implicitly only where its key says (a `CellNode` at its tile, a
`RunNode` in its column, a `SrcNode` in its component's cells), and explicitly in
any run or area that writes it; each of those is looked in, so the read limit bounds
the query. A tile no run covers has the void of the area that holds it, and of its source
component when none does. A cell's node is named by the level no edit changes, so equal
adjacent masks share a storage run and keep separate voids, and a split or
coalescing of the run never renames one. A cell has at most one void. A node with
no `KeyLink` record is an implicit singleton root: a source component is known
exactly when the compiled source calls it exterior, an air run, a narrowed cell's
void and a void born by a replacement are unknown. **Absent is confirmed
unknown**, which is a different fact from a record the provider has not supplied
(below).

A history is a function source's when it holds a processed or wanted record, a chunk obligation, a
pocket's name, a next, an ask or an obligation that holds owed members. Replay (which takes no
environment) then requires every stored hidden class to be exactly one ring, and refuses: a hidden
root, or a record beneath one, that names no next; a list that names a missing record, a record of a
hidden class or one already on a list; a known record on no list that names a next or carries an
ask; an ask on anything but a pocket, on a pocket whose chunk is not processed, towards a face that
chunk does not open on, or towards an unsupported chunk; a next or owed member that is, or whose
node or parent is, a source component or a closure's node; an owed obligation whose own part
today's rules refuse; and any of these forms in a history that holds a closure. An owed obligation
always holds a member by its form. Any other history may be a recipe's, and its hidden classes with
no next stay accepted; used over a function source, the root lookup refuses them as corrupt.

A history that holds a closure bounds its forest by one rule: no chain is longer
than `maxClosureChain` (62) links, and a root counts at least 2^hops members of
each chain beneath it and no more members than its class has records, as union by
size builds it. Replay refuses anything else (`ChainTooLong`, `OversizedClass`),
and every join of an accepted history keeps the rule. A closure drops the links of
the classes it replaces whatever their shape, and is refused if a surviving class
breaks the rule, or if a class it replaces still names a void the rebuild does not
reach, by a run, an area or where the name itself lies (`RetiredNode`; such a class
was not one space), leaving the history as readable as it was.

Joining two classes writes a child pointer and rewrites the larger class's root;
the new root is known when either was. Joining a known class to an unknown one
therefore makes every member of the unknown class known in one record: a source
range, a family of parameters joined by an earlier removal, many removed runs. A
range of repeated components is never enumerated and uninvolved members of a
family are never merged because their bounds overlap; only the components a
removal's faces reach are joined. Union by size bounds a chain by `maxLinkChain`
(64). A run whose lower end moves, or two runs a removal bridges, are joined to
the run that takes their place in the same candidate, so no alias names a
vanished run and unfinished work survives intervening removals.

### A removal and its obligation

`stageRemoval` produces one complete candidate delta: the canonical removal, the
joins that follow from the cell itself (the new full-air cell contains its old
void, so a cell that was known stays known), and a retained obligation naming the
cell. Neither half applies alone: the candidate is one value. The obligation holds
the six face connections, where the full-air cell meets a neighbour's portals over
positive area (the geometry of `Opening`; edge and point contact never connects)
and the upper boundary of the world (a removal at the top level reaches the
exterior). Removing air or an already removed cell is `NoChange`: no history, no
obligation and no revision.

A raw removal inside a sealed unknown space records its connections and joins its
own classes but joins no known class, so it reveals nothing. A later opening from
known space joins the whole modified class and discovers it. A removal of a known
solid beside an unknown void discovers it only through actual new connectivity.

### A narrowing and its obligation

`stageNarrowing env header provider allowance tile target` stages the same paired
candidate for a cell limited to the corner mask `target`. Whether the pair is a
narrowing is decided by `narrowedCell` on the cell the model resolves for the tile
from the source and its own records, never on a cell the caller supplies. A cell
the transition refuses (air, an equal target, a bit
the cell does not have) is `NarrowRefused`: no record, obligation or revision, and
different from `NarrowSuspended`, which is a record the provider has not supplied.
A target of mask 0 is air, and then the retained runs, joins, obligation and
drained knowledge are those of removing the cell, and the air coalesces with
adjacent air from either operation.

The candidate holds the run rewrite and the joins that follow from the cell itself:
a cell's first edit joins its new void to the void of its source cell, an air
replacement joins the void of the narrowed cell it replaces, and an air run that
loses its key joins the run that takes its place. After a closure, a void a removal
opens with none to keep joins nothing here, the air above and below it included: it
is a class of its own until discovery reaches it. A narrowed cell that is narrowed
again keeps its node, so its earlier joins stay valid as its void grows. The
obligation holds the six face connections, resolved against what both cells hold
when the connection is inspected: two voids connect where their exact openings
overlap over positive area, and only an open top at the upper boundary of the world
connects to the exterior. A bank's bottom opening at the lowest level and a side
opening at an X or Y limit open nothing. Edits made before earlier obligations
drain stay sound: an obligation reads the current cells, a cell edited again gets a
new obligation, and the connections are joins that are never undone, so every newly
available connection is considered whatever the order of edits and batches.

Content advances on every applied edit. Knowledge advances only when known space
grows, whether a class becomes known or a cell's void joins or widens inside a known
class.

### Replacing cells

`stageReplacement env header provider allowance entries` gives one to three cells of
distinct tiles over a function source, or one or two over a recipe, their exact final cells as one candidate. An entry
(`CellReplacement`) is a tile, the cell the caller observed there and the final
cell: air, or a solid of a material the source declares with a corner mask. The
entries are a set: all are resolved
against one base, in tile order, whatever order the request names them, and each
current cell is resolved from the source and the model's own records
(`queryResolvedCell`), never from a caller's copy.

| Outcome | When |
| --- | --- |
| `PlaceInvalid` | the request has no entry, more than its ground takes (three over a function source, two over a recipe), a tile twice, a corner solid of mask 0 or a final cell of a material the source does not declare; decided from the request and the source alone, before any record is read |
| `PlaceStale` | an observed cell differs from the cell resolved at its tile |
| `PlaceUnchanged` | every final cell equals its resolved cell: no candidate, obligation or revision |
| `MaySeal` | the request adds solid and the detour test fails; nothing is staged ([closures](#closures) take such a request) |
| `PlaceStaged` | the complete candidate |
| `PlaceSuspended` | a record the provider has not supplied; nothing is read as air or solid |

An allowance too small is the typed `CapacityBlocked` with the resource and the
figure it needs.

**The detour test.** A request adds solid when the final cell of a changed tile
has positive volume inside the void of the cell it replaces. The corner
bits decide that exactly, because every height is a mean of the corner heights with
weights that do not depend on the mask: solid is gained somewhere exactly when a bit
rises, void exactly when a bit falls (air has no bit), and one change can do both.
Any two cells that are not full share void near their centre, where both surfaces
are below the top, so only filling a cell completely ends its void. A request that
adds no solid (a source removal or narrowing, a change of material) is not tested,
since every old path still exists. Otherwise the window is the union of the clipped 3 × 3 × 3
neighbourhoods of the entries, one that changes nothing included. The voids of the window before and after the
request are flooded, two joined across a face only where their portals overlap
over positive area (edge and point contact joins nothing), and a void reaches the
sky when its cell is the top level of the world and open above; separate
openings never join through the sky. For each old component, every final void
that shares positive volume with it in the same cell must lie in one final
component, which must reach the sky when the old component did. An old void
filled completely has no mark. Every old path through a changed cell enters or
leaves the window through unchanged cells or ends in surviving volume, so a final
path between the marks of one old component keeps the whole space connected,
nonresident regions included. The test is conservative: a detour that leaves the
window is not seen. Two entries are judged together, so a doorway one closes
cannot count as the other's detour. `replacementSeals` answers the same test over a
cell function, for a caller that holds the cells and no store.

**Identity and knowledge.** A void that survives keeps its node, a singleton
included, so what was known stays known. A void opened with no void to keep starts
unknown under a `BornNode`, and a full solid has no void. Knowledge advances once,
when the final void of a cell whose old void was known has positive volume outside
it; a partial fill and a change of material give no gain. Faces are not joined at
staging. Each changed tile whose shape changes gets one obligation, inspected
later against the cells current then, so after the first replacement an obligation
whose cell has since been filled, restored to its source cell or narrowed joins only
what it finds there (a cell with no void joins nothing); before one, an obligation
whose cell holds no edit is corrupt. Exposure follows from the final geometry and
the known voids, as `queryCell` derives it.

**Runs.** A final cell is retained as `Changes` retains it: no run when it equals
the source cell, an air or mask run, or an exact run. A level that equals its
source cell holds a `BodySource` run exactly when its void is not the source
component's. A run split by a replaced level keeps its node in both parts, and two
touching runs merge only when body and node agree, so a replacement joins nothing.
`retainedRemovals`, `retainedReplacements` and `retainedExactRuns` list what a
level holds as `Changes` does: touching runs of equal value that differ only in the
void they name are one interval, and a run that only names a node is in none of
them.

**Cost.** Staging reads at most `placeCellReads` (54) cells, two root lookups of
up to `findReadsBound` (65) records, and the four flanking runs and eight run
records that the cell reads already hold (`worstPlaceReads`, 196), and writes at
most three run records and one obligation for each changed tile
(`worstPlaceWrites`, 8). Neither the size of the arena nor the height of a run
enters either figure. The facts of a trace (`ReadSet`) are the floor answers and the
records reached through the forest, each once. The two floods reuse `certificateScratchBytes`. All of it is
charged before it is made, so the smallest valid configuration holds a
replacement of two cells.

**Three cells.** The figures are linear in the entries, so one bound serves each size and a pair's are what they were. For each
entry a replacement reads its 27 cells, one root lookup of 65 records, two flanking runs and four run records, 98 in all, and writes
three run records and an obligation: the runs of a column are rewritten in one diff, in which a changed level moves only the run that
ends at it, the run that begins at it and the run that begins above it, and entries that share one write it once.

| Entries | `placeReadsOf` | `placeWritesOf` | `placeDeltaBytesOf` (128 and 256 a write) | `placeScratchOf` | Obligations at most |
| --- | --- | --- | --- | --- | --- |
| 1 | 98 | 4 | 1,152 | 26,496 | 1 |
| 2 | 196 | 8 | 2,176 | 52,480 | 2 |
| 3 | 294 | 12 | 3,200 | 78,464 | 3 |

A candidate retains no more than it writes, so the delta bounds the retained growth too. A replacement over a function source needs less
than this: it floods nothing, so an entry reads the floors at its level and at the two beside it and one root lookup, 68 records, and
the 64 bytes a row and 512 of the floods (5,696 for three entries) are never held. A run with exact corner contents is charged as any exact run.
`minimumScratchBytes` (52,736) is below three entries' figure: smaller limits stay valid, and a request of three that does
not fit them, or its allowance, is refused whole with the resource it lacks. A transaction that also reads and writes the mark of
each region the request changes needs 297 reads and 15 writes for three. That is a figure for a planner of three cells, and
no planner takes them today: the page-resident store's take two (`maxPlannedCells`), under its own unchanged bounds, and so does a closure
over either ground.

### Closures

A replacement `stageReplacement` answers `MaySeal` can divide a space or cut it
off from the sky. `beginClosure env header provider allowance entries` puts a
request to that entry, of at most two cells whatever its ground (more is `PlaceInvalid`). Every other answer is returned as it is
(`ClosureDecided`), with no private record; `MaySeal` starts a preparation.
`stepClosure env header provider private allowance` then does as much as the
allowance affords, until the candidate is complete in the private records.
It is read from there with nothing but those records and the pinned header, so a
preparation interrupted at any point continues or is read from them.
`closureOpen header private` gives the next header from the control record with a
cursor (`ClosureTaken`) bound to that preparation, and `closureOutput header private
taken` the next write one lookup at a time with the cursor advanced, so a publisher
holds one write and resumes from that value. It answers that none is left only when
the control record is still the one the cursor was opened on and what was taken is
what it counts and digests, and `ClosureIncomplete` otherwise: a store switches to
what it holds after that answer. `closureCandidate header private` reads the whole candidate, as applying one
does, with the same check. None of these is a step's charge. `stageClosure`
runs the whole preparation over records in memory.

| `closureCandidate` answers | When |
| --- | --- |
| the candidate | the preparation is finished and every record it counts is there |
| `ClosureNotFinished` | units are left, or there is no preparation |
| `ClosureStale` | the header is not the pinned one |
| `ClosureIncomplete` | the outputs and gaining classes are not those the control record counts and digests |
| `ClosureUnsupplied` | a private record was not supplied |

| Step result | Meaning |
| --- | --- |
| `ClosureAdvanced privateWrites` | apply the writes and step again |
| `ClosureFinished` | read the candidate with `closureCandidate` |
| `ClosureSuspended missing privateWrites` | a terrain or private record was not supplied; apply the writes and step again once it is |
| `ClosureOutdated` | the header is not the pinned authority; discard the preparation |
| `CapacityBlocked` | the first unit does not fit the allowance (the resource, the figure its rejected charge would reach, the figure available), or the private records or the candidate do not fit the retained limit |

The candidate's report names the classes that gained known void.

**What is rebuilt.** The changed cells, the neighbours their final cells connect
to, and every old void any of these belongs to, followed through edited and
source terrain. No path of the final terrain leaves that domain. Its classes are
the connected voids of the final terrain there. A class is known exactly when it
reaches the sky or shares positive volume with known old void, so discovery is
complete there at publication; separate top openings never join through the sky.
Content advances once, and knowledge once exactly when a known class holds void
that was not known. Obligations of rebuilt cells are finished; others keep their
sequence. The links of the replaced classes are deleted.

No rebuilt class is a family of voids that differ only in a coordinate: the domain
reaches a box wider than a tile along an axis only through a connection along that
axis.

**Membership.** One rule writes it, from the old records, both final cells and
the domain together. A source box of the domain gets an area naming its class; a
run segment of the domain names its class itself, and a run that only named a
source void goes; whatever an old area or run held outside the domain is written
again unchanged, and nothing of an area whose class is replaced. In the domain a run
keeps no name on a level where it names no void (a mask over source air, or a level
with none). Outside it a run is written as stored, cut only at the levels its own
name records name, so source content never adds work there. A void there still held
under a replaced class's name refuses the closure, and such a name goes where it
holds none; a mask run that writes one is also cut where its column's source changes,
and its source is read no further than the next of those levels.
Boxes and run segments that can be one record are.

**The grid.** Terrain can differ only at the lattice cuts, the ends of runs and
the changed cells, and the name of a void only at the ends of areas and the
coordinates a node names, written by a forest record or a run. The work cuts every
axis at each of these, and one level to each side of the first kind, so no level is
ever enumerated. The record
boundaries are looked up as needed: `fetchBound` answers the least of a kind on an
axis at or above a coordinate, or the greatest at or below it.

**Private records.** Everything a preparation needs to continue is in records a
`WorkProvider` serves by key: a record, and the record of the least key above one.
It resumes from the immutable source, the
pinned base and those records. No query, plan, operation or replay of the base
reads them, and the header's bytes leave them out; dropping them discards the
preparation and leaves the base, its revisions and obligations as they were. A
step is a sequence of units, each atomic: one record, one changed cell, one face
of one box, one box of an area, one stretch of a run, one box of a source component
a replaced class names, one obligation or one link.
An allowance bounds a step's reads, writes of private records, written bytes and
scratch; nothing is read or written that was not charged first, and a step's trace
holds every terrain lookup, those of a unit that did not fit included. A private
read is charged one record, and the control record's its own bound
(`controlRecordBytes`, 480). The private records and the candidate are not
bounded by one allowance; beside the base they are bounded by the retained limit.

**Cost.** For `S` records and lattice boxes and `B` grid boxes of the domain, the
units and private records are `O(S + B)`, each found by ordered lookups. `B` is a
worst case that can span the arena: one block placed in the space open to the sky
rebuilds all of it. The levels and cells a box spans never enter the cost.

**Ordinary operations after a closure.** Removal, narrowing, certified
replacement and discovery resolve a void no run covers through one point lookup
(`fetchArea`, one read) before its component, and its chains have at most 62 links
(see [records](#records-the-forest-and-runs)), so in every accepted history that
holds a closure removal and narrowing read at most 192 records
(`worstNarrowReads` 198), a certified replacement at most 182
(`worstPlaceReads` 196) and one inspection at most 130, 131 with its obligation
record (`worstEdgeReads` 132). Their writes are unchanged: no ordinary operation
writes an area. A history with no closure is never asked for one.

The store keeps a closure's records and [prepares one](../terrain-runtime/README.md#preparing-a-closure) across transactions.

### The read set of an operation

`stageRemovalTraced` and `stepDiscoveryTraced` are `stageRemoval` and `stepDiscovery` that also return a `ReadSet`: the
records and the floor-run answers the provider gave the operation, in key order, exactly as the provider gave them, with the
point, ordered and boundary lookups a history with a closure makes (`readAreas`, `readNexts`, `readBounds`), and the
supplied chunks of a function source it read (`readChunks`). They
are **additive**: the two original functions are `fst` of them and their results are unchanged (checked on every state
of a drain and on removals). A read set holds only #661's own logical types and never a value the operation staged (a
staged write lives in the overlay, which the set does not read). For a suspended operation it holds the records
resolved before the one it waits for; for a `Progress` step, those of the inspections the batch completed; for a
`Stalled` step, those its first inspection resolved (over a function source, a step stalled on a chunk holds those of
every inspection before it). It exists for a host that must drop the records it fetched between
two runs of the same operation (the page-resident store keeps them as facts when it drops pages, and answers the replay
from them): the replay reads the same records in the same order and gets the same values.

### Discovery batches

`stepDiscovery` inspects the connections of the oldest unfinished obligation, one
**structural update** per connection: one neighbour found by exact geometry, at
most one pair of classes joined and the obligation's progress. A batch performs at
most the validated `limitBatchUpdates` (1 to 64) updates. Each connection is
inspected exactly once and against the state at inspection time, so a connection
beside an already known or expanded region is joined, a class reached by two
fronts is joined once, and reaching sky ends only the outward branch. An
obligation is **unseen** before its first face, **pending** while partly inspected
and **expanded** (its record deleted) when finished (`queryObligation`); none is
the same fact as the knowledge of the class it touches, and an unfinished
obligation inside a known class is still inspected. Completion means no unfinished
obligation: the connected space and its exposed boundary are then known by
identity with no cell, boundary tile or resident detail enumerated or required.

A batch stops with a `Halt`: the batch limit, a drained queue, a record the provider
has not supplied, or a resource the allowance cannot fund. A first update that
cannot fit is refused with the resource and the work stays queued; pending capacity
never reads as completion.

### Exposed boundary and presentation

Exposed boundary knowledge is derived, not copied per chunk. `queryCell` resolves a
solid from exact contact geometry: a known void whose portal lies over the cell's
solid face section by positive area, the cell's own known void, or the sky above the
top level. `queryKnownBoundary` returns the compressed
boundary faces of a known source component one bounded **page** at a time (at most six per box of its class, never an
enumeration of tiles): a page scans at most `limitBoundaryFaces` boxes of the class and returns
at most as many faces, possibly none when the boxes it scans lie inside the class, with the
`BoundaryCursor` where the next page resumes (`boundaryStart` is the first): the box identity, resumed by a seek in an ordered
member index built once with the environment (charged once, 32 bytes a node, in `envSharedBytes`), so
a late page never walks the boxes before it and `pageVisited` stays within the limit on every page.
The page's bytes are charged before it is built, validation requires the scratch to cover the class
lookup as well as the page (no accepted configuration refuses every query), and the pages together are
the whole description (in box-identity order). The effect of an edit on a boundary is read cell by cell. A chunk reloaded later resolves
the same answers from the retained records alone.

After any replacement, certified or not, the three whole-component readers answer
from the current terrain, since a source component can then be consumed, several
classes or none. `queryComponentParts` gives the classes of the cells of the
component whose void still shares volume with the source's, every level of a run
that names nothing included, and `queryComponentKnown` holds when there is at least
one and all are known. `queryKnownBoundary` lists each face of a known one across
which its void does not continue into its own class, each as wide as one grid box,
with the layer of tiles that touches it, so what lies across is the same over all of
it. A page resumes at one face of a grid box of one box of the compiled component,
sought in the member index, charges each face as it makes it and ends before a face
that would overflow a resource. A cursor is opaque, and one that is no position of
the component asked about is refused (`BadCursor`); a key that names no component
is `UnknownComponent`. The other two walk every grid box of the component, so the
read limit bounds them. These walks need a provider that answers `fetchBound`. In a
history with no replacement they answer from the compiled source as above, and the
component has one class, which `queryComponentParts` finds by one root lookup.
`queryCellClass` gives the class of the void one tile holds.

### Regions

What `queryCell` answers for every cell of one 16 × 16 × 32 region, compressed, for a consumer that
copies a region's knowledge (the terrain service's regional snapshot). It is a pure, read-only
addition: no semantics, record, codec or obligation changes.

* `planRegionKnowledge env region runs` takes the runs, air or mask, of the region's 256 columns and the 64
  columns beside it (`regionColumns`, `regionHaloColumns`) over its levels and one beyond each end
  (`regionReadLevels`), read by the caller from one committed version. It reads no record. `planRegionKnowledgeOf env region runs`
  takes runs of any kind, exact and origin-only ones included (each level of a run but air has a void of its own, as in a mask run).
* The plan partitions the columns into **classes** whose inputs are identical (the same lattice
  intervals for the column and its four side neighbours, no run in any of the five, and the
  column's coordinate wherever a box there keeps it as a component parameter; a column with an edit
  in or beside it is a class of its own), and each class's levels into **pieces** bounded by the
  lattice's Z cuts and the ends of those runs. In a piece every cell but the first and last has the same
  inputs, its up and down neighbours included, so a piece is evaluated at its first, one interior and
  its last cell. A box whose components keep the level as a parameter (stacked non-flat cells, a
  component per level), and a piece inside a mask or exact run in the column or beside it (equal masks
  of adjacent levels share a run and keep separate voids), is evaluated at every level of the piece,
  counted apart (`planPerLevelTiles`). The assembled answer equals `queryCell` at every cell.
* A history that holds a closure is planned by `planRegionKnowledgeCells region`, which evaluates
  every level of every column: the lattice no longer says where two cells' answers agree. A region
  outside the supported coordinates has no plan (`Nothing`).
* The caller evaluates `queryCell` at `planTiles`, in order, against the same committed version;
  `assembleRegionKnowledge` coalesces each class's runs and keeps one copy of each distinct column
  (`RegionKnowledge`: its classes, each a run list covering the region's 32 levels, and the class of
  each column, empty when there is one class). A region whose answer is uniform is one class of one
  run. `mkRegionKnowledge` rebuilds a value from those parts and refuses parts that do not cover the
  region.

The plan's size grows with the lattice cuts, the removals and the parameterised boxes inside the
region, never with its 8,192 cells otherwise. State, ownership and lifetime: none.

### Missing data and replay

An operation reads through a `Provider`, a bounded window, never the whole history:
an exact record lookup, a floor lookup of the run, with its payload, at or below a level, the
area that holds a tile (`fetchArea`), the record of the least key above one (`fetchNext`) and
a boundary lookup (`fetchBound`). `providerRebuilt` tells a query whether the history holds a
closure and `providerReplaced` whether it holds a replacement; an operation takes the first
from its header, and `recordProvider` is given the header. A
lookup the provider answers `Unavailable` suspends the operation, which names it (`Lookup`), with its obligation
intact (`EditSuspended`, `Stalled`, `HaltSuspended`, `MissingRecord`). It is never
read as absent, as air, as newly forgotten fog or as proof that no connection exists,
and pristine source state is never regenerated in place of a record the model was not
given. `retainedFromRecords` rebuilds a `Retained` value from a header and its records
after checking that they are a legitimate state (kinds match their keys, a run lies
inside the supported range `[-2^62, 2^62]`, a mask is nonzero, an exact run holds a solid, with exact corner contents only in a history a function source can have, a name
is one the header's history can have made, after the first content revision and no later than
the header's, a closure's name held by a run or an area has its record, a chain ends
at a stored root within the history's bound (and in a history with a closure no root counts more members than its class has records), a class a closure made known ends at a known one, areas lie inside the supported range and never overlap, the finished
obligations are those the header counts, a chunk record names a supported region, no chunk is both wanted and processed, a chunk obligation's chunk is processed and opens on the faces it names, each face it compares is shared with a processed chunk that opens on it, its faces left follow the comparison order, it does not both compare and settle one face, its position lies within what its list can hold, it has work left, and runs of a column are disjoint and no two that
touch could be one, so discovery and the existing `Changes` consumers cannot disagree about a
restored run); resuming from those records alone gives the same knowledge and the same
remaining work.

A `Provider` and a `WorkProvider` are trusted to serve the records the engine wrote. The
engine refuses a record it can show is not a legitimate value: the checks above, each stored
field against its own range, and a store's checksum chain. A record forged so that its fields
agree with each other but not with the work done, including one built through
`Hetoimasia.Terrain.Discovery.Stored`, is outside the contract, and the engine gives no
guarantee for what follows from it.

### Authority and candidates

**The revision rule**, stated once (`nextAuthority`; every candidate takes its next
authority from it): *content* advances exactly when a candidate changes terrain (an
applied removal, narrowing or replacement that changes a cell, once for the whole replacement); *knowledge* advances
exactly when a candidate makes known space that was not known (a class becomes known, or a cell joins a known
class: an extended or bridged run, a known old void) and the revision never goes backwards, though what is known
of a cell can end (filled volume has no void, and a solid that loses its exposing void is no longer exposed). A replacement
that only fills known space advances content and not knowledge, and a change of material alone advances content
and nothing else; *store* advances on every candidate
(obligation progress and unions that change no knowledge). A reader that keyed a derived
result (a fog plan, a picked cell) by the knowledge revision it read is stale as soon as the
retained revision differs, and one keyed by content when terrain changed; a stale reader
keeps the old immutable value, correct for the authority it names, and never sees a
candidate that is not applied. A stale holder of a candidate is refused. A `Candidate` names the `Authority` it read: the arena incarnation (an
`ArenaId`) and the content, knowledge and store `Revision`s. `applyCandidate`
accepts it only against exactly that authority, so a candidate from a closed
incarnation, or one made stale by an applied candidate (a frontier-only one included),
is refused and applied nowhere, and a rejected or discarded candidate leaks neither
terrain nor knowledge. A candidate says whether it changes terrain (content revision),
knowledge (knowledge revision) or neither (frontier or union maintenance, store
revision only). Revision and sequence arithmetic is checked and refuses on overflow.
Staging is not publication: the atomic write, cancellation and settlement protocol
belong to TRA-20 to TRA-22. Retention is session semantics, not a save or crash
recovery.

### Limits and accounting

`DiscoveryLimits` are validated by `mkDiscoveryLimits`: a figure outside its range, or
too small for one minimal progress step (one edit with its continuation, or one
structural update with its worst-case inspected input), is refused by field and never
clamped, so a limit that can never fit gives a typed refusal and not an indefinite
pending state. An `Allowance` can only tighten them per call.

| Field | Range | Default |
| --- | --- | --- |
| batch updates | 1 to 64 | 64 |
| inspected records | `worstNarrowReads` (198) to 2^24 | 64 × `worstEdgeReads` |
| delta records | `worstNarrowWrites` (8) to 2^24 | 64 × `worstEdgeWrites` |
| delta bytes | `minimumDeltaBytes` to 2^40 | 1 MiB |
| scratch bytes | `minimumScratchBytes` to 2^40 | 4 MiB |
| unfinished obligations | 1 to 2^32 | 65,536 |
| retained bytes | `minimumRetainedBytes` to 2^40 | 48 MiB |
| boundary page | 6 to 2^16 boxes and faces (the scratch must cover the lookup of the class, `findReadsBound` records, and a page: `boundaryQueryScratch`) | 1,024 |

`worstEditReads` (197) and `worstEditWrites` (7) stay the true bounds of a removal in a history
of removals alone, with `worstEdgeReads` (132) and `worstEdgeWrites` (3) for one inspection. An
edit in a history that holds narrowed cells reads one more floor lookup, the run below a cell
that starts its run, and writes one more run record, so its bounds are the two figures
above and the minimums of the byte fields follow them. These figures do not change when no replacement has been made, and a history
that holds none reads exactly the records it always read. A replacement of two
cells stays within them: `worstPlaceReads` (196) and `worstPlaceWrites` (8), and
the scratch it holds (`worstPlaceScratch`) is within `minimumScratchBytes`.

Bytes and counts are conservative accounted figures (keys, aliases, obligations,
container overhead and scratch; a deletion is charged as the largest record of its
kind), not heap or process RSS, and not final encoded pages. Every bound is checked
**before** the work it pays for, through **one function** (`charge`): a provider read is
charged one read and the largest record (`maxRecordBytes`) of scratch before the provider is
asked, a staged write is charged its entry before it is staged, and the output and
traversal state of a boundary page is charged before the page is built, so a request that
would overflow the read count, the scratch, the candidate records or bytes, or the retained
bytes never reaches the provider, the overlay or the page. The peak scratch a report shows is
read from the same state the charges update, so a rejected or suspended attempt reports what
it had been charged. An inspection rejected part way is discarded whole, and the
reads it had already made are reported as `reportAttemptedReads` (never above the read
limit), so the report cannot understate the provider's work. The shared compiled
source is charged once to the arena (`envSharedBytes`), never to a candidate. The
integration envelope is P-15's 64 MiB edit bank (48 MiB record caches, 8 MiB staging,
8 MiB control), at most 4 MiB of RAM and 1 MiB of encoded pages per later store
transaction and at most 64 structural updates per batch; the model can stop below 64
when its allowance is tighter. The exact page charges are TRA-20's
(`hetoimasia-terrain-runtime`: a plan writes at most 256 pages and reserves at most
4 MiB, and stops a batch earlier when that is tighter than 64 updates) and the bank
enforcement is TRA-22's; a structural update stays this model's unit (one connection
inspected), never a page or an index copy.

### State, owner and lifetime

None. Every value is immutable and every function pure. The later owner holds the
`Retained` value (or the store that replaces it), supplies the arena and revision
authority, applies candidates on its single owner thread and decides when to schedule
a batch. This module starts no thread, allocates no identity and owns no resource.

## Packed storage

### Cell value and palette

A packed cell is 17 bits. Bit 16 is the corner tag, set for every solid; bits 4
to 15 are a 12-bit palette index and bits 0 to 3 the corner mask `1..15`. Index 0
is air, canonically the all-zero value; indices `1..4095` map to stable authored
identifiers. A word of the retired side family, a clear tag over a nonzero index
(every word from `0x0010` up), is refused (`LegacySideWord`) and never mapped to
a corner; the same low bits with the tag set are the corner values they always
were. Packing refuses rather than truncates: a full palette (`PaletteFull`), a
material not in the palette, an unassigned index, an air index carrying any other
bit (`NonCanonicalAir`), a bit above the tag (`UnknownTagBits`) and a corner value
of zero (`PackedCornerZero`). `mkPackedCell` checks a 16-bit word and
`mkPackedBits` a 17-bit value; `packKey`, `internKey`, `packCorner`,
`internCorner` and `packIndexed` build a solid cell, and `unpackKey` decodes one
to its material and `ShapeKey`. `unpackCell` decodes a value
to `CornerSolid`, and `packCell` refuses a `CornerSolid` of mask zero, which is
air, with `PackedCornerZero`. A value holds one material, so `packCell` and
`internCell` refuse `CornerExact` contents with `ExactCornersNotPacked` and leave
the palette unchanged. `packedBits` is the whole 17-bit value. Assigned
indices are never reassigned. This packing is internal: it is not a Lua numeric
identifier or a save-format promise, and the v1 page store never serializes a
packed word.

### Segments and encodings

A `Segment` covers `[start, start + length)` with `1 <= length <= 32`, entirely
inside one 32-aligned vertical region. For `N` cells and `R` runs of equal
adjacent values the encoding is chosen once, by:

| Condition | Encoding | Payload bytes |
| --- | --- | --- |
| `R = 1` | Uniform: one value | 2 for air, 3 for a solid |
| otherwise `4R < D` | Runs: one 32-bit word per run, the exclusive end offset from bit 17 up and the 17-bit value, tag included, below it, ascending and coalesced | `4R` |
| otherwise | Dense: the `N` 16-bit words and one tag bit per cell (a tie goes to direct indexing) | `D = 2N + ceil(N / 8)` |

The tag is part of the value. A segment stores exactly the bytes it charges: a uniform value or a dense payload is a byte array of that length (16-bit words little-endian, then the tag bits), not a wider field. The most an ordinary segment holds is `maxSegmentPayloadBytes`, 68: a dense
32-cell segment. Uniform and dense lookups index directly; runs use
binary search, with at most 16 runs in a nonuniform 32-cell segment. The suite pins
a uniform air segment at 2 bytes and a uniform solid one at 3, two runs at 8, three
runs at 12, 15 runs at 60, 16 runs at 64, and 17 or 32 alternating cells at 68. `segmentRunWords` exposes the run layout above. Payload bytes count the values
only: the segment's start, length and tag are metadata (`segmentMetadataBytes`,
32 accounted bytes), and the Haskell heap costs are neither, so they are
measured, not read from these figures. `updateSegment` decodes at most 32 values
into scratch, applies the changes and builds a fresh segment, choosing the new
encoding once; it never expands unknown depth, and the previous segment is
unchanged.

### Exact contents in a segment

A level that holds `CornerExact` contents has no packed value. A segment with
`k >= 1` such levels stores one of the encodings above, a 32-bit map of those
levels, and eight bytes for each: four 16-bit lanes in mask-bit order, zero for an
unraised corner and otherwise the material's palette index, `1..4095`, under its
fill (0 full, `1..15` partial). Every raised corner's material is interned and
checked, and new assignments are returned with the resident detail.

| | Ordinary segment | With `k` exact levels |
| --- | --- | --- |
| Payload (`segmentPayloadBytes`) | 2, 3, `4R` or `D`; at most 68 | that of its ordinary encoding and `4 + 8k` (`exactDetailBytes`); at most 328 (`maxExactSegmentPayloadBytes`) |
| Metadata (`segmentMetadataBytes`) | 32 | 48 |
| Retained heap of a dense 32-level segment, headers included | 208 | 304 for one level, 568 for 32 |

An ordinary segment has no field, byte or lookup for any of this.

**Reads.** The encoding beside the detail holds only an exact level's shape, under
one of its materials, and no read answers with it.

| Read | Ordinary level | Exact level | Not known here |
| --- | --- | --- | --- |
| `residentPacked`, `segmentLookup` | `PackedValue`, air included, whatever is beside it | `PackedNeedsDetail` | `PackedAbsent` |
| `segmentCells`, `segmentRunWords` | `Right` | `Left DetailNeeded` for the whole segment | |
| `segmentSlice` | `Right (Just ..)` | `Left DetailNeeded` if one is in the interval | `Right Nothing` |
| `residentCell`, `segmentCell` | the whole cell | the whole cell | `Right Nothing` |
| `segmentWholeCells`, `segmentWholeSlice` | whole cells | whole cells | `Right Nothing` (slice) |

The whole reads take the palette the detail was built with, or a later one grown
from it, and refuse an index it has not assigned at any corner (`UnassignedIndex`).
`segmentEncoding` and `segmentRunCount` describe the ordinary encoding, and
`segmentExactLevels` counts the exact levels.

**Ownership.** The detail belongs to its segment and goes with it: there is no
shared table, reserved index or lifetime of its own. A rebuild makes new arrays and
keeps nothing of the lists, chunks or segments it read, and a held old version still
answers with its palette. A segment whose last exact level is replaced or discarded
is the ordinary segment, in form, bytes and retained heap.

**Rebuilding.** `patchResidentCell` sets one known level to a whole cell, rebuilding
its segment alone; `replaceResidentCell` and `updateSegment` set packed values. Each
keeps every other level, as reuse, joining and trimming do. A patch at a level no
segment holds changes neither the detail nor the palette. A palette that fills at a
later corner, like every other refusal, returns nothing.

**Scratch.** A rebuild decodes at most 32 levels: 4 bytes each, and for an exact one
its level and lanes, 16 more, 640 bytes in all. Old and new storage are held together
meanwhile. Patching a full exceptional segment holds 376 (328 and 48) twice, so 1,392
accounted bytes with the scratch. A piece that joins a region's segments holds more: at
most 16 separated segments of 17 levels, 1,018 bytes, so 2,034 with the new segment and
the scratch. The runs read for a gap are the source read's own. These are accounted
values; as lists the scratch takes 40 bytes a level and 80 more an exact one, 3,840 in
all.

**Live charges.** The ordinary reservations of [the residency model](#residency-and-admission)
(68 payload bytes and 32 metadata a segment, `decodedCellBytes`, 4, a decoded cell)
cover ordinary cells only. An arena opened with `OpenExactArena` is reserved for exact
contents instead: an interval that adds `n` cells 100 + 16 of metadata, 4 of map and
8`n` (`exactReserveCost`), a column never more than it can hold in all
(`exactColumnStoredBytes`, 1,024 over 32 levels, within the ordinary 1,120), and a load
4 bytes more for each decoded cell and 80 for each of the 32 levels being rebuilt
(`exactScratchBytes`), and an edit 3,412 of staging a cell where an ordinary one reserves
576 (`exactRemovalStagingBytes`): the segment it rebuilds may hold them whatever it writes.
Its resident growth is 94 a cell where an ordinary one reserves 66 (`exactEditResidentGrowthBytes`): 8 of
lanes, and the 4 of map and 16 of metadata its segment may not have had, which the cells of one segment add once.
How many cells an edit may write is reckoned for each kind of arena apart
(`limitEditCells`, `limitExactEditCells`). The model opens one only under limits that `fundExactCorners` made:
the same limits, what they set aside worked out again from the larger of the ordinary and
the exact region, job and scratch, or refused by the bank that cannot hold it. An ordinary
arena is reserved the same under either.

### Sparse resident detail

`Resident` maps a column to its known segments. Coverage is explicit: a level
inside a segment is known (and may be air), a level in no segment is
**unmaterialized, not air**, and a segment never crosses a region boundary. Two
segments of one region are separate unless they are adjacent. `materialize`
makes exactly the requested levels known: a top-only request creates one
one-cell segment, widely separated requests leave their gap unmaterialized, and
nothing fills buried source cells. Values come from the same immutable source
plus all retained removals, so a cell removed while it was not resident is
absent when materialized later (over a function source an exact run gives its cell,
in the source's air too), and `discardRange`, `discardRegion` and
`discardColumn` drop resident detail only and never touch changes.
Re-materializing over known levels recomputes the merged interval (at most 32
values) from the authority, so a stale value cannot survive. A request is
bounded by the caller's level limit. `materializeColumns` is `materialize` of
each column's range in turn. `residentStats` reports segments, known
cells, payload bytes and metadata bytes separately.

A region key is an index key, never an allocated 16 × 16 × 32 array. Residency
admission, eviction eligibility and retained-edit reservations are decided by
[the residency model](#residency-and-admission); the single writer, revisions
and the live offload protocol (TRA-4) are not here.

### Growth

The routine suite counts the known segments and cells of four demands as far
as 2^60 levels apart: each makes its own segment, and no cell between them is
materialized.

### Measurement

`terrain-measure` is a benchmark component, outside every required group:

```sh
cabal bench --project-file cabal.project.cpu hetoimasia-terrain:terrain-measure
```

For flat, layered, hollow and fragmented fixtures over a 16 × 16 block of columns,
with a top-only and a 128-level demand, it prints segments, known cells, the
encoding mix, payload bytes, accounted metadata, accounted source bytes, the
heap the detail actually retains (the change in live bytes across major
collections) and the bytes allocated building it, then lookup (coherent and
scattered), bulk-scan, edit and encoding-transition costs in nanoseconds per
operation. These are one run on one machine; they make no speedup, universal
ratio or threshold claim, and the retained-heap figure is larger than the payload
because it includes object headers and the indexing maps.

## Residency and admission

`Hetoimasia.Terrain.Residency` (TRA-3) decides which regions may be admitted, shared,
evicted and protected under bounded horizontal and vertical residency. It
performs nothing: `step :: Model -> Event -> (Model, Either Refusal Report)` takes an
immutable `Model` and one `Event` and returns the next model with either a typed
refusal or a report. A refusal returns the model it was given, byte for byte. There
is no worker, mutable registry, STM or IO, and no Lua or graphics dependency. The
model is not a second authority for terrain contents: it tracks which cells of
which region are known, what they cost and who needs them, while the values live in
`Resident`, `Changes` and `Source`.

### State, owner and lifetime

| Item | Owner | Readers and writers | Thread | Lifetime | Reset or disposal |
| --- | --- | --- | --- | --- | --- |
| `Model` | The later terrain service (TRA-4) | Its single owner thread feeds events and reads decisions | That owner thread | The service's | A fresh `newModel`; `RetireArena` releases an incarnation |
| Identities (arena incarnation, content revision, request, view, hold) | The service | Supplied with events, never reused | Owner | Never wrap | Not allocated here |
| Job numbers | The model | Allocated by admission, checked | Owner | Until the job completes or is dropped | A refusal when exhausted |

The owner carries out every decision and reports the corresponding event: it
discards the detail of each victim a decision names and then sends
`VictimReleased`, runs the job a `Dispatched` decision names and sends
`JobCompleted` with the cost it actually stored, and so on. The ledgers are derived
from the model's records, so a credit cannot be freed twice or underflow. Time is
logical: an event counter orders least-recently-used choices and aging, and no
deadline or clock is read.

### Validated limits

`LimitsSpec` is plain data; `mkLimits` is the only way to a `Limits`, whose
constructor and fields are private, so a validated figure cannot be rewritten by
record update. A limit that is zero or negative (`LimitNotPositive`) or above its
ceiling, 2^40 (or the region's 16, 16 and 32 for the extent), is refused by field
and never clamped. The one figure that may be zero is the chunk figure
(`specChunkBytes`, read back with `limitChunkBytes`): the most a region's generated chunk
occupies packed, which every reserve below charges; zero means there are no chunks, and a
demand that asks for one is then `Invalid (ChunksDisabled ...)`.

**Capacity is guaranteed by configuration, not decided per request, for explicit
requests.** The limits carry the explicit request caps, and `mkLimits` refuses a
configuration whose banks cannot hold the worst-case footprint of the largest
admissible explicit request of every kind (`BankBelowMinimum`, naming the bank, the
bytes needed and the bytes configured). An explicit request (a query or a removal)
within its caps is therefore never refused as invalid for lack of capacity, in any
state; a shortage is only ever busy, and ends when the holders the progress
assumptions name release. A query is capped at 257 regions, which admits the approved
8,192-level column at any alignment; the cap does not depend on the number of
load-job slots, because a slot is taken when a job is dispatched, not when it is
admitted (an admitted job waits queued holding only its reservation). A surface
(highest-occupied or next-solid) query needs no resident detail beyond the same
8,192-level range, so the same cap bounds it.

**Camera demand is best effort.** It has no region cap, so the approved zoom range
and depth band (about 11,200 regions at zoom 0.125 on a 3840 x 2160 display with the
250-level band) are not limited by the model, and it is never refused for its size.
The model admits as much of it as the banks allow, strictly in the order the
producer lists it (nearest and visible first), and leaves the rest pending; unloaded
terrain stays absent until it fits. A description is normalized, never rejected: an
empty one withdraws the view's demand, repeated keys coalesce into the first
occurrence (keeping its priority, and asking for the region's chunk when any of them
does), keys outside the supported coordinate range and cells outside the configured
extent are excluded and reported (`cameraExcluded`; an entry left with no cell is
excluded whatever it asks, so a view cannot ask for a chunk alone),
and a description longer than its structural maximum (`specCameraRegions`, 16,384:
more than the approved envelope needs) or than the staging the camera may use is cut
at the end, lowest priority first, and the remainder reported (`cameraTruncated`). The
staging the camera may use must hold the description, and nothing else decides how much of
it is stored: a description is cut only by its own bytes (the ledger's `descriptionBytes`)
against the camera share, net of the one camera region's interest and scratch the share must
always keep for the first region to start (`limitCameraRegionStagingBytes`, the same figure
the staging minimum keeps), and against the room the bank has now beside the headroom for
explicit requests (`cameraStagingRoom`). Nothing predicts what will or will not load, and a
stored demand is dropped only by withdrawal or replacement. Setting a demand is withdrawing
the old one (the existing withdrawal), storing the new description and admitting its
regions in priority order through the ordinary `planAdmission` while they fit now; the rest
stay pending, and every `Service` admits the next pending regions in the same order
whenever they fit (nothing is protected from eviction but the regions an admission names).
Cancelled work keeps its slot, its scratch and the rest of its resident reservation until
its owner reports its completion or acknowledgement; the region's record and the chunk
figure, each if it holds it, can return earlier, when the region gets its first detail and
when the chunk is held. Properties check that the
kept prefix is what the ordinary path leaves (right after the set `Service` has nothing
more for the view; the kept prefix is stable; growing the description one region at a time
keeps `min i k`), that replacing is the same as withdrawing and setting, and that a stored
demand that fits an empty camera share is eventually admitted whole by `Service` and
acknowledgements alone.

What camera work can occupy, and why it cannot starve explicit work. The mechanism is
a reserve of room, not a race: camera admission and hold acquisition are refused
(busy) unless the resident bytes the camera side keeps out of explicit reach stay
within the bank less the explicit resident minimum (`limitExplicitResidentBytes`).
Those bytes are every region that is held or that a camera job is in, once each, at its
stored maximum (such a region can grow and cannot be evicted), plus camera jobs'
reservations less one region record for each region in which one reserves it (the
region's stored maximum already holds the record; finite work, but not reclaimable while
it is queued or running), plus each held chunk a live camera job that asked for it keeps.
The bound holds in every state, not only when camera work is admitted.

| Camera holding | Reclaimable by an explicit request? | Worst case kept out of explicit reach |
| --- | --- | --- |
| Resident detail held only by camera interests | Yes: the view's interest is dropped and its demand is pending again | none |
| A held chunk kept only by a view's interest that asked for it | Yes: it goes with its region or alone, the view's interest is dropped and its demand is pending again, and a job only that interest needed ends (`admissionDropped`, `admissionCancelling`) | none |
| Queued and running camera jobs (reservation, scratch) | They finish under the progress assumptions; foreground jobs are dispatched first and aged ones are not starved | each region a camera job is in at its stored maximum, with the jobs' reservations less the record that maximum holds, within the resident bank less the explicit minimum in every state, so re-admitting camera jobs cannot restore a reservation that blocks explicit work |
| Pins and borrowers over resident regions | No while held | each held region at its stored maximum, within the same bound; the bound is also an invariant of the model |
| Descriptions, interests, hold records, scratch | No while held | draw only on the staging beyond the explicit staging minimum (`limitExplicitStagingBytes`) |
| Load-job slots | Dispatch is foreground first | no reservation needed |

Camera work never takes a region anyone holds an interest in.

A job is camera work from the camera admission that creates or shares it until it ends. A
camera admission shares every live job the view's interest needs: by its cells, and, while
the chunk is not held, every job loading the chunk it asked for, an explicit one included
when that is the only reason. A view's interest needs only camera work: an explicit job that
loads its chunk after the admission is not kept by the view. A view's interest that asks for
a cell or a chunk neither resident or held nor loaded by a live camera job is dropped and its
region pending again, after every step. The resident share counts, in every state
(`modelCameraCount`): each region that is held or that camera work is in, once, at its
stored maximum; camera work's reservations, chunk reservations included, less one region
record for each region in which it reserves one; and the held chunks that live camera-work
asking jobs keep. The staging share counts camera work's scratch with its chunk staging. A
region's record is charged once: when a region gets its first detail, every job there
returns its reservation for the record. Only a camera admission and a hold acquisition raise
the count.

The explicit caps are validated from the request alone, independent of the model's
state:

* a query names at most `specQueryRegions` regions (`DemandTooLarge`); a hold names at
  most `specHoldRegions` (`DemandTooLarge`; zero disables holds);
* every cell of an explicit request lies inside the extent `specExtentX` x
  `specExtentY` x `specExtentZ` of its region, at most the region's 16 x 16 x 32
  (`OutsideExtent`). The extent is the storage format's maximum per-region cost:
  whatever sequence of requests and edits made a region, it occupies at most
  `256 + 48 c + 35 n` bytes, with `c` columns and `n` cells (every cell its own
  segment of 32 bytes of metadata and up to three payload bytes, which removals can make of
  it), and a job over the extent reserves at most `48 c + 100 s` beyond it, `s` being
  its separate intervals. The model charges a region for its own column entries once
  each (the columns its coverage gains, whatever the data layer reports) and refuses
  a completion that would take a region past that maximum (`RegionExceedsMaximum`),
  so a region's accumulated charge never exceeds the bound the check assumed;
* a handoff duplicate is at most one region at its stored maximum
  (`HandoffTooLarge`).

Every bank is partitioned into an explicit reserve (the explicit worst case) and a
camera share (the rest). Camera work and holds draw only on the share and never touch
the reserve; explicit work uses the reserve and whatever of the share is free. The
configuration check requires the reserve to meet the explicit worst case and the share
to hold the largest single camera unit, or the camera could never make progress
(`BankBelowMinimum`; a camera or holds disabled with a zero cap need no unit). The
minimum budgets (`explicitMinimumBytes` for the reserve, `minimumBytes` with the unit,
exact integer arithmetic):

| Bank | Worst-case footprint it must hold |
| --- | --- |
| Resident | the most of: a query's regions, a removal; each region of a query may already hold its stored maximum and then load the largest job beyond it and its chunk at the chunk figure (a removal: the stored maximum, one cell's 148 and its 66 of growth). Camera work and holds leave this much out of their reach. Beside it, the largest camera unit: the largest hold (its regions at the stored maximum) or one region's camera job (the stored maximum, the largest job and the chunk figure), whichever is larger |
| Staging | the most of: a query (command 128 + 32 per region, an interest, the scratch of the whole extent and the chunk figure for each region), a removal (command, its 576 and one cell's scratch) and a handoff duplicate of a region at its stored maximum; this is the headroom camera work and holds leave free. Beside it the larger of the largest hold's records (64 per region) and one camera region (a one-region description, its interest, its scratch and the chunk figure: `limitCameraRegionStagingBytes`) |
| Edit | one cell edit's retained growth, 72 (a split inside a run of another tag is two new runs of 24; the first edit of a column is one run and its 48-byte entry) |
| Load jobs | one: a slot is taken at dispatch |

A chunk figure of zero gives each bank the figures it had before chunks. These minimums are those of one edited cell. An edit may also write two or three cells, in as many regions or fewer (`SubmitReplacement`): each cell
reserves a removal's figures, each region is demanded once for the union of its cells, and several cells are admitted only under limits whose edit bank and explicit reserve, reckoned with a chunk figure of zero, hold that many,
each in a region of its own (`limitEditCells`, 1 to 3), whatever the query cap; other limits answer `Invalid (EditTooLarge ...)` from every state, before anything is demanded or reserved. `defaultLimits` holds three.
The model knows no ground: what serves a recipe, or plans at most a pair, refuses the third cell before it submits. The terrain service's requests hold two.

An edit may ask for its cells' generated chunks, and one that does meets a second ceiling, `limitEditChunkCells`: 0 to 3
cells. It is 0 under a chunk figure of zero. Otherwise it is the most cells, each in a region of its own, whose retained
growth the edit bank holds and whose other charges the explicit reserve, reckoned with the chunk figure, holds with the chunk
figure added once in the resident bank and once in staging for each cell. Either ceiling may be the smaller, and an edit that
asks may write the smaller of the two; an edit that asks for nothing is held to `limitEditCells` alone. No minimum above
counts an asking edit: limits whose reserve does not hold one cell with its chunk are valid and refuse every edit that asks.
`defaultLimits` holds three asking cells, in three regions with the largest chunks.

`defaultLimits` is the approved initial CPU profile, sized for a normal laptop
(hundreds of megabytes), and satisfies them:

| Limit | Initial |
| --- | --- |
| Resident terrain bank | 256 MiB |
| Retained session edit bank | 64 MiB |
| CPU render and staging bank | 128 MiB |
| Internal load jobs (running at once) | 128 |
| Queued (accepted, unsettled) terrain commands | 256 |
| Pinned CPU view revisions per view | 2 |
| Regions in a query | 257 |
| Regions in a hold | 256 |
| Regions in a stored camera description (structural maximum) | 16,384 |
| Region extent (columns, rows, levels) | 16 x 16 x 32 |
| Aging threshold (dispatches an eligible job may be passed over) | 8 |
| Generated chunk figure | 18,008 (`maxPackedChunkBytes`) |

Their worst cases (computed in the tests): a region stores at most 299,264 bytes at
that extent, its largest job reserves 421,888 more and its chunk 18,008, so a 257-region query needs
189,964,120 of the 268,435,456 resident bytes and 66,826,296 of the 134,217,728
staging bytes (command 128 + 32 x 257, an interest each, and 241,920 of scratch and the chunk per
region), which camera work and holds leave free, plus 260,184 for one camera region or
16,384 for the records of the largest hold (256 regions), and 76,611,584 resident bytes
for the held regions at their stored maximum (larger than one region's camera job,
739,160): 266,575,704 of the 268,435,456 in all; a removal needs 72 edit bytes of 67,108,864; a query needs one
load-job slot of 128. These are engineering defaults for the initial profile, not
measured capacity.

The byte banks are service-wide, never multiplied per arena. The 128 MiB GPU
data, the arena, view and lease caps and the source, column and input limits
belong to their owning slices. These budgets are conservative accounting, not a
process-RSS or measured performance guarantee.

### Who is charged for what

Each cost category is assigned to exactly one bank or slot:

| Category | Bank or slot | Charge |
| --- | --- | --- |
| Region metadata, for every resident region however little of it is known | Resident | 256 bytes |
| Sparse column index entries, charged to each region for its own columns | Resident | 48 bytes each |
| Segment metadata | Resident | 32 bytes each |
| Packed detail payload | Resident | the encoded bytes stored; reserved at the payload bound, 68 per interval |
| A removal's rebuilt segment (its payload is between 2 and 68 bytes) | Resident | 66 reserved, 94 in an arena opened with `OpenExactArena`; the growth actually stored is charged at the commit |
| Retained replacements | Edit | 16 per air run, 24 per mask run and 48 per column entry (worst case for one cell edit: 72) |
| Load scratch | Staging | 256 + 4 per decoded 32-bit cell (the whole segment each interval merges into: at most 32 cells per interval and the extent's height in a column; the cells themselves for a whole extent), and the replacement runs of every column it touches over the extent's height h: h runs of 24 (a run for each level: runs of different tags may alternate) and 48 a column (816 a column at 32 levels; 208,896 for a default region) |
| Interest records | Staging | 64 each |
| Hold records (borrowers and publication pins) | Staging | 64 per region held |
| Accepted command records | Staging | 128 + 32 per region |
| The pending latest-value camera description of a view | Staging | 128 + 64 per region named |
| Removal staging (the decoded segment, 128, its rebuilt copy, 68, the overlay at the tagged-run figure, 216, and the settlement, 160) | Staging | 576 |
| Temporary duplicate during a handoff | Staging | supplied by the owner |
| A held generated chunk, beside its region's detail | Resident | the packed bytes its first used completion reported (more than zero, at most the chunk figure) |
| A job that loads a chunk | Resident and staging | the chunk figure in each, beside its cells' figures; a job that loads the chunk and no cell, the chunk figure and 256 + the chunk figure |
| Internal load jobs (taken at dispatch, held until completion or acknowledgement); accepted commands; pins of one view | Slots | one each |

A region count or payload-only estimate is never enough: because region
metadata is charged, vertical regions holding almost no cells still consume the
resident bank, and descending cannot grow residency without bound while the
horizontal column count stays fixed. A one-cell job therefore reserves 256 + 48 +
32 + 68 = 404 resident bytes and, when its cell is air and needs two payload bytes, stores 338.

The reservation bounds the growth whatever else is or becomes known in the region
and in whatever order other work completes or is canceled: merging cells into an
existing segment can raise that segment's payload (a uniform air 31-cell segment is two
bytes, the merged dense segment 68), so a figure proportional to the new cells alone
would not bound it, and a job never depends on another job to fund its column. The
data layer keeps one index entry per column across all vertical regions; the model
charges each region for its own columns and keeps that charge until the region is
released, so it over-charges the shared index and evicting one region never leaves
another under-charged. When a job completes the owner reports what it stored as a
`Cost` whose columns are the region's own columns of the cells it added (not the
shared index's growth) and whose segments and payload are what it stored there; a
larger figure than reserved, or arithmetic that does not fit 64 bits, is a contract
failure, never silent growth or a retroactive busy. A removal's commit reports the
growth of the rebuilt segment the same way (`RemovalCommitted`'s last argument,
at most the 66, or 94, reserved for each cell; `ReplacementCommitted` reports it for each region of its cells); the removal's growth is funded like a job's and the commit
is refused (`EditNotFunded`) while it still waits for a victim's release. A commit never
lowers a region's charge, so the runtime reports only what an edited region occupies
beyond it: what one edit shrinks is room a later one fills.

An edit that asks for its cells' chunks is charged for them as a query is: the job that loads a chunk reserves the chunk
figure in the resident bank and in staging, and a held chunk is charged at its packed bytes. The edit's own reservations are
the same whether it asks or not, and its commit leaves each chunk it asked for held, at the bytes it had.

### Admission

Admission is the only point where work answers busy (a hold or handoff duplicate
admits a small staging record and may answer busy for the same reasons). The atomic
admission unit is one explicit request covering all of its regions, or one region
job of a camera demand. A unit reserves every credit together or none, and is fully
funded at admission from free capacity plus an eviction set chosen and committed in
the same step; it is never refused afterwards. A job funded by committed victims
waits for those victims' `VictimReleased` events, then is queued; a reservation the
model returns to it (its region's record, its chunk figure) comes off the bytes it
awaits first, so it can also be queued, and listed as funded, before a victim reports. A victim
cannot regain an interest or a hold, and a victim's bytes are never promised twice.
Checks run in a fixed order and the first failure is reported:

1. **Invalid** (permanent), from the request alone and so from every state: a
   malformed demand (empty, a query over its region cap, duplicated, a region key that
   names a tile outside the supported coordinate range, `UnsupportedRegion`,
   checked at the lowest and highest cell of the region, or a cell outside the
   configured extent), a duplicate identity, or a handoff duplicate larger than a
   region can be. No bank or slot is ever the reason: the minimum budgets above
   guarantee that an explicit request within its caps fits an otherwise empty model,
   and camera demand is best effort, so every shortfall below is pressure, and the
   model weighs no state to decide permanence.
2. **RetainedEditsExhausted** (edits only): the committed bytes plus this edit exceed
   the bank even with every reservation returned. It names the bank and persists until
   an arena's teardown frees retained bytes; the public Lua mapping stays `busy`
   until then (TRA-5 owns it). Reads, navigation and camera demand continue within
   their own banks. This bound and its persistent refusal are the current, interim
   rule: the design's D-40 (temporary disk backing for retained terrain changes) is
   specified, and its storage-aware admission decisions exist as a pure model in
   [`hetoimasia-terrain-runtime`](../terrain-runtime/README.md#the-temporary-store-tra-20)
   (TRA-20: a 48 MiB cache, 8 MiB staging and 8 MiB control division of this same
   64 MiB edit bank, backed-only eviction and a per-arena disk allowance). The model
   keeps this rule as stated, pinned by `Test.Terrain.StorageCompat`. The terrain
   service uses it with nothing retained: every removal it acknowledges is in the
   arena's store and commits with zero retained bytes, so this refusal does not arise
   there, and disk exhaustion is the `storage_full` pause.
3. **Busy**: the command slot, the staging bank, the edit bank (other
   reservations outstanding) and last the resident bank, whose refusal names the
   shortfall, the bytes of eligible victims and how many regions each condition
   keeps out of eviction.

Work is shared by arena incarnation, content revision and region. A caller whose
cells are already resident or already being loaded only gains an interest; any
cells that are not get a job of exactly those cells. Disjoint demands in one region
are never joined by filling the cells between them, and unloaded detail is never
air. Canceling an interest cancels a job only when no other interest intersects it;
a running job nobody needs is marked cancelling, and its result is dropped. Its slot,
its scratch and the rest of its resident reservation stay charged until its completion
or acknowledgement is reported; two reservations can return earlier, each if the job
holds it: the region's record when the region gets its first detail, and the chunk
figure when the chunk is held.

**Generated chunks.** A demand says whether it asks for its region's chunk, an entry of a
camera description included. Under a chunk figure of zero a description with any entry that
asks, read as submitted before entries are merged or clipped, is `Invalid (ChunksDisabled ...)`
whole: nothing of it is admitted and the view's stored demand is left as it was. The chunk
is one more item beside the cells, with no job of its own: a job created for an asking
demand while the chunk is not held loads it, reserving the chunk figure in the resident
bank (funded like the cells) and in staging, and several may load it at once. A demand
whose cells are all resident or loading and whose chunk is absent, not being released and
loaded by no live job gets a job that loads the chunk and no cell. `Dispatched` says whether
its job loads the chunk. The first used completion makes the chunk held at the bytes it
reports, and every other job's resident chunk reservation returns, from the credits it awaits
first: a job left awaiting nothing is queued and in `reportFunded`, unless the step dropped
it. A job's chunk staging returns only when it ends. A report above the chunk figure, or an
empty one that would make the chunk held, is a contract failure; a discarded result's report
is not read. A job is needed while the chunk is not held, it loads it and an interest asks for
it, and the one rule that drops unneeded jobs runs after every step (`Published` lists those
dropped and those now cancelling). A failure also drops the callers waiting for a chunk that
no live job loads after it, a view's region going into `viewFailed`; a view's interest that
only explicit work still loads the chunk for is dropped and its region pending, not failed; a commit reports the owners left asking for something neither held
nor loaded, chunk included, and leaves a held chunk as it is. A held chunk is kept by an
interest that asked for it (a view's or a reveal chain's against camera work only) and by a live
(waiting, queued or running) asking job, and by nothing else: a region may hold its chunk and no detail, listed by `modelRegions` with an empty
coverage and charged the chunk alone. Holds, handoffs and edits that ask for nothing keep detail, never a chunk.

**An edit's chunks.** An edit says for each of its cells whether it asks for the chunk of the cell's region
(`SubmitRemoval`, `SubmitReplacement`); a region's demand asks when any of its cells does. The edit is admitted for all of its
regions with the chunks it asked for, or for none, each region by the rule a query's asking demand for the same cells has.
Two checks come after the duplicate-request check and before the arena's and the revision's: under a chunk figure of zero an
asking edit is `Invalid (ChunksDisabled ...)`, and one of more cells than `limitEditChunkCells` is
`Invalid (EditTooLarge ...)`. Its interest keeps the chunk, as a query's does, until the edit commits or is withdrawn, or a
failed job drops the interest; the request and its reservations then stay until its owner withdraws it. The commit is accepted
only when every cell the edit names is resident and every chunk it asked for at submission is held, whether or not its
interest is still there; otherwise it is `ContractFailure (EditBeforeResident ...)`. The terrain service's removals and
narrowings over a function arena ask for their cell's chunk when the cell lies between the stated levels, and its replacements for
the chunk of each of their cells that does ([edits of a function arena](../terrain-runtime/README.md#edits-of-a-function-arena)).

**The reveal chain's asks.** An arena incarnation's reveal chain is a third owner of
interests (`OwnerChain`), beside a request and a view: it asks for chunks nobody else asked
for, such as the chunk above or below revealed air. It holds at most one interest in a
region, covering no cell and asking for the region's chunk. `AskChunk arena region` is one
admission unit, decided at once, as a view's demand for that region would be whose cells are
all resident and which asks for the chunk: where that demand would only gain its interest (the
chunk is held, or a live job loads it), the chain gains its interest and no job is created, and
a loader it shares becomes camera work if it was not already, charged to the camera's shares
from then until it ends, as a loader a view's demand shares does; only where the chunk is absent
and no live job loads it does it get a job that loads the chunk and no cell, at that job's
charges (the chunk figure in the resident bank, 256 and the chunk figure in staging). Its interest record is
charged 64 bytes of staging, and a held chunk is charged once at the bytes reported, whoever
asked. In every rule the chain's interest is treated as a view's: it is camera work, held inside
the camera's share of the resident and staging banks, it waits only on camera work, an ask takes
only victims nothing keeps (never a region or a chunk a view or another ask keeps), and it is
dispatched as camera work. Unlike a view it stores no pending demand and no description: an ask
that does not fit now is busy, naming what a camera region's admission would name, and changes
nothing. Asking again while the chain holds the ask is accepted and changes nothing but the event
clock, whatever came to load the chunk since. An ask under a chunk figure of zero is
`Invalid (ChunksDisabled ...)`, one for an unsupported region `Invalid (UnsupportedRegion ...)`,
one for an unknown or retiring arena is stale as a camera demand for it is, and one for a chunk
on its way out is `Busy (RegionEvicting ...)` while its region is released whole and
`Busy (ChunkEvicting ...)` while its chunk alone is. Under every `Limits` in which a one-region
camera description that asks for its chunk is admitted into an otherwise empty model, an ask is
admitted into one: it needs no more of any bank or share.

The chain holds an ask exactly while the region's chunk is held and not being released, or live
camera work loads it. A step that leaves an ask with neither drops it: an explicit admission that
takes the chunk, alone or with its region; a failure of the job that loaded it while the chunk is
still not held, with no live job left loading it (the chain is among the failed owners,
`JobFailedFor`) or only explicit work (it is not); and a commit that supersedes the work it waited
on. A failure while the chunk is already held, or while other camera work still loads it, keeps
the ask. Every step lists the asks it dropped, by arena and region, in `reportChainDropped`;
nothing becomes pending. `ReleaseChunkAsk arena region` drops the ask and reports the jobs that
leaves unneeded, as a withdrawal does, and releasing an ask the chain does not hold changes nothing
but the clock; `RetireArena` withdraws the arena's asks with its other demand. Neither is listed in
`reportChainDropped`. The terrain service's reveal chain sends both: it asks for the chunks a plan names and the wanted chunk it
stages, and releases them when that work ends (see the [terrain-runtime README](../terrain-runtime/README.md#function-arenas)).

### Content revisions

A request names the arena's current revision or is stale. Revisions change only at an
edit's commit: `RemovalCommitted`, which changes exactly one region, or `ReplacementCommitted`, which changes the one to
three regions of its cells together, with one report of resident growth for each. Work for other regions
carries over; queued work for a changed region is dropped, running work is
superseded: it becomes cancelling, so its result is discarded and the owner's
completion or acknowledgement releases its slot, scratch and reservation. The owners
whose demand lost work are reported with the queued jobs that were dropped and the
running jobs now cancelling. Every event that leaves a job without an interest (a withdrawal, a camera
replacement, a failure that drops the interests it served, a commit) reports the
jobs it dropped at once and the running ones awaiting acknowledgement.

### Camera demand

Camera demand is latest-value state per view: best effort and uncapped (its
description is charged to staging, beside the headroom explicit work keeps), replaced
as a whole, never a queue of pan events. Replacing it is exactly withdrawing the view's
current demand (its description and all its interests, through the ordinary withdrawal)
and admitting the new demand as a fresh one; there is no replacement-specific path. Work
only this view needed that is still queued is dropped, and running work is cancelled and
freed (its slot, its scratch and the rest of its resident reservation) only when its owner
reports its completion or acknowledgement, while the region's record and the chunk figure,
each if it holds it, can return earlier, when the region gets its first detail and when the
chunk is held; work another caller needs is untouched, and
the jobs the withdrawal made obsolete are reported (dropped at once if queued, awaiting
their acknowledgement if running). Each region is admitted as its own unit, strictly in
the order of the demand: the first region that cannot be admitted holds back the regions
after it, so a later region never takes room an earlier one needs. The demand's staging
(its description and the interest and scratch of the first region) is drawn from the
staging beyond the headroom kept for explicit work; a description that does not fit is
cut at its lowest-priority end and the remainder reported, so an accepted demand can
always be staged. What is not admitted stays as coalesced pending demand, holds nothing,
and is retried in the same order by the owner's `Service` quantum.

### One charge function

Every bank total is derived from the model's records (`bankLedger`); nothing stores or
adjusts one. The rules a total must obey are defined once, in `chargeCheck`, and every
transition is held to them:

* no bank or slot over its limit;
* no resident region over the most its extent allows (`RegionOverMaximum`);
* what the camera side keeps out of explicit reach within the camera share of the
  resident bank (`CameraResidentOverShare`), in every state: every region that is held
  or that camera work is in, once, at its stored maximum; the reservations of camera
  work less one region record for each region in which it reserves one (the record is
  charged once); and the held chunks its live asking jobs keep;
* what the camera side uses of the staging bank within the camera share
  (`CameraStagingOverShare`): view descriptions, the interests of views and reveal
  chains, hold records and camera work's scratch and chunk staging.

An admission (`planAdmission`) and a hold (`AcquireHold`) are tested against the state
they would produce (`chargeCheck`) and are busy if it would break a rule; an owner's
report (`JobCompleted`, `RemovalCommitted`) is a contract failure if it would
(`guardCharge`), changing nothing; and `step` refuses, as a `ChargeBreached` contract
failure, any transition whose result breaks a rule, so a path that forgot a check cannot
return a bad state. `modelInvariants` is the same function plus the structural checks
(victims, awaiting credits, interests), and the randomized interleaving property checks
it after every step.

### Eviction, holds and handoffs

A hold (a borrower or a publication pin) names at most `specHoldRegions` regions (a
typed refusal beyond that, from any state; the default is 256, so a view pins at most
the regions it is rendering from, and the rest of a large view is unpinned camera
detail, which stays evictable). Its records draw only on the staging the camera may
use, and a held region is charged at its stored maximum against the resident bank
less `limitExplicitResidentBytes`, together with the camera's jobs in flight; a hold
beyond either is busy, so a view that keeps releasing and re-acquiring pins can never
take the room an explicit request needs, and a pinned region that grows cannot either.

A **copied** hold (`Copied`) is a borrow of data copied out of the arena's store (the terrain
service's regional snapshot). It names whole regions of supported tiles, at most `specHoldRegions`,
distinct and at least one (`EmptyDemand`, `DuplicateRegion`, `UnsupportedRegion`, `DemandTooLarge`
otherwise), and charges its hold records on the camera's share of staging like any hold, but it
needs none of its regions resident, never protects resident detail from eviction, never touches
recency and is not charged at the stored maximum. The model checks no extent for it: the terrain
service refuses a regional snapshot under an extent smaller than a region. Like any hold it keeps its
arena retiring until it is released.

A resident region may be chosen as a victim only when it has no interest, no hold
(borrower or publication pin; a copied hold protects nothing), no job, no unsettled changes and no handoff in
flight, and its arena is live. The one exception is for explicit requests: a region
only camera views or reveal chains have an interest in may be taken (the interest is
dropped, a view's demand for it is pending again and a chain's ask is reported dropped),
because camera work is best effort. A whole
victim gives up its detail and its chunk together. A chunk nothing keeps is a candidate to go
alone wherever its region is not taken whole: a region an admission names, a region whose
detail is kept, a region with a chunk and no detail. Candidates, whole and alone, are taken in
one least-recently-used order of the logical clock (a chunk is used when it is made held and
whenever its region is), ties by arena and region, judged with the admission's own interests in place;
`admissionVictims` names whole victims and `admissionChunkVictims` the chunks that go alone.
While a chunk's release is pending a demand that asks for it is `Busy (ChunkEvicting ...)`,
its detail stays in use, the region is no candidate and its arena's retirement waits for the
release. Retained edits are never evicted. After
a removal commits, its region stays protected (dirty) until a handoff transfers its
changes: the transfer reserves its duplicate in staging, a confirmed transfer needs
no new edit allocation because the retained bytes were funded at the removal, and a
failed transfer keeps the changes, the protection and the retained bytes and is not
retried by the model. A handoff records the region's change generation, so confirming
an older handoff never clears a removal committed after it began: the region stays
changed and protected until a handoff that covers the newer change is confirmed.

### Scheduling

`Dispatch` chooses one queued job: foreground work (any explicit interest) and any
job already passed over for the aging threshold first, then the job whose callers
arrived or were served longest ago (callers take turns, however many regions each
asked for), then the lowest job number. Progress assumptions: required victims are
released, required holds are released, and dispatched finite work reports completion.
Superseded camera work need not finish solely for an obsolete view. A late failure
or completion of work a commit superseded is dropped and never touches current
demand.

### Arena retirement

`RetireArena` takes an incarnation the owner supplies. It withdraws that
incarnation's requests, interests, camera demand and its reveal chain's asks; its resident (held chunks included), staging and
retained-edit charges become releasable only after its in-flight jobs, borrowers,
pins and handoffs acknowledge, and after the owner has reported the release of every
region of it that was committed as another admission's victim (that credit funds the
other admission only at the release), in the same step as the last acknowledgement. Later
results for the incarnation are stale. The owner still performs the real close.

### What later owners must supply

TRA-4 supplies identities, sequencing, the real cells of each job, the measured cost
of each completed job, the real edit and its commit revision, and the discard of each
victim. The terrain service charges edits through the store's storage-aware decisions
(every edit has a backing copy before it is acknowledged). TRA-5 maps refusals to the Lua `busy`. Native memory, GPU ownership and
retirement, and every GPU limit belong to their render and graphics slices.

Retained trace evidence (separate resident, edit and staging ledgers around
reservation, cancellation, completion and handoff, vertical turnover, a failed
handoff, aging, and the negative controls) is in
[the TRA-3 evidence](../../docs/removed_records.md).

## Reference mapping

The reference is Synarchy at `3777d437ea00e1302bf55162ad5693fee4879187`. It
fixes some details of this contract and leaves others open; the library selects
the open ones. The design records Synarchy's face map as reference artwork
machinery, not a selected geometry specification for Hetoimasia (the terrain
arena design, lines 146-148 at `cef6921d`, listed in
[removed records](../../docs/removed_records.md)). Nothing
in the library or the suite reads a Synarchy checkout, a PNG or any other asset;
the reference's relevant arithmetic is restated in the fixtures with provenance.

**What the reference fixes**

- *The corner bit semantics.* The reference's slope bits are the four neighbor
  sides (`src/World/Slope/Compute.hs:116-119`, `:135-143`); this package's corner
  masks are its own four-bit family, north-west 1, north-east 2, south-east 4,
  south-west 8.
- *The view mapping.* `Textures.hs:27-37` (`viewSlopeId`) rotates the four bits
  by `0`, `1`, `2`, `3` places for the South, West, North and East facings, which
  is the table above.

The reference's sixteen slope identities, its face maps and its treatment of a raw
slope 15 are evidence of what its sprites do. They are not a shape definition of
this package, which has the 15 corner shapes only.

### The retained reference defect

The reference's own masks are not consistent with any one solid under a quarter
turn, and that is why its masks are evidence and not the shape definition. With the
reference's full-block projection `u = 48 + 48 (x - y)`, `v = 16 + 24 (x + y) - 16 z`,
the E mask's texel `(48, 2)` is opaque `(0, 255, 0, 255)`. The cell points that
project anywhere into that texel's whole area satisfy `0 <= x + y <= 1/8`,
`0 <= x - y <= 1/48` and `13/16 <= z <= 1`. Under the inverse quarter turn
`(x, y, z) -> (y, 1 - x, z)` they project into the N mask's window
`[0, 6] x [23.5, 27]`, every enclosing texel of which is transparent (the first
opaque N rows of columns 0 to 7 are `39, 39, 38, 38, 37, 37, 36, 36`). So an opaque
part E requires would lie inside a transparent part of N after the turn, by a wide
margin. `Test.Terrain.Reference` keeps the samples (the two pinned blobs
`effc21564c7a653605dcbafca23ce7bc560e262d` for N and
`5ed533b4d9467fa3b371a4cb489a87844fa64611` for E at the reference revision above),
`test/reference/extract_facemap_samples.py` reproduces them from a sibling checkout,
and the suite derives the implication itself in exact arithmetic. No PNG, checkout
or network is read at test time, and this is not corrected-mask, alpha-picking,
lighting or GPU evidence (TRA-14, TRA-16 and TRA-17).

## Tests

`hetoimasia-terrain:terrain-tests` is the non-optional CPU group `test.terrain`:

```sh
cabal test --project-file cabal.project.cpu hetoimasia-terrain:terrain-tests --test-show-details=direct
```

It is deterministic, starts no thread of its own and sleeps nowhere. Expected geometry is an
independently authored matrix of vertices and faces for all 15 masks, with
exact rotation checked in four facings against the tests' own turn. The opening
examples check the portals of every mask in all four orientations against a hand
table of areas and a height-rule oracle sampled on a lattice that avoids every
boundary, integrate the area two neighbors share across each side independently,
exercise all six directions, edge-only and point-only contact, and diagonal paths and
their sealed controls through every orientation at placements across chunk,
vertical-region and negative seams and at both ends of the range (a missing tile is
unavailable, never air), and tie portals back to point and ray results. The
storage examples compare the library with an
independent naive model (`Test.Terrain.Model`) that scans every record for every
level and shares no code with the library, and with literals; the encoding
examples assert the approved payload table. The suite is built with `-with-rtsopts=-T` for the allocation
checks of the discovery examples, which read the
runtime's statistics; an example that finds them disabled fails. No example's
expected value is produced by the code it checks. `Test.Support.ExternalClient`
compiles a client outside the package: three must link and run, and every attempt
to name a private constructor, forge a value from one, rewrite a validated limit or
the model's state with record update, or import a private module must be refused for
the specific diagnostic that names the cause. The residency examples drive the model
with controlled events (no thread, sleep or deadline), recompute every ledger from
the model's records after each step, run the model beside real resident detail and
retained changes, over function ground stated as data, across repeated edit, handoff,
evict and reconstruct cycles (`Test.Terrain.ResidencyCycle`), and
check the structural invariants over randomized event sequences.

The read, removal and packed-overlay examples (`Test.Terrain.Query`,
`Test.Terrain.Packed`), the stored-cell examples of
`Test.Terrain.CornerAdmission`, the narrowing and exact-replacement
examples (`Test.Terrain.Narrowing`, `Test.Terrain.Replacement`) and the
resident-detail examples (`Test.Terrain.Resident`,
`Test.Terrain.ResidencyCycle`) read function ground. Each states its ground as
data (`Test.Terrain.Model`'s stated ground:
materials, a sky level, bands of material and the cells that differ from them),
and `Test.Terrain.StatedSource`, the one builder, turns it into a function
source held with every chunk the example's reads and edits need; a read that
answers `Left` fails the example. The first three modules compare the library
with literals and with the model's naive reading of the same data (a cell, the
runs of a column range and the highest solid cell, with removals applied),
which scans every band, cell and removal for every level and shares no code
with the library or the builder: column ranges at their limits, the highest
occupied cell under removals, removals and their retained intervals, charges
and merging, random stated ground with random removals made in either order,
both ends of the supported levels, the packed form of an overlay against its
map form, and each corner mask's key in a cell and in the highest occupied
cell. The narrowing and replacement examples compare with literals and with
their own statement of one column, level by level: retained narrowings and
exact replacements, their runs, charges and limits, the refusal to merge an
exact cell, the highest occupied cell from a list of runs against the overlay
those runs make, and random edits against a per-level model. The
resident-detail examples compare with literals and with the model's naive
reading of the stated ground: exactly the requested cells known, segments that
join, stay apart and never cross a region boundary, refusals and accounting,
discards and trims, reconstruction from ground plus retained removals, and a
random sequence of demands, removals and discards; and, beside the residency
model, its reservations and charges against the bytes really stored. The
material identifier's examples (`Test.Terrain.Material`, group "Material
identifiers") build no ground.

No example of the suite builds a recipe. The recipe stays in the library frozen and
unsupported, and nothing verifies it (D-8 of #841).

The discovery examples (TRA-19, `Test.Terrain.Discovery` with the driver and explicit
oracle `Test.Terrain.DiscoveryHarness`) run ordered traces of removals, discovery
batches, drains and record replays over small authored worlds of function ground. Each
world states its ground as data (`Test.Terrain.Model`'s stated ground: materials, a sky
level, bands of material and the cells that differ from them); the oracle reads that
data, and one builder that shares no code with the reading (`Test.Terrain.StatedSource`)
turns it into the generator whose chunks the rig holds. A rig starts from a prepared state: every chunk it holds has
been processed and its obligations drained, and the reports of that work are checked
like any other. After every event and after every batch of a drain the retained state is
checked for legitimacy (it rebuilds from its own records, its removed runs are exactly
the removals applied, every report is within its limit), and production knowledge is
compared with an independent explicit model that shares no code with the overlay. The
model takes each shape's top from the stated height rule, decides which neighbours
connect by exact rational sampling of the shared face
(`Test.Terrain.ConnectivityOracle`), floods the window cell by cell and derives
known voids and known solids from first principles. Production knowledge must lie
between the oracle after the removals whose obligations are finished and the oracle
after every removal, and equal the latter when the obligations are drained. A finished
removal is one whose own queue position the queue has passed; the positions the
prepared state's work took are never counted as removals. The cases cover every interleaving of two openings with batches
of 1, 2, 3 and 64 updates, raw buried and long coalesced removals, known solid against
unknown void, edge-only and point-only controls, 48 generated traces (air and masks 1-5, 8-10, 14 and 15, four
origins across negative region seams), a ramp family `2^60` levels up, a bounded
working window and alike allocation while retained history grows, a record withheld and
restored, exact and insufficient allowances, stale and foreign candidates, overflow,
the coordinate extremes, and negative controls that the oracle must reject. A lockstep
example rebuilds one run from its records alone after every edit and every batch of a
drain and compares it with an uninterrupted run record for record. A counting provider,
independent of the model's accounting, shows no request is made beyond an allowance on
any exit. Generated properties cover the rest: a **revision property** over random edit,
batch, forget, replay and drain sequences (content advances with an applied removal
only, knowledge never decreases and advances whenever known space appeared, known voids
never shrink, a known solid is lost only by removing it, and a candidate staged before
an action is refused after it); and a **windowed replay property** that runs the same
sequences through a provider exposing only the 16, 24 or 40 most recently loaded
records, suspends and resumes on every missing record, evicts and reloads, rebuilds the
retained value from its records after every applied candidate and compares the logical
result (runs, removals, remaining work, knowledge) with the uninterrupted run. The
region examples (`Test.Terrain.DiscoveryRegion`) settle six such worlds and require a
region's compressed knowledge to equal the cell query at every one of its cells. A
client compiled outside the package shows the discovery state unforgeable through
`Hetoimasia.Terrain.Discovery`.

The narrowing examples (`Test.Terrain.DiscoveryNarrowing`) stand on seven grounds stated as data in
the same form, each held with every chunk its examples' reads and edits need. They process no chunk: each
starts from the empty retained state, over ground where no cell of covered air and no edited cell has empty
space across a chunk face from it. They judge the model against an oracle of their own, which applies the
same edits to the tagged overlay of `Changes` over the same held ground, reads every cell of a finite
window, joins two cells where their exact openings overlap over positive area, and floods from the stated
sky. They cover a sealed space under a narrowed cell, stacks of equal masks and of equal banks that share
one run, edits in any order before earlier work drains, records restored, withheld and refused, the edges of
the supported levels and columns, refused narrowings and the bytes of an edit.

The replacement examples (`Test.Terrain.DiscoveryReplacement`) stand on four grounds stated as data in the
same form, each held with every chunk its examples' edits and queries need. They process no chunk: each
starts from the empty retained state, or from records it builds by hand, over ground where no untouched
pocket of covered air connects across a chunk face. They judge the model against an oracle that applies the
same edits to the tagged overlay of `Changes` over the same held ground, floods an explicit finite window of
cells from the stated sky, joined where their exact openings overlap over positive area, and decides volume
by sampling the surface heights of a 32 × 32 grid of footprint points, where the model decides it exactly.
After every operation of a history each cell, each run the `Changes`-facing readers list, the replay of the
records and, once the obligations are finished, the void and the solid known are compared with the overlay
and the oracle. Other examples cover the outcome of a request, the volume two cells share, and the reads,
writes, obligations and retained bytes of a replacement. None is about the detour test, which no request over
a function source is put to.

## Consumers

TRA-4 builds the transactional service on the sparse representation, the removal
overlay and the residency model. TRA-5 copies values across the Lua
boundary. TRA-7 builds camera projection, picking and visible-face planning on `ShapeKey`,
`sideCoverage` and `castKeyRay`; TRA-8 compares the visual matrix.
