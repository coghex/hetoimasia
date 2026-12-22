# Falling terrain groups design

Widdershins will let a detached group of terrain cells fall and settle (request
`user-het-ws-fall-20261206`). The game owns support, gravity and every rule; the
engine owes it a representation of the landed terrain and one atomic commit.
This is an assessment for the owner to set scope from: what the engine lacks,
the options, a recommendation and the decisions only the owner can make. It
approves no cap, budget or issue.

Design state: `exploring`

Status legend: `[ ]` unprocessed · `[#N]` linked to issue N · `[no-issue]`
reviewed and deliberately not tracked separately · `[deferred]` blocked on a
concrete precondition

## Processing status

- [ ] EPIC. Move a terrain group in one atomic edit
- [ ] FALL-1. Replace a bounded set of cells as one candidate in the pure model
- [ ] FALL-2. Admit, receipt and commit a group replacement in the terrain service
- [ ] FALL-3. Accept a group replacement from Lua

The slices of a half-level landing are added after Q-1, Q-3 and Q-4.

## Epic contract

- **Goal:** a game moves a detached group to its landing place with one
  conditional edit: the source cells clear and the destination cells fill at
  one content revision, under one receipt, whatever the fall distance.
- **Done when:** a group of at least four distinct addresses commits or fails
  as a whole, a lost reply is recovered by asking again, one- and two-cell
  replacements cost what they cost today, and (if Q-1 chooses it) a landing on
  a half-height top settles touching it with both materials kept.
- **Users and operators:** Widdershins, through `replaceAt` and Lua's
  `api.terrain.replace`.
- **Arc label:** None proposed.

## Given with the request

Owner direction relayed by the hetoimasia manager; none of it is reopened here.

- Falling detached groups are approved in Widdershins, which owns support
  geometry, gravity and game rules.
- Every snapshot sees one coherent terrain revision: before the fall or after.
- One settled landing, independent of fall distance; no stored edit per level.
- A group keeps today's closure and discovery behaviour; sealing is allowed.
- Two horizontally joined cells (four addresses) is the test minimum, not a cap.
  No new cap, budget or cost is approved.

## Current state and evidence

Verified at `9f95c298`. `T` is `packages/terrain/src/Hetoimasia/Terrain`, `R` is
`packages/terrain-runtime/src/Hetoimasia/Terrain/Runtime`.
README line numbers below are also read at `9f95c298`; the READMEs have been rewritten since.

- **A cell is one material and one solid on its base.** `Air`, `Solid material
  side` or `CornerSolid material mask` (`T/Internal/Cell.hs:119`). Every catalog
  solid is `0 <= z <= H(x, y)` over the footprint (`T/Internal/Discovery/Volume.hs:3`),
  so it rests on the cell base and its underside is flat. The catalog is closed
  and has no fractional slab (`packages/terrain/README.md:126`). A packed cell is
  17 bits (`T/Palette.hs:1`).
- **A replacement is one or two cells.** `replaceAt` (`R.hs:541`) takes a
  `ReceiptRequest` of at most `maxReceiptEntries = 2` entries
  (`R/Receipt.hs:99`). The same two bounds every layer: `resolveReplacements`
  behind `replaceCells` (`T/Changes.hs:418`) and `stageReplacement`
  (`T/Internal/Discovery/Core.hs:1406`), `limitEditCells`
  (`T/Internal/Residency/Limits.hs:197`, `:348`), `EditTooLarge`
  (`T/Internal/Residency/Model.hs:1120`), the edit bank sized at two cells a
  command slot (`R/Internal/Core.hs:1853`) and Lua's `cells = {ENTRY [, ENTRY]}`
  (`packages/lua-engine/README.md:1506`).
- **It is already one coherent revision.** Both cells, the receipt and the
  success settle in one decision that advances content once
  (`packages/terrain-runtime/README.md:282`). A fresh request must match the
  incarnation, the content revision and every observed cell, or it is
  `StaleView` with nothing changed (`:289`). Because the request names the
  content revision, any edit anywhere since the game looked makes it stale, so a
  landing computed from a snapshot cannot commit over a path that changed, though
  the path's cells are no entries.
