# Hetoimasia manager backlog

Updated 16 December 2026 to reflect current priorities, retired items, and upcoming Widdershins engine dependencies. Do not start new design or implementation work from this file without explicit owner authorization.

## 1. Active critical path · WGS-13 (`#905` / PR `#908`)

- **Current blocker:** `#905` (`WGS-13`, PR `#908`) is paused after review round 25 (`fd0966738`) awaiting the owner's `905-r26` decision (`IC / ID / IE / IF`).
- **Why it comes first:** `WGS-19` (`#890`) and `WGS-20` (`#912`) have merged; **`#905` is the sole remaining WGS blocker holding back both `EQ-2` (`#900`) and `WGS-26`**.
- **After `#905` merges:** Unblock `EQ-2` (`#900` equal-quarter geometry switch, `het-designer-20`) and resume remaining `WGS` slices (`WGS-26`, `WGS-5`, `WGS-10`, `WGS-6`, `WGS-7`, `WGS-11`, `het-designer-19`).

## 2. Equal-quarter terrain (`#900` · `EQ-2`, `EQ-3`)

- Design: [docs/designs/equal_quarter_terrain_design.md](docs/designs/equal_quarter_terrain_design.md) (`153f63d75d`). `EQ-1` (`#901` / PR `#902`) is merged.
- **Unchanged single-material geometry contract:** Keep `#900` strictly 1 material per cell with the 15-shape single-surface equal-quarter catalog. Do **not** split 3D convex polytopes by material.
- Once `EQ-2` and `EQ-3` land, hand off the merged SHA to `ws-manager` for Widdershins `087` qualification.

## 3. Queued milestone · The First Expedition (`H1`, `H2`)

- **Approved private specifications:** `~/work/Overview/Analysis/first-expedition/H1.md` (terrain requests & readiness) and `~/work/Overview/Analysis/first-expedition/H2.md` (committed edits, eviction & recovery evidence), approved by Gemini 4 Neon on 15 December 2026 (`~/work/Overview/Analysis/expedition-spec-reviews.nYQB8s/record.md`).
- **No speculative engine changes:** Widdershins will first qualify `H1` and `H2` on a flat constant test source against its adopted pin `0bf76a266`. Request engine work only for demonstrated gaps.
- **Resolved decision cross-link (`knowledge-d13-v9`):** First Expedition decides that camera panning/cutaway never generates simulation terrain, activates regions, or grants gameplay vision (`~/work/Overview/Analysis/first-expedition.md`). Close `knowledge-d13-v9` in the Decision Inbox once confirmed with the owner.

## 4. Upcoming Widdershins terrain & spoil redesign (after `#900`)

- **Owner direction (16 December 2026):** `~/work/widdershins/docs/terrain/corner-materials-and-piling.md`.
- **Retired:** Widdershins `086` matching-slope fill and all stacked-strata / placement-order / layer-settling / fixed-cut mixed-material proposals.
- **Two engine capabilities to expect from `ws-manager` when authorized:**
  1. **Multi-cell atomic `replaceAt` (`≥ 3` cells):** Aligns with [docs/designs/terrain_falling_groups_design.md](docs/designs/terrain_falling_groups_design.md) (`FALL-1` / `FALL-2`, `≥ 4` cells) so a single granite strike can atomically commit `Source + Destination 1 + Destination 2`.
  2. **Sparse per-corner `(MaterialId, Amount)` cell attributes:** Preserve the 17-bit packed fast path for all world-generated and homogeneous full-density cells, keep the 15-shape single-surface geometry untouched (zero 3D polytope splitting), and store per-corner `(MaterialId, Amount)` (`1/16..4/16`) only on rare mixed or partial cells across receipts, eviction/reload, storage pages, and Lua reads.

## Completed / retired

- **Sample a freshly rendered colour target on the GPU (Widdershins `069`):** Completed and merged on 9 December 2026 via `#867` / PR `#868` (`copyTargetToTexture`, pin `0bf76a266`); verified and landed in Widdershins `069`.
