# Hetoimasia manager backlog

Updated 20 December 2026 after the world-generation split and the guide review at `8cc8676ee`. Do not start new design or implementation work from this file without explicit owner authorization.

## 1. The First Expedition (`H1`, `H2`)

- **Approved private specifications:** `~/work/Overview/Analysis/first-expedition/H1.md` (terrain requests & readiness) and `~/work/Overview/Analysis/first-expedition/H2.md` (committed edits, eviction & recovery evidence), approved by Gemini 4 Neon on 15 December 2026 (`~/work/Overview/Analysis/expedition-spec-reviews.nYQB8s/record.md`).
- **Now (owner `LJ`, 20 December 2026):** the engine work is in master. Widdershins qualifies `H1` and `H2` on flat ground at hetoimasia `93105e877` (the old pin `0bf76a266` predates the split), then redesigns from there. Request engine work only for demonstrated gaps.
- **Knowledge rule (owner `IJ`, 19 December 2026):** game rules use simulation-tick knowledge only; camera-loaded terrain is display only. Camera panning never grants gameplay vision.

## 2. Widdershins terrain & spoil redesign

- **Owner direction (16 December 2026):** `~/work/widdershins/docs/terrain/corner-materials-and-piling.md`.
- **Retired:** Widdershins `086` matching-slope fill and all stacked-strata / placement-order / layer-settling / fixed-cut mixed-material proposals.
- **Two engine capabilities to expect from `ws-manager` when authorized:**
  1. **Multi-cell atomic `replaceAt` (`≥ 3` cells):** today's replacement accepts at most two cells; [docs/designs/terrain_falling_groups_design.md](docs/designs/terrain_falling_groups_design.md) (`FALL-1` / `FALL-2`) explores `≥ 4`. When a real strike needs it, the owner chooses the bounded maximum and the failure semantics against a concrete consumer trace: one revision and receipt across regions, or refuse the whole request.
  2. **Sparse per-corner `(MaterialId, Amount)` cell attributes:** needs its own ownership, encoding, reload and Lua decision. Preserve the packed fast path for world-generated and homogeneous cells and `#900`'s one-material, 15-shape geometry. Amounts in 1/16 are Widdershins rules; the engine stores a generic sparse per-corner payload.

## 3. Engine follow-ups from the 20 December guide review

- `#841` closes on owner `LF`: cave knowledge is equal for the same successfully staged chunks. `WGS-45` stays deferred until a measurement shows the cell-by-cell regional plan is too slow.
- `#967` (flaky backed recovery example): investigate now (owner `LH`).
- GUIDE-2: document where function arenas evaluate sky levels (Haddock).
- Remove the remaining count and position assertions named by the guide (`Hardening`, `Backed/Fairness`, `Interleaving`).
- Decide `bench/Measure.hs` (terrain-measure) at the next cleanup: the guide recommends retiring it.

## Completed / retired

- **World-generation split (`#841`):** every slice delivered except deferred `WGS-45`; the last were WGS-11 (`#973` / PR `#976`) and the test-time trims `#969`, `#972`, `#975`.
- **Equal-quarter terrain (`#900`):** closed 17 December 2026 (`EQ-1` `#901`, `EQ-2` `#915`, `EQ-3` `#918`); the merged SHA went to `ws-manager` for Widdershins `087`.
- **WGS-13 (`#905` / PR `#908`):** merged 17 December 2026.
- **Sample a freshly rendered colour target on the GPU (Widdershins `069`):** Completed and merged on 9 December 2026 via `#867` / PR `#868` (`copyTargetToTexture`, pin `0bf76a266`); verified and landed in Widdershins `069`.
