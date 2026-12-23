# Hetoimasia manager backlog

Updated 22 December 2026 after the guide review at `49f7ee5fd`. Do not start new design or implementation work from this file without explicit owner authorization.

## 1. The First Expedition (`H1`, `H2`)

- **Approved private specifications:** `~/work/Overview/Analysis/first-expedition/H1.md` (terrain requests & readiness) and `~/work/Overview/Analysis/first-expedition/H2.md` (committed edits, eviction & recovery evidence), approved by Gemini 4 Neon on 15 December 2026 (`~/work/Overview/Analysis/expedition-spec-reviews.nYQB8s/record.md`).
- **Now (owner `LJ`, 20 December 2026):** the engine work is in master. Widdershins qualifies `H1` and `H2` on flat ground at hetoimasia `93105e877` (the old pin `0bf76a266` predates the split), then redesigns from there. Request engine work only for demonstrated gaps.
- **Knowledge rule (owner `IJ`, 19 December 2026):** game rules use simulation-tick knowledge only; camera-loaded terrain is display only. Camera panning never grants gameplay vision. Before a game rule uses knowledge, a scene has to show that this holds while the camera pans.

## 2. Widdershins terrain & spoil redesign

- **Owner direction (16 December 2026):** `~/work/widdershins/docs/terrain/corner-materials-and-piling.md`.
- **Retired:** Widdershins `086` matching-slope fill and all stacked-strata / placement-order / layer-settling / fixed-cut mixed-material proposals.
- **The engine's part is delivered (`#986`, 22 December 2026):**
  - One edit changes up to three cells, the source included, or none of them, also across regions. This holds on function arenas that opt in and are funded for it; everywhere else the most is two cells.
  - A raised corner can hold its own material and be full or partly filled (levels 1 to 15; the game decides what a level means). Only cells that use this cost more.
  - Recipe terrain gets no new features (owner `MG`). It stays for predefined playtest layouts and a future testing arena.
  - Units, piling and settling are Widdershins rules.
- **Next:** Widdershins `106` checks its scenes. After that the engine deletes the design document (owner `ML`).

## 3. Engine follow-ups

- **Copies of function terrain, second step (`#1033`, owner `NU`):** look a loaded region up instead of listing them all, and find a cell's part once per kind of place. With it goes one measurement of what slows loading as more is loaded; a larger fix returns to the owner.

## Completed / retired

- **Copies of function terrain planned by runs (`WGS-45`, owner `NP`):** `#1030`, PR `#1031`. A copy of 8 regions takes 205–215 ms of CPU instead of 532–575 ms. Owner `LF` stands: cave knowledge is equal for the same successfully staged chunks.
- **Guide review of 22 December (owner `NC`):** all four findings merged: `#1024` (PR `#1027`), `#1025` (PR `#1029`), `#1026` (PR `#1028`). An edit's memory charge stays an admission figure and the README states the measured extra (owner `NM`).
- **Shorter documentation (`#741`, owner `MU`):** documents and evidence went from 3,665,263 to 3,069,643 bytes; comments in PR `#1023`.
- **Follow-ups of the 20 December guide review:** `#967` (PR `#981`), where function arenas evaluate sky levels (`#979`, PR `#980`), the count and position assertions (`#983`, PR `#985`), terrain-measure retired (`#1016`, PR `#1017`).
- **World-generation split (`#841`):** every slice delivered, `WGS-45` last; its design document is retired (owner `NF`).
- **Equal-quarter terrain (`#900`):** closed 17 December 2026 (`EQ-1` `#901`, `EQ-2` `#915`, `EQ-3` `#918`); the merged SHA went to `ws-manager` for Widdershins `087`.
- **WGS-13 (`#905` / PR `#908`):** merged 17 December 2026.
- **Sample a freshly rendered colour target on the GPU (Widdershins `069`):** Completed and merged on 9 December 2026 via `#867` / PR `#868` (`copyTargetToTexture`, pin `0bf76a266`); verified and landed in Widdershins `069`.
