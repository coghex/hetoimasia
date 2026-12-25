# Hetoimasia manager backlog

Updated 24 December 2026 at master `35ce1fb2f`. The guide has reviewed everything merged up to there ([report](docs/guide/2026-12-23T055158Z-35ce1fb.md), owner `PF`). Do not start new design or implementation work from this file without explicit owner authorization.

## 1. The First Expedition (`H1`, `H2`)

- **Approved private specifications:** `~/work/Overview/Analysis/first-expedition/H1.md` (terrain requests & readiness) and `~/work/Overview/Analysis/first-expedition/H2.md` (committed edits, eviction & recovery evidence), approved by Gemini 4 Neon on 15 December 2026 (`~/work/Overview/Analysis/expedition-spec-reviews.nYQB8s/record.md`).
- **Now (owner `LJ`, 20 December 2026):** the engine work is in master. Widdershins qualified `H1` and `H2` at hetoimasia `45322544b` (`#982`, PR `#984`) and, on flat ground, again at `35ce1fb2f` on 23 December 2026 with the scenes of its `106` (all six `H1` and five `H2` cases). It has asked for nothing more. Request engine work only for demonstrated gaps.
- **Knowledge rule (owner `IJ`, 19 December 2026):** game rules use simulation-tick knowledge only; camera-loaded terrain is display only. Camera panning never grants gameplay vision. Before a game rule uses knowledge, a scene has to show that this holds while the camera pans.

## 2. Widdershins terrain & spoil redesign

- **Owner direction (16 December 2026):** `~/work/widdershins/docs/terrain/corner-materials-and-piling.md`.
- **Retired:** Widdershins `086` matching-slope fill and all stacked-strata / placement-order / layer-settling / fixed-cut mixed-material proposals.
- **The engine's part is delivered (`#986`, 22 December 2026):**
  - One edit changes up to three cells, the source included, or none of them, also across regions. This holds on function arenas that opt in and are funded for it; everywhere else the most is two cells.
  - A raised corner can hold its own material and be full or partly filled (levels 1 to 15; the game decides what a level means). Only cells that use this cost more.
  - Recipe terrain gets no new features (owner `MG`). It stays for predefined playtest layouts and a future testing arena.
  - Units, piling and settling are Widdershins rules.
- **Air below the lowest level (`#1037`, `#1039`, owner `NY`):** a function world can say that there is air under its lowest level, so a floor can be dug through and a floating scene stays hidden from below until something known reaches it. Recipe terrain does not have this.
- **Scenes checked (23 December 2026):** Widdershins `106` runs all 27 of its scenes on `35ce1fb2f`, and its independent review approved the conversion and, in a test apart from the game, a strike across regions with a lost reply, an eviction and retries. The design document is deleted (owner `ML`).
- **In the game (25 December 2026):** the owner passed all four checks on numbered `106`. Widdershins adopted `35ce1fb2f` in its general player `116`, where `H1` and `H2` passed again (11 of 11 cases). A click that got no route for 30 seconds and a drawing timeout at a low view angle were each seen once in `106`. They stay listed as known problems, and nobody looks for their causes unless they reproduce reliably (owner `PK`). Live mixed-material digging is Widdershins' own work (`117`, `118`) and needs no engine change so far.

## 3. Engine follow-ups

No approved engine work is open. Widdershins builds mixed-material digging on `35ce1fb2f`; engine work follows only from a demonstrated gap.

- **Parked by earlier decisions:** `#742`, `#825` and `#831`.
- **Waiting for a gameplay need:** over function ground a stream of reads can run ahead of an edit while the edit's chunk is analysed. Decide when a scene shows it matters.

## Completed / retired

- **Guide review of 23 December (owner `PF`):** no defect found in the code; two wrong sentences in the terrain README corrected (owner `PI`).
- **Air below a function world's lowest level (owner `NY`, `PC`):** `#1037` (PR `#1038`) and `#1039` (PR `#1040`), 23 December 2026.
- **Loading asks for a free slot first (owner `PA`):** `#1035`, PR `#1036`. Loading 780 regions with 8 slots took 5.9 s instead of 21.3 s in the engine's probe on function ground. The game itself was not measured.
- **Loaded regions are looked up (owner `NU`):** `#1033`, PR `#1034`, with the measurement that led to `#1035`.
- **Copies of function terrain planned by runs (`WGS-45`, owner `NP`):** `#1030`, PR `#1031`. A copy of 8 regions takes 205–215 ms of CPU instead of 532–575 ms. Owner `LF` stands: cave knowledge is equal for the same successfully staged chunks.
- **Guide review of 22 December (owner `NC`):** all four findings merged: `#1024` (PR `#1027`), `#1025` (PR `#1029`), `#1026` (PR `#1028`). An edit's memory charge stays an admission figure and the README states the measured extra (owner `NM`).
- **Shorter documentation (`#741`, owner `MU`):** documents and evidence went from 3,665,263 to 3,069,643 bytes; comments in PR `#1023`.
- **Follow-ups of the 20 December guide review:** `#967` (PR `#981`), where function arenas evaluate sky levels (`#979`, PR `#980`), the count and position assertions (`#983`, PR `#985`), terrain-measure retired (`#1016`, PR `#1017`).
- **World-generation split (`#841`):** every slice delivered, `WGS-45` last; its design document is retired (owner `NF`).
- **Equal-quarter terrain (`#900`):** closed 17 December 2026 (`EQ-1` `#901`, `EQ-2` `#915`, `EQ-3` `#918`); the merged SHA went to `ws-manager` for Widdershins `087`.
- **WGS-13 (`#905` / PR `#908`):** merged 17 December 2026.
- **Sample a freshly rendered colour target on the GPU (Widdershins `069`):** Completed and merged on 9 December 2026 via `#867` / PR `#868` (`copyTargetToTexture`, pin `0bf76a266`); verified and landed in Widdershins `069`.