- **Receipts.** Eight slots of 256 accounted bytes, 2,048 an arena, charged when
  the arena opens; a slot holds the exact request, two entries of six words
  (`R/Receipt.hs:135`, `:144`). Same identity and request replays the receipt; a
  different request is `IdentityConflict` (`packages/terrain-runtime/README.md:266`).
- **What one replaced cell costs.** 576 bytes of staging
  (`T/Internal/Residency/Coverage.hs:277`), 27 cell reads for the detour test,
  at most three run records and one obligation
  (`T/Internal/Discovery/Limits.hs:131`), and 32 bytes a region in the command
  record (`Coverage.hs:236`). Every shape change needs a free pending obligation
  (`R/Internal/Core.hs:1031`).
- **Sealing.** A replacement the detour test does not certify builds a closure
  over several transactions and switches in one decision
  (`packages/terrain-runtime/README.md:294`); `beginClosure` already takes a
  list of entries (`T/Internal/Discovery/Closure.hs:262`). Its cost follows the
  rebuilt domain, which can span the arena (`packages/terrain/README.md:1135`).
- **Discovery assumes one void a cell.** A void is named by column and level
  (`CellNode`, `T/Internal/Discovery/Records.hs:95`;
  `packages/terrain/README.md:890`). `Opening` lists components explicitly
  (`T/Opening.hs:302`); the discovery records carry no component.
- **Storage and reload.** Runs are keyed by column and level
  (`Records.hs:168`). An exact run holds a solid at any level, source air
  included (`packages/terrain/README.md:526`), so a whole-level fill of air is
  storable today. Resident detail is a cache of source plus store
  (`packages/terrain-runtime/README.md:313`).
- **Picks and support.** The engine gives exact per-cell geometry
  (`convexPieces`, `surfaceHeight`, `T/Geometry.hs:276`, `:305`) and coherent
  snapshots. It owns no hit policy (`packages/terrain/README.md:312`) and no
  support rule.
- **Tracker.** No open issue or epic overlaps this arc (checked 2026-12-06).

The engine therefore lacks two things: an atomic edit of more than two cells,
and any way to hold terrain that rests between two levels.

## The Side 15 case

Stone peak (side 15) at `(0,0,0)`, apex `(1/2,1/2,1/2)`. A soil shelf of two
full blocks at `(0,0,2)` and `(1,0,2)`. Air at `(0,0,1)`, `(1,0,1)` and
`(1,0,0)`; solid ground at `(1,0,-1)`.

The shelf's underside is at elevation 2. Column 0 stops it at the apex, 1/2;
column 1 at the ground's top, 0. A rigid fall is the smaller distance, 3/2, so
the shelf comes to rest occupying elevation `[1/2, 3/2]`.

| Grid cell | Holds after the landing |
| --- | --- |
| `(0,0,0)` | the stone peak under `min(x, 1-x, y, 1-y)` (volume 1/6); the soil slab `1/2 <= z <= 1` (1/2); a void between them (1/3), open through the lower half of all four walls. Stone and soil touch at the apex alone |
| `(0,0,1)`, `(1,0,1)` | the soil slab `0 <= z <= 1/2`, air above |
| `(1,0,0)` | air below, the soil slab `1/2 <= z <= 1` |
| `(0,0,2)`, `(1,0,2)` | air |

A cell says one material and a solid on its base. `(0,0,0)` needs two materials
and a solid that does not touch the base; the other three need half slabs, one
of them hanging. No widening of the replace expresses that: with the grid
alone the shelf can only be stored at level 1, half a level above the apex.

Three facts generalise the case. They are derived here by argument from the
catalog's height functions, not machine-checked.

- **Half is the only offset.** A catalog top is affine between the nine points
  `{0, 1/2, 1}²` of the footprint and takes a value in `{0, 1/2, 1}` at each
  (`Volume.hs:5`); an underside is flat on a cell base. So a rigid vertical
  fall ends at a whole or half level, and a group resting at a half level again
  shows tops and undersides at multiples of 1/2: the set is closed under
  further falls.
- **Seven shapes cause it.** The tops that peak at 1/2 are side identities 5 and
  10 (tents), 7, 11, 13 and 14 (three sides) and 15. No corner mask does.
  Landing on any other top, flat ground included, is a whole-level landing.
