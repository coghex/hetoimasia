# Terrain corner materials and atomic strikes design

A miner takes one granite corner. The game must be able to leave a full
gravel corner and a smaller remainder across a region boundary, then recover
exactly what each holds. Losing the reply must never pay for the strike twice.

Design state: `ready for issue processing`

Status legend: `[ ]` unprocessed · `[#N]` linked to issue N · `[no-issue]` reviewed and deliberately not tracked separately · `[deferred]` blocked on a concrete precondition

## Processing status

- [x] EPIC. Preserve exact corner contents through one atomic terrain edit — [#986]
- [x] MAT-1. Define exact corner values and mask projections — [#987]
- [x] MAT-2. Retain exact edits and compare whole cells — [#989]
- [x] MAT-3. Preserve sparse values in resident segments — [#991]
- [x] MAT-4. Encode exact runs and private work on storage pages — [#992]
- [x] MAT-5. Carry exact cells through native reads and copies — [#993]
- [x] MAT-6. Admit sparse replacements and retain exact receipts — [#995]
- [x] MAT-7. Expose exact corner reads and edits to Lua — [#996]
- [x] MAT-8. Bound a three-cell candidate and its resource demands — [#997]
- [x] MAT-9A. Bound and encode private three-cell work — [#998]
- [x] MAT-9B. Prepare a three-cell store candidate privately — [#999]
- [x] MAT-10. Commit one native replacement across three regions — [#1000]
- [x] MAT-11. Qualify the strike and recovery from Lua — [#1001]

## Epic contract

- **Goal:** On function ground, a game can inspect and conditionally exchange the exact contents of raised corners without changing terrain geometry.
- **Done when:** On function ground, native and Lua callers recover the same three final cells and one receipt after eviction and a lost reply, or keep the whole original view on refusal. Ordinary terrain retains its packed costs.
- **Users and operators:** Game authors, terrain service hosts and maintainers of the terrain, terrain-runtime and lua-engine packages.
- **Arc label:** None proposed.

## Decisions

The owner answered Q-1 through Q-3 directly in the het-manager tab at
`2026-12-21T19:14:49Z`. Het-manager relayed the answers in
`#het-ws-materials` (message `yzpc5m9gxd7gbd7g4hqg48znns`).

The implementation details below remain proposals. The owner authorized
filing on 2026-12-21 (MB, relayed by het-manager in `eakdxvjfbyrks8pvw82wy78kxi`).
Process the epic first, then one eligible slice per run. Het-manager signs
off each draft before filing. The consumer prerequisites in Scope apply
before implementation.

### D-1. Preserve exact contents at each raised corner

Each raised corner holds one material and either full or one of 15 exact
partial amounts. The game defines the amounts. This resolves Q-1 (LT).

### D-2. Limit one strike to three distinct cells

Count the source against the three-cell cap. Refuse the whole strike
before mutation if the plan exceeds it. This resolves Q-2 (LW).

### D-3. Allow atomic strikes across region seams

A strike may span regions. Publish all changes at one content revision
under one receipt, or leave every cell unchanged with no debit or partial
receipt. This resolves Q-3 (LZ).

### D-4. Use function ground for corner materials and three-cell strikes

The owner chose MG on 2026-12-21. Het-manager relayed the decision in
`#het-ws-materials` (message `5685jk2tx7bgari7puqk7t9z6a`).
[World generation D-8](world_generation_split_design.md#d-8-function-plus-changes-is-the-system-the-recipe-is-frozen-legacy)
stands. For gameplay, predefined playtest layouts and a future testing arena,
a function supplies the starting ground and the game replays ordinary edits.

Existing recipe arenas keep ordinary behavior, including uniform solids in
exact replacement runs. If any observed or final cell holds `CornerExact`,
refuse the entire recipe edit. Never substitute a representative material.
Recipe discovery, closures and their private records keep MAT-1's refusal,
including control entries, open runs and outputs on resume and retrieval.
Recipe limits, the Lua recipe opener and closure processing stay unchanged.

## Open questions

None outstanding. The resolved questions retain the rationale and alternatives.

### Q-1. How much detail should a shovel be able to recover from one raised corner?

Resolved by D-1.

A shovel can recover a tiny remainder even when the ground looks full.
The proposed interface gives native code and Lua the same complete cell
in the usual reads and replacements, enabled by the host when opening
the arena. The proposed encoding costs eight value bytes for an exceptional cell plus sparse
indexing and requires readers to understand mixed ground. A separate corner
query would preserve old signatures but could mix observations from different
revisions and leave old clients guessing a material.
Four states alone fit this game but constrain other recipes. Wider amounts
would support finer games at a cost to copies, pages and receipts. A separate
game ledger would need its own atomic recovery across terrain edits.

Widdershins may restrict intact rock to full corners. Bulking 1/16 of
granite by 5/4 yields 5/64 of gravel, outside its loose-spoil grid.
That restriction belongs to the game. Terrain stores the supplied value
without inferring which materials can be partial.

Affects MAT-1 through MAT-7 and the request sizes in MAT-8 through MAT-11.

### Q-2. How many tiles may one strike change together?

Resolved by D-2.

Three cells cover ordinary piling at the lowest cost of the options below.
The cap can leave a miner blocked at a fragmented pile even with room for all
the gravel. Four admits a third destination but still leaves that problem.
Six covers every distribution of this strike on the game's current grid.

**Reachable in the ordinary pile.** Count in sixteenths. Starting empty,
each full granite corner yields five units. With no matching partial, four
go to one fresh corner and one to another. A single matching partial holding
one, two or three takes three, two or one respectively. The remaining two,
three or four fit one fresh corner. Each case leaves at most one matching
partial. Hence the demonstrated maximum is two destination cells plus the
source. This assumes the whole spill path offers at most one matching
partial and the next eligible empty corner can take four, even when the
pile expands beyond the vertex.

**If several partials are reachable.** Sparse storage permits four matching
3/16 corners around a vertex. If authored edits or re-exposure make them
eligible together, each takes 1/16 and a fifth corner nearby takes the last
1/16. With five different destination cells and a separate source, **six**
is tight. Each destination takes at least one of five units. Shared cells
reduce the count. The ordinary sequence alone does not establish that this
state occurs in play. Six follows from this game's yield and minimum deposit,
with no such bound implied by the generic fill codes.

**Cost at each cap.** The [store calculation](#three-cells-one-decision)
allows five record writes per distinct cell including its region mark.
The receipt comparison uses the proposed fixed-arity layout, adding 48
bytes and one 8-byte pointer for each entry beyond two. Every accepted
strike still uses one slot. The last column includes the 2,048-byte base
when all eight slots hold requests at the cap.

| Cell cap | Destinations beside source | Worst writes | Page bound vs 256 | Extra bytes per receipt | Full table bytes |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 3 | 2 | 15 | 325 (+69) | 56 | 2,496 |
| 4 | 3 | 20 | 410 (+154) | 112 | 2,944 |
| 6 | 5 | 30 | 580 (+324) | 224 | 3,840 |

These bounds cover arbitrary edits at each cap. Filling an already raised
corner changes no mask and may be cheaper. All three caps need a way to
prepare the worst case privately within the transaction limit.

**When the plan is too large.** Widdershins combines changes by cell and
checks the complete plan against the funded cap before mutation. Reject an
oversize strike with the source intact, no deposit, credit or receipt.
A larger job can be divided into independently valid whole strikes, each
with its own source, complete yield and receipt. Never split a single
strike into a debit and later deposits or bank an unpaid remainder.
The service independently enforces its cap. Affects MAT-8 through MAT-11.

### Q-3. Should a miner be able to strike across a region seam?

Resolved by D-3.

If either destination fails, the miner keeps the granite and both landing
cells stay as they were. Refusing every three-cell strike across a seam
would make an invisible grid affect where mining works. Today's cross-region
pairs remain supported. Affects MAT-8 through MAT-11.

## Verified current state

Checked at `45322544b939` against [owner direction](../../BACKLOG.md#2-widdershins-terrain--spoil-redesign),
[vision](../vision.md) and the [component boundaries](../engine_foundation_design.md#component-boundaries).
The equal-quarter handoff through `668ae9713` covers 15 occupied masks and
up to five convex pieces. The consumer evidence is Widdershins'
`docs/terrain/corner-materials-and-piling.md` §§2, 4, 6 (local copy,
SHA-256 prefix `9b2f9db74723`) and request `het-ws-materials-20261221`,
including the reachability qualification relayed by het-manager on
`#het-ws-materials` (message `xax8w895ny7uevcbrkaavyrutw`).

| Boundary | What works today |
| --- | --- |
| [Terrain](../../packages/terrain/README.md#packed-storage) | Air or one material per occupied cell. A 17-bit value has a tag, 12-bit palette index and four mask bits. Generated chunks have their own 16-bit codes. Source plus changes determines a cell. |
| [Replacement](../../packages/terrain/README.md#replacing-cells) | One or two distinct observed/final pairs form a single candidate. Shape changes drive discovery. A recipe may need a closure. [Function ground](../../packages/terrain-runtime/README.md#edits-of-a-function-arena) demands chunks and never builds a sealing closure. |
| [Service](../../packages/terrain-runtime/README.md#conditional-replacement) | A pair can already span two regions. Eight exact receipts survive eviction. [Private pages](../../packages/terrain-runtime/README.md#the-page-format) belong to one arena. |
| [Lua](../../packages/lua-engine/README.md#replacement-and-acknowledgment) | Scripts share native operation identities. Solid reads and edits carry one material and a mask. A [region](../../packages/lua-engine/README.md#a-regional-read) can already cost 57,355 of 65,536 copied elements. |

[The falling groups proposal](terrain_falling_groups_design.md#delivery-plan)
explores larger groups. MAT-8 covers the shared FALL-1 work, MAT-9A through MAT-10
FALL-2 and MAT-11 FALL-3 for this cap only. Reconcile those slices before
tracking either arc. No open matching implementation issue surfaced in the
repository check. Falling rules and larger groups remain undecided.

## Desired experience

On known function ground, let the source be a full block and both landing
cells air. These starting values illustrate the supplied strike. The game
chooses the destinations around vertex (16,16) in simulation-tick knowledge.

| Cell | Region | Observed → final | Game accounting |
| --- | --- | --- | --- |
| (15,15,1) | (0,0,0) | granite mask 15 → granite 14 | remove NW, full 4/16 |
| (16,15,1) | (1,0,0) | air → gravel 8 | add SW, full 4/16 |
| (15,16,1) | (0,1,0) | air → gravel 2 with NE partial 1 | add NE, 1/16 |

SW and NE meet at the vertex. The source's NW is the mined corner elsewhere.
Widdershins turns 4/16 into 5/16, tops up matching partials and checks support,
capacity and knowledge. A blocked destination means no request. An intervening
terrain change invalidates the whole comparison. Unrelated corners survive
in the final values supplied by the game. A subsequent top-up of NE to 4/16
alone changes contents and removes the exception while keeping mask 2.

## Scope

The new reads, edits and recovery guarantees below apply to function arenas.
Shared value and storage code must preserve complete cells. Enforce D-4 at
the boundaries that know the ground, including after restoring records.

Hetoimasia owns generic values, coherent observations, bounded conditional
edits and recovery within the arena. Generation and authored layers remain
single-material. Widdershins owns units, bulking, placement, picking, artwork,
saves and credit. No strata, settling, extra shapes, camera-based game
knowledge or game dependency. Widdershins' 087 qualification and visual
signoff are consumer prerequisites to confirm before implementation.

## Proposals

### One value from observation to replacement

Extend `Cell` with a checked sparse alternative beside `Air` and
`CornerSolid`. Offer `cornerAt ∷ Cell → Corner → Maybe (MaterialId, Fill)`
and a checked constructor from distinct corner assignments. `Fill` is
`Full` or `Partial n` for integers 1…15. No denominator, rounding or
conversion in terrain. Widdershins uses partial codes 1, 2, 3 and maps
4 to full. Absence clears the bit. No assignments yield air. A single
material full at every raised bit always collapses to `CornerSolid`, even
on a wedge. Mixed full corners remain exceptional. Reject duplicates,
out-of-range fill, inconsistent masks and unknown palette entries.

Use `cellAt`, `columnAt`, `surfaceAt`, `snapshotCell`, `regionCell` and
`regionChanges` at the version they report. Coalesce only equal values.
Select the highest occupied level, shape, openings, support geometry,
exposure and connectivity solely from masks. Carry the exact cell with a
surface answer. Replace the assumption of a unique material in
`cellOccupant`, `Occupied` and render facts with an explicit uniform or
per-corner result. Migrate exhaustive native matches together. A renderer
needing one material requires an explicit caller choice. Never silently
paint, debit or return just the first material.

Keep `mkReceiptRequest` with `ReceiptEntry tile observed final` and
`replaceAt` / `replaceWith`. Compare normalized whole cells at one incarnation
and content revision, including every fill. Use this exchange for paid
removals. Whole-cell removal still clears everything. Narrowing compares the
exact expected value and retains each surviving pair. Material-only and
fill-only changes advance content and edited-region marks, with no shape
obligation or knowledge gain. Keep void identity and existing source, air
and mask run rules. Any exceptional value requires an exact run. Split and
merge on complete body and void identity, preserving source restoration.

### Representation and ownership

The pure terrain package owns canonical values. The arena owner alone
publishes source-relative changes, resident patches and receipts. Workers
prepare immutable results against pinned versions. Readers borrow snapshots
under current holds. Lua gets copies. No global table or independently
mutable corner history.

Use four 16-bit lanes in NW, NE, SE, SW order (mask weights 1, 2, 4, 8,
NW in the low word in memory). A zero lane is absent. Otherwise the low 12 bits name an
assigned index 1…4095 and the high nibble is zero for full or the partial
code. Each exception carries **all** its raised corners. Validate against
the arena palette. Reject noncanonical sparse encodings on disk.

| Location | Proposed bytes and invariant |
| --- | --- |
| Ordinary terrain | Unchanged segment payloads, 2/3 bytes uniform, 4 per run or at most 68 dense, 32 accounted metadata. No extra field, lookup, pool or reserved palette index. Generated chunk maximum stays 18,008. |
| Exceptional resident segment | A separate payload variant holds the ordinary mask-bearing base plus a 32-bit local bitmap and 8 bytes per exception by bitmap rank. Added payload is 12 for one, 260 for 32, at most 328 total. Use the first raised index internally in the base. A packed-only accessor must report that detail is required. Rebuild the ordinary variant when the last exception goes. |
| Packed changes | Keep 16-byte air and 24-byte non-air runs. In the payload word reserve impossible NW lanes `0x1000` and `0x2000` (index zero with fill) for mask and packed exact respectively, with their value above bit 15. Other nonzero words encode exceptional lanes. Replace the old high-byte discriminator throughout [Overlay](../../packages/terrain/src/Hetoimasia/Terrain/Internal/Overlay.hs). |
| Regional copies | New terrain tag 17, two ends, tag and eight bytes, 11 per exceptional run versus 6 per ordinary exact run. Worst extra 8,192 × 5 = 40,960 per region, raising [the copy bound](../../packages/terrain-runtime/backed/Hetoimasia/Terrain/Runtime/Backed/RegionCopy.hs) from 66,832 to 107,792 before build scratch and held chunks. |
| Runs on pages | Next private format (v7 from v6), tag 4, upper level 8, tag 1, lanes 8 in fixed big-endian order, optional node up to 52. Maximum 69 bytes versus 64, within 72. With a 24-byte key and two lengths, 95 bytes, 42 such entries per 4,052-byte leaf payload. No new tree or wider page. |

These are layout calculations. Charge array headers, alignment, segment
transitions, decoded values, read facts, load and copy scratch, pinned old
versions and handoffs separately. Only function arenas can opt in to
reserve the larger worst cases before admission. Existing profiles retain
their limits and refuse exceptional input. Even on opted-in ground, charge
actual retained detail only where present. More conservative reservations
can reduce simultaneous holds. Recalculate validated limits and measure
ordinary retained heap and allocation against the pinned baseline before
enabling the feature. Stop for redesign on an ordinary data regression.

Eviction drops the segment and its detail together. Function arenas reload
the pinned runs over regenerated chunks, including edits above source air.
Recipe reload preserves ordinary values and refuses exceptional runs.
A missing page stays pending. Malformed bytes, unknown indices, bad
nodes or inconsistent masks fail integrity or make the affected copy part
unavailable under the existing read contract. Never substitute base terrain.
Preserve checksum, version, history and range checks on both sides of the
codec. Closing drains workers and borrows and retires the arena's files
and receipts. Rebuild a fresh arena from source and game edits on adoption.
There is no page migration or cross-session receipt guarantee.

### Three cells, one decision

Treat the entries as a set. Reject empty, duplicate or over-cap requests
without truncation. For function ground, derive `limitEditCells` and
`limitEditChunkCells` up to three from funded reserves. Target three on
the default-sized banks. Smaller profiles may admit fewer. Recipe arenas
retain the existing maximum of two and unchanged closure limits.
Demand the union of regions and required chunks all or nothing.
Prepare one combined patch per affected region, including multiple edits in
one segment. Compare against one base, never against a sibling's result.

| Charge | Two → three, excluding exceptional data unless stated |
| --- | --- |
| Service preparation | At 66 resident growth, 576 staging and 72 edit bytes per cell, 132 → 198, 1,152 → 1,728 and 144 → 216 respectively, plus command, scratch and interests. Three different chunks can add 54,024 in each of resident and staging. |
| [Discovery](../../packages/terrain/src/Hetoimasia/Terrain/Internal/Discovery/Limits.hs) | Union of at most 81 neighbourhood cells. Extending the current bound gives 3 × (27 + 65 + 2 + 4) = 294 reads, 12 writes, up to three shape obligations and 5,696 bytes of certificate scratch. With marks, at most 297 reads and 15 writes. Reprice decoded records, delta and scratch as well. |
| [Receipts](../../packages/terrain-runtime/src/Hetoimasia/Terrain/Runtime/Receipt.hs) | Use two unpacked 64-bit values per entry with the overlay's exact encoding and zero for air. Still six charged words including coordinates and header. Preserve 256 per slot, 2,048 per arena and 192 per ordinary command. A three-entry constructor adds one pointer and one entry, 56 bytes per held triple, at most 448 for eight. |
| Private function request | Count byte plus three entries of 24 coordinate bytes and two 8-byte values = 121 bytes. Keep the existing compact recipe request (at most 61 bytes) unchanged. Charge the root copy and [work records](../../packages/terrain-runtime/store/Hetoimasia/Terrain/Runtime/Store/Internal/WorkRecords.hs) separately. |

The extra 56 includes the pointer beyond FALL's 48-byte entry. Fund it
from the retained bank at reservation, with busy headroom for replay and
acknowledgment. Verify the full table against live heap. Keep the extra
charge through settlement until acknowledgment or close, or return it
on failure when safe. Never substitute a digest for request equality.

**Store feasibility.** [State](../../packages/terrain-runtime/store/Hetoimasia/Terrain/Runtime/Store/Internal/State.hs)
and [Format](../../packages/terrain-runtime/store/Hetoimasia/Terrain/Runtime/Store/Internal/Format.hs)
give `editPagesWritten w = 17w + 2 + 68` at height eight. Today's ten
writes give 240 pages. Q-2 compares the larger candidates at `w = 5 × cells`
against `maxTxnPages = 256`. Actual strike costs need measurement.
The window proof also grows by 150 pages for five
extra writes even before probes. Merely raising the list limit loses the
guarantee that an admitted edit fits.

For a function triple, prepare one validated delta against pinned roots.
Use bounded copy-on-write work for runs, marks, links, obligations and
boundary counts. Keep old roots readable. Track function keys and chunk
lifetimes explicitly. Function ground needs no closure or new discovery
policy. Leave the [recipe closure](../../packages/terrain-runtime/README.md#preparing-a-closure)
and its private control, progress and output formats alone.

Size and validate the function request, root copy, changed-cell ranges,
cursor and work outputs together. Derive the control size and chunk count
from the actual function encoding. The existing recipe control budget
does not establish that bound. Include root comparison, checkpoint facts,
pending boundaries, probes, reclamation, storage reserve and `chargeFor`
in the proof for each private transaction. Keep the established page and
RAM ceilings. If the smallest safe unit cannot fit, stop and revisit the
design before enabling triples.

The arena owner revalidates authority, base and observation at the switch.
A changed content revision makes the request stale. Replan against a newer
publication with unchanged content. Publish roots, patches, discovery,
revisions, receipt and successful settlement together. Discard superseded
or abandoned work under existing reader and cleanup rules. No visible
intermediate edit, even if private work needs more backing than expected.

### Receipts, failure and replay

| Condition | Guarantee |
| --- | --- |
| Held operation in this arena | Check identity before fresh admission. Same incarnation, revision and normalized tile-to-pair mapping replay the original answer even after eviction or later edits. Identical in flight is `BusyReceipts`. Any difference, even one partial code, is `IdentityConflict`. |
| Fresh operation | Validate both sides, limits and declared materials. Refuse unsupported size (`EditTooLarge` for a profile limit), authority or malformed input. Busy slots or banks are retryable. Reserve once for the group. |
| Stale observation, cancellation before commit, lost authority, failed storage, generation or capacity | Keep the corresponding typed outcome. Publish none of this request's contents, discovery or revisions. No receipt, credit or partial debit. Release reservations at safe retirement. An unrelated winning edit stands. |
| Success | One content increment if anything changed. An all-equal request gets a retained receipt with unchanged revision and `changed = false`. Knowledge moves only under its existing rules. |
| Lost reply or cancellation after commit | The receipt survives. Retry with the same operation and original request through any live lease of that incarnation. No second change. |

The game records the observed and final cells and their worth before
submission. Credit a changed success once under the operation, then
`acknowledgeReceipt` or Lua `acknowledge`. A pending reservation cannot be
acknowledged. Acknowledgment frees the identity. For a fresh arena replay
the game's log with fresh incarnation and revisions, preserving its own
credit history. Terrain cannot roll back a game ledger.

### Lua boundary

Keep `api.terrain.replace(arena, request [, pick])`, existing pick authority,
receipt fields and busy, capacity, conflict and stale outcomes. The native
host opts in when opening a function arena. Scripts use `attach` or
`attach_host` without changing the frozen Lua recipe opener. Allow the
dense `cells` list to reach three only on funded function arenas.
Each entry still supplies coordinates,
`observed` and `final`. Accept air and ordinary solids unchanged. A sparse
value has a mask and exactly its raised corner keys, with no top-level
material. For example, topping up the second destination uses

```lua
observed = {corner_mask = 2, corners = {ne = {material = "gravel", fill = 1}}}
final = {material = "gravel", corner_mask = 2}
```

Use `"full"` or a checked integer, with keys `nw`, `ne`, `se`, `sw`.
Return this variant on cell, column and occupied surface reads with their
existing envelope fields. Narrowing accepts the exact expected variant.
Reject malformed records, holes, conflicting fields and invalid types
before service work. Preserve held-identity handling for well-formed
requests. Use the service limits and the VM's copied-value checks.

For the dense regional reply replace `material` on exceptions with one
`corner_data` text field. Supply a pure Lua-facing decoder to the same
`corners` table. For each raised mask bit in NW, NE, SE, SW order encode
two decimal digits of UTF-8 byte length, that many material bytes, then
one hex digit (0 full). Maximum 4 × 67 = 268 bytes per cell. This keeps
the same field count and depth without exposing palette indices. Check
the worst region, column and replacement against byte, element, text and
depth limits at admission, including the provider's copies. Never truncate
a read or discover an oversized success after committing.

## Verification strategy

Extend the existing [pure replacement](../../packages/terrain/test/Test/Terrain/Replacement.hs),
[live arena](../../packages/terrain-runtime/test/Test/TerrainRuntime/Replacements.hs),
[receipt](../../packages/terrain-runtime/test/Test/TerrainRuntime/Receipts.hs)
and [Lua](../../packages/lua-engine/test/Test/LuaEngine/Terrain/Replacement.hs)
fixtures. Fold overlapping cases into these guarantees.

| Guarantee | Observable outcome |
| --- | --- |
| Exact contents, unchanged geometry | Mixed and partial cells round-trip, top-up collapses and narrowing preserves survivors. Equal masks across the 15 shapes give equal solids, openings, surface geometry and discovery. |
| Coherent terrain | Function reads, pinned copies and eviction/reload agree at equal revisions. A corrupt exceptional run cannot become ordinary terrain. |
| Atomic recovery | The supplied strike on function ground, including native/Lua retry after a lost reply, has the stated cells and one receipt. Changed fill conflicts. An unfittable destination, stale view or failed private build leaves no partial effect. |
| Recipe compatibility | Ordinary edits and runs still work. A request containing `CornerExact` leaves every cell unchanged. Recipe reads of supplied exceptional runs and closure reads of exceptional private records retain MAT-1’s refusal. |
| Bounded ownership | Ordinary baselines hold. Exceptional resident data, maximal copies, retained triples and private work fit their measured charges. Oversize requests are refused intact. |

## Delivery plan

### MAT-1. Define exact corner values and mask projections

- **Outcome:** Checked values and total corner reads, with explicit handling of mixed occupants.
- **Scope / Out of scope:** Terrain types and affected native matches. Keep input disabled. No rendering policy.
- **Phase & ordering:** 1, critical path
- **Depends on:** none
- **Relevant decisions & open questions:** D-1
- **Acceptance signals:** Canonical values preserve all 15 mask projections.

### MAT-2. Retain exact edits and compare whole cells

- **Outcome:** Pure changes, overlay and discovery agree on complete cells.
- **Scope / Out of scope:** Function edits and discovery, shared run storage and mask-only obligations. Preserve recipe refusal. No service admission.
- **Phase & ordering:** 1, critical path
- **Depends on:** MAT-1
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** Surviving corners and void identities are exact, including source restoration. Ordinary returned runs stay within 96 bytes. Measure and bound exceptional answers separately.

### MAT-3. Preserve sparse values in resident segments

- **Outcome:** Materialization, patching and discard own detail with each segment.
- **Scope / Out of scope:** Cache, snapshots of resident data and charges. No page change.
- **Phase & ordering:** 1, critical path
- **Depends on:** MAT-2
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** Ordinary layout holds and the last exception leaves no detail.

### MAT-4. Encode exact runs and private work on storage pages

- **Outcome:** Function terrain pages preserve exceptional runs. Ordinary recipe work still decodes.
- **Scope / Out of scope:** Function run codecs, validation and charges for existing edit sizes. Keep exact corner contents out of recipe closure records. No new closure encoding or save format.
- **Phase & ordering:** 1, independent of MAT-3
- **Depends on:** MAT-2
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** Valid records fit. Corrupt records and exceptional recipe work fail closed.

### MAT-5. Carry exact cells through native reads and copies

> **Readiness note from PR #988.** Specify how staged answers with four
> partial corners fit the service charge. Measure direct and preparing
> hosts against [WaitingFootprint](../../packages/terrain-runtime/test/Test/TerrainRuntime/WaitingFootprint.hs).
> Today's cell bounds are 256 and 280 bytes and surface bounds are 312 and
> 344 bytes respectively, within the 384-byte reservation. The manager's
> estimate of 450–500 bytes for an exceptional answer is unmeasured.
> Use compact storage or explicitly fund the additional retention before
> admitting such reads. Preserve ordinary bounds. For any slice changing a
> type held by a waiting record, run the terrain-runtime tests matching
> `A staged read's record`.

- **Outcome:** Pinned reads, reload, regional copies and surfaces agree.
- **Scope / Out of scope:** Function reads, holds, scratch, regional copies and funding for exceptional column and staged answers. No new writers.
- **Phase & ordering:** 1, critical path
- **Depends on:** MAT-3, MAT-4
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** Equal-version answers agree across cache loss within funded bounds.

### MAT-6. Admit sparse replacements and retain exact receipts

- **Outcome:** Native clients of function arenas can opt in and edit one or two cells safely.
- **Scope / Out of scope:** Profiles, service staging, receipts and recovery. No larger group.
- **Phase & ordering:** 1, critical path
- **Depends on:** MAT-5
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** A fill-only change survives reload and distinguishes replay from conflict.

### MAT-7. Expose exact corner reads and edits to Lua

- **Outcome:** Scripts attached to function arenas can inspect and replace sparse cells under the native receipt contract.
- **Scope / Out of scope:** Schemas, regional decoder, copied-value bounds and adapter. No game rules.
- **Phase & ordering:** 1, independent of MAT-8
- **Depends on:** MAT-6
- **Relevant decisions & open questions:** D-1, D-4
- **Acceptance signals:** Native and Lua values agree within the existing VM profile.

### MAT-8. Bound a three-cell candidate and its resource demands

- **Outcome:** One pure candidate covers the strike under validated host limits.
- **Scope / Out of scope:** Function changes, discovery, region and chunk demands and residency reserves. Keep recipe edits and closure limits unchanged. Service stays capped at two.
- **Phase & ordering:** 2, critical path
- **Depends on:** MAT-6
- **Relevant decisions & open questions:** D-2, D-3, D-4
- **Acceptance signals:** The complete candidate fits funded profiles and oversize requests have no effect.

### MAT-9A. Bound and encode private three-cell work

- **Outcome:** The store can represent a function triple and its progress under existing page limits.
- **Scope / Out of scope:** Size and validate the function request, root copy, keys, cursor and work records. Prove transaction feasibility. No recipe closure changes or planner activation.
- **Phase & ordering:** 2, critical path
- **Depends on:** MAT-8
- **Relevant decisions & open questions:** D-1, D-2, D-3, D-4
- **Acceptance signals:** The widest request and its minimal work unit fit all charged bounds.

### MAT-9B. Prepare a three-cell store candidate privately

- **Outcome:** A bounded private build can publish or abandon the entire function delta.
- **Scope / Out of scope:** Function planner, chunk lifetimes, private publication and reclamation. No recipe sealing build for triples or public admission.
- **Phase & ordering:** 2, critical path
- **Depends on:** MAT-9A
- **Relevant decisions & open questions:** D-1, D-2, D-3, D-4
- **Acceptance signals:** Old pins remain coherent and the candidate fits validated transaction ceilings.

### MAT-10. Commit one native replacement across three regions

- **Outcome:** One native operation on function ground settles all three cells and owns one receipt.
- **Scope / Out of scope:** Admission, retained extension, region demands, publication and recovery. No Lua changes.
- **Phase & ordering:** 2, critical path
- **Depends on:** MAT-9B
- **Relevant decisions & open questions:** D-2, D-3, D-4
- **Acceptance signals:** The strike commits whole or leaves no debit and no receipt.

### MAT-11. Qualify the strike and recovery from Lua

- **Outcome:** Lua can submit the same function-ground strike and recover a native receipt.
- **Scope / Out of scope:** Adapter limits and shared recovery fixture. Consumer adoption stays separate.
- **Phase & ordering:** 2, critical path
- **Depends on:** MAT-7, MAT-10
- **Relevant decisions & open questions:** D-2, D-3, D-4
- **Acceptance signals:** Both endpoints agree on the exact result, refusal and retained identity.
