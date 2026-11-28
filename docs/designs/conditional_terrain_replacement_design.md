# Conditional terrain replacement

Design state: `ready for issue processing`

## Processing status

An unchecked entry awaits filing. A checked entry names its issue.

- [x] EPIC. Replace observed terrain cells together in a live arena — [#777]
- [x] PLACE-1. Resolve exact replacement cells across source boundaries — [#778]
- [x] PLACE-2. Preserve discovered void when terrain closes a passage — [#779]
- [x] PLACE-3. Store and reload exact terrain and split discovery records — [#780]
- [x] PLACE-4. Bound and acknowledge arena edit receipts — [#781]
- [x] PLACE-5. Publish conditional cell replacements in one settlement — [#782]
- [x] PLACE-6. Expose replacement and receipt acknowledgment to Lua — [#783]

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
| All comparisons pass | One receipt. Content advances if either cell changed |
| No free slot for a fresh ID | Capacity refusal, retryable after acknowledgment |
| Cancellation, closure, authority, storage or host failure wins before publication | Applicable failure with prior terrain and committed receipts intact |
| Success wins before cancellation or reply loss | Both final cells and their receipt are committed |

## Reads and storage

Store disjoint final-cell runs carrying air or explicit palette material and tagged shape. At a level equal to its source the override may be omitted. Point lookup uses the containing run or source. Column and surface scans merge source and override boundaries to find solids inside source-air gaps. Version the private pages. Validate material indices, tags and extents. Bound alternating payloads, split records, two-region staging, halos, pins and packed copies under the existing allowances.

A regional copy pins terrain and knowledge at one committed version and preserves availability states. Held snapshots keep their old answers. Fresh render, pick and navigation inputs use the new material, shape and knowledge, including neighbours whose exposure changed and distant connectivity changes. A displayed pick retains its displayed revision. Reload reconstructs the same facts and pending discovery. Existing [2D catalog](../../packages/terrain-render-2d/README.md) support still defines which shapes it can draw.

## Delivery plan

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
