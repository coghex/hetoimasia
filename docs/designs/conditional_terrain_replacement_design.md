# Conditional terrain replacement

Design state: `ready for issue processing`

## Processing status

An unchecked entry awaits filing. A checked entry names its issue.

- [x] EPIC. Replace observed terrain cells together in a live arena — [#777]
- [x] PLACE-1. Resolve exact replacement cells across source boundaries — [#778]
- [x] PLACE-4. Bound and acknowledge arena edit receipts — [#781]
- [x] PLACE-7. Stage locally certified replacements — [#788]
- [x] PLACE-3. Store and reload exact terrain for Part 1 — [#780, amendment pending]
- [x] PLACE-5. Publish conditional cell replacements in one settlement — [#782]
- [x] PLACE-6. Expose replacement and receipt acknowledgment to Lua — [#783]
- [x] PLACE-2. Preserve discovered void when terrain closes a passage — [#779, parked]
- [x] PLACE-8. Store and resume a closure from private records — [#789]
- [x] PLACE-9. Settle sealing placements through the existing replacement API — [#790]

## Epic contract

A caller can replace one or two observed cells in a single arena. Source loss and destination output settle together, including across region boundaries. The application owns recipes, fractional credits, destination and capacity policy, visuals and cross-session recovery. Delivery follows #772.

## Current state

At `b97a8e96`, [the narrowing arc](live_corner_mutation_design.md) has delivered tagged replacements through #770. Its single-cell native and Lua work is tracked by #771 and #772. The [terrain model](../../packages/terrain/README.md#discovery-and-knowledge) resolves a mask against the source material, skips source-air gaps in surface scans and can only join voids. Filling one cell can divide an entire source component. The [runtime](../../packages/terrain-runtime/README.md) stages private pages before publishing roots and settling the request together in STM. Its store survives eviction and ends with the arena.

## Decisions

Owner sign-off for Q-1 through Q-3 was relayed by the manager on 2026-11-28 in `#het-ws-place`, message `shh94ygvxvwfd3682st4crjs92`.

### D-1. Replace exact observed cells (resolves Q-1)

One or two distinct positions each carry their observed and final `Cell`. Air and every valid material and tagged shape in the arena's existing palette are supported. Side 0 and corner 15 are distinct observations. Entry order has no meaning. Existing removal and narrowing keep their contracts. A separate placement verb would still need a way to compose with source edits.

### D-2. Commit the exchange and its receipt together (resolves Q-2)

A fresh request must match its arena incarnation, observed content revision and every observed cell. One changed pair advances content once. The arena owner prepares the final terrain, discovery, resident patches and receipt, then publishes them with the successful settlement in one decision. A retry with the same operation ID and identical request returns the original receipt through subsequent edits and eviction, until acknowledged.

Per the manager's bound, reserve a small fixed-size receipt table per arena and charge its entire space up front. Each slot fits one operation ID, its exact bounded request and its receipt. A new ID needs a free slot. Replay and acknowledgment work when the table is full. Failed or cancelled work releases its reservation. Acknowledgment releases the slot, the caller retires the ID, and the arena releases the table at close.

The application first makes its terrain intent and any fractional credit recoverable together under a stable operation ID. It records the settled outcome before acknowledging the receipt. Recovery in the same arena retries an uncertain submission. Across arena destruction it uses its own consistent checkpoint and log to rebuild the logical operation and credit together, translating incarnation-bound observations for the restored state. A failed comparison earns no credit. A stale result alone cannot prove a previous commit. The engine owns no cross-session journal.

### D-3. Keep discovered void when connectivity splits (resolves Q-3)

Surviving previously known void remains known on both sides of a closure. Filled volume has no void knowledge. New void becomes known only through current discovery, and solid exposure follows the resulting geometry. Form connections from positive-area openings in the final cells. Split affected source and edited components and revalidate pending work against current portals before it can spread knowledge. At publication no query may follow a severed connection. Account for the work and storage needed for a cut through a large component. A failed preparation leaves the prior version readable.

## Public contract

Haskell `replaceAt` and its host endpoint form `replaceWith` take a lease, operation ID, observed incarnation and content revision, and the entries. Success returns the ID, incarnation, committed revision and changed flag. Provide acknowledgment by lease and ID, separate from retiring a pending request. The stock Lua binding exposes replacement and acknowledgment through the shared arena authority and ordinary request lifecycle. Exact integer IDs must round-trip in both languages. The staged-effect query lets a host distinguish revision advancement from replay, unchanged success and stale settlement to the extent needed for eligibility.

| Condition | Outcome |
| --- | --- |
| Malformed cell, unknown target material, invalid ID, empty or oversized request, duplicate position | Invalid input |
| Retained ID with the same request, including reordered positions | Original receipt, even if current content differs |
| Retained ID with different input | Identity conflict |
| Fresh ID with a stale incarnation, revision or observed cell | Stale, with neither cell changed |
| Fresh, matched Part 1 request that fails the local detour test | `MaySeal`. Both cells and all receipts stay intact. |
| All comparisons pass and the placement is admitted | One receipt. Content advances if either cell changed |
| No free slot for a fresh ID | Capacity refusal, retryable after acknowledgment |
| Cancellation, closure, authority, storage or host failure wins before publication | Applicable failure with prior terrain and committed receipts intact |
| Success wins before cancellation or reply loss | Both final cells and their receipt are committed |

## Reads and storage

Store disjoint final-cell runs carrying air or explicit palette material and tagged shape. At a level equal to its source the override may be omitted. Point lookup uses the containing run or source. Column and surface scans merge source and override boundaries to find solids inside source-air gaps. Version the private pages. Validate material indices, tags and extents. Bound alternating payloads, split records, two-region staging, halos, pins and packed copies under the existing allowances.

A regional copy pins terrain and knowledge at one committed version and preserves availability states. Held snapshots keep their old answers. Fresh render, pick and navigation inputs use the new material, shape and knowledge, including neighbours whose exposure changed and distant connectivity changes. A displayed pick retains its displayed revision. Reload reconstructs the same facts and pending discovery. Existing [2D catalog](../../packages/terrain-render-2d/README.md) support still defines which shapes it can draw.

## Delivery plan

The original slices and the [signed closure amendment](#connectivity-after-a-closure) are below. The [two-part delivery plan](#placement-in-two-parts) supersedes their issue order and assigns the remaining work.

### PLACE-1. Resolve exact replacement cells across source boundaries

Depends on #772. Deliver D-1's pure overlay and queries. Check a solid high in source air, changed material, exact side and corner identities, and restored source cells. Preserve existing public readers or migrate their callers in the same PR.

### PLACE-2. Preserve discovered void when terrain closes a passage

Depends on PLACE-1. Deliver D-3's split-capable discovery candidates, identities and bounded work. Exercise a severed source component, sealed unknown space, pending discovery and a later reopening. Inspect both chambers and exposed solids.

### PLACE-3. Store and reload exact terrain and split discovery records

Depends on PLACE-1 and PLACE-2. Version the private store and regional encoding together with their readers, including native and Lua regional copies. Check alternating payloads, halos, capacity refusal, corrupt pages, pinned versions and restored discovery against the pure result. No cross-session format migration.

### PLACE-4. Bound and acknowledge arena edit receipts

Depends on #772 and can proceed independently of PLACE-1 through PLACE-3. Deliver D-2's fixed table, exact request matching, acknowledgment and lifecycle to the native settlement path. Check a full table, replay with reversed positions, conflicting ID, failed reservation, eviction and acknowledgment. A slot carries its original result until acknowledged.

### PLACE-5. Publish conditional cell replacements in one settlement

Depends on PLACE-3 and PLACE-4. Expose D-1 through D-3 in the live owner. Compare a cross-region pair under stale destination, storage failure, both cancellation outcomes and reply loss followed by replay after a later edit. Check fresh cell, surface, view, regional and reloaded answers against a held older snapshot. Document the application checkpoint/log boundary with an example that recovers a source change and fractional credit exactly once.

### PLACE-6. Expose replacement and receipt acknowledgment to Lua

Depends on PLACE-5. In one shared arena, compare native and Lua submissions, replies, stale picks, replay and acknowledgment. Keep the existing Lua narrowing and regional cell schemas usable.

Use headless outcome checks with causal gates. Run each selected check once and investigate a test problem for at most two iterations. Tests impose no gameplay-irrelevant order or timing.

## Connectivity after a closure

At `8660aee6`, #778 supplies exact final cells and #781 supplies receipts. The merged discovery code still joins classes. PR #787 attempted to undo their joins. Its second review found both halves of a known tunnel still had one identity and an untouched level could lose knowledge when its storage run split. D-3 requires both the partition and the knowledge of each part to be correct. [First review](https://github.com/coghex/hetoimasia/pull/787#issuecomment-7244729399) · [Second review](https://github.com/coghex/hetoimasia/pull/787#issuecomment-7246487427)

### Rebuild the affected spaces

1. Pin the old version, sort the entries before any lookup, and resolve all final cells together. Use this rule whenever any cell adds positive-volume solid, including a reshape that also opens space. Start with the changed cells. Include their entire old geometric void components and the old component of every neighbour that has a positive-area opening to a changed cell in the final terrain. Walk actual old portals, including paths through edited terrain and nonresident regions. This is a closed boundary for the calculation. Any final path leaving a changed cell first enters another changed cell or one of those old components. Every subsequent edge between untouched cells already existed. A distant bypass is therefore inside the calculation, even when the two edits are in different regions. An open upper face seeds sky knowledge without creating a shortcut between separate top openings.
2. Partition this domain by the positive-area face openings in the final terrain. Use the source compiler's uniform boxes, portal directions and free coordinate parameters, refined at overlay ends, attachment faces and old knowledge boundaries. An air shaft is an interval. Repeated ramps with closed bottoms keep separate levels unless a final path joins them. Range lookup must find faces and edits inside a long box. A common refinement of pinned and final geometry gives each piece its old and final address in one traversal.
3. Give each final connected component a class in the candidate. It is known if it reaches the upper boundary or contains positive-volume overlap with old known void. Evaluate overlap in the same cell using the actual old and final shapes. Widening can add known volume. Filling part of a known cell contributes no gain from that cell. Advance knowledge once exactly when the final known volume contains positive volume outside the old known set. Derive solid exposure from the final known void and final surfaces. Discovery completes within the rebuilt domain at publication. Consume its covered obligations, retain disjoint pending work, and inspect any resumed face against current geometry. A missing input suspends the private calculation.
4. Resolve membership by live spatial piece and retained class identity. Assign a fresh, non-wrapping incarnation-local identity to each rebuilt class, using coordinate parameters for repeated families. Every edit path, including ordinary removal extending an air run, resolves current live membership. A retired identity can answer only against its pinned old version. A solid has no void class. A whole-source query can report several surviving parts or none. Its known predicate requires at least one survivor and all survivors known, and its boundary enumerates current known parts. Point and regional answers agree at each cell. Two separated chambers may both be known and still have different classes.

### Cost and lifetime

Enumerate ordered structural records through charged cursors. One conservative bound uses the common cuts on each axis, including explicit old class/knowledge exceptions and both edit positions. For input size `S` and interval counts `X,Y,Z`, the common grid has at most `B = X·Y·Z` boxes and at most `3B` internal face pairs. Count cuts, index scans and solid boxes inspected in this bound, including any arena-wide directory scan used to locate inputs. Use wide arithmetic. A coordinate interval or an uninstantiated family counts once regardless of span. Resolve old reachability and final classes on this grid with the compiler's parameter rules, ordered lookups and union by size. Sorting cuts and traversing the two graphs takes `O((S+B) log(2+S+B))` record operations, including private writes. Join old knowledge to final pieces by common-box address. Working records on private backing take `O(S+B)` space. This is a worst case for an edit whose reachable space can span the arena.

The arena owner stages those records in bounded private store steps. A cursor can stop between records, including partway through a root lookup or an index build. Count cursor, frontier, labels, index and retirement writes against the same allowance. A step with a completed prefix checkpoints it privately. With no room for its first primitive it reports the actual needed and available amounts. Backing space, old-version pins and reclamation use the ordinary store allowance. Exhaustion or cancellation discards the private candidate and leaves the base and its obligations readable. Long cuts can require many steps before one publication.

| Per-step charge | Derivation at the current format bounds |
| --- | --- |
| Writes and plan window | For `w` record writes at height 8, budget `17w+69` written pages and `30w+64` window pages. The window needs `(30w+65) × 4,288 + (17w+69) × 256` B including probes and read residue. Ten writes need 239 pages and 1,626,304 B. Eleven need 1,759,296 B. Round the ten-write need to 64 KiB and retain **1,638,400 B** and the **256-page** cap. |
| RAM | At ten writes, 198 retained read facts and the rounded full window, the existing store charge is 4,750,300 B. Budget an additional **32,768 B total** for all live rebuild buffers, cursors and added root/control state across that step. Page larger frontiers to private backing and charge simultaneously held old and new state. The sum is **4,783,068 B**, rounding to **4,784,128 B** with 1,060 B spare. |

These figures constrain the encoding and scheduling. They require the existing 8-level trees and 64-byte key/value maxima, bounded read facts, and one private writer. Split larger descriptors into charged records. Include private roots in allocator proofs and account for held reader controls and all live copies. PLACE-3 must establish that its smallest progress step and final root switch fit, including populated pins, cleanup and a one-step-down check on both derived ceilings. If the codec or live-state account exceeds the figures, return the measured or derived shortfall for an owner decision before changing a limit. [Store derivation](https://github.com/coghex/hetoimasia/issues/779#issuecomment-7245787588) · [Approved ceilings](https://github.com/coghex/hetoimasia/issues/779#issuecomment-7245808189)

Persist the current exact overlay, spatial membership and class knowledge (including family parameters), the identity allocator, authority and outstanding discovery under one versioned root. Unaffected source families can remain implicit. Current spatial directories describe the terrain at this version. Replay uses only that version's records and immutable source. Validate extents, membership, live targets and identity ranges, including the next unused identity. Private build roots and their cursors live only until commit or abort. Reclaim superseded records when the last pin releases. The session holds a bounded charged cache. No chronological join log or session-wide heap map is needed.

### Closure decisions

The owner delegated Q-4 through Q-6 to the Hetoimasia manager, who signed off A, A, A and the slice dispositions on 2026-11-28 in `#het-ws-place`, message `d33bmncwn2zfwfuvux5a2e3bww`, request `user-het-ws-place-20261128`.

- **D-4. Complete discovery at publication (resolves Q-4).** Publish the exact final partition and complete discovery from surviving known volume and sky throughout the affected domain. This can settle previously pending discovery there earlier. The alternative publishes retained knowledge first and propagates it in later batches, requiring a distinct pending-knowledge representation for an already connected class.
- **D-5. Prepare large closures in private steps (resolves Q-5).** Use resumable private preparation under the existing three ceilings, with store-capacity refusal if private backing cannot be reserved. The alternative is one bounded store transaction, which can permanently refuse a valid tunnel cut solely because its result exceeds one transaction. At 40 distinct changed membership records, even the output alone exceeds the ten-write step.
- **D-6. Store live membership per version (resolves Q-6).** Withdraw the per-union edge record, extra ordinary join reads/writes and interim in-memory exception from the PLACE-2 and PLACE-3 amendments. Keep the fresh-identity guarantee through live versioned membership. Keeping join history as well would require a second persisted, accounted index with no role in this calculation. [PLACE-2 amendments](https://github.com/coghex/hetoimasia/issues/779#issuecomment-7245662146) · [PLACE-3 amendments](https://github.com/coghex/hetoimasia/issues/780#issuecomment-7245809668)

### Signed slice dispositions

| Slice | Independently mergeable outcome |
| --- | --- |
| PLACE-2, #779, after #778 | Deliver the pure resumable rebuild, live identities, logical replay and point/region agreement through a separate replacement staging entry. Keep ordinary no-replacement provider reads and budgets. An in-memory test provider exercises the complete model. No existing store caller emits the new records at this stage. |
| PLACE-3, #780, after #779 | Deliver the private paged builder, versioned codec, accounting, validation and reclamation together with regional readers. Stage and reload through the store before exposing public replacement. Include the first replacement after ordinary edit history. Amend both provenance mandates and supersede the stopped implementation's README descriptions with each delivered slice. |
| PLACE-5, #782, after #780 and merged #781 | Retain the public contract. Add the multi-step preparation to cancellation, stale-base restaging and atomic root/receipt settlement. Verify a held snapshot across private checkpoints and the final switch. |
| PLACE-6, #783, after #782 | Existing scope and dependency suffice. Lua observes the same settlement, replay and acknowledgment as native callers. |

For Part 2, compare small histories with an independent cell flood and exact old/final volume overlap. Include a distant bypass, both known and unknown tunnel halves, a formerly edited source ramp, an untouched run suffix, a closed then re-carved singleton, a partial fill and a disjoint reshape. A complete provider and adequate backing must stage every valid changed request. Compare identities by their partition, knowledge revisions, exposure and pending work before and after reload. Scale the same cases to a long shaft and a many-piece cut to exercise private continuation and accounting. Each applicable headless selection runs once.

## Placement in two parts

**D-7. Ship non-sealing placement first.** Part 1 delivers the native and Lua exchange for placements the engine can prove leave spaces connected. Part 2 adds sealing with explored-space preservation. D-4 through D-6 govern Part 2. The [parked branch and solver handoff](https://github.com/coghex/hetoimasia/pull/787#issuecomment-7258852607) are the starting point for Part 2.

### Widdershins’ first playtest (042)

Part 1 serves this playtest. Spoil piles grow beside the acolyte on flat, known support. Until a pile fills, only the source corner changes and the game records fractional credit. When the pile fills, its destination changes from air to one full solid cell. Widdershins expects this exchange to succeed in an open yard and accepts a conservative refusal in a sole doorway or one-cell-wide tunnel. It has no measured sealing rate yet. The native endpoint is enough to start integration at PLACE-5.

The signed one- or two-cell contract covers both cases. A fresh request must match the arena incarnation, content revision and exact observed cells. When a pile fills, the source edit and full destination settle together, including across a region boundary. The game can replay the same operation ID and acknowledges its receipt after durably recording the credits.

### D-8. Use the local detour rule (resolves Q-7)

The owner chose option A on 2026-11-29 in the manager pane, relayed in `#het-ws-place` message `wes7zfhx87q32g27jhj7476yxa`. Part 1 accepts a detour visible within one cell of the request and returns `MaySeal` when it cannot certify one.

A freestanding wall block or a floor tile over solid ground usually leaves a route around it. Plugging a one-cell-wide tunnel between two chambers fails. So does closing one of two doorways when the other doorway lies outside the inspected area. A partial ramp can pass even in a narrow passage if its remaining openings still connect both sides. Closing the last opening to the sky over surviving void also fails.

**Non-sealing test.** A source-only narrowing or removal that only adds void always passes the non-sealing check. Every old path still exists. For a request that adds solid, pin one version and take the union of the two clipped 3 × 3 × 3 neighbourhoods (one for a single entry). Resolve the whole request in that window twice, before and after both entries. Its graph has one vertex per connected cell void, at most one per cell in the supported catalog. Join across a face only for positive-area intersection of opposite portal polygons. Edge or point contact cannot carry a path. Mark top-world openings as reaching sky. Each opening marks its own component.

For each old connected component in the window, mark every final vertex sharing positive **volume** with it in the same cell. All its marks must lie in one final component. If the old component reached sky and has marks, that final component must also reach sky within the window. An old void filled completely with no surviving volume has no marks. Evaluate partial masks from exact catalog geometry, including reshapes that add and remove solid. Apply the same rule to a pair sharing a face. Two independent checks against the old terrain could each count a doorway the other entry closes.

Every old path through the changed cells enters or leaves the window through unchanged cells, or ends at surviving volume inside. Those endpoints are marks of the same old window component. The test supplies a final path between them. Outside segments are unchanged. Splicing the paths proves the claim for the whole arena, including nonresident regions. A distant detour can only make this test overly conservative.

On a fresh, matched request that fails the test, return the distinct typed result `MaySeal` (Lua `may_seal`). Stale observations and storage failures retain their own outcomes. Neither entry stages. Terrain, knowledge, obligations, revisions and retained receipts keep their old values, and any fresh reservation is released with settlement. Missing input uses the ordinary fetch/integrity path. A retained identical request still replays before comparison or this test. Widdershins credits nothing for a refused exchange and can try another neighbour or pause.

### Knowledge and replay

Both points resolve against the same base. A surviving void keeps its old forest node, including a known singleton. A newly opened void with no positive-volume overlap starts with a fresh implicit unknown node. Use the non-wrapping content revision and canonical entry position to name its birth. A full solid has no void. Advance knowledge once for positive newly known volume. A partial fill or a material change alone gives no gain. A widening of a known ramp can gain volume even with the same top opening. Keep ordinary queued discovery for new face connections and sky. Each inspection uses current geometry, including when an older obligation now sees solid or restored source. Outstanding work elsewhere keeps its identity and progress.

The Part 1 replay format extends the existing terrain run value with the exact palette cell and, where needed, its forest-node origin. Old run fragments retain their original air node or per-level mask rule. Coalesce only when both cell payload and node rule agree. Drop an override at source equality only if implicit lookup also gives the right node. Ordinary removal and narrowing after replacement use the same origin rule, including on reopening a filled cell. These are run values, forest links and face obligations under the committed header. There is no component rebuild, spatial membership index, cut or piece record, or private preparation state in Part 1. Point, regional and reload readers must resolve the same node and derive exposure from the final face geometry.

### One ordinary transaction

Budget the **joint final edit of at most two points**. Replacing a level changes at most three run keys (split one run in three, or coalesce through both neighbours). Compute one diff per column so a shared run cannot regain a fragment removed by the other entry. At most one new face obligation per changed point and no eager face unions give at most **eight record writes**. The header travels with the roots and the receipt slot is already charged. Discovery joins use their existing later transactions.

The certificate takes at most 54 cell lookups and 162 internal neighbour pairs per graph. The immutable catalog supplies portal and volume relations. At most two old roots need knowledge lookups (65 reads each). Four flanking run probes and up to eight old-key confirmations bring the total to **196 read facts**, within 198. Neither arena size nor run height enters this count. At height eight, the signed store rule gives `17w + 69` pages written and `(30w + 65) × 4,288 + (17w + 69) × 256` window bytes. At eight writes this is **205 pages and 1,360,320 B**, within 256 pages and 1,638,400 B.

Use the signed upper charge at ten writes and 198 facts, **4,750,300 B** including the full window. For both geometries, packed cell tags, portal masks and component labels fit in 54 fixed 64-byte rows (3,456 B). A queue of 54 byte indices and per-component mark and sky arrays fit in another 512 B. Reuse that scratch during the two floods. The 32,768 B allowance covers these buffers together with new codec/control state and live copies. The resulting ceiling is **4,783,068 B**, within 4,784,128 B. These are design bounds. PLACE-3 must substantiate value widths, simultaneous buffers, populated pins and admission at the supported configuration. Existing same-version read checkpoints can fetch data for one transaction. A failure to fit must return to the manager with the shortfall.

### Issue order

| Order | Independently mergeable result |
| --- | --- |
| Already merged | PLACE-1 (#778) supplies exact geometry. PLACE-4 (#781) supplies the receipt table. |
| Part 1 · PLACE-7, new, after #778 | Deliver the pure certificate, exact runs, ordinary discovery and logical replay. The old store continues to serve its ordinary edits. |
| Part 1 · PLACE-3, amend #780, after PLACE-7 | Version exact runs, store planning and regional readers together. Prove the ordinary transaction and reload bounds. Move private builder and closure codec work to PLACE-8. |
| Part 1 · PLACE-5, amend #782, after #780 and #781 | Publish the certified pair and receipt atomically. Compare again after stale restaging. Deliver typed refusal, cancellation, held snapshots and application recovery. Move multi-step settlement to PLACE-9. |
| Part 1 · PLACE-6, amend #783, after #782 | Expose the same success, refusal, replay and acknowledgment to Lua. Retain native/Lua parity across eviction. |
| Part 2 · PLACE-2, retain #779 and PR #787 | Reconcile the parked pure model at `5427f83c` with PLACE-7 and fix the open partition, membership, query and structural-cost findings. Preserve the Part 1 fast path. |
| Part 2 · PLACE-8, new, after #779 and #780 | Store and resume the D-5 preparation from addressable records after discarding its heap state. Deliver D-6 validation, accounting, pins and reclamation. |
| Part 2 · PLACE-9, new, after PLACE-8 and #782/#783 | Enable sealing on the existing native/Lua request. Publish the rebuilt roots, knowledge and receipt in one settlement and exercise cancellation across private checkpoints. |

**Playtest acceptance.** In an open flat yard, first narrow or remove the source for fractional-only output. Then let a pile reach one full cell across a region boundary. The source change and full destination commit together. Replaying the ID returns the original receipt and the game records the credit once before acknowledgment. Put the same exchange in the sole open doorway between two spaces. It returns `MaySeal`, leaves the source corner, destination, discovery and receipts intact, and earns zero credit.

**Acceptance.** Compare actual outcomes with an independent finite flood for both request orders, including a paired doorway, a remote bypass, face contact of zero area and a partial fill of a known ramp. Carry histories through eviction, reload and ordinary edits. Check a known size-one root, a filled then re-carved singleton, an untouched suffix, stacked ramps with distinct voids, a joint restoration in one run, pending work and old/fresh exposure at each face. A refusal preserves the whole base and all receipts. The Part 2 oracle also checks exact class sets including empty, and current boundaries split wherever their neighbours differ. Run each selected headless check once. [Review rounds 2–7 and handoff](https://github.com/coghex/hetoimasia/pull/787#issuecomment-7246487427)