- **A cell can then hold several voids.** A shelf on a tent's ridge leaves a
  pocket each side of the ridge in one cell, and a raised sloped cell, whose
  base is a full square at the half level, parts the space under it from the
  space over it in the same grid cell. This follows from the geometry, so every
  representation below meets it.

## Options

### W. Group replacement (every option needs it)

One conditional replacement of N entries, under the rules of two.

- **Receipts.** The slot stays as it is. A request with more than two entries
  keeps the rest in an extension charged per entry (48 bytes, an entry's six
  words) in the retained bank at admission and returned at acknowledgment or
  failure; `RefusedBusy BusyRetained` when the bank cannot fund it. Replay and
  conflict stay exact comparisons. Rejected: a digest in the slot, which keeps
  the size fixed by making equality probabilistic.
- **Limit.** `limitEditCells` becomes the most cells the configured reserves
  hold, the rule of `holdsTwoCells` for N; more is `EditTooLarge` as today. The
  owner names the size that must fit (Q-2).
- **Discovery and closure.** Staging and the closure entry already take a list;
  reads, writes and obligations are linear in entries. Sealing is unchanged.
- **Regions.** Entries may lie in up to N regions, demanded all or nothing.
- **One and two cells.** Same slot, same 192-byte record, same order of checks,
  same reads: their figures and examples do not change.
- **Stale and retry.** Unchanged: the content revision guards the whole view,
  the operation identity recovers a lost reply.
- **Risks.** The decision's transaction patches a resident segment per changed
  cell, so it grows with N; the patches must be prepared before the decision,
  as answers already are. A large fill can seal and rebuild a wide domain,
  which one cell can already do.

### G. Whole-level rest

W and nothing else. A shelf over a half-height top rests at the whole level
above it, with the half-level gap authored terrain already shows for a block
over a peak. Both materials, picks, support, edits and reload are today's. It
is not the landing the request describes; it is the baseline, and what
Widdershins shows until anything more exists.

### S. Persisted offset sections

An arena owns a registry of sections, each with an identity, an anchor, an
offset, an extent and its own cells.

- **Storage and caps.** A new record family, a registry, an identity that can
  run out, a cap on sections and on a section's size.
- **Readers.** Every read merges the grid with each overlapping section.
- **Edits.** Landing on a section (merge), mining one in two (split), emptying
  and moving one are new conditional operations, each with its own stale and
  receipt rules. A pick names a section and a local cell and goes stale when
  sections merge or split.
- **Invariants.** No overlap with the grid, and none between any two sections.
- **Eviction.** A section spans regions: pinned whole, a new charge, or sliced
  by region, which is option H.
- **Risk.** The most new concepts and caps, for an offset that is always 1/2.

### H. A raised layer

The uniform form of S: one implicit section covering the arena. An address is a
tile and a phase, aligned or raised, a raised cell's base lying half a level
above its tile's. A raised cell is an ordinary `Cell`: the same palette, packed
value, catalog and geometry, placed half a level up (`T/Geometry.hs:147`). The
Side 15 case is four entries: two aligned sources to air, two raised
destinations from air to soil. The peak is untouched.

- **Invariant.** A raised solid shares no positive volume with the aligned
  cells at its tile and the tile above, decided exactly at the commit.
- **Storage.** A second run family keyed by column and level, exact cells only:
  the raised layer has no source. The page format gains a version.
- **Readers.** Cell, column, surface and knowledge reads, snapshots, Lua values
  and the 2D plan and pick each gain the raised layer. A reader that ignores it
  is wrong, so readers ship before the first raised commit is admitted.
- **Edits.** An entry carries its phase as a constructor, no extra word.
  Mining a landed cell is a one-entry replacement at today's cost.
  `removeAt` and `narrowAt` stay aligned-only.
- **Eviction and reload.** Raised runs are store records like exact runs. A
  raised cell at a region's top level reaches into the region above, so loads
  and regional reads take one more level below their floor.
- **Picks.** A consumer clips against the pieces of the aligned cell and of at
  most two raised cells; a pick names a tile and a phase and never goes stale by
  lifecycle.
