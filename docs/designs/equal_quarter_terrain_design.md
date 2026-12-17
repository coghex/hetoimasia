# Equal-quarter terrain design

Each raised corner contributes exactly a quarter of a cell. A consumer can
trace a ray through the same opening that exposes the floor below.

Design state: `ready for issue processing`

Status legend: `[ ]` unprocessed · `[#N]` linked to issue N · `[no-issue]` reviewed and deliberately not tracked separately · `[deferred]` blocked on a concrete precondition

## Processing status

- [x] EPIC. Give corner terrain equal-quarter geometry — [#900]
- [x] EQ-1. Build convex polygon patches and collapse planar cells — [#901]
- [x] EQ-2. Switch solids, openings and discovery to equal quarters — [#915]
- [x] EQ-3. Verify native and Lua agreement through edits and reload — [#918]

## Epic contract

- **Goal:** One exact surface determines height, solid extent, external contact, exposure and passage for each mask.
- **Done when:** All 16 masks meet the oracle below under every square symmetry. Discovery and sealing agree with the solid before and after edits, replay and eviction. Native and Lua clients observe the same cells.
- **Users and operators:** Terrain consumers, arena owners and maintainers of the pure terrain catalogue.
- **Arc label:** None proposed

## Verified current state

At `def4ba1d4`, [terrain §Corner solids](../../packages/terrain/README.md#corner-solids)
describes the diagonal split in `Internal.Corner`. `Geometry` clips rays to
its wedges. `Opening` subtracts closed face sections. `Internal.Connectivity.Kind`
and `Internal.Discovery.Faces` use those portals for pocket joins.
`Internal.Discovery.Volume` assumes the diagonals and medians subdivide every
surface into planes. That proof fails on the new creases.

[The canonical cutout and normal-map assets (TRA-14)](../../packages/terrain-render-2d/README.md#the-canonical-cutout-and-normal-map-assets-tra-14)
checks committed test maps against the shared geometry.
[World generation](world_generation_split_design.md) changes the source and
reveal path while retaining mask identity.

## Decisions

### D-1. Interpolate the edge midpoints

The owner approved the geometry in Widdershins tracker 087 at Darcs
`d3c8c9dd`, §Geometry contract for Hetoimasia and the `equal-quarters.html` study.
One material per occupied cell. No game rules, movement, pathfinding,
rendering features, shading or mixed-material storage.

With x east and y south, let a,b,c,d be NW,NE,SE,SW (bits 0–3).
Each edge midpoint averages its ends. Join adjacent midpoints. On the
diamond and on the NW triangle respectively the reference heights are

```text
(a+b+c+d)/4 + (x-1/2)(b+c-a-d)/2 + (y-1/2)(c+d-a-b)/2
a + (b-a)x + (d-a)y                                      x+y ≤ 1/2
```

Rotate the triangle formula for the other corners. Shared edges agree.

| Mask | Centre | Volume | Open bottom | Level top at 1 |
| --- | --- | --- | --- | --- |
| 0 | No surface | 0 | 1 | 0 |
| 1 | ¼ | ¼ | ⅛ | 0 |
| 3 | ½ | ½ | 0 | 0 |
| 5 | ½ | ½ | 0 | 0 |
| 7 | ¾ | ¾ | 0 | ⅛ |
| 15 | 1 | 1 | 0 | 1 |

### D-2. Derive every query from one rational catalogue

Engine decisions D-2 through D-4 approved by het-manager on #het-eq087,
message `i6fetnmk6pppqvntegvkmd9fvi` for `het-overnight-1211`.

Terrain owns immutable local patches per key. Each has a convex footprint,
an upward plane and vertical edge planes tagged as cell sides or internal
cuts. Collapse a coplanar surface to one square (full block or planar ramp).
Height evaluates the containing patch. Keep the solid between z=0 and each
patch only where it has positive volume. **At most five convex pieces** follow
from the partition, four for a single high, one for a planar solid, none
for air. This is a derived count. All existing budgets stand.

Use the closed union for membership and merge touching ray intervals,
preserving gaps and the [Rays and segments](../../packages/terrain/README.md#rays-and-segments)
contact rules. Only positive-area outer facets count. A partition inside
the solid gives neither a wall nor a ray exit. A zero-height patch has
height zero but contributes no floor. Its shared rim can belong to a solid.

Keep [Openings and connections](../../packages/terrain/README.md#openings-and-connections).
For a key, the exact bottom polygons in local (x,y) are

```haskell
concatMap (openingPieces . portalOpening) (portalsOn BottomFace (keyOpenings key))
```

Use `airOpenings` for air and `openingContains` on each opening for exact
edge membership. Mask 1 leaves the SE triangle (1,1), (1,½), (½,1).
Air below connects over ⅛. A full block below exposes ⅛ of its top and
admits no passage. Only positive-area overlaps connect. Every nonfull cell
has one void, connected upward to the open top. Full has none.

For edits, solid increases somewhere exactly when any bit rises, and void
increases somewhere exactly when any bit falls (air has zero bits). A changed
corner witnesses strict difference nearby and every interpolation weight is
nonnegative. Any two nonfull voids overlap near the centre where both heights
are below one. Delete the diagonal clipping in `Discovery.Volume`. In particular
7 → 13 retains known overlapping void, invalidating the old disjoint-void case.
Keep portal checks for detours and sealing across cells.

### D-3. Preserve cells and rebuild derived state at adoption

[Cell value and palette](../../packages/terrain/README.md#cell-value-and-palette)
keeps the tag, 12-bit palette index and four mask bits. Store `Records` and
`WorkRecords` retain masks or cells. No geometry-driven page version change
or migration. [The page format](../../packages/terrain-runtime/README.md#the-page-format)
is v6 at this snapshot. [The storage backend (TRA-21)](../../packages/terrain-runtime/README.md#the-storage-backend-tra-21)
unlinks each arena's private file at creation. No later build reopens it.

Widdershins owns game saves. They hold masks and omit derived geometry. Replay
source materials, masks and edits in a fresh arena at adoption. Recompute
pockets, links, knowledge, pending discovery and geometry caches. Old derived
records cannot establish new exposure. Within a build, eviction and reload
still use the same committed runs and knowledge, including retained edits.

[Queries](../../packages/terrain/README.md#queries) and [The terrain calls
(TRA-5, TRA-23)](../../packages/lua-engine/README.md#the-terrain-calls-tra-5-tra-23)
keep returning the highest occupied cell for a column. Subcell height and
ray contact come from the key. No Lua schema change.

### D-4. Separate preparation, the geometry switch and consumer evidence

Keep one active geometry. Switch its dependent answers together so a build
cannot expose a new surface with old discovery or stale baked test data.
Apply the world-generation gate at EQ-2 readiness as specified below.

## Failure table

| Condition | Observable result |
| --- | --- |
| Mask outside 0…15 or invalid packed word | Existing checked refusal, no truncation. Validated zero resolves to air. |
| Point outside the unit square, including air | `OutsideCellSquare` before lookup. Inside, air gives `Nothing`. |
| Nonfinite ray input or zero direction | `NonFiniteComponent` takes precedence over `ZeroLengthDirection`. A valid miss gives no hit. |
| Only a point or edge shared | No connection or positive-area exposure. A ray can still graze. |
| Missing record, damaged page or stale edit | Suspend for missing data, report storage integrity failure for damage, refuse stale edits without publication. Never infer air. |

## Verification strategy

Use the formulas and table independently of the builder. Integrate each
triangle by area times mean vertex height, fanning the diamond about its
centre. Check every mask, rotation and reflection, shared edges and points
on and to both sides of every crease. Mask 3 is `1-y`, mask 5 has a level
½ diamond. For mask 1 above a block, a descending ray at (⅞,⅞) reaches
the lower floor while (⅝,⅝) hits at ⅛. Transform both probes with the cell.

Replace stale expectations in existing focused checks. Delete duplicate
examples and keep only distinct outcomes. Compare regions, contact, knowledge
and returned values, never enumeration order, timing or step counts. Run
each focused check once, headless, with the two-iteration cap on test problems.

## Open questions

### Q-1. Catalogue and query semantics

Resolved by D-2.

### Q-2. Storage compatibility

Resolved by D-3.

### Q-3. Delivery boundaries and world-generation ordering

Resolved by D-4.

## Delivery plan

### EQ-1. Build convex polygon patches and collapse planar cells

- **Outcome:** `Internal.Corner` and `Geometry` accept triangular and quadrilateral patches. Full and planar cells use one piece.
- **Scope / Out of scope:** Generalize footprint planes and internal cuts. Keep the current nonplanar folds, discovery and store untouched.
- **Phase & ordering:** 1, `can land first` alongside world generation.
- **Depends on:** none
- **Relevant decisions & open questions:** D-2, D-4. None.
- **Acceptance signals:** Planar solids have one piece. Heights, boundary coverage, ray contacts, openings and map bytes stay equivalent.

### EQ-2. Switch solids, openings and discovery to equal quarters

- **Outcome:** All geometric and discovery answers use D-1 in one release.
- **Scope / Out of scope:** Replace the folds, simplify volume comparisons, update owning contracts and independent oracles, refresh checked `terrain-mapgen` fixtures and obsolete assertions. No renderer changes or store migration.
- **Phase & ordering:** 2, `critical path`. Wait for overlapping WGS work filed or in flight at readiness (currently WGS-19 #890, WGS-13 and WGS-20). Unfiled WGS-21, 5, 10, 7 and 11 take the new geometry. WGS-21 would conflict specifically if concurrently moving the disjoint-void examples in `DiscoveryClosure`. Coordinate those edits if filed by then.
- **Depends on:** EQ-1
- **Relevant decisions & open questions:** D-1, D-2, D-3, D-4. None.
- **Acceptance signals:** Exact oracle, union intervals, external facets, openings, pocket joins, lower-floor exposure, detour and sealing outcomes agree, including 7 → 13. Committed maps match the bake.

### EQ-3. Verify native and Lua agreement through edits and reload

- **Outcome:** Clients of one arena agree on the edited surface and exposed lower cell across eviction and replay.
- **Scope / Out of scope:** Reuse runtime and Lua fixtures on the available arena path. No new recipe support, generator work, save format or API.
- **Phase & ordering:** 3, `critical path`. Later WGS fixture moves carry these outcomes forward.
- **Depends on:** EQ-2
- **Relevant decisions & open questions:** D-1, D-2, D-3, D-4. None.
- **Acceptance signals:** Narrowing to a bank, sealing by replacement and removal preserve agreement on material, mask, highest cell, revisions and knowledge where exposed. Reload reproduces the committed answers. Stale edits leave them unchanged.