- **Support.** Both layers come from one snapshot at one revision.
- **Discovery and closure.** A grid cell's empty space is what the aligned
  solid and two raised solids leave: exact, and possibly several voids. A void's
  name gains a component, openings and volumes are computed for the composite,
  and the detour test, the closure's grid and region knowledge cut at half
  levels where raised runs lie. This reopens the corner-solid, narrowing and
  replacement arcs and is the largest cost and risk of the option.
- **One and two cells.** A history with no raised cell reads the records it
  reads today, by a header flag as `hReplaced` and `hRebuilt` are
  (`packages/terrain/README.md:835`).
- **Risk.** A later shape whose top is neither whole nor half needs more
  phases. Vertical falls only: nothing here slides or topples.

### F. A half-level grid everywhere

- Every whole cell becomes two: a one-cell replacement takes both entries and a
  two-cell exchange needs four, so today's cost is not kept. The minimum case
  is eight addresses.
- The catalog gains the lower and upper half of every sloped key, past the
  four-bit shape value; the packed format and the baked render catalog change.
- Every coordinate changes meaning: source layers, the 32-level region, the Lua
  API, Widdershins' data and logs.
- A block is two cells every editor must keep in step.

### M. Several partial solids in one cell

A cell value becomes up to three parts with up to three materials: the rest of
the raised cell below, the aligned solid, the start of the raised cell above.

- The 17-bit packed cell and the segment encodings change for every arena,
  falling or not, and the resident bank's figures with them.
- A landed cell is two half records in two grid cells: mining one block takes
  both entries, and the minimum case is six entries with compound observations.
- The catalog gains half shapes as in F.
- Its one advantage: nothing straddles a region.

### Comparison

| | G | S | H | F | M |
| --- | --- | --- | --- | --- | --- |
| Half-level landing, both materials | no | yes | yes | yes | yes |
| Minimum case, addresses | 4 | 2 and a section | 4 | 8 | 6 |
| Pick target | tile | section and cell, can go stale | tile and phase | half cell | tile and part |
| Mine one landed block | 1 entry | section edit | 1 entry | 2 entries | 2 entries |
| One- and two-cell cost kept | yes | yes | yes | no | no |
| Eviction and reload | today's | new residency for sections | runs, one level of overlap | today's, rescaled | today's |
| Support reads | today's | grid and every section | two layers, one snapshot | rescaled | compound cells |
| Stale and retry | W's | W's and a rule per section operation | W's | W's | W's |
| Several voids a cell | no | yes | yes | yes | yes |
| New caps | W's | sections, section size, identities | W's and larger snapshots | W's | W's |

## Recommendation

1. Build W first. Every option needs it, and alone it serves every landing but
   those on the seven half-height tops, exactly and with sealing.
2. For half-level landings choose H, with exact voids. S adds a registry and
   lifecycle the fixed half offset never uses; F and M break the cost of
   ordinary edits and change every arena's cell format.
3. Until H is delivered, Widdershins rests those landings at the whole level
   (G).

H's discovery work is the real price of a half-level landing. If the owner
answers Q-1 with the whole level, this arc is W and is done.

## Scope

### In scope

- The group replacement W.
- If Q-1 chooses it, the raised layer H in the terrain, terrain-runtime and
  lua-engine packages.

### Out of scope

- Support, gravity, when a group detaches and what a group larger than the
  limit does: Widdershins'.
- The fall's animation. The engine commits the move once and holds no
  in-flight body, so during the animation picks and support read the terrain on
  whichever side of that commit Widdershins chose.
- Sliding, toppling and any horizontal offset.
- New catalog shapes.

## Decisions

None recorded. Everything under Options and Recommendation is a proposal until
the owner signs it.

## Open questions

### Q-1. Does a piece that lands on a pointed or ridged top settle on it?

Seven shapes have a top half a tile high. A falling piece can come to rest:

- **A. At the whole tile above**, leaving a half-tile gap over the point, as a
  block placed over a peak already looks. Engine work: W only.
- **B. Touching the top, half a tile lower.** Engine work: W, then the raised
  layer, an arc about the size of the three terrain-editing arcs it reopens.

Recommendation: B as the target, delivered after W, with A as what the game
shows meanwhile. Affects every slice after FALL-3.

### Q-2. How large a piece may fall as one?

Every engine resource is reserved before work starts, so there is a largest
group that moves atomically; a larger one must stand or break by a game rule.

- **A. No number in the engine**: the largest group the arena's configured
  reserves hold, the two-cell rule extended. The owner names the size the
  default configuration must hold.
- **B. A fixed ceiling** in the engine, beside the reserves.

Recommendation: A, with the size taken from what Widdershins' design needs, and
the commit's time at that size measured and reported before the default is set.
The reserves it draws on, each an owner budget: the retained bank (48 bytes for
each entry past two until acknowledged), staging (576 bytes a cell), the edit
bank and explicit resident reserve (a removal's figures a cell), the discovery
allowance (27 reads a cell) and Lua's argument limits. Affects FALL-1 to FALL-3.

### Q-3. May the raised layer raise the snapshot and resident figures?

Only if Q-1 is B. A region's worst-case snapshot reservation is 66,832 bytes
(`packages/terrain-runtime/README.md:449`); a second terrain part adds about
50,000. Resident detail and the store gain the raised runs, and the page format
a version (arena files end with the arena, so nothing migrates).

Recommendation: approve in principle; each slice reports its exact figure.

### Q-4. Does Widdershins draw and pick through `terrain-render-2d`?

Only if Q-1 is B. If it does, the 2D planner and picker gain the raised layer in
this arc; if it draws for itself, they do not, and the engine supplies only the
reads. Asked of Widdershins' manager.

## Verification strategy

Examples assert outcomes, never order, timing or counts; time is reported.

- W: a four-address move commits at one revision; a snapshot taken at any time
  shows all of it or none; the same identity and request answers the original
  receipt after later edits and eviction; a moved revision is `StaleView` with
  nothing changed; a group fill that seals commits through a closure; an
  evicted region reloads the moved cells; the one- and two-cell accounting
  examples stand unedited.
- H: the Side 15 case is the acceptance example. Both materials read back
  before and after eviction; a raised solid that would overlap an aligned one
  is refused; the void under the shelf is one class open through the four
  walls; a tent under a shelf has two.

## Delivery plan

FALL-1 to FALL-3 are W and do not depend on Q-1. Their limit depends on Q-2.

### FALL-1. Replace a bounded set of cells as one candidate in the pure model

- **Outcome:** `replaceCells`, `stageReplacement` and the closure entry accept
  N distinct tiles; `limitEditCells` is the most the reserves hold.
- **Scope:** `hetoimasia-terrain`: changes, discovery staging and figures per
  entry, residency limits and `EditTooLarge`.
- **Phase:** 1
- **Depends on:** `none`
- **Ordering:** `critical path`
- **Relevant decisions:** none yet; Q-2
- **Acceptance signals:** a four-tile candidate applies or refuses whole; the
  two-cell figures are unchanged.
- **Out of scope:** receipts, the service, Lua, the raised layer.
- **Open questions:** Q-2

### FALL-2. Admit, receipt and commit a group replacement in the terrain service

- **Outcome:** `replaceAt` commits a group at one revision with a replayable
  receipt; a certified group and a sealing group both settle.
- **Scope:** `hetoimasia-terrain-runtime`: the receipt extension and its
  charge, admission, staging, patches prepared before the decision, the
  README's contract.
- **Phase:** 1
- **Depends on:** FALL-1
- **Ordering:** `critical path`
- **Relevant decisions:** none yet; Q-2
- **Acceptance signals:** the W examples under Verification strategy.
- **Out of scope:** Lua, the raised layer.
- **Open questions:** Q-2

### FALL-3. Accept a group replacement from Lua

- **Outcome:** `api.terrain.replace` takes as many entries as the service
  admits and answers the same receipt.
- **Scope:** `hetoimasia-lua-engine`: decoding, limits read from the service,
  refusals.
- **Phase:** 1
- **Depends on:** FALL-2
- **Ordering:** `critical path`
- **Relevant decisions:** none yet; Q-2
- **Acceptance signals:** a script moves a four-address group and replays its
  receipt.
- **Out of scope:** the raised layer.
- **Open questions:** Q-2
